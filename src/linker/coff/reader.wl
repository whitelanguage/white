// src/linker/coff/reader.wl
// format reference: https://learn.microsoft.com/en-us/windows/win32/debug/pe-format
import * from "model.wl"
import ar_is_regular from "../ar.wl"
import link_read_u16, link_read_u32 from "../bytes.wl"
import LINK_SIGNED_I32_MAX from "../limits.wl"


func coff_range(size: Int, offset: Long, count: Long, width: Int) -> Bool {
// bounds-check `offset + count * width <= size` without overflow

    return offset >= 0L && offset <= Long(size) && count >= 0L && width > 0 && count <= (Long(size) - offset) / Long(width);
}

func coff_u16(bytes: Vector(Byte), offset: Int) -> UInt32 {
    return link_read_u16(bytes, offset);
}

func coff_u32(bytes: Vector(Byte), offset: Int) -> UInt32 {
    return link_read_u32(bytes, offset);
}

func coff_invalid(offset: Int, message: String) -> CoffResult {
    return CoffResult(status=CoffError.InvalidObject, offset=offset, message=message);
}

func coff_unsupported(offset: Int, message: String) -> CoffResult {
    return CoffResult(status=CoffError.UnsupportedObject, offset=offset, message=message);
}

func coff_short_name(bytes: Vector(Byte), offset: Int) -> CoffSpan {
    let size: Int = 0;
    while (size < 8 && bytes[offset + size] != Byte(0)) {
        size++;
    }

    return CoffSpan(offset, size);
}

func coff_long_name(offset: UInt32, table: CoffSpan, ends: Vector(Int)) -> CoffSpan {
// binary-search NUL-terminated COFF string table offsets
    if (offset < 4U || Long(offset) >= Long(table.size)) { return CoffSpan(-1, 0); }

    let start: Int = table.offset + Int(offset);
    let low: Int = 0;
    let high: Int = ends.length();
    while (low < high) {
        let mid: Int = low + (high - low) / 2;
        if (ends[mid] < start) {
            low = mid + 1;
        } else {
            high = mid;
        }
    }

    if (low == ends.length()) { return CoffSpan(-1, 0); }

    return CoffSpan(start, ends[low] - start);
}

func coff_section_name(bytes: Vector(Byte), offset: Int, table: CoffSpan, ends: Vector(Int)) -> CoffSpan {
    if (bytes[offset] != Byte(47)) { return coff_short_name(bytes, offset); }

    let value: UInt32 = 0U;
    let i: Int = 1;
    while (i < 8 && bytes[offset + i] != Byte(0)) {
        let digit: UInt32 = UInt32(bytes[offset + i]);
        if (digit < 48U || digit > 57U || value > (4294967295U - (digit - 48U)) / 10U) {
            return CoffSpan(-1, 0);
        }

        value = value * 10U + digit - 48U;
        i++;
    }

    if (i == 1) { return CoffSpan(-1, 0); }

    return coff_long_name(value, table, ends);
}

func coff_name_matches(object: CoffObject, name: CoffSpan, text: String) -> Bool {
// compare raw bytes; COFF symbol names aren't guaranteed to be UTF-8
    if (name.size != text.length() || !coff_range(object.bytes.length(), Long(name.offset), Long(name.size), 1)) {
        return false;
    }

    for (let i: Int = 0; i < name.size; i++) {
        if (object.bytes[name.offset + i] != text[i]) { return false; }
    }

    return true;
}

func coff_reloc_width(kind: UInt32) -> Int {
    if (kind == 0U) { return 0; }
    if (kind == 1U) { return 8; }
    if (kind >= 2U && kind <= 9U) { return 4; }
    if (kind == 10U) { return 2; }
    if (kind == 11U || kind == 13U) { return 4; }
    if (kind == 12U) { return 1; }

    return -1;
}

