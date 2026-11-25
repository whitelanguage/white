// src/linker/coff/symbols.wl
import * from "model.wl"
import * from "link_model.wl"
import coff_range from "reader.wl"


struct CoffNameEntry(name: CoffSymbolRef, definition: CoffSymbolRef = CoffSymbolRef(), next: Int = -1, fallback: CoffSymbolRef = CoffSymbolRef(), alternate: Bool = false, search_library: Bool = false)
struct CoffNameIndex(buckets: Dict(UInt64, Int) = Dict(), entries: Vector(CoffNameEntry) = [])

func coff_address_symbol(symbol: CoffSymbol) -> Bool {
    return symbol.storage == Byte(2) || symbol.storage == Byte(3) || symbol.storage == Byte(6) || symbol.storage == Byte(104);
}

func coff_is_common(symbol: CoffSymbol) -> Bool {
    return symbol.storage == Byte(2) && symbol.section == 0 && symbol.value != 0U;
}

func coff_name_hash(bytes: Vector(Byte), name: CoffSpan) -> UInt64 {
// 64-bit FNV-1a hash over raw byte span
    let hash: UInt64 = 14695981039346656037UL;
    for (let i: Int = 0; i < name.size; i++) {
        hash = (hash ^ UInt64(bytes[name.offset + i])) * 1099511628211UL;
    }

    return hash;
}

func coff_same_name(objects: Vector(CoffObject), left: CoffSymbolRef, right: CoffSymbolRef) -> Bool {
    let a: CoffSpan = objects[left.object].symbols[left.symbol].name;
    let b: CoffSpan = objects[right.object].symbols[right.symbol].name;
    if (a.size != b.size) { return false; }

    for (let i: Int = 0; i < a.size; i++) {
        if (objects[left.object].bytes[a.offset + i] != objects[right.object].bytes[b.offset + i]) { return false; }
    }

    return true;
}

func coff_name_slot(objects: Vector(CoffObject), ref index: CoffNameIndex, name: CoffSymbolRef) -> Int {
// compare two symbol spans across object buffers by raw byte equality
    let hash: UInt64 = coff_name_hash(objects[name.object].bytes, objects[name.object].symbols[name.symbol].name);
    let head: Int = -1;
    let found: Optional(Int) = index.buckets.lookup(hash);
    if (found is !null) { head = found; }
    let current: Int = head;
    while (current >= 0) {
        let entry: CoffNameEntry = index.entries[current];
        if (coff_same_name(objects, entry.name, name)) { return current; }

        current = entry.next;
    }

    let slot: Int = index.entries.length();
    index.entries.append(CoffNameEntry(name=name, next=head));
    index.buckets.put(hash, slot);

    return slot;
}

func coff_define_symbol(objects: Vector(CoffObject), ref names: CoffNameIndex, definition: CoffSymbolRef) -> Bool {
// merge COMMON symbol sizes during resolution; storage is allocated after extraction
    let slot = coff_name_slot(objects, ref names, definition);
    let previous = names.entries[slot].definition;
    if (previous.object < 0) {
        names.entries[slot].definition = definition;
        return true;
    }

    let old = objects[previous.object].symbols[previous.symbol];
    let symbol = objects[definition.object].symbols[definition.symbol];
    if (coff_is_common(symbol)) {
        if ((coff_is_common(old) && symbol.value > old.value) || old.section == -1) {
            names.entries[slot].definition = definition;
        }

        return true;
    }

    if (coff_is_common(old)) {
        // defined sections and absolutes supersede COMMON allocations.
        if (symbol.section > 0) { names.entries[slot].definition = definition; }

        return true;
    }

    return false;
}

func coff_register_object_aliases(objects: Vector(CoffObject), id: Int, ref names: CoffNameIndex) -> Vector(CoffLinkError) {
// resolve weak external fallbacks after strong definitions
    let errors: Vector(CoffLinkError) = [];
    let object = objects[id];
    for (let s = 0; s < object.symbols.length(); s++) {
        let symbol = object.symbols[s];
        if (symbol.storage != Byte(2) && symbol.storage != Byte(105)) { continue; }
        let discarded = symbol.section > 0 && object.sections[symbol.section - 1].discarded;
        if (symbol.section != 0 && !discarded) { continue; }
        let slot = coff_name_slot(objects, ref names, CoffSymbolRef(id, s));

        if (symbol.storage != Byte(105)) { continue; }
        let target = CoffSymbolRef(id, symbol.weak_target);
        coff_name_slot(objects, ref names, target);
        if (names.entries[slot].definition.object >= 0) { continue; }
        let previous = names.entries[slot].fallback;
        if (previous.object >= 0 && !names.entries[slot].alternate) {
            if (!coff_same_name(objects, previous, target)) {
                errors.append(CoffLinkError(status=CoffLinkStatus.DuplicateSymbol, object=id, symbol=s, other=previous,
                    message="Conflicting weak external fallbacks"));
                continue;
            }

            if (names.entries[slot].search_library != (symbol.weak_search == 2U)) {
                errors.append(CoffLinkError(status=CoffLinkStatus.DuplicateSymbol, object=id, symbol=s, other=previous,
                    message="Conflicting weak external library search modes"));
                continue;
            }
        }

        names.entries[slot].fallback = target;
        names.entries[slot].alternate = false;
        names.entries[slot].search_library = symbol.weak_search == 2U;
    }

    return errors;
}

