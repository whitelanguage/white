// src/linker/elf/dynamic_tables.wl
import * from "model.wl"
import * from "image_model.wl"
import * from "shared_model.wl"
import ElfDynamicPlan from "dynamic_model.wl"
import elf_symbol_slot, elf_name_hash from "symbols.wl"
import elf_version_hash from "shared_versions.wl"
import elf_put from "writer.wl"


struct ElfNeededVersion(library: Int, source: Int, name: Int, index: Int, weak: Bool)
struct ElfDynamicTables(
    strings: Vector(Byte) = [Byte(0)],
    symbols: Vector(Byte) = [],
    hashes: Vector(Byte) = [],
    versym: Vector(Byte) = [],
    verneed: Vector(Byte) = [],
    needed: Vector(Int) = [],
    exports: Vector(ElfSymbolRef) = [],
    need_count: Int = 0,
    message: String = ""
)

func elf_zero_bytes(count: Int) -> Vector(Byte) {
    let bytes: Vector(Byte) = [];
    for (let i = 0; i < count; i++) { bytes.append(Byte(0)); }

    return bytes;
}

func elf_dyn_string(strings: Vector(Byte), bytes: Vector(Byte), span: ElfSpan) -> Int {
    if (span.size < 0 || strings.length() > 2147483647 - 1 - span.size) { return -1; }

    let at = strings.length();
    for (let i = 0; i < span.size; i++) { strings.append(bytes[span.offset + i]); }

    strings.append(Byte(0));

    return at;
}

func elf_dyn_symbol(bytes: Vector(Byte), name: Int, binding: Int, kind: Int, visibility: Int, section: Int, size: UInt64) -> Void {
    let at = bytes.length();
    for (let i = 0; i < 24; i++) { bytes.append(Byte(0)); }

    elf_put(bytes, at, 4, UInt64(name));
    bytes[at + 4] = Byte((binding << 4) | kind);
    bytes[at + 5] = Byte(visibility);
    elf_put(bytes, at + 6, 2, UInt64(section));
    elf_put(bytes, at + 16, 8, size);
}