func coff_read_comdats(ref object: CoffObject) -> CoffResult {
// read COMDAT selection and associative section links from section auxiliary records
    let found = false;
    for (let probe = 0; probe < object.sections.length(); probe++) {
        if ((object.sections[probe].flags & 4096U) != 0U) {
            found = true;
            break;
        }
    }

    if (!found) { return CoffResult(); }

    let defs: Vector(Int) = [];
    for (let sec = 0; sec < object.sections.length(); sec++) {
        defs.append(-1);
    }

    for (let s = 0; s < object.symbols.length(); s++) {
        let symbol = object.symbols[s];
        if (symbol.section <= 0) { continue; }
        let id = symbol.section - 1;
        let section = object.sections[id];
        if ((section.flags & 4096U) == 0U) { continue; }
        if (defs[id] < 0) {
            if (symbol.storage != Byte(3) || symbol.value != 0U || symbol.type != 0U || symbol.aux.size != object.symbol_size ||
                symbol.name.size != section.name.size) {
                return coff_invalid(symbol.aux.offset, "COMDAT section requires a section definition auxiliary record");
            }

            for (let b = 0; b < symbol.name.size; b++) {
                if (object.bytes[symbol.name.offset + b] != object.bytes[section.name.offset + b]) {
                    return coff_invalid(symbol.name.offset, "COMDAT section definition has the wrong name");
                }
            }

            let mode = UInt32(object.bytes[symbol.aux.offset + 14]);
            if (mode < 1U || mode > 6U) {
                return coff_unsupported(symbol.aux.offset + 14, "Unsupported COMDAT selection mode");
            }
            if (coff_u32(object.bytes, symbol.aux.offset) != section.size) {
                return coff_invalid(symbol.aux.offset, "COMDAT auxiliary length does not match its section");
            }
            section.selection = mode;
            if (mode == 5U) {
                // reject extended 32-bit section numbers that overflow signed Int.
                let number = coff_u16(object.bytes, symbol.aux.offset + 12) | (coff_u16(object.bytes, symbol.aux.offset + 16) << 16U);
                if (number == 0U || Long(number) > Long(object.sections.length()) || Long(number) == Long(id + 1)) {
                    return coff_invalid(symbol.aux.offset + 12, "Invalid associative COMDAT parent");
                }
                section.parent = Int(number) - 1;
            }
            defs[id] = s;
        } else if (section.selection != 5U && section.leader < 0) {
            if (symbol.storage != Byte(2) && symbol.storage != Byte(3) && symbol.storage != Byte(6)) {
                return coff_invalid(symbol.name.offset, "Invalid COMDAT leader symbol");
            }
            section.leader = s;
        }

        object.sections[id] = section;
    }

    for (let check = 0; check < object.sections.length(); check++) {
        let section = object.sections[check];
        if ((section.flags & 4096U) != 0U && (defs[check] < 0 || (section.selection != 5U && section.leader < 0))) {
            return coff_invalid(section.name.offset, "COMDAT section has no definition or leader");
        }
    }

    return CoffResult();
}

struct __CoffReadLayout(
    header_size: Int = 0,
    symbol_size: Int = 0,
    section_total: Long = 0L,
    header_end: Int = 0,
    symbol_offset: Long = 0L,
    symbol_count: Long = 0L,
    timestamp: UInt32 = 0U,
    flags: UInt32 = 0U,
    strings: CoffSpan = CoffSpan(),
    string_ends: Vector(Int) = []
)

