// src/linker/elf/image_sections.wl
import ElfObject from "model.wl"
import ElfLayout, ElfSelection from "image_model.wl"
import ElfDynamicPlan from "dynamic_model.wl"
import ElfDynamicTables from "dynamic_tables.wl"
import elf_put from "writer.wl"


struct ElfImageSection(name: Int, kind: UInt32, flags: UInt64, address: UInt64, offset: UInt64,
    size: UInt64, alignment: UInt64, link: Int = 0, info: Int = 0, entsize: UInt64 = 0UL)

func elf_image_section_name(names: Vector(Byte), text: String) -> Int {
    let at = names.length();
    for (let b = 0; b < text.length(); b++) {
        names.append(text[b]);
    }

    names.append(Byte(0));

    return at;
}

func elf_dynamic_sections(bytes: Vector(Byte), objects: Vector(ElfObject), kept: ElfSelection, layout: ElfLayout,
    plan: ElfDynamicPlan, tables: ElfDynamicTables, synthetic: Int) -> String {
// emit ELF64 section headers and patch final .dynsym shndx values
    let names: Vector(Byte) = [Byte(0)];
    let sections: Vector(ElfImageSection) = [ElfImageSection(0, 0U, 0UL, 0UL, 0UL, 0UL, 0UL)];
    let indices: Vector(Vector(Int)) = [];
    let metadata = [".plt", ".interp", ".dynstr", ".dynsym", ".hash", ".gnu.version", ".gnu.version_r",
        ".rela.dyn", ".dynamic", ".got", ".preinit_array", ".init_array", ".fini_array", ".relro.padding",
        ".eh_frame", ".eh_frame_hdr"];

    for (let o = 0; o < objects.length(); o++) {
        let object = objects[o];
        let map: Vector(Int) = [];
        for (let s = 0; s < object.sections.length(); s++) {
            map.append(0);
            let section = object.sections[s];
            let place = layout.placements[o][s];
            if (!kept.kept[o][s] || (section.flags & 2UL) == 0UL || place.address == 0UL) { continue; }
            let name = names.length();
            if (o == synthetic) { name = elf_image_section_name(names, metadata[s]); }
            else {
                for (let b = 0; b < section.name.size; b++) {
                    names.append(object.bytes[section.name.offset + b]);
                }
                names.append(Byte(0));
            }
            map[s] = sections.length();
            let offset = UInt64(layout.file_size);
            if (place.file >= 0) { offset = UInt64(place.file); }
            sections.append(ElfImageSection(name, section.kind, section.flags & 7UL, place.address,
                offset, section.size, section.alignment));
        }
        indices.append(map);
    }

    let common = 0;
    if (plan.names.commons.length() != 0) {
        let first = layout.commons[0];
        let last = layout.commons[layout.commons.length() - 1] + plan.names.commons[plan.names.commons.length() - 1].size;
        let alignment = plan.names.commons[0].alignment;
        common = sections.length();
        sections.append(ElfImageSection(elf_image_section_name(names, ".bss.common"), 8U, 3UL, first,
            UInt64(layout.file_size), last - first, alignment));
    }

    let meta = indices[synthetic];
    // array and frame inputs were packed into synthetic storage before layout,
    // their symbols must name the merged output section as well.
    // slots 10..12 and 14 follow the metadata order in elf_dynamic_image.
    for (let part = 0; part < plan.arrays.parts.length(); part++) {
        let array = plan.arrays.parts[part];
        indices[array.object][array.section] = meta[10 + array.kind];
    }

    for (let f = 0; f < plan.frames.parts.length(); f++) {
        let frame = plan.frames.parts[f];
        indices[frame.object][frame.section] = meta[14];
    }

    // runtime loaders use PT_DYNAMIC, but static/inspect tools read section links.
    // .dynsym has a single local STN_UNDEF entry at index 0, so sh_info = 1.
    sections[meta[2]].kind = 3U;
    sections[meta[3]].kind = 11U;
    sections[meta[3]].link = meta[2];
    sections[meta[3]].info = 1;
    sections[meta[3]].entsize = 24UL;

    sections[meta[4]].kind = 5U;
    sections[meta[4]].link = meta[3];
    sections[meta[4]].entsize = 4UL;

    sections[meta[5]].kind = 0x6fffffffU;
    sections[meta[5]].link = meta[3];
    sections[meta[5]].entsize = 2UL;
    sections[meta[6]].kind = 0x6ffffffeU;
    sections[meta[6]].link = meta[2];
    sections[meta[6]].info = tables.need_count;

    sections[meta[7]].kind = 4U;
    sections[meta[7]].link = meta[3];
    sections[meta[7]].entsize = 24UL;

    sections[meta[8]].kind = 6U;
    sections[meta[8]].link = meta[2];
    sections[meta[8]].entsize = 16UL;

    for (let array = 0; array < 3; array++) {
        let kind = 16U;
        if (array == 1) { kind = 14U; }
        if (array == 2) { kind = 15U; }
        sections[meta[10 + array]].kind = kind;
        sections[meta[10 + array]].entsize = 8UL;
    }

    // dynsym was sized before output section numbers existed, fill them now.
    for (let e = 0; e < tables.exports.length(); e++) {
        let target = tables.exports[e];
        let symbol = objects[target.object].symbols[target.symbol];
        let index = 65521;
        if (symbol.section == -2) { index = common; }
        else if (symbol.section > 0) { index = indices[target.object][symbol.section]; }
        if (index == 0) { return "ELF export has no output section"; }
        elf_put(bytes, layout.placements[synthetic][3].file + (plan.imports.imports.length() + 1 + e) * 24 + 6,
            2, UInt64(index));
    }

    // append section headers after all PT_LOAD segments so virtual addresses
    // already baked into code and relocations stay untouched.
    let strings = sections.length();
    let string_name = elf_image_section_name(names, ".shstrtab");
    sections.append(ElfImageSection(string_name, 3U, 0UL, 0UL, UInt64(bytes.length()), UInt64(names.length()), 1UL));
    if (sections.length() >= 65280 || UInt64(bytes.length()) + UInt64(names.length()) +
        UInt64(sections.length()) * 64UL + 7UL > 2147483647UL) {
        return "ELF output section table exceeds the current size limit";
    }

    for (let n = 0; n < names.length(); n++) {
        bytes.append(names[n]);
    }

    while ((bytes.length() & 7) != 0) {
        bytes.append(Byte(0));
    }

    let table = bytes.length();
    for (let h = 0; h < sections.length() * 64; h++) {
        bytes.append(Byte(0));
    }

    for (let i = 1; i < sections.length(); i++) {
        let section = sections[i];
        let at = table + i * 64;
        elf_put(bytes, at, 4, UInt64(section.name));
        elf_put(bytes, at + 4, 4, UInt64(section.kind));
        elf_put(bytes, at + 8, 8, section.flags);
        elf_put(bytes, at + 16, 8, section.address);
        elf_put(bytes, at + 24, 8, section.offset);
        elf_put(bytes, at + 32, 8, section.size);
        elf_put(bytes, at + 40, 4, UInt64(section.link));
        elf_put(bytes, at + 44, 4, UInt64(section.info));
        elf_put(bytes, at + 48, 8, section.alignment);
        elf_put(bytes, at + 56, 8, section.entsize);
    }

    elf_put(bytes, 40, 8, UInt64(table));
    elf_put(bytes, 58, 2, 64UL);
    elf_put(bytes, 60, 2, UInt64(sections.length()));
    elf_put(bytes, 62, 2, UInt64(strings));

    return "";
}