func elf_dynamic_tables(objects: Vector(ElfObject), libraries: Vector(ElfShared), plan: ElfDynamicPlan) -> ElfDynamicTables {
// build .dynstr, .dynsym, .hash, and GNU version tables before image layout
    if (plan.message.length() != 0) { return ElfDynamicTables(message=plan.message); }

    let result = ElfDynamicTables();
    let sonames: Vector(Int) = [];
    let owners: Dict(UInt64, Vector(Int)) = Dict();

    for (let l = 0; l < libraries.length(); l++) {
        let library = libraries[l];
        if (library.soname.size == 0) { return ElfDynamicTables(message="ELF dynamic output requires a shared-library SONAME"); }

        let hash = elf_name_hash(library.bytes, library.soname);
        let seen: Vector(Int) = [];
        let cached = owners.lookup(hash);
        if (cached is !null) { seen = cached; }

        let duplicate = -1;

        for (let n = 0; n < seen.length(); n++) {
            let old = libraries[seen[n]];
            if (old.soname.size != library.soname.size) { continue; }
            let equal = true;

            for (let b = 0; b < library.soname.size; b++) {
                if (old.bytes[old.soname.offset + b] != library.bytes[library.soname.offset + b]) {
                    equal = false;
                    break;
                }
            }

            if equal {
                duplicate = sonames[seen[n]];
                break;
            }
        }

        if (duplicate >= 0) {
            sonames.append(duplicate);
            continue;
        }

        let offset = elf_dyn_string(result.strings, library.bytes, library.soname);
        if (offset < 0) { return ElfDynamicTables(message="ELF dynamic strings exceed the image size limit"); }

        seen.append(l);
        owners.put(hash, seen);
        sonames.append(offset);
        result.needed.append(offset);
    }

    let versions: Vector(ElfNeededVersion) = [];
    let version_ids: Dict(UInt64, Int) = Dict();
    let sym_versions: Vector(Int) = [0];
    let sym_names: Vector(ElfSpan) = [ElfSpan()];

    result.symbols = elf_zero_bytes(24);
    for (let i = 0; i < plan.imports.imports.length(); i++) {
        let source = plan.imports.imports[i];
        let library = libraries[source.library];
        let symbol = library.symbols[source.symbol];
        let name = elf_dyn_string(result.strings, library.bytes, symbol.symbol.name);
        if (name < 0 || result.symbols.length() > 2147483647 - 24) {
            return ElfDynamicTables(message="ELF dynamic symbols exceed the image size limit");
        }

        let binding = 1;
        if (plan.imports.weak[i]) { binding = 2; }
        elf_dyn_symbol(result.symbols, name, binding, symbol.symbol.kind, 0, 0, symbol.symbol.size);
        sym_names.append(ElfSpan(name, symbol.symbol.name.size));
        let version = 1;

        if (symbol.version >= 2) {
            let key = (UInt64(source.library) << 32UL) | UInt64(symbol.version);
            let cached = version_ids.lookup(key);
            let at = -1;
            if (cached is !null) { at = cached; }
            else {
                let input = library.version_map.lookup(symbol.version);
                if (input is null) { return ElfDynamicTables(message="ELF import has no version definition"); }
                let definition = library.versions[input];
                if (!definition.definition) { return ElfDynamicTables(message="ELF import version is not a definition"); }
                if (versions.length() >= 32766) { return ElfDynamicTables(message="Too many ELF dynamic versions"); }
                let version_name = elf_dyn_string(result.strings, library.bytes, definition.name);
                if (version_name < 0) { return ElfDynamicTables(message="ELF dynamic strings exceed the image size limit"); }
                at = versions.length();
                version_ids.put(key, at);
                versions.append(ElfNeededVersion(source.library, input, version_name, at + 2, true));
            }

            if (!plan.imports.weak[i]) { versions[at].weak = false; }

            version = versions[at].index;
        }

        sym_versions.append(version);
    }

    // DSOs can bind back to executable definitions, so export those in .dynsym
    // to prevent the dynamic linker from picking a competing DSO symbol.
    let names = plan.names;
    let visibility: Dict(Int, Int) = Dict();

    for (let o = 0; o < objects.length(); o++) {
        for (let s = 0; s < objects[o].symbols.length(); s++) {
            let symbol = objects[o].symbols[s];
            if (symbol.binding == 0 || !plan.selection.kept[o][symbol.table]) { continue; }
            let slot = elf_symbol_slot(objects, ref names, ElfSymbolRef(o, s));
            let old = visibility.lookup(slot);
            let merged = symbol.visibility;

            if (old is !null) {
                if (old == 1 || merged == 1) { merged = 1; }
                else if (old == 2 || merged == 2) { merged = 2; }
                else if (old == 3) { merged = 3; }
            }

            visibility.put(slot, merged);
        }
    }

    for (let e = 0; e < names.entries.length(); e++) {
        let target = names.entries[e].definition;
        if (target.object < 0) { continue; }
        let symbol = objects[target.object].symbols[target.symbol];
        let merged = visibility.lookup(e);
        if (merged is null) { continue; }
        let access: Int = merged;
        if (access == 1 || access == 2) { continue; }
        if (symbol.section > 0 && (objects[target.object].sections[symbol.section].flags & 2UL) == 0UL) { continue; }

        for (let b = 0; b < symbol.name.size; b++) {
            if (objects[target.object].bytes[symbol.name.offset + b] == Byte(64)) {
                return ElfDynamicTables(message="Versioned executable ELF exports are not supported yet");
            }
        }

        if (symbol.kind != 0 && symbol.kind != 1 && symbol.kind != 2 && symbol.kind != 5) {
            return ElfDynamicTables(message="Unsupported executable ELF export type");
        }

        let name = elf_dyn_string(result.strings, objects[target.object].bytes, symbol.name);
        if (name < 0 || result.symbols.length() > 2147483647 - 24) {
            return ElfDynamicTables(message="ELF dynamic symbols exceed the image size limit");
        }

        let section = 1;
        if (symbol.section == -1) { section = 65521; }

        let kind = symbol.kind;
        let size = symbol.size;

        if (symbol.section == -2) {
            kind = 1;
            size = names.entries[e].common_size;
        }

        elf_dyn_symbol(result.symbols, name, symbol.binding, kind, access, section, size);
        sym_names.append(ElfSpan(name, symbol.name.size));
        sym_versions.append(1);
        result.exports.append(target);
    }

    let count = sym_names.length();
    if (count > (2147483647 - 8) / 8) { return ElfDynamicTables(message="ELF dynamic hash exceeds the image size limit"); }

    // use SysV DT_HASH so imports and exports need no special .dynsym bucket order.
    result.hashes = elf_zero_bytes(8 + count * 8);
    elf_put(result.hashes, 0, 4, UInt64(count));
    elf_put(result.hashes, 4, 4, UInt64(count));
    let heads: Vector(Int) = [];
    for (let bucket = 0; bucket < count; bucket++) { heads.append(0); }

    for (let sym = 1; sym < count; sym++) {
        let bucket = Int(UInt64(elf_version_hash(result.strings, sym_names[sym])) % UInt64(count));
        elf_put(result.hashes, 8 + count * 4 + sym * 4, 4, UInt64(heads[bucket]));
        heads[bucket] = sym;
    }

    for (let h = 0; h < count; h++) { elf_put(result.hashes, 8 + h * 4, 4, UInt64(heads[h])); }

    result.versym = elf_zero_bytes(count * 2);
    for (let v = 0; v < count; v++) { elf_put(result.versym, v * 2, 2, UInt64(sym_versions[v])); }

    let groups: Vector(Vector(Int)) = [];
    for (let group_pad = 0; group_pad < libraries.length(); group_pad++) { groups.append([]); }
    for (let item = 0; item < versions.length(); item++) { groups[versions[item].library].append(item); }

    let last_header = -1;

    for (let owner = 0; owner < groups.length(); owner++) {
        let group = groups[owner];
        if (group.length() == 0) { continue; }
        let at = result.verneed.length();
        last_header = at;
        let size = 16 + group.length() * 16;
        for (let pad = 0; pad < size; pad++) { result.verneed.append(Byte(0)); }

        elf_put(result.verneed, at, 2, 1UL);
        elf_put(result.verneed, at + 2, 2, UInt64(group.length()));
        elf_put(result.verneed, at + 4, 4, UInt64(sonames[owner]));
        elf_put(result.verneed, at + 8, 4, 16UL);
        elf_put(result.verneed, at + 12, 4, UInt64(size));

        for (let a = 0; a < group.length(); a++) {
            let version = versions[group[a]];
            let record = at + 16 + a * 16;
            let span = libraries[owner].versions[version.source].name;
            elf_put(result.verneed, record, 4, UInt64(elf_version_hash(libraries[owner].bytes, span)));
            if (version.weak) { elf_put(result.verneed, record + 4, 2, 2UL); }

            elf_put(result.verneed, record + 6, 2, UInt64(version.index));
            elf_put(result.verneed, record + 8, 4, UInt64(version.name));
            if (a + 1 < group.length()) { elf_put(result.verneed, record + 12, 4, 16UL); }
        }

        result.need_count++;
    }

    if (last_header >= 0) { elf_put(result.verneed, last_header + 12, 4, 0UL); }

    return result;
}
