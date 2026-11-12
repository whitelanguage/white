// src/linker/elf/reader.wl
// format reference: https://refspecs.linuxfoundation.org/elf/gabi4+/contents.html
import * from "model.wl"


func elf_range(size: Int, offset: UInt64, count: UInt64, width: Int) -> Bool {
// bounds-check `offset + count * width <= size` in unsigned arithmetic

    return width > 0 && offset <= UInt64(size) && count <= (UInt64(size) - offset) / UInt64(width);
}

func elf_read_u16(bytes: Vector(Byte), at: Int) -> UInt32 {
// caller validates record bounds before calling.

    return UInt32(bytes[at]) | (UInt32(bytes[at + 1]) << 8U);
}

func elf_read_u32(bytes: Vector(Byte), at: Int) -> UInt32 {
    return elf_read_u16(bytes, at) | (elf_read_u16(bytes, at + 2) << 16U);
}

func elf_read_u64(bytes: Vector(Byte), at: Int) -> UInt64 {
    return UInt64(elf_read_u32(bytes, at)) | (UInt64(elf_read_u32(bytes, at + 4)) << 32UL);
}

func elf_read_i64(bytes: Vector(Byte), at: Int) -> Long {
// read signed 64-bit little-endian integer safely (including INT64_MIN)
    let bits = elf_read_u64(bytes, at);
    if (bits <= 9223372036854775807UL) { return Long(bits); }

    return -1L - Long(~bits);
}

func elf_invalid(at: Int, message: String) -> ElfResult {
    return ElfResult(status=ElfError.InvalidObject, offset=at, message=message);
}

func elf_unsupported(at: Int, message: String) -> ElfResult {
    return ElfResult(status=ElfError.UnsupportedObject, offset=at, message=message);
}

func elf_name(offset: UInt32, table: ElfSpan, ends: Vector(Int)) -> ElfSpan {
// binary-search string table offsets (suffix sharing is valid in ELF)
    if (offset == 0U && table.size == 0) { return ElfSpan(table.offset, 0); }
    if (UInt64(offset) >= UInt64(table.size)) { return ElfSpan(-1, 0); }

    let start = table.offset + Int(offset);
    let low = 0;
    let high = ends.length();
    while (low < high) {
        let mid = low + (high - low) / 2;
        if (ends[mid] < start) {
            low = mid + 1;
        } else {
            high = mid;
        }
    }

    if (low == ends.length()) { return ElfSpan(-1, 0); }

    return ElfSpan(start, ends[low] - start);
}

func elf_name_matches(object: ElfObject, name: ElfSpan, text: String) -> Bool {
    if (name.offset < 0 || name.size != text.length() ||
        !elf_range(object.bytes.length(), UInt64(name.offset), UInt64(name.size), 1)) {
        return false;
    }

    for (let i = 0; i < name.size; i++) {
        if (object.bytes[name.offset + i] != text[i]) { return false; }
    }

    return true;
}

func elf_check_spans(object: ElfObject, headers: Int, header_size: Int) -> ElfResult {
// reject overlapping ELF section payloads
    let indices: Vector(Int) = [];
    let ordered = true;
    let previous = -1;

    for (let s = 1; s < object.sections.length(); s++) {
        let data = object.sections[s].data;
        if (data.size == 0) { continue; }
        if (data.offset < 64 || (data.offset < headers + header_size && data.offset + data.size > headers)) {
            return elf_invalid(object.sections[s].header + 24, "ELF section data overlaps a header");
        }
        if (data.offset < previous) { ordered = false; }

        previous = data.offset;
        indices.append(s);
    }

    if (!ordered) {
        let scratch: Vector(Int) = [];
        for (let pad = 0; pad < indices.length(); pad++) {
            scratch.append(0);
        }

        let run = 1;
        while (run < indices.length()) {
            let start = 0;
            while (start < indices.length()) {
                let mid = indices.length();
                if (run <= mid - start) { mid = start + run; }

                let end = indices.length();
                if (run <= end - mid) { end = mid + run; }

                let left = start;
                let right = mid;

                for (let out = start; out < end; out++) {
                    if (right == end || (left < mid && object.sections[indices[left]].data.offset <= object.sections[indices[right]].data.offset)) {
                        scratch[out] = indices[left];
                        left++;
                    } else {
                        scratch[out] = indices[right];
                        right++;
                    }
                }

                start = end;
            }

            let swap = indices;
            indices = scratch;
            scratch = swap;
            if (run > indices.length() / 2) { run = indices.length(); }
            else { run *= 2; }
        }
    }

    let finish = 0;
    for (let index = 0; index < indices.length(); index++) {
        let section = object.sections[indices[index]];
        if (section.data.offset < finish) {
            return elf_invalid(section.header + 24, "ELF section data ranges overlap");
        }

        finish = section.data.offset + section.data.size;
    }

    return ElfResult();
}

