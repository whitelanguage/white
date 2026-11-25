// src/compiler/machine/x86_64/coff.wl
import * from "model.wl"
import coff_plan from "coff_layout.wl"


// COFF object fields are little-endian. The timestamp is always zero, this also
// keeps objects made from the same WIR byte-for-byte reproducible.

func coff_emit_u16(ref output: Vector(Byte), value: UInt32) -> Void {
    output.append(Byte(value & 255U));
    output.append(Byte((value >> 8U) & 255U));
}

func coff_emit_u32(ref output: Vector(Byte), value: UInt32) -> Void {
    output.append(Byte(value & 255U));
    output.append(Byte((value >> 8U) & 255U));
    output.append(Byte((value >> 16U) & 255U));
    output.append(Byte((value >> 24U) & 255U));
}

func coff_emit_name(ref output: Vector(Byte), name: String, width: Int) -> Bool {
    if (name.length() > width) { return false; }

    let i = 0;

    while (i < name.length()) {
        output.append(name[i]);
        i += 1;
    }

    while (i < width) {
        output.append(Byte(0));
        i += 1;
    }

    return true;
}

func coff_find_symbol(symbols: Vector(X86Symbol), name: String) -> Int {
    let i = 0;

    while (i < symbols.length()) {
        if (symbols[i].name == name) { return i; }

        i++;
    }

    return -1;
}

func coff_emit_symbol_name(ref output: Vector(Byte), name: String, offsets: Dict(String, Int)) -> Bool {
    if (name.length() <= 8) {
        return coff_emit_name(ref output, name, 8);
    }

    let offset: Int = 0;
    offset = offsets.get(name)?;
    catch(err) { offset = 0; }

    if (offset == 0) { return false; }

    // zero in the first four bytes selects the string table form
    coff_emit_u32(ref output, 0U);
    coff_emit_u32(ref output, UInt32(offset));

    return true;
}

func coff_alignment_bits(alignment: Int) -> UInt32 {
    if (alignment == 0) {
        return 0U;
    }

    let power: Int = 1;
    let code: UInt32 = 1U;

    while (power < alignment) {
        power <<= 1;
        code++;
    }

    return code << 20U;
}

func coff_section_name(ref output: Vector(Byte), name: String, offsets: Dict(String, Int)) -> Bool {
    if (name.length() <= 8 && name[0] != Byte(47)) {
        return coff_emit_name(ref output, name, 8);
    }

    let offset = offsets.get(name)?;
    catch(err) { return false; }

    return coff_emit_name(ref output, "/" + offset, 8);
}

func coff_emit_section_def(ref output: Vector(Byte), section: X86CodeSection, number: Int, parent: Int, count: Int, offsets: Dict(String, Int), bigobj: Bool = false) -> Bool {
// a COMDAT definition precedes its key symbol, associative auxiliaries carry the owner's section number
    if (!coff_emit_symbol_name(ref output, section.name, offsets)) { return false; }

    coff_emit_u32(ref output, 0U);
    if bigobj { coff_emit_u32(ref output, UInt32(number)); }
    else { coff_emit_u16(ref output, UInt32(number)); }

    coff_emit_u16(ref output, 0U);
    output.append(Byte(3));
    output.append(Byte(1));

    coff_emit_u32(ref output, UInt32(section.bytes.length()));
    let relocs = count;
    if (relocs > 65535) { relocs = 65535; }
    coff_emit_u16(ref output, UInt32(relocs));
    coff_emit_u16(ref output, 0U);
    coff_emit_u32(ref output, 0U);
    coff_emit_u16(ref output, UInt32(parent + 1) & 65535U);
    output.append(Byte(section.comdat));
    output.append(Byte(0));
    coff_emit_u16(ref output, UInt32(parent + 1) >> 16U);
    if bigobj { coff_emit_u16(ref output, 0U); }

    return true;
}

