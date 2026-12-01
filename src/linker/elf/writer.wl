// src/linker/elf/writer.wl
import * from "model.wl"
import * from "image_model.wl"
import * from "symbols.wl"
import elf_image_layout, elf_load_alignment from "layout.wl"
import elf_select_groups from "groups.wl"
import ElfArchive from "archive_model.wl"
import extract_elf_archives from "extract.wl"
import elf_collect_got, elf_got_reloc, elf_got_key from "got.wl"
import elf_read_u32 from "reader.wl"
import elf_a64_reloc_width, elf_a64_reloc_bits from "aarch64_relocs.wl"
import link_put_word from "../bytes.wl"
import ET_EXEC, ELF_MAGIC, PT_LOAD, PT_GNU_STACK, SHT_PROGBITS from "format.wl"
import LINK_BUFFER_MAX, LINK_SIGNED_I32_MIN, LINK_SIGNED_I32_MAX from "../limits.wl"


func elf_put(bytes: Vector(Byte), at: Int, width: Int, value: UInt64) -> Void {
    link_put_word(bytes, at, width, value);
}

struct ElfAddress(value: UInt64 = 0UL, message: String = "")

func elf_symbol_address(objects: Vector(ElfObject), layout: ElfLayout, ref names: ElfNameIndex, ref_id: ElfSymbolRef, weak_value: UInt64 = 0UL, reject_undefined_weak: Bool = false) -> ElfAddress {
// resolve the virtual address of a local or global ELF symbol
    let symbol = objects[ref_id.object].symbols[ref_id.symbol];
    let target = ref_id;
    if (symbol.binding != 0) {
        target = names.entries[elf_symbol_slot(objects, ref names, ref_id)].definition;
        if (target.object < 0 && symbol.binding == 2) {
            if reject_undefined_weak {
                // fail if R_AARCH64_CALL26 targets an undefined weak symbol (BL #0 would branch to addend)
                return ElfAddress(message="AArch64 R_AARCH64_CALL26 targets an undefined weak symbol");
            }
            return ElfAddress(weak_value);
        }
    } else if (symbol.index == 0) {
        return ElfAddress();
    }

    if (target.object < 0) { return ElfAddress(message="Undefined ELF symbol"); }

    symbol = objects[target.object].symbols[target.symbol];
    if (symbol.section == -2) {
        let common = names.common_map.lookup(elf_common_key(target));
        if (common is null) { return ElfAddress(message="ELF COMMON has no allocation"); }

        return ElfAddress(layout.commons[common]);
    }

    if (symbol.section == -1) { return ElfAddress(symbol.value); }
    if (symbol.section <= 0) { return ElfAddress(message="Undefined local ELF symbol"); }

    let section = objects[target.object].sections[symbol.section];
    if ((section.flags & 2UL) == 0UL) { return ElfAddress(message="ELF relocation references a non-allocated section"); }
    if (layout.placements[target.object][symbol.section].address == 0UL) {
        return ElfAddress(message="ELF relocation references a discarded local symbol");
    }

    return ElfAddress(layout.placements[target.object][symbol.section].address + symbol.value);
}