func coff_register_alternates(objects: Vector(CoffObject), aliases: Vector(CoffAlias), ref names: CoffNameIndex) -> Vector(CoffLinkError) {
// apply /ALTERNATENAME fallbacks to remaining undefined symbols
    for (let i = 0; i < aliases.length(); i++) {
        let alias = aliases[i];
        if (alias.source.object < 0 || alias.source.object >= objects.length() || alias.target.object < 0 ||
            alias.target.object >= objects.length() || alias.source.symbol < 0 || alias.target.symbol < 0 ||
            alias.source.symbol >= objects[alias.source.object].symbols.length() ||
            alias.target.symbol >= objects[alias.target.object].symbols.length()) {
            return [CoffLinkError(status=CoffLinkStatus.InvalidObject, object=alias.source.object,
                symbol=alias.source.symbol, message="Invalid alternate name symbol reference")];
        }

        let source = objects[alias.source.object].symbols[alias.source.symbol];
        let target = objects[alias.target.object].symbols[alias.target.symbol];
        if ((source.storage != Byte(2) && source.storage != Byte(105)) ||
            (target.storage != Byte(2) && target.storage != Byte(105))) {
            return [CoffLinkError(status=CoffLinkStatus.InvalidObject, object=alias.source.object,
                symbol=alias.source.symbol, message="Alternate names require external symbols")];
        }

        let slot = coff_name_slot(objects, ref names, alias.source);
        coff_name_slot(objects, ref names, alias.target);
        let previous = names.entries[slot].fallback;
        if (names.entries[slot].definition.object >= 0 || (previous.object >= 0 && !names.entries[slot].alternate)) { continue; }
        if (previous.object >= 0 && !coff_same_name(objects, previous, alias.target)) {
            return [CoffLinkError(status=CoffLinkStatus.DuplicateSymbol, object=alias.source.object,
                symbol=alias.source.symbol, message="Conflicting COFF alternate names")];
        }

        names.entries[slot].fallback = alias.target;
        names.entries[slot].alternate = true;
    }

    return [];
}

func coff_register_aliases(objects: Vector(CoffObject), ref names: CoffNameIndex) -> Vector(CoffLinkError) {
    let errors: Vector(CoffLinkError) = [];
    for (let obj = 0; obj < objects.length(); obj++) {
        let added = coff_register_object_aliases(objects, obj, ref names);
        for (let e = 0; e < added.length(); e++) {
            errors.append(added[e]);
        }
    }

    return errors;
}

func coff_bind_aliases(objects: Vector(CoffObject), ref names: CoffNameIndex) -> CoffSymbolResult {
// follow weak/alias chains iteratively with path compression and cycle detection
    let has_alias = false;
    for (let name = 0; name < names.entries.length(); name++) {
        if (names.entries[name].fallback.object >= 0) {
            has_alias = true;
            break;
        }
    }

    if (!has_alias) { return CoffSymbolResult(); }

    let next: Vector(Int) = [];
    let state: Vector(Byte) = [];
    for (let slot = 0; slot < names.entries.length(); slot++) {
        let fallback = names.entries[slot].fallback;
        let edge = -1;
        if (fallback.object >= 0) { edge = coff_name_slot(objects, ref names, fallback); }
        next.append(edge);
        state.append(Byte(0));
    }

    for (let start = 0; start < next.length(); start++) {
        if (state[start] == Byte(2)) { continue; }
        if (names.entries[start].definition.object >= 0) {
            state[start] = Byte(2);
            continue;
        }

        let path: Vector(Int) = [];
        let current = start;
        let definition = CoffSymbolRef();
        let missing = CoffSymbolRef();

        while true {
            let entry = names.entries[current];
            if (state[current] == Byte(2)) {
                definition = entry.definition;
                missing = entry.fallback;
                break;
            }

            if (state[current] == Byte(1)) {
                return CoffSymbolResult(errors=[CoffLinkError(status=CoffLinkStatus.InvalidObject,
                    object=entry.name.object, symbol=entry.name.symbol, message="COFF alias cycle")]);
            }

            state[current] = Byte(1);
            path.append(current);
            if (entry.definition.object >= 0) {
                definition = entry.definition;
                break;
            }

            if (next[current] < 0) {
                missing = entry.name;
                break;
            }

            current = next[current];
        }

        for (let p = 0; p < path.length(); p++) {
            let slot = path[p];
            names.entries[slot].definition = definition;
            names.entries[slot].fallback = missing;
            state[slot] = Byte(2);
        }
    }

    return CoffSymbolResult();
}

