// src/compiler/machine/elf.wl
import * from "object.wl"


struct ElfSection(
    name: String,
    kind: UInt32,
    flags: UInt64,
    align: UInt64,
    data: Vector(Byte),
    link: UInt32,
    info: UInt32,
    entsize: UInt64
)

func elf_u16(ref out: Vector(Byte), value: UInt32) -> Void {
    out.append(Byte(value & 255U));
    out.append(Byte((value >> 8U) & 255U));
}

func elf_u32(ref out: Vector(Byte), value: UInt32) -> Void {
    out.append(Byte(value & 255U));
    out.append(Byte((value >> 8U) & 255U));
    out.append(Byte((value >> 16U) & 255U));
    out.append(Byte((value >> 24U) & 255U));
}

func elf_u64(ref out: Vector(Byte), value: UInt64) -> Void {
    elf_u32(ref out, UInt32(value & 4294967295UL));
    elf_u32(ref out, UInt32((value >> 32UL) & 4294967295UL));
}

func elf_i64(ref out: Vector(Byte), value: Long) -> Void {
    if (value >= 0L) {
        elf_u64(ref out, UInt64(value));

        return;
    }

    let magnitude: UInt64 = UInt64(-(value + 1L)) + 1UL;
    elf_u64(ref out, (~magnitude) + 1UL);
}

func elf_copy(ref out: Vector(Byte), data: Vector(Byte)) -> Void {
    let i: Int = 0;

    while (i < data.length()) {
        out.append(data[i]);
        i += 1;
    }
}

func elf_align(value: Int, alignment: Int) -> Int {
    if (alignment <= 1) { return value; }
    let mask: Int = alignment - 1;

    if (value > 2147483647 - mask) { return -1; }

    return (value + mask) & -alignment;
}

func elf_section_index(sections: Vector(ElfSection), name: String) -> Int {
    let i: Int = 0;

    while (i < sections.length()) {
        if (sections[i].name == name) { return i; }
        i += 1;
    }

    return -1;
}

func elf_add_string(ref table: Vector(Byte), name: String, ref offsets: Dict(String, Int)) -> Int {
    let old: Int = 0;
    old = offsets.get(name)?;
    catch(err) { old = 0; }

    if (old != 0 || name.length() == 0) { return old; }

    let offset: Int = table.length();
    let i: Int = 0;
    while (i < name.length()) {
        table.append(name[i]);
        i += 1;
    }

    table.append(Byte(0));
    offsets.put(name, offset);

    return offset;
}

func elf_reloc_data(
    relocations: Vector(MachineRelocation),
    indices: Vector(Int),
    symbols: Dict(String, Int)
) -> Vector(Byte)? {
// encode the RELA records for one section
    let out: Vector(Byte) = [];
    let i: Int = 0;

    while (i < indices.length()) {
        let relocation: MachineRelocation = relocations[indices[i]];
        let symbol: Int = 0;
        symbol = symbols.get(relocation.symbol)?;
        catch(err) { symbol = 0; }

        if (symbol == 0 || relocation.kind == 0U) { throw Error.InvalidArgument; }
        elf_u64(ref out, UInt64(relocation.offset));
        elf_u64(ref out, (UInt64(symbol) << 32UL) | UInt64(relocation.kind));
        elf_i64(ref out, relocation.addend);

        i += 1;
    }

    return out;
}

func elf_write_symbol(ref table: Vector(Byte), symbol: MachineSymbol, names: Dict(String, Int),
    sections: Dict(String, Int)) -> Void {
    let section = sections.lookup(symbol.section);
    let name = names.lookup(symbol.name);
    let type = UInt32(Int(symbol.elf_type));
    if (symbol.elf_type == MachineElfSymbolType.Inferred) {
        if (symbol.section == ".text" || symbol.section.starts_with(".text.")) { type = 2U; }
        else if (symbol.section.length() != 0) { type = 1U; }
    }
    let visibility: Byte = Byte(0);
    if (symbol.hidden) { visibility = Byte(2); }

    let name_offset = 0U;
    if (name is !null) { name_offset = UInt32(name); }
    let section_number = 0U;
    if (section is !null) { section_number = UInt32(section); }
    elf_u32(ref table, name_offset);
    table.append(Byte((UInt32(Int(symbol.elf_binding)) << 4U) | type));
    table.append(visibility);
    elf_u16(ref table, section_number);
    elf_u64(ref table, UInt64(symbol.offset));
    elf_u64(ref table, 0UL);
}