func elf_read_symbols(ref object: ElfObject, strings: Vector(Vector(Int))) -> ElfResult {
// parse ELF64 symbol tables
    for (let table = 1; table < object.sections.length(); table++) {
        let section = object.sections[table];
        if (section.kind != 2U) { continue; }
        if (section.entsize != 24UL || section.size % 24UL != 0UL || section.size == 0UL) {
            return elf_invalid(section.header + 56, "Invalid ELF64 symbol table size");
        }

        let count = Int(section.size / 24UL);
        if (section.link == 0U || UInt64(section.link) >= UInt64(object.sections.length()) ||
            object.sections[Int(section.link)].kind != 3U) {
            return elf_invalid(section.header + 40, "ELF symbol table requires a string table");
        }

        if (section.info == 0U || UInt64(section.info) > UInt64(count)) {
            return elf_invalid(section.header + 44, "Invalid ELF local symbol boundary");
        }

        let names = object.sections[Int(section.link)].data;
        section.symbols = object.symbols.length();
        section.symbol_count = count;
        let extended = ElfSpan();

        if (section.extended_indices >= 0) {
            let indices = object.sections[section.extended_indices];
            if (indices.entsize != 4UL || indices.size != UInt64(count) * 4UL) {
                return elf_invalid(indices.header + 32, "Invalid ELF extended symbol index table");
            }

            extended = indices.data;
        }

        for (let index = 0; index < count; index++) {
            let at = section.data.offset + index * 24;
            if (index == 0) {
                for (let byte = 0; byte < 24; byte++) {
                    if (object.bytes[at + byte] != Byte(0)) {
                        return elf_invalid(at, "ELF null symbol must be zero");
                    }
                }
            }

            let name = elf_name(elf_read_u32(object.bytes, at), names, strings[Int(section.link)]);
            if (name.offset < 0) { return elf_invalid(at, "Invalid ELF symbol name"); }

            let info = Int(object.bytes[at + 4]);
            let binding = info >> 4;
            if ((index < Int(section.info)) != (binding == 0)) {
                return elf_invalid(at + 4, "ELF local symbols must precede global symbols");
            }

            let raw_section = elf_read_u16(object.bytes, at + 6);
            let number = raw_section;
            if (raw_section == 65535U) {
                if (extended.size == 0) { return elf_invalid(at + 6, "Missing ELF extended symbol indices"); }
                number = elf_read_u32(object.bytes, extended.offset + index * 4);
                if (number == 0U || UInt64(number) >= UInt64(object.sections.length())) {
                    return elf_invalid(at + 6, "Invalid ELF extended symbol section");
                }
            } else if (extended.size != 0 && elf_read_u32(object.bytes, extended.offset + index * 4) != 0U) {
                return elf_invalid(extended.offset + index * 4, "Unused ELF extended symbol index must be zero");
            }

            let resolved = 0;
            if (raw_section == 65521U) { resolved = -1; }
            else if (raw_section == 65522U) { resolved = -2; }
            else if (raw_section != 65535U && raw_section >= 65280U) {
                return elf_unsupported(at + 6, "Unsupported reserved ELF symbol section");
            } else {
                if (UInt64(number) >= UInt64(object.sections.length())) {
                    return elf_invalid(at + 6, "Invalid ELF symbol section");
                }
                resolved = Int(number);
            }

            let value = elf_read_u64(object.bytes, at + 8);
            let size = elf_read_u64(object.bytes, at + 16);
            if (resolved > 0 && (value > object.sections[resolved].size || size > object.sections[resolved].size - value)) {
                return elf_invalid(at + 8, "ELF symbol extends beyond its section");
            }
            if (resolved == -2 && value != 0UL && (value & (value - 1UL)) != 0UL) {
                return elf_invalid(at + 8, "ELF common symbol alignment must be a power of two");
            }

            object.symbols.append(ElfSymbol(name, value, size, resolved, binding, info & 15,
                Int(object.bytes[at + 5]) & 3, table, index, at, other=Int(object.bytes[at + 5])));
        }

        object.sections[table] = section;
    }

    return ElfResult();
}

