// src/linker/elf/imports.wl
import * from "model.wl"
import * from "shared_model.wl"
import * from "image_model.wl"
import * from "import_model.wl"
import elf_select_groups from "groups.wl"
import elf_define_symbols, elf_common_key from "symbols.wl"
import elf_link_slot, elf_object_link_name from "export_names.wl"
import elf_index_exports from "exports.wl"


func elf_link_definition(objects: Vector(ElfObject), ref index: ElfLinkIndex, slot: Int, candidate: ElfSymbolRef) -> String {
    let old = index.entries[slot].definition;
    if (old.object == candidate.object && old.symbol == candidate.symbol) { return ""; }
    if (old.object < 0) {
        index.entries[slot].definition = candidate;
        return "";
    }

    let before = objects[old.object].symbols[old.symbol];
    let after = objects[candidate.object].symbols[candidate.symbol];
    // check if an input symbol is referenced by a kept relocation
    if (old.object == candidate.object && before.section != -2 && before.section == after.section &&
        before.value == after.value && before.size == after.size && before.kind == after.kind && before.binding == after.binding) {
        return "";
    }

    if (after.section == -2) {
        if (before.section != -2 && before.binding == 2) { index.entries[slot].definition = candidate; }
    } else if (before.section == -2) {
        if (after.binding == 1) { index.entries[slot].definition = candidate; }
    } else {
        if (before.binding == 1 && after.binding == 1) { return "ELF symbol is defined more than once"; }
        if (after.binding == 1) { index.entries[slot].definition = candidate; }
    }

    return "";
}

func elf_link_objects(objects: Vector(ElfObject), selection: ElfSelection, names: ElfNameIndex, ref index: ElfLinkIndex, ref slots: Vector(Vector(Int))) -> String {
    // build a flat dense table of input symbols for O(1) relocation lookups.
    for (let o = 0; o < objects.length(); o++) {
        let mapped: Vector(Int) = [];
        for (let s = 0; s < objects[o].symbols.length(); s++) {
            let symbol = objects[o].symbols[s];
            let slot = -1;
            if (symbol.binding != 0 && selection.kept[o][symbol.table]) {
                let default_version = false;
                let name = elf_object_link_name(ref index, o, symbol.name, ref default_version);
                if (index.message.length() != 0) { return index.message; }
                if (default_version && symbol.section == 0) { return "Undefined ELF symbol cannot declare a default version"; }
                if (name.version.size != 0 && symbol.section == -2) { return "Versioned ELF COMMON definitions are not supported"; }

                slot = elf_link_slot(ref index, name);
                if (slot < 0) { return index.message; }
                if (symbol.visibility != 0) { index.entries[slot].local = true; }
                if (symbol.binding != 2) { index.entries[slot].strong = true; }
            }

            mapped.append(slot);
        }

        slots.append(mapped);
    }

    for (let n = 0; n < names.entries.length(); n++) {
        let definition = names.entries[n].definition;
        if (definition.object < 0) { continue; }
        let slot = slots[definition.object][definition.symbol];
        let message = elf_link_definition(objects, ref index, slot, definition);
        if (message.length() != 0) { return message; }

        let default_version = false;
        let symbol = objects[definition.object].symbols[definition.symbol];
        let name = elf_object_link_name(ref index, definition.object, symbol.name, ref default_version);

        if default_version {
            name.version = ElfSpan();
            let plain = elf_link_slot(ref index, name);
            if (plain < 0) { return index.message; }

            message = elf_link_definition(objects, ref index, plain, definition);
            if (message.length() != 0) { return message; }
            if (symbol.visibility != 0) { index.entries[plain].local = true; }
        }
    }

    return "";
}

func resolve_elf_imports(objects: Vector(ElfObject), libraries: Vector(ElfShared), machine: UInt32 = 62U) -> ElfImports {
// resolve global symbols across objects and DSOs, binding dynamic imports
    let selection = elf_select_groups(objects);
    if (selection.message.length() != 0) { return ElfImports(message=selection.message); }

    let names = ElfNameIndex();
    let message = elf_define_symbols(objects, selection, ref names);
    if (message.length() != 0) { return ElfImports(message=message); }

    return elf_bind_imports(objects, libraries, selection, names, machine);
}