func elf64_object(input: MachineObject) -> Vector(Byte)? {
// serialize a target's sections and final ELF relocation numbers as ELF64
    // an empty relocatable object still carries the null symbol and section.
    if (input.machine == 0U) {
        throw Error.InvalidArgument;
    }

    let sections: Vector(ElfSection) = [];
    let section_numbers: Dict(String, Int) = Dict();
    let i: Int = 0;
    while (i < input.sections.length()) {
        let source: MachineSection = input.sections[i];

        if (source.name.length() == 0 || section_numbers.contains_key(source.name)) {
            throw Error.InvalidArgument;
        }

        let flags: UInt64 = 2UL;

        if (source.executable) { flags |= 4UL; }
        if (source.writable) { flags |= 1UL; }

        let align: UInt64 = UInt64(source.alignment);

        if (align == 0UL) { align = 1UL; }
        sections.append(ElfSection(name=source.name, kind=UInt32(Int(source.elf_kind)), flags=flags,
            align=align, data=source.bytes, link=0U, info=0U, entsize=0UL));
        section_numbers.put(source.name, sections.length());
        i += 1;
    }

    let strtab: Vector(Byte) = [Byte(0)];
    let stroffsets: Dict(String, Int) = Dict();
    let sym_indices: Dict(String, Int) = Dict();
    let locals = 0;

    for (i = 0; i < input.symbols.length(); i++) {
        let symbol: MachineSymbol = input.symbols[i];

        if (symbol.name.length() == 0 || sym_indices.contains_key(symbol.name)) {
            throw Error.InvalidArgument;
        }

        elf_add_string(ref strtab, symbol.name, ref stroffsets);
        sym_indices.put(symbol.name, i + 1);
        if (symbol.elf_binding == MachineElfSymbolBinding.Local) { locals++; }
    }

    let reloc_names: Vector(String) = [];
    // one list per input section keeps relocation order without rescanning
    // the entire object for each of the thousands of function sections.
    let reloc_groups: Vector(Vector(Int)) = [];

    for (i = 0; i < input.sections.length(); i++) {
        reloc_groups.append([]);
    }

    for (i = 0; i < input.relocations.length(); i++) {
        let section: Int = 0;
        section = section_numbers.get(input.relocations[i].section)?;
        catch(err) { section = 0; }

        if (section == 0) { throw Error.InvalidArgument; }

        reloc_groups[section - 1].append(i);
    }

    for (i = 0; i < input.sections.length(); i++) {
        let found: Bool = reloc_groups[i].length() != 0;

        if found { reloc_names.append(".rela" + input.sections[i].name); }
    }

    // Mark the object as not requiring an executable process stack. Without
    // this empty note GNU ld warns and may carry an executable-stack flag.
    if (!section_numbers.contains_key(".note.GNU-stack")) {
        sections.append(ElfSection(name=".note.GNU-stack", kind=1U, flags=0UL, align=1UL, data=[], link=0U, info=0U, entsize=0UL));
        section_numbers.put(".note.GNU-stack", sections.length());
    }

    for (i = 0; i < reloc_names.length(); i++) {
        sections.append(ElfSection(name=reloc_names[i], kind=4U, flags=0UL, align=8UL, data=[], link=0U, info=0U, entsize=24UL));
        section_numbers.put(reloc_names[i], sections.length());
    }

    let symtab_index: Int = sections.length();
    sections.append(ElfSection(name=".symtab", kind=2U, flags=0UL, align=8UL, data=[], link=0U,
        info=UInt32(locals + 1), entsize=24UL));
    section_numbers.put(".symtab", sections.length());
    let strtab_index: Int = sections.length();

    sections.append(ElfSection(name=".strtab", kind=3U, flags=0UL, align=1UL, data=strtab, link=0U, info=0U, entsize=0UL));
    section_numbers.put(".strtab", sections.length());
    let shstrtab_index: Int = sections.length();
    sections.append(ElfSection(name=".shstrtab", kind=3U, flags=0UL, align=1UL, data=[], link=0U, info=0U, entsize=0UL));
    section_numbers.put(".shstrtab", sections.length());

    let symtab: Vector(Byte) = [];
    elf_u32(ref symtab, 0U);
    let zero: Int = 0;
    while (zero < 20) {
        symtab.append(Byte(0));
        zero += 1;
    }

    // ELF requires STB_LOCAL symbols first; remap relocation indices if reordering changed them.
    let symbol_index = 1;
    if (locals != 0) {
        for (let s = 0; s < input.symbols.length(); s++) {
            let symbol = input.symbols[s];
            if (symbol.elf_binding != MachineElfSymbolBinding.Local) { continue; }
            elf_write_symbol(ref symtab, symbol, stroffsets, section_numbers);
            sym_indices.put(symbol.name, symbol_index);
            symbol_index++;
        }
    }

    for (let s = 0; s < input.symbols.length(); s++) {
        let symbol = input.symbols[s];
        if (symbol.elf_binding == MachineElfSymbolBinding.Local) { continue; }
        elf_write_symbol(ref symtab, symbol, stroffsets, section_numbers);
        if (locals != 0) {
            sym_indices.put(symbol.name, symbol_index);
            symbol_index++;
        }
    }

    sections[symtab_index].data = symtab;
    sections[symtab_index].link = UInt32(strtab_index + 1);

    for (i = 0; i < reloc_names.length(); i++) {
        let target: String = reloc_names[i].slice(5, reloc_names[i].length());
        let section_number: Int = 0;
        section_number = section_numbers.get(reloc_names[i])?;
        catch(err) { section_number = 0; }

        let target_number: Int = 0;

        target_number = section_numbers.get(target)?;
        catch(err) { target_number = 0; }

        if (section_number == 0 || target_number == 0) { throw Error.InvalidArgument; }

        let reloc: Vector(Byte) = elf_reloc_data(input.relocations, reloc_groups[target_number - 1], sym_indices)?;
        let section_index: Int = section_number - 1;
        sections[section_index].data = reloc;
        sections[section_index].link = UInt32(symtab_index + 1);
        sections[section_index].info = UInt32(target_number);
    }

    let shstrtab: Vector(Byte) = [Byte(0)];
    let shoffsets: Dict(String, Int) = Dict();
    for (i = 0; i < sections.length(); i++) {
        elf_add_string(ref shstrtab, sections[i].name, ref shoffsets);
    }

    sections[shstrtab_index].data = shstrtab;

    let offsets: Vector(UInt64) = [];
    let file_size: Int = 64;
    for (i = 0; i < sections.length(); i++) {
        let aligned: Int = elf_align(file_size, Int(sections[i].align));

        if (aligned < 0) { throw Error.Overflow; }

        offsets.append(UInt64(aligned));
        file_size = aligned + sections[i].data.length();
    }

    let section_headers: Int = elf_align(file_size, 8);

    if (section_headers < 0 || sections.length() > 65534) { throw Error.Overflow; }

    let output: Vector(Byte) = [];
    let header: Int = 0;
    while (header < 64) {
        output.append(Byte(0));
        header += 1;
    }

    output[0] = Byte(127);
    output[1] = Byte(69);
    output[2] = Byte(76);
    output[3] = Byte(70);
    output[4] = Byte(2);
    output[5] = Byte(1);
    output[6] = Byte(1);
    output[16] = Byte(1);
    output[18] = Byte(input.machine & 255U);
    output[19] = Byte((input.machine >> 8U) & 255U);
    output[20] = Byte(1);
    output[52] = Byte(64);
    output[58] = Byte(64);

    let section_count: UInt32 = UInt32(sections.length() + 1);
    let string_section: UInt32 = UInt32(shstrtab_index + 1);
    output[60] = Byte(section_count & 255U);
    output[61] = Byte((section_count >> 8U) & 255U);
    output[62] = Byte(string_section & 255U);
    output[63] = Byte((string_section >> 8U) & 255U);

    let shoff: UInt64 = UInt64(section_headers);
    let shoff_index: Int = 40;
    let shoff_byte: Int = 0;
    while (shoff_byte < 8) {
        output[shoff_index + shoff_byte] = Byte((shoff >> UInt64(shoff_byte * 8)) & 255UL);
        shoff_byte += 1;
    }

    for (i = 0; i < sections.length(); i++) {
        while (output.length() < Int(offsets[i])) { output.append(Byte(0)); }

        elf_copy(ref output, sections[i].data);
    }

    while (output.length() < section_headers) { output.append(Byte(0)); }

    let null_header: Int = 0;
    while (null_header < 64) {
        output.append(Byte(0));
        null_header += 1;
    }

    for (i = 0; i < sections.length(); i++) {
        let name_offset = 0;
        name_offset = shoffsets.get(sections[i].name)?;
        catch(err) { name_offset = 0; }

        elf_u32(ref output, UInt32(name_offset));
        elf_u32(ref output, sections[i].kind);
        elf_u64(ref output, sections[i].flags);
        elf_u64(ref output, 0UL);
        elf_u64(ref output, offsets[i]);
        elf_u64(ref output, UInt64(sections[i].data.length()));
        elf_u32(ref output, sections[i].link);
        elf_u32(ref output, sections[i].info);
        elf_u64(ref output, sections[i].align);
        elf_u64(ref output, sections[i].entsize);
    }

    return output;
}