func __coff_read_layout(bytes: Vector(Byte), ref layout: __CoffReadLayout) -> CoffResult {
// bounds-check section, symbol, and string tables before decoding records.
    let size: Int = bytes.length();
    if (ar_is_regular(bytes)) {
        return coff_unsupported(0, "Expected a COFF object, found an archive");
    }
    if (size < 20) { return coff_invalid(0, "Truncated COFF header"); }
    if (coff_u16(bytes, 0) == PE_DOS_SIGNATURE) { return coff_unsupported(0, "Expected a COFF object, found a PE image"); }

    let header_size = 20;
    let symbol_size = 18;
    let section_field = 2;
    let symbol_field = 8;
    let section_total = Long(coff_u16(bytes, 2));
    let symbol_offset: Long = Long(coff_u32(bytes, 8));
    let symbol_count: Long = Long(coff_u32(bytes, 12));
    let timestamp = coff_u32(bytes, 4);

    let flags = coff_u16(bytes, 18);
    if (coff_u16(bytes, 0) == 0U && coff_u16(bytes, 2) == 65535U) {
        if (coff_u16(bytes, 4) != 2U) {
            return coff_unsupported(4, "Unsupported anonymous COFF or import header version");
        }
        if (size < 56) { return coff_invalid(0, "Truncated COFF bigobj header"); }
        if (coff_u16(bytes, 6) != COFF_MACHINE_AMD64) { return coff_unsupported(6, "Expected an AMD64 COFF object"); }
        if (coff_u32(bytes, 12) != 0xD1BAA1C7U || coff_u32(bytes, 16) != 0x4BA9BAEEU ||
            coff_u32(bytes, 20) != 0xF6FA20AFU || coff_u32(bytes, 24) != 0xB8DCA46AU) {
            return coff_unsupported(12, "Unsupported COFF bigobj class identifier");
        }
        if (coff_u32(bytes, 28) != 0U || coff_u32(bytes, 32) != 0U ||
            coff_u32(bytes, 36) != 0U || coff_u32(bytes, 40) != 0U) {
            return coff_unsupported(28, "COFF bigobj metadata is not supported");
        }
        header_size = 56;
        symbol_size = 20;
        section_field = 44;
        symbol_field = 48;
        section_total = Long(coff_u32(bytes, 44));
        symbol_offset = Long(coff_u32(bytes, 48));
        symbol_count = Long(coff_u32(bytes, 52));
        timestamp = coff_u32(bytes, 8);
        flags = 0U;
    } else {
        if (coff_u16(bytes, 0) != COFF_MACHINE_AMD64) { return coff_unsupported(0, "Expected an AMD64 COFF object"); }
        if (coff_u16(bytes, 16) != 0U || (flags & 2U) != 0U) {
            return coff_unsupported(16, "COFF images and optional headers are not supported");
        }
        if (section_total > 65279L) { return coff_unsupported(2, "COFF section count requires bigobj"); }
    }

    // validate bigobj table sizes before narrowing counts to Int.
    if (!coff_range(size, Long(header_size), section_total, 40)) {
        return coff_invalid(section_field, "Truncated COFF section table");
    }

    let section_count = Int(section_total);
    let header_end = header_size + section_count * 40;
    let strings: CoffSpan = CoffSpan();
    let ends: Vector(Int) = [];

    if (symbol_offset == 0L) {
        if (symbol_count != 0L) { return coff_invalid(symbol_field, "Missing COFF symbol table"); }
    } else {
        if (symbol_offset < Long(header_end) || !coff_range(size, symbol_offset, symbol_count, symbol_size)) {
            return coff_invalid(symbol_field, "Invalid COFF symbol table range");
        }

        let start: Int = Int(symbol_offset + symbol_count * Long(symbol_size));
        if (!coff_range(size, Long(start), 1L, 4)) {
            return coff_invalid(start, "Missing COFF string table length");
        }

        let length: Long = Long(coff_u32(bytes, start));
        if (length < 4L || !coff_range(size, Long(start), length, 1)) {
            return coff_invalid(start, "Invalid COFF string table range");
        }
        strings = CoffSpan(start, Int(length));
        for (let i: Int = start + 4; i < start + Int(length); i++) {
            if (bytes[i] == Byte(0)) { ends.append(i); }
        }
    }

    layout = __CoffReadLayout(header_size=header_size, symbol_size=symbol_size, section_total=section_total,
        header_end=header_end, symbol_offset=symbol_offset, symbol_count=symbol_count, timestamp=timestamp,
        flags=flags, strings=strings, string_ends=ends);

    return CoffResult();
}