func elf_read_relocs(ref object: ElfObject) -> ElfResult {
// parse ELF64 RELA relocation tables
    for (let index = 1; index < object.sections.length(); index++) {
        let section = object.sections[index];
        if (section.kind == 9U) { return elf_unsupported(section.header + 4, "ELF REL relocations are not supported yet"); }
        if (section.kind != 4U) { continue; }
        if (section.entsize != 24UL || section.size % 24UL != 0UL) {
            return elf_invalid(section.header + 56, "Invalid ELF64 RELA table size");
        }
        if (section.link == 0U || UInt64(section.link) >= UInt64(object.sections.length()) ||
            object.sections[Int(section.link)].kind != 2U) {
            return elf_invalid(section.header + 40, "ELF relocation requires a symbol table");
        }

        if (section.info == 0U || UInt64(section.info) >= UInt64(object.sections.length())) {
            return elf_invalid(section.header + 44, "Invalid ELF relocation target section");
        }

        let table = object.sections[Int(section.link)];
        let target = Int(section.info);
        for (let r = 0; r < Int(section.size / 24UL); r++) {
            let at = section.data.offset + r * 24;
            let offset = elf_read_u64(object.bytes, at);
            let info = elf_read_u64(object.bytes, at + 8);
            let symbol = info >> 32UL;
            let kind = UInt32(info & 4294967295UL);

            if (symbol >= UInt64(table.symbol_count)) { return elf_invalid(at + 8, "Invalid ELF relocation symbol"); }
            if (offset > object.sections[target].size || (kind != 0U && offset == object.sections[target].size)) {
                return elf_invalid(at, "ELF relocation offset is outside its target section");
            }

            object.sections[target].relocs.append(ElfReloc(offset, table.symbols + Int(symbol), kind,
                elf_read_i64(object.bytes, at + 16), at, index));
        }
    }

    return ElfResult();
}

func elf_read_groups(ref object: ElfObject) -> ElfResult {
// parse ELF64 SHT_GROUP section memberships
    for (let index = 1; index < object.sections.length(); index++) {
        let section = object.sections[index];
        if (section.kind != 17U) { continue; }
        if (section.flags != 0UL) { return elf_invalid(section.header + 8, "ELF section group has nonzero section flags"); }
        if (section.entsize != 4UL || section.size < 4UL || section.size % 4UL != 0UL) {
            return elf_invalid(section.header + 32, "Invalid ELF section group size");
        }
        if (section.link == 0U || UInt64(section.link) >= UInt64(object.sections.length()) ||
            object.sections[Int(section.link)].kind != 2U) {
            return elf_invalid(section.header + 40, "ELF group requires a symbol table");
        }

        let table = object.sections[Int(section.link)];
        if (section.info == 0U || UInt64(section.info) >= UInt64(table.symbol_count)) {
            return elf_invalid(section.header + 44, "Invalid ELF group signature symbol");
        }
        if (elf_read_u32(object.bytes, section.data.offset) > 1U) {
            return elf_unsupported(section.data.offset, "Unsupported ELF section group flags");
        }

        for (let member = 1; member < Int(section.size / 4UL); member++) {
            let at = section.data.offset + member * 4;
            let number = elf_read_u32(object.bytes, at);
            if (number == 0U || UInt64(number) >= UInt64(object.sections.length()) || Int(number) <= index) {
                return elf_invalid(at, "Invalid ELF section group member");
            }

            let target = Int(number);
            if ((object.sections[target].flags & 512UL) == 0UL || object.sections[target].group >= 0 ||
                object.sections[target].kind == 17U) {
                return elf_invalid(at, "Invalid or duplicate ELF section group ownership");
            }

            object.sections[target].group = index;
        }
    }

    for (let check = 1; check < object.sections.length(); check++) {
        if ((object.sections[check].flags & 512UL) != 0UL && object.sections[check].group < 0) {
            return elf_invalid(object.sections[check].header + 8, "ELF grouped section has no group");
        }
    }

    return ElfResult();
}

