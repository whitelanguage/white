// src/linker/pe/version.wl
import pe_resource_key from "resources.wl"
import pe_emit_word from "reloc.wl"
import coff_put_word from "../coff/reloc.wl"


struct PeVersionString(key: String, values: Vector(String))
struct PeVersionTable(key: String, strings: Vector(PeVersionString) = [])
struct PeVersionInfo(
    // VS_FIXEDFILEINFO fields (timestamps zeroed for reproducible builds)
    fixed: Vector(UInt32) = [0U, 0U, 0U, 0U, 0U, 0U, 0U, 0U, 0U],
    tables: Vector(PeVersionTable) = [],
    translations: Vector(UInt32) = [],
    has_strings: Bool = false,
    has_vars: Bool = false,
    has_translation: Bool = false,
    vars_first: Bool = false
)
struct PeVersionData(bytes: Vector(Byte) = [], message: String = "")

func pe_version_locale(key: String) -> Optional(UInt32) {
    if (key.length() != 8) { return null; }

    let value = 0U;
    for (let i = 0; i < key.length(); i++) {
        let digit = Int(key[i]) - 48;
        if (key[i] >= 'a' && key[i] <= 'f') { digit = Int(key[i]) - 87; }
        if (key[i] >= 'A' && key[i] <= 'F') { digit = Int(key[i]) - 55; }
        if (digit < 0 || digit > 15) { return null; }

        value = (value << 4U) | UInt32(digit);
    }

    return value;
}

func pe_version_cut(text: String) -> String {
// encode RC string literal as UTF-16LE, stopping at the first NUL
    for (let i = 0; i < text.length(); i++) {
        if (text[i] == Byte(0)) { return text.slice(0, i); }
    }

    return text;
}

func pe_version_begin(ref bytes: Vector(Byte), key: String, value_length: Int, is_text: Bool) -> Int {
// patch VS_VERSION_INFO node length before DWORD-aligning the trailing padding
    let units = pe_resource_key(key);
    if ((key.length() != 0 && units.length() == 0) || value_length < 0 || value_length > 65535) { return -1; }

    let aligned = (Long(bytes.length()) + 3L) & ~3L;
    let end = (aligned + 8L + Long(units.length()) * 2L + 3L) & ~3L;
    if (end > 65535L) { return -1; }

    while (Long(bytes.length()) < aligned) { bytes.append(Byte(0)); }

    let start = bytes.length();

    pe_emit_word(ref bytes, 0UL, 2);
    pe_emit_word(ref bytes, UInt64(value_length), 2);
    let kind = 0UL;
    if is_text { kind = 1UL; }
    pe_emit_word(ref bytes, kind, 2);
    for (let i = 0; i < units.length(); i++) { pe_emit_word(ref bytes, UInt64(units[i]), 2); }

    pe_emit_word(ref bytes, 0UL, 2);
    while (Long(bytes.length()) < end) { bytes.append(Byte(0)); }

    return start;
}

func pe_version_end(bytes: Vector(Byte), start: Int) -> Bool {
    if (start < 0 || start > bytes.length() - 6 || bytes.length() > 65535) { return false; }

    coff_put_word(bytes, start, 2, UInt64(bytes.length() - start));

    return true;
}

