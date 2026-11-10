// src/linker/elf/order_symbols.wl
import * from "model.wl"
import * from "image_model.wl"
import * from "import_model.wl"
import * from "shared_model.wl"
import * from "order_model.wl"
import elf_select_object from "groups.wl"
import elf_register_object from "symbols.wl"
import elf_link_definition from "imports.wl"
import elf_link_slot, elf_object_link_name from "export_names.wl"


func elf_order_source(ref state: ElfOrderState, bytes: Vector(Byte)) -> Int {
    let source = state.index.buffers.length();
    state.index.buffers.append(bytes);
    state.index.hashes.append(Dict());
    state.index.limit += UInt64(bytes.length()) * 16UL;

    return source;
}

func elf_order_demand(ref state: ElfOrderState, slot: Int, ordinary: Bool) -> Void {
    if ordinary { state.ordinary.put(slot, true); }
    else { state.shared.put(slot, true); }
    if (!state.queued.contains_key(slot)) {
        state.queued.put(slot, true);
        state.work.append(slot);
    }
}

func elf_order_pending(state: ElfOrderState, slot: Int, common: Bool = false) -> Bool {
    let item = state.index.entries[slot];
    if (item.definition.object >= 0) {
        return common && state.objects[item.definition.object].symbols[item.definition.symbol].section == -2;
    }

    return item.local || item.shared.library < 0;
}

func elf_order_local(ref state: ElfOrderState, slot: Int) -> Void {
    if (state.index.entries[slot].local) { return; }

    state.index.entries[slot].local = true;
    // propagate visibility and re-check demands after adding an object
    if (state.queued.contains_key(slot) && state.index.entries[slot].definition.object < 0 &&
        state.index.entries[slot].shared.library >= 0) { state.work.append(slot); }
}

func elf_order_object(ref state: ElfOrderState, object: ElfObject, input: Int, member: Int = -1) -> Void {
// register an object's definitions and record any new undefined demands
    if (object.machine != state.machine) {
        state.message = "ELF ordered input has the wrong target machine";
        return;
    }

    let id = state.objects.length();
    state.objects.append(object);
    state.object_inputs.append(input);
    state.object_members.append(member);
    let source = elf_order_source(ref state, object.bytes);

    state.message = elf_select_object(state.objects, id, ref state.selection, ref state.signatures);
    if (state.message.length() == 0) { state.message = elf_register_object(state.objects, state.selection, id, ref state.names); }
    if (state.message.length() != 0) { return; }

    let slots: Vector(Int) = [];
    for (let s = 0; s < object.symbols.length(); s++) {
        let symbol = object.symbols[s];
        let slot = -1;
        if (symbol.binding != 0 && state.selection.kept[id][symbol.table]) {
            let default_version = false;
            let name = elf_object_link_name(ref state.index, source, symbol.name, ref default_version);
            if (state.index.message.length() != 0) {
                state.message = state.index.message;
                return;
            }

            if (default_version && symbol.section == 0) {
                state.message = "Undefined ELF symbol cannot declare a default version";
                return;
            }

            if (name.version.size != 0 && symbol.section == -2) {
                state.message = "Versioned ELF COMMON definitions are not supported";
                return;
            }

            slot = elf_link_slot(ref state.index, name);
            if (slot < 0) {
                state.message = state.index.message;
                return;
            }

            if (symbol.visibility != 0) { elf_order_local(ref state, slot); }
            if (symbol.binding != 2) { state.index.entries[slot].strong = true; }
            if (symbol.section != 0 && (symbol.section < 0 || state.selection.kept[id][symbol.section])) {
                state.message = elf_link_definition(state.objects, ref state.index, slot, ElfSymbolRef(id, s));
                if (state.message.length() != 0) { return; }
                if default_version {
                    name.version = ElfSpan();
                    let plain = elf_link_slot(ref state.index, name);
                    if (plain < 0) {
                        state.message = state.index.message;
                        return;
                    }

                    state.message = elf_link_definition(state.objects, ref state.index, plain, ElfSymbolRef(id, s));
                    if (state.message.length() != 0) { return; }
                    if (symbol.visibility != 0) { elf_order_local(ref state, plain); }
                }
            }
        }

        slots.append(slot);
    }

    for (let d = 0; d < object.symbols.length(); d++) {
        let symbol = object.symbols[d];
        if (slots[d] >= 0 && symbol.binding == 1 && (symbol.section == 0 || symbol.section == -2 ||
            (symbol.section > 0 && !state.selection.kept[id][symbol.section]))) {
            elf_order_demand(ref state, slots[d], true);
        }
    }
}

func elf_order_shared_demands(ref state: ElfOrderState, library: ElfShared, source: Int) -> Void {
// scan a DSO's DT_NEEDED/undefined entries to activate as-needed libraries
    for (let s = 0; s < library.symbols.length(); s++) {
        let item = library.symbols[s];
        let symbol = item.symbol;
        if (symbol.section != 0 || symbol.binding != 1 || symbol.name.size == 0 || item.version == 0 ||
            symbol.visibility == 1 || symbol.visibility == 2) { continue; }

        let name = ElfLinkName(source, symbol.name);

        if (item.version >= 2) {
            let found = library.version_map.lookup(item.version);
            if (found is null) {
                state.message = "Unknown ELF shared reference version";
                return;
            }

            let version = library.versions[found];
            if (version.definition) {
                state.message = "ELF shared reference uses a version definition";
                return;
            }

            name.version = version.name;
        }

        let slot = elf_link_slot(ref state.index, name);
        if (slot < 0) {
            state.message = state.index.message;
            return;
        }

        elf_order_demand(ref state, slot, false);
    }

    for (let n = 0; n < library.needed.length(); n++) {
        let slot = elf_link_slot(ref state.index, ElfLinkName(source, library.needed[n]));
        if (slot < 0) {
            state.message = state.index.message;
            return;
        }

        state.dependencies.put(slot, true);
    }
}