func coff_object(input: X86Object) -> Vector(Byte)? {
    let plan = coff_plan(input)?;
    let output: Vector(Byte) = [];
    if (plan.bigobj) {
        coff_emit_u16(ref output, 0U);
        coff_emit_u16(ref output, 65535U);
        coff_emit_u16(ref output, 2U);
        coff_emit_u16(ref output, 34404U);
        coff_emit_u32(ref output, 0U);
        // the anonymous-object signature is shared with imports; this class identifies bigobj.
        coff_emit_u32(ref output, 0xD1BAA1C7U);
        coff_emit_u32(ref output, 0x4BA9BAEEU);
        coff_emit_u32(ref output, 0xF6FA20AFU);
        coff_emit_u32(ref output, 0xB8DCA46AU);
        for (let unused = 0; unused < 4; unused++) { coff_emit_u32(ref output, 0U); }
        coff_emit_u32(ref output, UInt32(input.sections.length()));
        coff_emit_u32(ref output, plan.symbol_offset);
        coff_emit_u32(ref output, UInt32(input.symbols.length() + plan.aux_count));
    } else {
        coff_emit_u16(ref output, 34404U);
        coff_emit_u16(ref output, UInt32(input.sections.length()));
        coff_emit_u32(ref output, 0U);
        coff_emit_u32(ref output, plan.symbol_offset);
        coff_emit_u32(ref output, UInt32(input.symbols.length() + plan.aux_count));
        coff_emit_u16(ref output, 0U);
        coff_emit_u16(ref output, 4U);
    }

    for (let i = 0; i < input.sections.length(); i++) {
        let section = input.sections[i];
        if (!coff_section_name(ref output, section.name, plan.name_offsets)) { throw Error.InvalidArgument; }

        coff_emit_u32(ref output, 0U);
        coff_emit_u32(ref output, 0U);
        coff_emit_u32(ref output, UInt32(section.bytes.length()));
        let raw = 0U;
        let reloc = 0U;

        if (section.bytes.length() != 0) { raw = plan.raw_offsets[i]; }
        if (plan.counts[i] != 0) { reloc = plan.relocation_offsets[i]; }

        coff_emit_u32(ref output, raw);
        coff_emit_u32(ref output, reloc);
        coff_emit_u32(ref output, 0U);

        let count = plan.counts[i];
        if (count > 65535) { count = 65535; }
        coff_emit_u16(ref output, UInt32(count));
        coff_emit_u16(ref output, 0U);

        let flags = 1073741888U;
        if (section.executable) { flags = 1610612768U; }
        if (section.writable) { flags |= 2147483648U; }

        // directive bytes never become part of the image.
        if (section.name == ".drectve") { flags = 2560U; }
        if (section.comdat != 0U) { flags |= 4096U; }
        if (plan.counts[i] > 65535) { flags |= 16777216U; }
        flags |= coff_alignment_bits(section.alignment);
        coff_emit_u32(ref output, flags);
    }

    for (let sec = 0; sec < input.sections.length(); sec++) {
        let section = input.sections[sec];
        for (let b = 0; b < section.bytes.length(); b++) { output.append(section.bytes[b]); }
        // the overflow sentinel counts itself, its index is never a symbol reference.
        if (plan.counts[sec] > 65535) {
            coff_emit_u32(ref output, UInt32(plan.counts[sec]) + 1U);
            coff_emit_u32(ref output, 0U);
            coff_emit_u16(ref output, 0U);
        }

        let r = plan.heads[sec];
        while (r >= 0) {
            let relocation = input.relocations[r];
            let width = 4;
            let kind = 4U;
            if (relocation.kind == X86RelocationKind.Abs64) {
                width = 8;
                kind = 1U;
            } else if (relocation.kind == X86RelocationKind.Addr32NB) {
                kind = 3U;
            }

            for (let byte_index = 0; byte_index < width; byte_index++) {
                output[Int(plan.raw_offsets[sec] + relocation.offset) + byte_index] = Byte((relocation.addend >> Long(byte_index * 8)) & 255L);
            }

            let symbol_index = plan.symbol_ids.get(relocation.symbol)?;

            coff_emit_u32(ref output, relocation.offset);
            coff_emit_u32(ref output, UInt32(symbol_index - 1));
            coff_emit_u16(ref output, kind);
            r = plan.next[r];
        }
    }

    for (let def = 0; def < input.sections.length(); def++) {
        let section = input.sections[def];
        if (section.comdat != 0U &&
            !coff_emit_section_def(ref output, section, def + 1, plan.parents[def], plan.counts[def], plan.name_offsets, plan.bigobj)) {
            throw Error.InvalidArgument;
        }
    }

    for (let s = 0; s < input.symbols.length(); s++) {
        let symbol = input.symbols[s];
        if (!coff_emit_symbol_name(ref output, symbol.name, plan.name_offsets)) { throw Error.InvalidArgument; }

        let section = plan.symbol_sections[s];
        let value = 0U;
        let type = 0U;

        if (section >= 0) {
            value = symbol.offset;
            if (input.sections[section].executable) { type = 32U; }
        }

        coff_emit_u32(ref output, value);
        if (plan.bigobj) { coff_emit_u32(ref output, UInt32(section + 1)); }
        else { coff_emit_u16(ref output, UInt32(section + 1)); }

        coff_emit_u16(ref output, type);
        let storage = Byte(3);
        if (symbol.external) { storage = Byte(2); }
        output.append(storage);
        output.append(Byte(0));
    }

    coff_emit_u32(ref output, UInt32(plan.string_size));
    for (let n = 0; n < plan.names.length(); n++) {
        let name = plan.names[n];
        for (let b = 0; b < name.length(); b++) { output.append(name[b]); }

        output.append(Byte(0));
    }

    return output;
}

func coff_object_for_text_symbols(code: Vector(Byte), symbols: Vector(X86Symbol), relocations: Vector(X86Relocation)) -> Vector(Byte)? {
    if (code.length() == 0 || symbols.length() == 0) {
        throw Error.InvalidArgument;
    }

    let section: X86CodeSection = X86CodeSection(name=".text", bytes=code, alignment=0, executable=true, writable=false);

    return coff_object(X86Object(sections=[section], symbols=symbols, relocations=relocations))?;
}

func coff_object_for_text(symbol: String, code: Vector(Byte)) -> Vector(Byte)? {
    if (symbol.length() == 0 || code.length() == 0) {
        throw Error.InvalidArgument;
    }

    return coff_object_for_text_symbols(code, [X86Symbol(name=symbol, section=".text", offset=0U, external=true)], [])?;
}

func coff_object_for_text_relocations(symbol: String, code: Vector(Byte), relocations: Vector(X86Relocation)) -> Vector(Byte)? {
    if (symbol.length() == 0 || code.length() == 0) {
        throw Error.InvalidArgument;
    }

    let symbols: Vector(X86Symbol) = [X86Symbol(name=symbol, section=".text", offset=0U, external=true)];
    let i = 0;

    while (i < relocations.length()) {
        if (coff_find_symbol(symbols, relocations[i].symbol) < 0) {
            symbols.append(X86Symbol(name=relocations[i].symbol, section="", offset=0U, external=true));
        }
        i += 1;
    }

    return coff_object_for_text_symbols(code, symbols, relocations)?;
}
