// src/linker/elf/exports.wl
import * from "model.wl"
import * from "shared_model.wl"
import * from "image_model.wl"
import * from "import_model.wl"
import elf_link_slot, elf_link_hash, elf_link_same from "export_names.wl"


func elf_shared_export_slots(library: ElfShared, source: Int, ref index: ElfLinkIndex) -> ElfExportSlots {
// build an indexed export table for one shared library
    let result = ElfExportSlots();
    for (let s = 0; s < library.symbols.length(); s++) {
        let item = library.symbols[s];
        let symbol = item.symbol;
        if (symbol.section == 0 || symbol.binding == 0 || symbol.name.size == 0 || item.version == 0 ||
            symbol.visibility == 1 || symbol.visibility == 2) { continue; }

        let name = ElfLinkName(source, symbol.name);
        if (item.version >= 2) {
            let found = library.version_map.lookup(item.version);
            if (found is null) { return ElfExportSlots(message="Unknown ELF export version"); }

            let version = library.versions[found];
            if (!version.definition) { return ElfExportSlots(message="ELF export refers to a version requirement"); }

            name.version = version.name;
            let exact = elf_link_slot(ref index, name);
            if (exact < 0) { return ElfExportSlots(message=index.message); }

            result.slots.append(exact);
            result.symbols.append(s);
        }

        if (!item.hidden_version) {
            name.version = ElfSpan();
            let plain = elf_link_slot(ref index, name);
            if (plain < 0) { return ElfExportSlots(message=index.message); }

            result.slots.append(plain);
            result.symbols.append(s);
        }
    }

    return result;
}

func elf_index_exports(libraries: Vector(ElfShared), first_source: Int, ref index: ElfLinkIndex) -> String {
// register both unversioned and exact name@ver for default symbol versions
    let sonames: Dict(UInt64, Vector(Int)) = Dict();
    for (let l = 0; l < libraries.length(); l++) {
        let library = libraries[l];
        let source = first_source + l;
        if (library.soname.size != 0) {
            let hash = elf_link_hash(ref index, source, library.soname);
            if (index.message.length() != 0) { return index.message; }

            let seen: Vector(Int) = [];
            let cached = sonames.lookup(hash);
            if (cached is !null) { seen = cached; }

            let duplicate = false;

            for (let n = 0; n < seen.length(); n++) {
                let previous = seen[n];
                if (elf_link_same(index, ElfLinkName(source, library.soname),
                    ElfLinkName(first_source + previous, libraries[previous].soname))) {
                    duplicate = true;
                    break;
                }
            }

            if duplicate { continue; }
            seen.append(l);
            sonames.put(hash, seen);
        }

        let exports = elf_shared_export_slots(library, source, ref index);
        if (exports.message.length() != 0) { return exports.message; }

        for (let e = 0; e < exports.slots.length(); e++) {
            let slot = exports.slots[e];
            // first loaded DSO wins in dependency order (including weak exports).
            if (index.entries[slot].shared.library < 0) { index.entries[slot].shared = ElfSharedRef(l, exports.symbols[e]); }
        }
    }

    return "";
}
