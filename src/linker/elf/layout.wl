// src/linker/elf/layout.wl
import * from "model.wl"
import * from "image_model.wl"
import elf_name_matches from "reader.wl"
import SHT_INIT_ARRAY, SHT_FINI_ARRAY, SHT_PREINIT_ARRAY, SHT_X86_64_UNWIND, SHT_PROGBITS, SHT_NOBITS, SHF_EXCLUDE from "format.wl"
import LINK_BUFFER_MAX from "../limits.wl"


func elf_image_align(value: UInt64, alignment: UInt64) -> UInt64 {
// align value up to a validated power-of-two boundary
    if (alignment <= 1UL) { return value; }

    return (value + alignment - 1UL) & ~(alignment - 1UL);
}

func elf_load_group(section: ElfSection) -> Int {
    if ((section.flags & 4UL) != 0UL) { return 0; }
    if ((section.flags & 1UL) != 0UL) { return 2; }

    return 1;
}

func elf_load_alignment(machine: UInt32) -> UInt64 {
    // AArch64 Linux uses up to 64 KiB pages, so keep segment alignment >= 64 KiB.
    if (machine == 183U) { return 65536UL; }

    return 4096UL;
}

func elf_image_layout(objects: Vector(ElfObject), selection: ElfSelection, names: ElfNameIndex, base: UInt64, got_count: Int = 0, allow_arrays: Bool = false, allow_frames: Bool = false, machine: UInt32 = 62U) -> ElfLayout {
// partition kept sections into R/RX/RW PT_LOAD segments with page separation
    if (got_count < 0 || UInt64(got_count) > UInt64(LINK_BUFFER_MAX) / 8UL) {
        return ElfLayout(message="ELF GOT exceeds the current image size limit");
    }

    let layout = ElfLayout();
    if (machine != 62U && machine != 183U) {
        return ElfLayout(message="Unsupported ELF image target machine");
    }

    let page = elf_load_alignment(machine);

    for (let o = 0; o < objects.length(); o++) {
        if (objects[o].machine != machine || (objects[o].osabi != 0 && objects[o].osabi != 3) || objects[o].abi_version != 0) {
            return ElfLayout(message="ELF image inputs do not match the Linux target machine or ABI");
        }

        let placements: Vector(ElfPlacement) = [];
        for (let s = 0; s < objects[o].sections.length(); s++) {
            let section = objects[o].sections[s];
            placements.append(ElfPlacement());
            if (!selection.kept[o][s]) { continue; }
            if ((section.flags & 4UL) != 0UL && elf_name_matches(objects[o], section.name, ".note.GNU-stack")) {
                return ElfLayout(message="Executable ELF stacks are not supported");
            }
            if ((section.flags & SHF_EXCLUDE) != 0UL) {
                return ElfLayout(message="Excluded ELF sections are not supported yet");
            }
            if ((section.flags & 2UL) == 0UL) { continue; }
            let array = allow_arrays && (section.kind == SHT_INIT_ARRAY || section.kind == SHT_FINI_ARRAY || section.kind == SHT_PREINIT_ARRAY);

            let frame = allow_frames && section.kind == SHT_X86_64_UNWIND && elf_name_matches(objects[o], section.name, ".eh_frame");
            if ((section.kind != SHT_PROGBITS && section.kind != SHT_NOBITS && !array && !frame) || (section.flags & 1024UL) != 0UL) {
                return ElfLayout(message="Unsupported allocated ELF section type or TLS storage");
            }
            if ((section.flags & 5UL) == 5UL) { return ElfLayout(message="Writable executable ELF sections are not supported"); }
            if (section.alignment > 1048576UL || section.size > UInt64(LINK_BUFFER_MAX)) {
                return ElfLayout(message="ELF section exceeds the current image size or alignment limit");
            }
        }

        layout.placements.append(placements);
    }

    let cursor = 0UL;
    let file_end = 0UL;
    for (let group = 0; group < 3; group++) {
        let start = elf_image_align(cursor, page);
        let position = start;
        if (group == 0) { position = 4096UL; }

        let present = group == 0;

        // place SHT_PROGBITS before SHT_NOBITS within each segment.
        for (let pass = 0; pass < 2; pass++) {
            for (let o = 0; o < objects.length(); o++) {
                for (let s = 0; s < objects[o].sections.length(); s++) {
                    let section = objects[o].sections[s];
                    if (!selection.kept[o][s] || (section.flags & 2UL) == 0UL || elf_load_group(section) != group ||
                        ((section.kind == SHT_NOBITS) != (pass == 1))) { continue; }

                    present = true;
                    position = elf_image_align(base + position, section.alignment) - base;
                    if (position > UInt64(LINK_BUFFER_MAX) || section.size > UInt64(LINK_BUFFER_MAX) - position) {
                        return ElfLayout(message="ELF image exceeds the current size limit");
                    }

                    layout.placements[o][s] = ElfPlacement(address=base + position);
                    if (pass == 0) { layout.placements[o][s].file = Int(position); }

                    position += section.size;
                }
            }

            if (pass == 0) {
                if (group == 1 && got_count != 0) {
                    // place static/read-only sections in R rather than RW.
                    position = elf_image_align(base + position, 8UL) - base;
                    let size = UInt64(got_count) * 8UL;
                    if (position > UInt64(LINK_BUFFER_MAX) || size > UInt64(LINK_BUFFER_MAX) - position) {
                        return ElfLayout(message="ELF GOT exceeds the current image size limit");
                    }

                    layout.got = ElfPlacement(Int(position), base + position);
                    position += size;
                    present = true;
                }

                file_end = position;
            }
        }

        if (group == 2) {
            // place COMMON symbols after NOBITS at the tail of the RW segment.
            for (let c = 0; c < names.commons.length(); c++) {
                let common = names.commons[c];
                if (common.alignment > 1048576UL || common.size > UInt64(LINK_BUFFER_MAX)) {
                    return ElfLayout(message="ELF COMMON exceeds the current size or alignment limit");
                }

                position = elf_image_align(base + position, common.alignment) - base;
                if (position > UInt64(LINK_BUFFER_MAX) || common.size > UInt64(LINK_BUFFER_MAX) - position) {
                    return ElfLayout(message="ELF COMMON exceeds the current image size limit");
                }

                layout.commons.append(base + position);
                position += common.size;
                present = true;
            }
        }

        if present {
            let flags = 4U;
            if (group == 0) { flags |= 1U; }
            if (group == 2) { flags |= 2U; }
            layout.segments.append(ElfSegment(Int(start), base + start, Int(file_end - start), position - start, flags));
            cursor = position;
            if (file_end > UInt64(layout.file_size)) { layout.file_size = Int(file_end); }
        }
    }

    return layout;
}