func read_elf(bytes: Vector(Byte)) -> ElfResult {
// decode an ELF64 ET_REL object file with full bounds validation
    let size = bytes.length();
    if (size < 16) { return elf_invalid(0, "Truncated ELF identification"); }
    if (bytes[0] != Byte(127) || bytes[1] != 'E' || bytes[2] != 'L' || bytes[3] != 'F') {
        return elf_invalid(0, "Invalid ELF signature");
    }
    if (bytes[4] != Byte(2) || bytes[5] != Byte(1)) {
        return elf_unsupported(4, "Expected a little-endian ELF64 object");
    }
    if (bytes[6] != Byte(1)) { return elf_invalid(6, "Invalid ELF identification version"); }
    if (size < 64) { return elf_invalid(16, "Truncated ELF64 header"); }
    if (elf_read_u16(bytes, 16) != 1U) { return elf_unsupported(16, "Expected an ELF relocatable object"); }

    let machine = elf_read_u16(bytes, 18);
    if (machine != 62U && machine != 183U) { return elf_unsupported(18, "Expected an x86-64 or AArch64 ELF object"); }
    if (elf_read_u32(bytes, 20) != 1U) { return elf_invalid(20, "Invalid ELF header version"); }
    if (elf_read_u16(bytes, 52) != 64U || elf_read_u16(bytes, 58) != 64U) {
        return elf_unsupported(52, "Unsupported ELF64 header or section entry size");
    }
    if (elf_read_u64(bytes, 24) != 0UL || elf_read_u64(bytes, 32) != 0UL || elf_read_u16(bytes, 56) != 0U) {
        return elf_unsupported(24, "ELF relocatable objects with entry points or program headers are not supported");
    }
    if (elf_read_u32(bytes, 48) != 0U) { return elf_unsupported(48, "Unsupported ELF processor flags"); }

    let offset = elf_read_u64(bytes, 40);
    if (offset < 64UL || !elf_range(size, offset, 1UL, 64)) {
        return elf_invalid(40, "Invalid ELF section table range");
    }

    let first = Int(offset);
    if (elf_read_u32(bytes, first) != 0U || elf_read_u32(bytes, first + 4) != 0U ||
        elf_read_u64(bytes, first + 8) != 0UL || elf_read_u64(bytes, first + 16) != 0UL ||
        elf_read_u64(bytes, first + 24) != 0UL || elf_read_u64(bytes, first + 48) != 0UL ||
        elf_read_u64(bytes, first + 56) != 0UL || elf_read_u32(bytes, first + 44) != 0U) {
        return elf_invalid(first, "Invalid ELF null section");
    }

    let count = UInt64(elf_read_u16(bytes, 60));
    let names = elf_read_u16(bytes, 62);
    if (count == 0UL) { count = elf_read_u64(bytes, first + 32); }
    else if (elf_read_u64(bytes, first + 32) != 0UL) { return elf_invalid(first + 32, "Unexpected ELF extended section count"); }
    if (names == 65535U) { names = elf_read_u32(bytes, first + 40); }
    else if (elf_read_u32(bytes, first + 40) != 0U) { return elf_invalid(first + 40, "Unexpected ELF extended name table index"); }
    if (count == 0UL || !elf_range(size, offset, count, 64)) { return elf_invalid(60, "Truncated ELF section table"); }
    if (UInt64(names) >= count) { return elf_invalid(62, "Invalid ELF section name table index"); }

    let object = ElfObject(bytes=bytes, machine=machine, osabi=Int(bytes[7]), abi_version=Int(bytes[8]));
    let strings: Vector(Vector(Int)) = [];
    for (let s = 0; s < Int(count); s++) {
        let at = first + s * 64;
        let kind = elf_read_u32(bytes, at + 4);
        let start = elf_read_u64(bytes, at + 24);
        let length = elf_read_u64(bytes, at + 32);
        let align = elf_read_u64(bytes, at + 48);
        if (align != 0UL && (align & (align - 1UL)) != 0UL) {
            return elf_invalid(at + 48, "ELF section alignment must be a power of two");
        }
        if (s != 0 && elf_read_u64(bytes, at + 16) != 0UL) {
            return elf_invalid(at + 16, "ELF relocatable section has a nonzero address");
        }

        let data = ElfSpan();
        if (kind != 0U && kind != 8U) {
            if (!elf_range(size, start, length, 1)) { return elf_invalid(at + 24, "Invalid ELF section data range"); }

            data = ElfSpan(Int(start), Int(length));
        }

        if ((elf_read_u64(bytes, at + 8) & 2048UL) != 0UL) {
            return elf_unsupported(at + 8, "Compressed ELF sections are not supported yet");
        }

        strings.append([]);
        object.sections.append(ElfSection(ElfSpan(), kind, elf_read_u64(bytes, at + 8), length, align,
            data, elf_read_u32(bytes, at + 40), elf_read_u32(bytes, at + 44), elf_read_u64(bytes, at + 56), at));
    }

    let result = elf_check_spans(object, first, Int(count) * 64);
    if (result.status != ElfError.None) { return result; }

    for (let table = 1; table < object.sections.length(); table++) {
        let section = object.sections[table];
        if (section.kind != 3U || section.data.size == 0) { continue; }
        let data = section.data;
        if (bytes[data.offset] != Byte(0) || bytes[data.offset + data.size - 1] != Byte(0)) {
            return elf_invalid(data.offset, "ELF string table must begin and end with a null byte");
        }

        for (let b = 0; b < data.size; b++) {
            if (bytes[data.offset + b] == Byte(0)) { strings[table].append(data.offset + b); }
        }
    }

    if (names != 0U && object.sections[Int(names)].kind != 3U) {
        return elf_invalid(62, "ELF section names require a string table");
    }

    for (let sec = 0; sec < object.sections.length(); sec++) {
        let section = object.sections[sec];
        let name_offset = elf_read_u32(bytes, section.header);
        let name = ElfSpan();
        if (names != 0U) { name = elf_name(name_offset, object.sections[Int(names)].data, strings[Int(names)]); }
        else if (name_offset != 0U) { return elf_invalid(section.header, "Missing ELF section name table"); }
        if (name.offset < 0) { return elf_invalid(section.header, "Invalid ELF section name"); }

        object.sections[sec].name = name;
        if (section.kind == 18U) {
            if (section.link == 0U || UInt64(section.link) >= UInt64(object.sections.length()) ||
                object.sections[Int(section.link)].kind != 2U || object.sections[Int(section.link)].extended_indices >= 0) {
                return elf_invalid(section.header + 40, "Invalid or duplicate ELF extended index table link");
            }

            object.sections[Int(section.link)].extended_indices = sec;
        }
    }

    result = elf_read_symbols(ref object, strings);
    if (result.status != ElfError.None) { return result; }

    result = elf_read_relocs(ref object);
    if (result.status != ElfError.None) { return result; }

    result = elf_read_groups(ref object);
    if (result.status != ElfError.None) { return result; }

    return ElfResult(object=object);
}
