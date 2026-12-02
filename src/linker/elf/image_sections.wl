// src/linker/elf/image_sections.wl
import ElfObject from "model.wl"
import ElfLayout, ElfSelection from "image_model.wl"
import ElfDynamicPlan from "dynamic_model.wl"
import ElfDynamicTables from "dynamic_tables.wl"
import elf_put from "writer.wl"
import * from "format.wl"
import LINK_BUFFER_MAX from "../limits.wl"


struct ElfImageSection(name: Int, kind: UInt32, flags: UInt64, address: UInt64, offset: UInt64,
    size: UInt64, alignment: UInt64, link: Int = 0, info: Int = 0, entsize: UInt64 = 0UL)

struct ElfDynamicSlots(
    plt: Int = -1,
    interp: Int = -1,
    dynstr: Int = -1,
    dynsym: Int = -1,
    hash: Int = -1,
    versym: Int = -1,
    verneed: Int = -1,
    rela: Int = -1,
    dynamic: Int = -1,
    got: Int = -1,
    preinit_array: Int = -1,
    init_array: Int = -1,
    fini_array: Int = -1,
    relro_padding: Int = -1,
    eh_frame: Int = -1,
    eh_frame_hdr: Int = -1
)

func elf_dynamic_array_slot(slots: ElfDynamicSlots, kind: Int) -> Int {
// map lifecycle array kind (0=preinit, 1=init, 2=fini) to its synthetic slot.
    if (kind == 0) { return slots.preinit_array; }
    if (kind == 1) { return slots.init_array; }
    if (kind == 2) { return slots.fini_array; }

    return -1;
}

func elf_image_section_name(names: Vector(Byte), text: String) -> Int {
    let at = names.length();
    for (let b = 0; b < text.length(); b++) {
        names.append(text[b]);
    }

    names.append(Byte(0));

    return at;
}

func elf_dynamic_sections(bytes: Vector(Byte), objects: Vector(ElfObject), kept: ElfSelection, layout: ElfLayout,
    plan: ElfDynamicPlan, tables: ElfDynamicTables, synthetic: Int, slots: ElfDynamicSlots) -> String {
// emit ELF64 section headers and patch final .dynsym shndx values
    let names: Vector(Byte) = [Byte(0)];
    let sections: Vector(ElfImageSection) = [ElfImageSection(0, SHT_NULL, 0UL, 0UL, 0UL, 0UL, 0UL)];
    let indices: Vector(Vector(Int)) = [];

    for (let o = 0; o < objects.length(); o++) {
        let object = objects[o];
        let map: Vector(Int) = [];
        for (let s = 0; s < object.sections.length(); s++) {
            map.append(0);
            let section = object.sections[s];
            let place = layout.placements[o][s];
            if (!kept.kept[o][s] || (section.flags & 2UL) == 0UL || place.address == 0UL) { continue; }
            let name = names.length();
            for (let b = 0; b < section.name.size; b++) {
                names.append(object.bytes[section.name.offset + b]);
            }
            names.append(Byte(0));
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
        sections.append(ElfImageSection(elf_image_section_name(names, ".bss.common"), SHT_NOBITS, 3UL, first,
            UInt64(layout.file_size), last - first, alignment));
    }

    let meta = indices[synthetic];
    // redirect symbols in packed array/frame inputs to their merged output section.
    for (let part = 0; part < plan.arrays.parts.length(); part++) {
        let array = plan.arrays.parts[part];
        indices[array.object][array.section] = meta[elf_dynamic_array_slot(slots, array.kind)];
    }

    for (let f = 0; f < plan.frames.parts.length(); f++) {
        let frame = plan.frames.parts[f];
        indices[frame.object][frame.section] = meta[slots.eh_frame];
    }

    // runtime loaders use PT_DYNAMIC, but static/inspect tools read section links.
    // .dynsym has a single local STN_UNDEF entry at index 0, so sh_info = 1.
    let dynstr = meta[slots.dynstr];
    let dynsym = meta[slots.dynsym];
    sections[dynstr].kind = SHT_STRTAB;
    sections[dynsym].kind = SHT_DYNSYM;
    sections[dynsym].link = dynstr;
    sections[dynsym].info = 1;
    sections[dynsym].entsize = 24UL;

    let hash = meta[slots.hash];
    sections[hash].kind = SHT_HASH;
    sections[hash].link = dynsym;
    sections[hash].entsize = 4UL;

    let versym = meta[slots.versym];
    sections[versym].kind = SHT_GNU_VERSYM;
    sections[versym].link = dynsym;
    sections[versym].entsize = 2UL;
    let verneed = meta[slots.verneed];
    sections[verneed].kind = SHT_GNU_VERNEED;
    sections[verneed].link = dynstr;
    sections[verneed].info = tables.need_count;

    let rela = meta[slots.rela];
    sections[rela].kind = SHT_RELA;
    sections[rela].link = dynsym;
    sections[rela].entsize = 24UL;

    let dynamic = meta[slots.dynamic];
    sections[dynamic].kind = SHT_DYNAMIC;
    sections[dynamic].link = dynstr;
    sections[dynamic].entsize = 16UL;

    for (let array = 0; array < 3; array++) {
        let kind = SHT_PREINIT_ARRAY;
        if (array == 1) { kind = SHT_INIT_ARRAY; }
        if (array == 2) { kind = SHT_FINI_ARRAY; }
        let output_slot = meta[elf_dynamic_array_slot(slots, array)];
        sections[output_slot].kind = kind;
        sections[output_slot].entsize = 8UL;
    }

    // dynsym was sized before output section numbers existed, fill them now.
    for (let e = 0; e < tables.exports.length(); e++) {
        let target = tables.exports[e];
        let symbol = objects[target.object].symbols[target.symbol];
        let index = 65521;
        if (symbol.section == -2) { index = common; }
        else if (symbol.section > 0) { index = indices[target.object][symbol.section]; }
        if (index == 0) { return "ELF export has no output section"; }
        elf_put(bytes, layout.placements[synthetic][slots.dynsym].file + (plan.imports.imports.length() + 1 + e) * 24 + 6,
            2, UInt64(index));
    }

    // append section headers after all PT_LOAD segments so virtual addresses
    // already baked into code and relocations stay untouched.
    let strings = sections.length();
    let string_name = elf_image_section_name(names, ".shstrtab");
    sections.append(ElfImageSection(string_name, SHT_STRTAB, 0UL, 0UL, UInt64(bytes.length()), UInt64(names.length()), 1UL));
    if (sections.length() >= 65280 || UInt64(bytes.length()) + UInt64(names.length()) +
        UInt64(sections.length()) * 64UL + 7UL > UInt64(LINK_BUFFER_MAX)) {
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