func pe_version_strings(ref bytes: Vector(Byte), tables: Vector(PeVersionTable)) -> Bool {
// encode a VS_VERSION_INFO resource block preserving key declaration order
    let root = pe_version_begin(ref bytes, "StringFileInfo", 0, true);
    if (root < 0) { return false; }

    let known: Dict(UInt32, Bool) = Dict();

    for (let i = 0; i < tables.length(); i++) {
        let table = tables[i];
        let locale = pe_version_locale(table.key);
        if (locale is null || known.contains_key(locale)) { return false; }

        known.put(locale, true);
        let block = pe_version_begin(ref bytes, table.key, 0, true);
        if (block < 0) { return false; }

        let keys: Dict(String, Bool) = Dict();

        for (let item = 0; item < table.strings.length(); item++) {
            let value = table.strings[item];
            if (value.key.length() == 0 || keys.contains_key(value.key) || value.values.length() == 0) { return false; }

            keys.put(value.key, true);
            let entry = pe_version_begin(ref bytes, value.key, 0, true);
            if (entry < 0) { return false; }

            let data = bytes.length();

            for (let part = 0; part < value.values.length(); part++) {
                let text = value.values[part];
                if (!text.is_valid_utf8()) { return false; }

                let units = pe_resource_key(pe_version_cut(text));
                if (Long(bytes.length()) + (Long(units.length()) + 1L) * 2L > 65535L) { return false; }

                for (let unit = 0; unit < units.length(); unit++) { pe_emit_word(ref bytes, UInt64(units[unit]), 2); }

                pe_emit_word(ref bytes, 0UL, 2);
            }

            coff_put_word(bytes, entry + 2, 2, UInt64((bytes.length() - data) / 2));
            if (!pe_version_end(bytes, entry)) { return false; }
        }

        if (!pe_version_end(bytes, block)) { return false; }
    }

    return pe_version_end(bytes, root);
}

func pe_version_vars(ref bytes: Vector(Byte), info: PeVersionInfo) -> Bool {
    let root = pe_version_begin(ref bytes, "VarFileInfo", 0, true);
    if (root < 0) { return false; }
    if (info.has_translation) {
        if (info.translations.length() == 0 || info.translations.length() > 16383) { return false; }
        let entry = pe_version_begin(ref bytes, "Translation", info.translations.length() * 4, false);
        if (entry < 0 || Long(bytes.length()) + Long(info.translations.length()) * 4L > 65535L) { return false; }
        let known: Dict(UInt32, Bool) = Dict();
        for (let i = 0; i < info.translations.length(); i++) {
            let pair = info.translations[i];
            if (known.contains_key(pair)) { return false; }
            known.put(pair, true);
            pe_emit_word(ref bytes, UInt64(pair), 4);
        }
        if (!pe_version_end(bytes, entry)) { return false; }
    } else if (info.translations.length() != 0) { return false; }

    return pe_version_end(bytes, root);
}

func pe_version_data(info: PeVersionInfo) -> PeVersionData {
// encode the complete RT_VERSION resource with 16-bit subtree length checks
    if (info.fixed.length() != 9 || (!info.has_strings && info.tables.length() != 0) ||
        (!info.has_vars && (info.translations.length() != 0 || info.has_translation))) {
        return PeVersionData(message="Invalid VERSIONINFO fields or blocks");
    }

    let bytes: Vector(Byte) = [];
    let root = pe_version_begin(ref bytes, "VS_VERSION_INFO", 52, false);
    pe_emit_word(ref bytes, 0xFEEF04BDUL, 4);
    pe_emit_word(ref bytes, 0x10000UL, 4);
    for (let i = 0; i < info.fixed.length(); i++) { pe_emit_word(ref bytes, UInt64(info.fixed[i]), 4); }

    pe_emit_word(ref bytes, 0UL, 4);
    pe_emit_word(ref bytes, 0UL, 4);

    if (info.has_vars && info.vars_first && !pe_version_vars(ref bytes, info)) {
        return PeVersionData(message="Invalid or oversized VERSIONINFO translation block");
    }
    if (info.has_strings && !pe_version_strings(ref bytes, info.tables)) {
        return PeVersionData(message="Invalid, duplicate or oversized VERSIONINFO string table");
    }
    if (info.has_vars && !info.vars_first && !pe_version_vars(ref bytes, info)) {
        return PeVersionData(message="Invalid or oversized VERSIONINFO translation block");
    }
    if (!pe_version_end(bytes, root)) { return PeVersionData(message="VERSIONINFO exceeds its 16-bit length"); }

    return PeVersionData(bytes=bytes);
}