func coff_resolve_symbols(objects: Vector(CoffObject), required: Optional(Vector(CoffSymbolRef)) = null, alternates: Optional(Vector(CoffAlias)) = null, bind_aliases: Bool = true) -> CoffSymbolResult {
// two-pass COFF symbol resolution: collect definitions, then bind references
    let result: CoffSymbolResult = CoffSymbolResult();
    let names: CoffNameIndex = CoffNameIndex();
    let object_id: Int = 0;
    for (; object_id < objects.length(); object_id++) {
        let object: CoffObject = objects[object_id];
        let row: Vector(CoffSymbolRef) = [];
        for (let section_id: Int = 0; section_id < object.sections.length(); section_id++) {
            if ((object.sections[section_id].flags & 4096U) != 0U) {
                if (!object.sections[section_id].selected) {
                    result.errors.append(CoffLinkError(status=CoffLinkStatus.Unsupported, object=object_id, section=section_id, message="COMDAT sections require selection before symbol resolution"));
                }
            }
        }

        for (let symbol_id: Int = 0; symbol_id < object.symbols.length(); symbol_id++) {
            let symbol: CoffSymbol = object.symbols[symbol_id];
            let target: CoffSymbolRef = CoffSymbolRef(object_id, symbol_id);
            row.append(CoffSymbolRef());
            if (!coff_range(object.bytes.length(), Long(symbol.name.offset), Long(symbol.name.size), 1) || symbol.section < -2 || symbol.section > object.sections.length()) {
                result.errors.append(CoffLinkError(status=CoffLinkStatus.InvalidObject, object=object_id, symbol=symbol_id, message="Invalid symbol record supplied to resolver"));
                continue;
            }

            if (symbol.storage == Byte(105)) {
                if (symbol.section != 0 || symbol.value != 0U || symbol.aux.size != object.symbol_size ||
                    (object.symbol_size != 18 && object.symbol_size != 20) ||
                    !coff_range(object.bytes.length(), Long(symbol.aux.offset), Long(object.symbol_size), 1) ||
                    symbol.weak_target < 0 || symbol.weak_target >= object.symbols.length()) {
                    result.errors.append(CoffLinkError(status=CoffLinkStatus.InvalidObject, object=object_id, symbol=symbol_id, message="Invalid COFF weak external record"));
                } else if (symbol.weak_search != 1U && symbol.weak_search != 2U && symbol.weak_search != 3U) {
                    result.errors.append(CoffLinkError(status=CoffLinkStatus.Unsupported, object=object_id, symbol=symbol_id, message="Unsupported COFF weak external search mode"));
                } else if (object.symbols[symbol.weak_target].storage != Byte(2) && object.symbols[symbol.weak_target].storage != Byte(105)) {
                    result.errors.append(CoffLinkError(status=CoffLinkStatus.InvalidObject, object=object_id, symbol=symbol_id, message="Weak external fallback must be external"));
                }
            }

            if (coff_is_common(symbol) && symbol.name.size == 0) {
                result.errors.append(CoffLinkError(status=CoffLinkStatus.InvalidObject, object=object_id, symbol=symbol_id, message="Common symbol requires a name"));
            }
            if (coff_address_symbol(symbol) && symbol.section > 0 && symbol.value > object.sections[symbol.section - 1].size) {
                result.errors.append(CoffLinkError(status=CoffLinkStatus.InvalidObject, object=object_id, symbol=symbol_id, message="Defined symbol extends beyond its section"));
            }

            let discarded = symbol.section > 0 && object.sections[symbol.section - 1].discarded;
            if (coff_is_common(symbol)) {
                coff_define_symbol(objects, ref names, target);
            } else if (coff_address_symbol(symbol) && !discarded && (symbol.section > 0 || symbol.section == -1)) {
                row[symbol_id] = target;
                if (symbol.storage == Byte(2)) {
                    if (!coff_define_symbol(objects, ref names, target)) {
                        let slot = coff_name_slot(objects, ref names, target);
                        result.errors.append(CoffLinkError(status=CoffLinkStatus.DuplicateSymbol, object=object_id, symbol=symbol_id,
                            other=names.entries[slot].definition, message="Duplicate external symbol definition"));
                    }
                }
            }
        }

        result.targets.append(row);
    }

    if (result.errors.length() > 0) { return result; }

    let aliases = coff_register_aliases(objects, ref names);
    if (aliases.length() != 0) { return CoffSymbolResult(errors=aliases); }
    if (alternates is !null) {
        let added = coff_register_alternates(objects, alternates, ref names);
        if (added.length() != 0) { return CoffSymbolResult(errors=added); }
    }

    if bind_aliases {
        let bound = coff_bind_aliases(objects, ref names);
        if (bound.errors.length() != 0) { return bound; }
    }

    for (object_id = 0; object_id < objects.length(); object_id++) {
        let object: CoffObject = objects[object_id];
        let symbol_id: Int = 0;
        for (; symbol_id < object.symbols.length(); symbol_id++) {
            let symbol: CoffSymbol = object.symbols[symbol_id];
            let discarded = symbol.section > 0 && object.sections[symbol.section - 1].discarded;
            if ((symbol.storage == Byte(2) || symbol.storage == Byte(105)) && (symbol.section == 0 || symbol.section == -1 || discarded)) {
                let slot: Int = coff_name_slot(objects, ref names, CoffSymbolRef(object_id, symbol_id));
                result.targets[object_id][symbol_id] = names.entries[slot].definition;
            }
        }

        // report each referenced undefined symbol once; unreferenced externs are allowed.
        let reported: Vector(Bool) = [];
        for (symbol_id = 0; symbol_id < object.symbols.length(); symbol_id++) {
            reported.append(false);
        }

        for (let section_id: Int = 0; section_id < object.sections.length(); section_id++) {
            let section: CoffSection = object.sections[section_id];
            if (section.discarded || section.collected) {
                continue;
            }

            for (let i: Int = 0; i < section.relocs.length(); i++) {
                let reloc: CoffReloc = section.relocs[i];
                if (reloc.symbol < 0 || reloc.symbol >= object.symbols.length()) {
                    result.errors.append(CoffLinkError(status=CoffLinkStatus.InvalidObject, object=object_id, section=section_id, offset=reloc.offset, message="Invalid relocation symbol index"));
                } else if (result.targets[object_id][reloc.symbol].object < 0 && !reported[reloc.symbol]) {
                    let missing = CoffSymbolRef();
                    let reference = object.symbols[reloc.symbol];
                    if (reference.storage == Byte(2) || reference.storage == Byte(105)) {
                        let slot = coff_name_slot(objects, ref names, CoffSymbolRef(object_id, reloc.symbol));
                        missing = names.entries[slot].fallback;
                    }

                    let message = "Relocation references an undefined or non-address symbol";
                    if (reference.section > 0 && object.sections[reference.section - 1].discarded && reference.storage != Byte(2)) {
                        message = "Relocation references a discarded local COMDAT symbol";
                    }
                    result.errors.append(CoffLinkError(status=CoffLinkStatus.UndefinedSymbol, object=object_id, section=section_id, symbol=reloc.symbol, offset=reloc.offset, other=missing, message=message));
                    reported[reloc.symbol] = true;
                }
            }
        }
    }

    if (required is !null) {
        let roots: Vector(CoffSymbolRef) = required;
        for (let root = 0; root < roots.length(); root++) {
            let reference = roots[root];
            if (reference.object < 0 || reference.object >= objects.length() || reference.symbol < 0 ||
                reference.symbol >= objects[reference.object].symbols.length()) {
                result.errors.append(CoffLinkError(status=CoffLinkStatus.InvalidObject, object=reference.object,
                    symbol=reference.symbol, message="Invalid required linker symbol"));
            } else if (result.targets[reference.object][reference.symbol].object < 0) {
                let slot = coff_name_slot(objects, ref names, reference);
                result.errors.append(CoffLinkError(status=CoffLinkStatus.UndefinedSymbol, object=reference.object,
                    symbol=reference.symbol, other=names.entries[slot].fallback, message="Required linker symbol is not defined"));
            }
        }
    }

    return result;
}