func elf_relocate(objects: Vector(ElfObject), selection: ElfSelection, layout: ElfLayout, ref names: ElfNameIndex, got: ElfGot, bytes: Vector(Byte), machine: UInt32 = 62U) -> String {
// apply an ELF64 relocation using 64-bit wrapping arithmetic before width checks
    for (let o = 0; o < objects.length(); o++) {
        for (let s = 0; s < objects[o].sections.length(); s++) {
            let section = objects[o].sections[s];
            if (!selection.kept[o][s] || (section.flags & 2UL) == 0UL) { continue; }
            let place = layout.placements[o][s];

            for (let r = 0; r < section.relocs.length(); r++) {
                let relocation = section.relocs[r];
                if (relocation.source >= 0 && !selection.kept[o][relocation.source]) { continue; }
                if (!selection.kept[o][objects[o].symbols[relocation.symbol].table]) {
                    return "ELF relocation references a discarded symbol table";
                }
                if (relocation.kind == 0U || (machine == 183U && relocation.kind == 256U)) { continue; }
                let width = 4;

                if (machine == 183U) {
                    width = elf_a64_reloc_width(relocation.kind);
                    if (width == 0) { return "Unsupported AArch64 ELF relocation"; }
                } else if (relocation.kind == 1U) { width = 8; }
                else if (relocation.kind != 2U && relocation.kind != 4U && relocation.kind != 10U && relocation.kind != 11U &&
                    !elf_got_reloc(relocation.kind)) {
                    return "Unsupported x86-64 ELF relocation";
                }

                if (place.file < 0 || relocation.offset > section.size || UInt64(width) > section.size - relocation.offset) {
                    return "ELF relocation field is outside initialized section storage";
                }

                let source = ElfSymbolRef(o, relocation.symbol);
                let address = ElfAddress();
                if (elf_got_reloc(relocation.kind, machine)) {
                    let slot = got.index.lookup(elf_got_key(objects, ref names, source));
                    if (slot is null || layout.got.file < 0) { return "ELF GOT relocation has no allocated slot"; }
                    address.value = layout.got.address + UInt64(slot) * 8UL;
                } else {
                    let weak_value = 0UL;
                    if (machine == 183U && relocation.kind == 261U) {
                        // for PREL32 against an undefined weak symbol, S is P.
                        weak_value = place.address + relocation.offset;
                    }
                    let direct_call = machine == 183U && relocation.kind == 283U;
                    address = elf_symbol_address(objects, layout, ref names, source, weak_value, reject_undefined_weak=direct_call);
                }

                if (address.message.length() != 0) { return address.message; }
                if (machine == 183U) {
                    let at = place.file + Int(relocation.offset);
                    let word = 0U;
                    if (width == 4) { word = elf_read_u32(bytes, at); }
                    let patched = elf_a64_reloc_bits(relocation.kind, word, address.value,
                        place.address + relocation.offset, relocation.addend);
                    if (patched.message.length() != 0) { return patched.message; }

                    elf_put(bytes, at, width, patched.bits);

                    continue;
                }

                let value = Int128(address.value) + Int128(relocation.addend);
                if (relocation.kind == 2U || relocation.kind == 4U || elf_got_reloc(relocation.kind)) {
                    value -= Int128(place.address + relocation.offset);
                }

                let modulus = Int128(18446744073709551615UL) + Int128(1);
                if (value < Int128(0)) { value += modulus; }
                else if (value >= modulus) { value -= modulus; }
                if (relocation.kind == 10U) {
                    if (value > Int128(4294967295UL)) { return "ELF unsigned 32-bit relocation overflow"; }
                } else if (relocation.kind != 1U) {
                    if (value >= Int128(9223372036854775807UL) + Int128(1)) { value -= modulus; }
                    if (value < Int128(LINK_SIGNED_I32_MIN) || value > Int128(LINK_SIGNED_I32_MAX)) {
                        return "ELF signed 32-bit relocation overflow";
                    }
                }

                let bits = 0UL;
                if (value < Int128(0)) { bits = 4294967296UL - UInt64(-value); }
                else { bits = UInt64(value); }
                elf_put(bytes, place.file + Int(relocation.offset), width, bits);
            }
        }
    }

    return "";
}

func elf_program_header(bytes: Vector(Byte), at: Int, kind: UInt32, flags: UInt32, offset: UInt64, address: UInt64, filesz: UInt64, memsz: UInt64, alignment: UInt64) -> Void {
    elf_put(bytes, at, 4, UInt64(kind));
    elf_put(bytes, at + 4, 4, UInt64(flags));
    elf_put(bytes, at + 8, 8, offset);
    elf_put(bytes, at + 16, 8, address);
    elf_put(bytes, at + 24, 8, address);
    elf_put(bytes, at + 32, 8, filesz);
    elf_put(bytes, at + 40, 8, memsz);
    elf_put(bytes, at + 48, 8, alignment);
}

