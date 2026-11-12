// src/linker/elf/ordered.wl
import * from "model.wl"
import * from "import_model.wl"
import * from "input_model.wl"
import * from "order_model.wl"
import elf_order_source, elf_order_demand, elf_order_pending, elf_order_object, elf_order_shared_demands from "order_symbols.wl"
import elf_order_archive, elf_order_extract from "order_archives.wl"
import elf_link_slot from "export_names.wl"
import elf_shared_export_slots from "exports.wl"
import resolve_elf_imports from "imports.wl"


func elf_order_shared(ref state: ElfOrderState, input: ElfInput, position: Int) -> Void {
// resolve ordered ELF inputs (objects, archives, DSOs, and GROUPs)
    if (state.done[position]) { return; }
    if (input.library is null) {
        state.message = "Missing ELF shared input";
        return;
    }

    let library = input.library;
    if (library.machine != state.machine) {
        state.message = "ELF shared library has the wrong machine";
        return;
    }

    let source = state.input_sources[position];
    if (source < 0) {
        source = elf_order_source(ref state, library.bytes);
        state.input_sources[position] = source;
        state.exports[position] = elf_shared_export_slots(library, source, ref state.index);
        if (state.exports[position].message.length() != 0) {
            state.message = state.exports[position].message;
            return;
        }
    }

    let soname = -1;
    if (library.soname.size != 0) {
        soname = elf_link_slot(ref state.index, ElfLinkName(source, library.soname));
        if (soname < 0) {
            state.message = state.index.message;
            return;
        }

        if (state.sonames.contains_key(soname)) {
            state.done[position] = true;
            return;
        }
    }

    let needed = !input.as_needed;
    let exports = state.exports[position];
    for (let e = 0; e < exports.slots.length() && !needed; e++) {
        let slot = exports.slots[e];
        if (state.index.entries[slot].local || !elf_order_pending(state, slot)) { continue; }
        if (state.ordinary.contains_key(slot) ||
            (state.shared.contains_key(slot) && (soname < 0 || !state.dependencies.contains_key(soname)))) { needed = true; }
    }

    if (!needed) { return; }
    if (soname < 0) {
        state.message = "Selected ELF shared library requires a SONAME";
        return;
    }

    let id = state.libraries.length();
    state.libraries.append(library);
    state.library_inputs.append(position);
    state.library_ids[position] = id;
    state.sonames.put(soname, true);
    state.done[position] = true;

    for (let export = 0; export < exports.slots.length(); export++) {
        let slot = exports.slots[export];
        let old = state.index.entries[slot].shared;
        // keep final DSO list in original command-line order even if activated inside a GROUP.
        if (old.library < 0 || state.library_inputs[old.library] > position) {
            state.index.entries[slot].shared = ElfSharedRef(id, exports.symbols[export]);
        }
    }

    elf_order_shared_demands(ref state, library, source);
}

func elf_order_range(ref state: ElfOrderState, inputs: Vector(ElfInput), first: Int, end: Int) -> Void {
// loop over GROUP inputs until fixed point; linear inputs run once
    let position = first;
    while (position < end && state.message.length() == 0) {
        let input = inputs[position];
        if (input.kind == ElfInputKind.GroupBegin) {
            let last = state.groups[position];
            let changed = true;
            while changed {
                let objects = state.objects.length();
                let libraries = state.libraries.length();
                elf_order_range(ref state, inputs, position + 1, last);
                if (state.message.length() != 0) { return; }
                changed = objects != state.objects.length() || libraries != state.libraries.length();
            }
            position = last;
        } else if (input.kind == ElfInputKind.Object && !state.done[position]) {
            if (input.object is null) {
                state.message = "Missing ELF ordinary input";
                return;
            }

            let object = input.object;
            elf_order_object(ref state, object, position);
            state.done[position] = true;
        } else if (input.kind == ElfInputKind.Archive) {
            let id = state.archive_ids[position];
            if (id < 0) {
                if (input.archive is null) {
                    state.message = "Missing ELF archive input";
                    return;
                }

                let archive = input.archive;
                id = elf_order_archive(ref state, archive);
                if (id < 0) { return; }
                state.archive_ids[position] = id;
            }
            elf_order_extract(ref state, id, position);
        } else if (input.kind == ElfInputKind.Shared) {
            elf_order_shared(ref state, input, position);
        }

        position++;
    }
}

func resolve_ordered_elf(inputs: Vector(ElfInput), entry: String = "_start", machine: UInt32 = 62U) -> ElfOrdered {
// seed resolution with the entry symbol if building an executable
    if (machine != 62U && machine != 183U) { return ElfOrdered(message="Unsupported ordered ELF target machine"); }

    let state = ElfOrderState(machine=machine);
    let open: Vector(Int) = [];
    let depth = 0;

    for (let i = 0; i < inputs.length(); i++) {
        state.archive_ids.append(-1);
        state.input_sources.append(-1);
        state.exports.append(ElfExportSlots());
        state.done.append(false);
        state.library_ids.append(-1);
        state.groups.append(-1);
        if (inputs[i].kind == ElfInputKind.GroupBegin) {
            if (depth == 64) { return ElfOrdered(message="ELF input groups exceed the nesting limit"); }
            if (depth == open.length()) { open.append(i); }
            else { open[depth] = i; }
            depth++;
        } else if (inputs[i].kind == ElfInputKind.GroupEnd) {
            if (depth == 0) { return ElfOrdered(message="Unmatched ELF input group end"); }
            depth--;
            state.groups[open[depth]] = i;
        }
    }

    if (depth != 0) { return ElfOrdered(message="Unclosed ELF input group"); }

    let query = ElfObject(machine=machine);
    state.objects.append(query);
    state.selection.kept.append([true]);
    let root = -1;

    if (entry.length() != 0) {
        for (let b = 0; b < entry.length(); b++) {
            query.bytes.append(entry[b]);
        }

        query.symbols.append(ElfSymbol(ElfSpan(0, entry.length()), 0UL, 0UL, 0, 1, 0, 0, 0, 0, 0));
        state.objects[0] = query;
        let source = elf_order_source(ref state, query.bytes);

        root = elf_link_slot(ref state.index, ElfLinkName(source, ElfSpan(0, entry.length())));
        if (root < 0) { return ElfOrdered(message=state.index.message); }

        // reject entry points supplied only by a shared library.
        state.index.entries[root].local = true;
        elf_order_demand(ref state, root, true);
    }

    elf_order_range(ref state, inputs, 0, inputs.length());
    if (state.message.length() != 0) { return ElfOrdered(message=state.message); }
    if (root >= 0 && state.index.entries[root].definition.object < 0) { return ElfOrdered(message="Undefined ELF entry symbol"); }

    let result = ElfOrdered();
    for (let object = 1; object < state.objects.length(); object++) {
        result.objects.append(state.objects[object]);
    }

    result.object_inputs = state.object_inputs;
    result.object_members = state.object_members;

    // preserve original input order for final DT_NEEDED and import binding
    for (let event = 0; event < inputs.length(); event++) {
        let library = state.library_ids[event];
        if (library >= 0) {
            result.libraries.append(state.libraries[library]);
            result.library_inputs.append(event);
        }
    }

    result.imports = resolve_elf_imports(result.objects, result.libraries, machine);
    if (result.imports.message.length() != 0) { return ElfOrdered(message=result.imports.message); }

    return result;
}