func elf_bind_imports(objects: Vector(ElfObject), libraries: Vector(ElfShared), selection: ElfSelection, names: ElfNameIndex, machine: UInt32) -> ElfImports {
// prepare groups, symbol definitions, and dynamic imports for ELF output
    let message = "";
    let index = ElfLinkIndex();
    for (let o = 0; o < objects.length(); o++) {
        if (objects[o].machine != machine) { return ElfImports(message="ELF import object has the wrong machine"); }

        index.buffers.append(objects[o].bytes);
        index.hashes.append(Dict());
        index.limit += UInt64(objects[o].bytes.length()) * 16UL;
    }

    for (let l = 0; l < libraries.length(); l++) {
        if (libraries[l].machine != machine) { return ElfImports(message="ELF shared library has the wrong machine"); }

        index.buffers.append(libraries[l].bytes);
        index.hashes.append(Dict());
        index.limit += UInt64(libraries[l].bytes.length()) * 16UL;
    }

    let slots: Vector(Vector(Int)) = [];
    message = elf_link_objects(objects, selection, names, ref index, ref slots);
    if (message.length() != 0) { return ElfImports(message=message); }

    let ordinary_count = index.entries.length();

    message = elf_index_exports(libraries, objects.length(), ref index);
    if (message.length() != 0) { return ElfImports(message=message); }

    let strong_imports: Dict(UInt64, Bool) = Dict();
    for (let n = 0; n < ordinary_count; n++) {
        let entry = index.entries[n];
        if (entry.strong && !entry.local && entry.definition.object < 0 && entry.shared.library >= 0) {
            // track strongest binding across plain and versioned aliases sharing one .dynsym slot.
            let key = (UInt64(entry.shared.library) << 32UL) | UInt64(entry.shared.symbol);
            strong_imports.put(key, true);
        }
    }

    let result = ElfImports();
    let imported: Dict(UInt64, Int) = Dict();
    for (let object = 0; object < objects.length(); object++) {
        for (let section = 0; section < objects[object].sections.length(); section++) {
            let data = objects[object].sections[section];
            if (!selection.kept[object][section] || (data.flags & 2UL) == 0UL) { continue; }
            for (let r = 0; r < data.relocs.length(); r++) {
                let reloc = data.relocs[r];
                if (reloc.kind == 0U || (reloc.source >= 0 && !selection.kept[object][reloc.source])) { continue; }
                let symbol = objects[object].symbols[reloc.symbol];
                if (symbol.binding == 0) { continue; }
                let source = ElfSymbolRef(object, reloc.symbol);
                let key = elf_common_key(source);
                if (result.bindings.contains_key(key)) { continue; }
                if (!selection.kept[object][symbol.table]) {
                    return ElfImports(reference=source, message="ELF relocation references a discarded symbol table");
                }

                let entry = index.entries[slots[object][reloc.symbol]];
                if (entry.definition.object >= 0) {
                    result.bindings.put(key, ElfResolved(definition=entry.definition));
                    continue;
                }

                if (entry.local || entry.shared.library < 0) {
                    if (entry.strong) {
                        let reason = "Undefined ELF symbol";
                        if (entry.local) { reason = "ELF symbol with nondefault visibility requires a local definition"; }

                        return ElfImports(reference=source, message=reason);
                    }

                    result.bindings.put(key, ElfResolved());
                    continue;
                }

                let target = entry.shared;
                let export = libraries[target.library].symbols[target.symbol].symbol;
                if (export.kind == 6) { return ElfImports(reference=source, message="ELF TLS imports are not supported yet"); }
                if (export.kind == 10) { return ElfImports(reference=source, message="ELF IFUNC imports are not supported yet"); }
                if ((export.binding != 1 && export.binding != 2) || (export.other & ~3) != 0 ||
                    (export.kind != 0 && export.kind != 1 && export.kind != 2)) {
                    return ElfImports(reference=source, message="Unsupported ELF import type, binding or calling convention");
                }

                let id = -1;
                let import_key = (UInt64(target.library) << 32UL) | UInt64(target.symbol);
                let found = imported.lookup(import_key);
                if (found is !null) { id = found; }
                else {
                    id = result.imports.length();
                    imported.put(import_key, id);
                    result.imports.append(target);
                    result.weak.append(!strong_imports.contains_key(import_key));
                }

                result.bindings.put(key, ElfResolved(import_id=id));
            }
        }
    }

    return result;
}