func __coff_read_symbols(ref object: CoffObject, layout: __CoffReadLayout) -> CoffResult {
    let bytes = object.bytes;
    let symbol_size = layout.symbol_size;
    let symbol_offset = layout.symbol_offset;
    let symbol_count = layout.symbol_count;
    let section_total = layout.section_total;
    let strings = layout.strings;
    let ends = layout.string_ends;

    let index: Int = 0;
    while (Long(index) < symbol_count) {
        // COFF symbol indices count auxiliary slots; skip them in the dense map.
        object.symbol_map.append(-1);
        index++;
    }

    index = 0;
    while (Long(index) < symbol_count) {
        let entry: Int = Int(symbol_offset) + index * symbol_size;
        let aux_count: Int = Int(bytes[entry + symbol_size - 1]);
        if (Long(aux_count) >= symbol_count - Long(index)) {
            return coff_invalid(entry + symbol_size - 1, "Truncated COFF auxiliary symbols");
        }

        let name: CoffSpan = coff_short_name(bytes, entry);
        if (coff_u32(bytes, entry) == 0U) { name = coff_long_name(coff_u32(bytes, entry + 4), strings, ends); }
        if (name.offset < 0) { return coff_invalid(entry, "Invalid COFF symbol name"); }

        let section = Long(coff_u16(bytes, entry + 12));
        if (symbol_size == 20) {
            section = Long(coff_u32(bytes, entry + 12));
            if (section > LINK_SIGNED_I32_MAX) { section -= 4294967296L; }
        } else if (section > 65279L) {
            section -= 65536L;
        }

        if (section < -2L || section > section_total) {
            return coff_invalid(entry + 12, "Invalid COFF symbol section");
        }

        object.symbol_map[index] = object.symbols.length();
        object.symbols.append(CoffSymbol(name=name, value=coff_u32(bytes, entry + 8), section=Int(section), type=coff_u16(bytes, entry + symbol_size - 4), storage=bytes[entry + symbol_size - 2], table_index=index, aux=CoffSpan(entry + symbol_size, aux_count * symbol_size)));
        index += aux_count + 1;
    }

    // reject weak external TagIndex values that point to an auxiliary record.
    for (index = 0; index < object.symbols.length(); index++) {
        let symbol = object.symbols[index];
        if (symbol.storage == Byte(105)) {
            if (symbol.section != 0 || symbol.value != 0U || symbol.aux.size != symbol_size) {
                return coff_invalid(symbol.aux.offset, "Invalid COFF weak external record");
            }

            let tag = Long(coff_u32(bytes, symbol.aux.offset));
            if (tag >= Long(object.symbol_map.length()) || object.symbol_map[Int(tag)] < 0) {
                return coff_invalid(symbol.aux.offset, "Weak external fallback does not name a primary symbol");
            }

            let target = object.symbol_map[Int(tag)];
            if (object.symbols[target].storage != Byte(2) && object.symbols[target].storage != Byte(105)) {
                return coff_invalid(symbol.aux.offset, "Weak external fallback must be external");
            }

            let search = coff_u32(bytes, symbol.aux.offset + 4);
            if (search != 1U && search != 2U && search != 3U) {
                return coff_unsupported(symbol.aux.offset + 4, "Unsupported COFF weak external search mode");
            }

            symbol.weak_target = target;
            symbol.weak_search = search;
            object.symbols[index] = symbol;
        }
    }

    return CoffResult();
}