func write_elf(objects: Vector(ElfObject), entry: String = "_start", base: UInt64 = 4194304UL, archives: Optional(Vector(ElfArchive)) = null, machine: UInt32 = 62U) -> ElfImageResult {
// write a static non-dynamic ELF64 executable
    let libraries: Vector(ElfArchive) = [];
    if (archives is !null) { libraries = archives; }

    let page = elf_load_alignment(machine);
    if ((objects.length() == 0 && libraries.length() == 0) || entry.length() == 0 || (base & (page - 1UL)) != 0UL || base < page ||
        base > 140737488355328UL - UInt64(LINK_BUFFER_MAX)) {
        return ElfImageResult(message="Invalid ELF entry or image base");
    }

    if (libraries.length() != 0) {
        let extracted = extract_elf_archives(objects, libraries, entry, machine);
        if (extracted.message.length() != 0) { return ElfImageResult(message=extracted.message); }

        // copy only the local vector handle; never mutate the caller's slice.
        objects = extracted.objects;
    }

    let selection = elf_select_groups(objects);
    if (selection.message.length() != 0) { return ElfImageResult(message=selection.message); }

    let names = ElfNameIndex();
    let message = elf_define_symbols(objects, selection, ref names);
    if (message.length() != 0) { return ElfImageResult(message=message); }

    let got = elf_collect_got(objects, selection, ref names, machine);
    if (got.message.length() != 0) { return ElfImageResult(message=got.message); }

    let layout = elf_image_layout(objects, selection, names, base, got.slots.length(), machine=machine);
    if (layout.message.length() != 0) { return ElfImageResult(message=layout.message); }

    let entry_ref = elf_entry_symbol(objects, names, entry);
    if (entry_ref.object < 0) { return ElfImageResult(message="Undefined ELF entry symbol"); }

    let symbol = objects[entry_ref.object].symbols[entry_ref.symbol];
    if (symbol.section <= 0) { return ElfImageResult(message="ELF entry must belong to executable storage"); }

    let section = objects[entry_ref.object].sections[symbol.section];
    if ((section.flags & 4UL) == 0UL || symbol.value >= section.size || section.kind != SHT_PROGBITS) {
        return ElfImageResult(message="ELF entry must belong to initialized executable storage");
    }

    let start = elf_symbol_address(objects, layout, ref names, entry_ref);
    if (start.message.length() != 0) { return ElfImageResult(message=start.message); }
    if (machine == 183U && (start.value & 3UL) != 0UL) {
        return ElfImageResult(message="Unaligned AArch64 ELF entry");
    }

    let bytes: Vector(Byte) = [];
    for (let pad = 0; pad < layout.file_size; pad++) {
        bytes.append(Byte(0));
    }

    for (let o = 0; o < objects.length(); o++) {
        for (let s = 0; s < objects[o].sections.length(); s++) {
            let place = layout.placements[o][s];
            if (place.file < 0) { continue; }
            let data = objects[o].sections[s].data;
            for (let b = 0; b < data.size; b++) {
                bytes[place.file + b] = objects[o].bytes[data.offset + b];
            }
        }
    }

    for (let g = 0; g < got.slots.length(); g++) {
        let address = elf_symbol_address(objects, layout, ref names, got.slots[g]);
        if (address.message.length() != 0) { return ElfImageResult(message=address.message); }

        elf_put(bytes, layout.got.file + g * 8, 8, address.value);
    }

    message = elf_relocate(objects, selection, layout, ref names, got, bytes, machine);
    if (message.length() != 0) { return ElfImageResult(message=message); }

    elf_put(bytes, 0, 4, UInt64(ELF_MAGIC));
    bytes[4] = Byte(2);
    bytes[5] = Byte(1);
    bytes[6] = Byte(1);
    elf_put(bytes, 16, 2, UInt64(ET_EXEC));
    elf_put(bytes, 18, 2, UInt64(machine));
    elf_put(bytes, 20, 4, 1UL);
    elf_put(bytes, 24, 8, start.value);
    elf_put(bytes, 32, 8, 64UL);
    elf_put(bytes, 52, 2, 64UL);
    elf_put(bytes, 54, 2, 56UL);
    elf_put(bytes, 56, 2, UInt64(layout.segments.length() + 1));

    for (let p = 0; p < layout.segments.length(); p++) {
        let segment = layout.segments[p];
        elf_program_header(bytes, 64 + p * 56, PT_LOAD, segment.flags, UInt64(segment.offset), segment.address,
            UInt64(segment.filesz), segment.memsz, page);
    }

    elf_program_header(bytes, 64 + layout.segments.length() * 56, PT_GNU_STACK, 6U, 0UL, 0UL, 0UL, 0UL, 16UL);

    return ElfImageResult(image=ElfImage(bytes, start.value));
}