func __coff_read_sections(ref object: CoffObject, layout: __CoffReadLayout) -> CoffResult {
    let bytes = object.bytes;
    let size = bytes.length();
    let header_size = layout.header_size;
    let header_end = layout.header_end;
    let section_count = Int(layout.section_total);
    let symbol_count = layout.symbol_count;
    let strings = layout.strings;
    let ends = layout.string_ends;

    for (let index = 0; index < section_count; index++) {
        let header: Int = header_size + index * 40;
        if (bytes[header] == Byte(47) && bytes[header + 1] == Byte(47)) {
            return coff_unsupported(header, "Base64 COFF section names are not supported yet");
        }

        let name: CoffSpan = coff_section_name(bytes, header, strings, ends);
        if (name.offset < 0) { return coff_invalid(header, "Invalid COFF section name"); }

        let flags: UInt32 = coff_u32(bytes, header + 36);
        let align_code: Int = Int((flags >> 20U) & 15U);
        if (align_code == 15) { return coff_invalid(header + 36, "Invalid COFF section alignment"); }

        let alignment: Int = 0;
        if (align_code > 0) { alignment = 1 << (align_code - 1); }

        let raw_size: UInt32 = coff_u32(bytes, header + 16);
        let raw_offset: Long = Long(coff_u32(bytes, header + 20));
        let data: CoffSpan = CoffSpan();
        if (raw_offset != 0L && raw_size != 0U) {
            if (raw_offset < Long(header_end) || !coff_range(size, raw_offset, Long(raw_size), 1)) {
                return coff_invalid(header + 20, "Invalid COFF section data range");
            }
            data = CoffSpan(Int(raw_offset), Int(raw_size));
        } else if (raw_size != 0U && (flags & 128U) == 0U) {
            return coff_invalid(header + 20, "Missing initialized COFF section data");
        }

        let line_offset: Long = Long(coff_u32(bytes, header + 28));
        let line_count: Long = Long(coff_u16(bytes, header + 34));
        let lines: CoffSpan = CoffSpan();
        if (line_count != 0L) {
            if (line_offset < Long(header_end) || !coff_range(size, line_offset, line_count, 6)) {
                return coff_invalid(header + 28, "Invalid COFF line number table range");
            }

            lines = CoffSpan(Int(line_offset), Int(line_count * 6L));
        }

        let reloc_offset: Long = Long(coff_u32(bytes, header + 24));
        let reloc_count: Long = Long(coff_u16(bytes, header + 32));
        let overflow: Bool = (flags & 16777216U) != 0U;
        if overflow {
            if (reloc_count != 65535L || reloc_offset < Long(header_end) || !coff_range(size, reloc_offset, 1L, 10)) {
                return coff_invalid(header + 24, "Invalid COFF relocation overflow record");
            }

            reloc_count = Long(coff_u32(bytes, Int(reloc_offset)));
            if (reloc_count <= 65535L || coff_u32(bytes, Int(reloc_offset) + 4) != 0U || coff_u16(bytes, Int(reloc_offset) + 8) != 0U) {
                return coff_invalid(Int(reloc_offset), "Invalid COFF relocation overflow count");
            }
        }

        if (reloc_count != 0L && (reloc_offset < Long(header_end) || !coff_range(size, reloc_offset, reloc_count, 10))) {
            return coff_invalid(header + 24, "Invalid COFF relocation table range");
        }

        let relocs: Vector(CoffReloc) = [];
        let i: Int = 0;
        // extended relocation count is stored in reloc[0].VirtualAddress; skip that sentinel.
        if overflow { i = 1; }

        while (Long(i) < reloc_count) {
            let entry: Int = Int(reloc_offset) + i * 10;
            let kind: UInt32 = coff_u16(bytes, entry + 8);
            let width: Int = coff_reloc_width(kind);
            if (width < 0) { return coff_unsupported(entry + 8, "Unsupported AMD64 COFF relocation"); }

            // skip IMAGE_REL_AMD64_ABSOLUTE padding entries.
            if (width != 0) {
                let target: Long = Long(coff_u32(bytes, entry + 4));
                if (target >= symbol_count || object.symbol_map[Int(target)] < 0) {
                    return coff_invalid(entry + 4, "COFF relocation does not name a primary symbol");
                }

                let address: UInt32 = coff_u32(bytes, entry);
                let base: UInt32 = coff_u32(bytes, header + 12);
                if (address < base || Long(address - base) + Long(width) > Long(raw_size)) {
                    return coff_invalid(entry, "COFF relocation extends beyond its section");
                }

                relocs.append(CoffReloc(address - base, object.symbol_map[Int(target)], kind));
            }

            i++;
        }

        object.sections.append(CoffSection(name=name, size=raw_size, address=coff_u32(bytes, header + 12), data=data, flags=flags, alignment=alignment, relocs=relocs, lines=lines));
    }

    return CoffResult();
}

func read_coff(bytes: Vector(Byte)) -> CoffResult {
// publish the CoffObject only after all records pass validation.
    let layout = __CoffReadLayout();
    let header = __coff_read_layout(bytes, ref layout);
    if (header.status != CoffError.None) { return header; }

    let object = CoffObject(bytes=bytes, timestamp=layout.timestamp, flags=layout.flags, symbol_size=layout.symbol_size);
    let symbols = __coff_read_symbols(ref object, layout);
    if (symbols.status != CoffError.None) { return symbols; }

    let sections = __coff_read_sections(ref object, layout);
    if (sections.status != CoffError.None) { return sections; }

    let comdats = coff_read_comdats(ref object);
    if (comdats.status != CoffError.None) { return comdats; }

    return CoffResult(object=object);
}
