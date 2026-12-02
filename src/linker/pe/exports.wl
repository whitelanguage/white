// src/linker/pe/exports.wl
import PeExport, PeExportBinding, PeLayout, PE_IMAGE_MAX from "model.wl"
import * from "../coff/model.wl"
import * from "../coff/link_model.wl"
import * from "../coff/symbols.wl"
import coff_put_word from "../coff/reloc.wl"
import pe_forwarder_valid from "forwarders.wl"
import LINK_BUFFER_MAX from "../limits.wl"


struct PeExportTable(bytes: Vector(Byte) = [], errors: Vector(CoffLinkError) = [], bindings: Vector(PeExportBinding) = [])

func pe_export_error(message: String) -> PeExportTable {
    return PeExportTable(errors=[CoffLinkError(status=CoffLinkStatus.InvalidLayout, object=-1, message=message)]);
}

func pe_export_text(name: String, ascii: Bool) -> Bool {
    for (let i = 0; i < name.length(); i++) {
        let byte = Int(name[i]);
        if (byte == 0 || (ascii && (byte < 32 || byte > 126))) { return false; }
    }

    return name.length() != 0;
}

func pe_export_before(left: String, right: String) -> Bool {
// compare export names by unsigned ASCII bytes (matches Windows loader bsearch)
    let count = left.length();
    if (right.length() < count) { count = right.length(); }
    for (let i = 0; i < count; i++) {
        if (left[i] != right[i]) { return left[i] < right[i]; }
    }

    return left.length() < right.length();
}

func pe_export_order(requests: Vector(PeExport)) -> Vector(Int) {
// sort export names by index so ordinal-only entries keep original slots
    let order: Vector(Int) = [];
    let i = 0;
    for (; i < requests.length(); i++) {
        order.append(i);
    }

    let count = order.length();
    let ordered = true;
    for (i = 1; i < count; i++) {
        if (pe_export_before(requests[order[i]].name, requests[order[i - 1]].name)) {
            ordered = false;
            break;
        }
    }

    if ordered { return order; }

    let scratch: Vector(Int) = [];
    for (i = 0; i < count; i++) {
        scratch.append(0);
    }

    let run = 1;
    while (run < count) {
        let start = 0;
        while (start < count) {
            let mid = count;
            if (run <= count - start) { mid = start + run; }

            let finish = count;
            if (run <= count - mid) { finish = mid + run; }

            let left = start;
            let right = mid;

            for (let out = start; out < finish; out++) {
                if (right == finish || (left < mid && !pe_export_before(requests[order[right]].name, requests[order[left]].name))) {
                    scratch[out] = order[left];
                    left++;
                } else {
                    scratch[out] = order[right];
                    right++;
                }
            }

            start = finish;
        }

        let swap = order;
        order = scratch;
        scratch = swap;
        if (run > count / 2) { run = count; }
        else { run *= 2; }
    }

    return order;
}

func pe_export_string(ref bytes: Vector(Byte), text: String) -> Int {
    let offset = bytes.length();
    for (let i = 0; i < text.length(); i++) {
        bytes.append(text[i]);
    }

    bytes.append(Byte(0));

    return offset;
}

func pe_export_table(objects: Vector(CoffObject), layout: PeLayout, requests: Vector(PeExport), image_name: String, rva: UInt32, import_object: Int = -1, alternates: Optional(Vector(CoffAlias)) = null) -> PeExportTable {
// build the PE .edata export table using final section RVAs
    if (requests.length() == 0) { return PeExportTable(); }
    if (!pe_export_text(image_name, true) || image_name.length() > 255) {
        return pe_export_error("Export image name must be nonempty ASCII and at most 255 bytes");
    }

    let i = 0;
    for (; i < image_name.length(); i++) {
        if (image_name[i] == Byte(47) || image_name[i] == Byte(92) || image_name[i] == Byte(58)) {
            return pe_export_error("Export image name must not contain a path");
        }
    }

    // ordinal table entries are 16-bit indices biased from ordinal_base.
    if (requests.length() > 65535) { return pe_export_error("Too many PE exports"); }

    let normalized: Vector(PeExport) = [];
    let names: Dict(String, Bool) = Dict();
    let ordinals: Dict(UInt32, Bool) = Dict();
    let name_size = Long(image_name.length()) + 1L;
    let query_size = 0L;
    let named = 0;

    for (i = 0; i < requests.length(); i++) {
        let item = requests[i];
        if (item.symbol.length() == 0) { item.symbol = item.name; }
        if (!pe_export_text(item.symbol, false) || (item.name.length() != 0 && !pe_export_text(item.name, true))) {
            return pe_export_error("Invalid PE export name or symbol");
        }
        if (item.forwarder.length() != 0 && !pe_forwarder_valid(item.forwarder)) {
            return pe_export_error("Invalid PE export forwarder");
        }
        if (item.name.length() == 0 && item.ordinal is null) {
            return pe_export_error("Unnamed exports require an explicit ordinal");
        }
        if (item.name.length() != 0) {
            if (names.contains_key(item.name)) { return pe_export_error("Duplicate PE export name '" + item.name + "'"); }

            names.put(item.name, true);
            named++;
            name_size += Long(item.name.length()) + 1L;
        }

        if (item.ordinal is !null) {
            let ordinal: UInt32 = item.ordinal;
            if (ordinal == 0U || ordinal > 65535U) { return pe_export_error("PE export ordinal must be between 1 and 65535"); }
            if (ordinals.contains_key(ordinal)) { return pe_export_error("Duplicate PE export ordinal"); }

            ordinals.put(ordinal, true);
        }

        normalized.append(item);
        if (item.forwarder.length() == 0) { query_size += Long(item.symbol.length()) + 1L; }
        else { name_size += Long(item.forwarder.length()) + 1L; }
    }

    let order = pe_export_order(normalized);
    let next = 1U;
    let base = 65535U;
    let last = 0U;

    for (i = 0; i < order.length(); i++) {
        let item = normalized[order[i]];
        let supplied = item.ordinal;
        let ordinal = 0U;
        if (supplied is !null) {
            ordinal = supplied;
        } else {
            while (next <= 65535U && ordinals.contains_key(next)) {
                next++;
            }
            if (next > 65535U) { return pe_export_error("No free PE export ordinal"); }
            ordinal = next;
            ordinals.put(next, true);
            next++;
        }

        item.ordinal = ordinal;
        if (ordinal < base) { base = ordinal; }
        if (ordinal > last) { last = ordinal; }

        normalized[order[i]] = item;
    }

    let slots = Int(last - base + 1U);
    let name_table = 40 + slots * 4;
    let ordinal_table = name_table + named * 4;
    let strings = ordinal_table + named * 2;
    if (query_size > Long(LINK_BUFFER_MAX) || Long(strings) + name_size > PE_IMAGE_MAX - Long(rva)) {
        return pe_export_error("PE export table exceeds the image range");
    }

    // resolve exported symbols via the shared COFF name index.
    let inputs: Vector(CoffObject) = [];
    for (i = 0; i < objects.length(); i++) {
        inputs.append(objects[i]);
    }

    let query = CoffObject();
    let query_symbols: Vector(Int) = [];
    for (i = 0; i < normalized.length(); i++) {
        if (normalized[i].forwarder.length() != 0) {
            query_symbols.append(-1);
            continue;
        }

        let offset = query.bytes.length();
        pe_export_string(ref query.bytes, normalized[i].symbol);
        let symbol_id = query.symbols.length();
        query_symbols.append(symbol_id);
        query.symbols.append(CoffSymbol(name=CoffSpan(offset, normalized[i].symbol.length()), value=0U, section=0,
            type=0U, storage=Byte(2), table_index=symbol_id, aux=CoffSpan()));
    }

    let query_id = inputs.length();
    inputs.append(query);
    let index = CoffNameIndex();

    for (let object_id = 0; object_id < objects.length(); object_id++) {
        let object = objects[object_id];
        for (i = 0; i < object.symbols.length(); i++) {
            let symbol = object.symbols[i];
            if (symbol.section > 0 && object.sections[symbol.section - 1].discarded) {
                continue;
            }
            if (symbol.storage == Byte(2) && (symbol.section > 0 || symbol.section == -1)) {
                let slot = coff_name_slot(inputs, ref index, CoffSymbolRef(object_id, i));
                let entry = index.entries[slot];
                entry.definition = CoffSymbolRef(object_id, i);
                index.entries[slot] = entry;
            }
        }
    }

    let aliases = coff_register_aliases(inputs, ref index);
    if (aliases.length() != 0) { return PeExportTable(errors=aliases); }
    if (alternates is !null) {
        let added = coff_register_alternates(inputs, alternates, ref index);
        if (added.length() != 0) { return PeExportTable(errors=added); }
    }

    let bound = coff_bind_aliases(inputs, ref index);
    if (bound.errors.length() != 0) { return PeExportTable(errors=bound.errors); }

    let bytes: Vector(Byte) = [];
    while (bytes.length() < strings) {
        bytes.append(Byte(0));
    }

    let image_offset = pe_export_string(ref bytes, image_name);
    coff_put_word(bytes, 12, 4, UInt64(rva) + UInt64(image_offset));
    coff_put_word(bytes, 16, 4, UInt64(base));
    coff_put_word(bytes, 20, 4, UInt64(slots));
    coff_put_word(bytes, 24, 4, UInt64(named));
    coff_put_word(bytes, 28, 4, UInt64(rva) + 40UL);
    if (named != 0) {
        coff_put_word(bytes, 32, 4, UInt64(rva) + UInt64(name_table));
        coff_put_word(bytes, 36, 4, UInt64(rva) + UInt64(ordinal_table));
    }

    let name_id = 0;
    let bindings: Vector(PeExportBinding) = [];
    for (i = 0; i < order.length(); i++) {
        let request_id = order[i];
        let item = normalized[request_id];
        let address = 0U;
        let is_data = item.data;

        if (item.forwarder.length() != 0) {
            // write forwarder string RVAs directly into the EAT slot.
            let offset = pe_export_string(ref bytes, item.forwarder);
            address = rva + UInt32(offset);
        } else {
            let slot = coff_name_slot(inputs, ref index, CoffSymbolRef(query_id, query_symbols[request_id]));
            let target = index.entries[slot].definition;
            if (target.object < 0) {
                return PeExportTable(errors=[CoffLinkError(status=CoffLinkStatus.UndefinedSymbol, object=-1,
                    message="PE export symbol '" + item.symbol + "' is not defined by an input object")]);
            }
            if (target.object == import_object) { return pe_export_error("PE export must be defined by an input object, not a DLL import"); }
            let symbol = objects[target.object].symbols[target.symbol];
            if (symbol.section <= 0) { return pe_export_error("PE export must point into loadable storage"); }
            let section = objects[target.object].sections[symbol.section - 1];
            let place = layout.placements[target.object][symbol.section - 1];
            if (place.section == 0 || symbol.value >= section.size) { return pe_export_error("PE export must point into loadable storage"); }
            if (item.data && (section.flags & 0x20000000U) != 0U) { return pe_export_error("COFF DATA export must point into data storage"); }
            address = place.rva + symbol.value;
            is_data = (section.flags & 0x20000000U) == 0U;
        }

        let assigned = item.ordinal;
        if (assigned is null) { return pe_export_error("Missing assigned PE export ordinal"); }

        let ordinal: UInt32 = assigned;
        bindings.append(PeExportBinding(item.name, item.symbol, ordinal, UInt32(name_id), is_data));
        let address_slot = Int(ordinal - base);

        coff_put_word(bytes, 40 + address_slot * 4, 4, UInt64(address));
        if (item.name.length() != 0) {
            let name_offset = pe_export_string(ref bytes, item.name);
            coff_put_word(bytes, name_table + name_id * 4, 4, UInt64(rva) + UInt64(name_offset));
            coff_put_word(bytes, ordinal_table + name_id * 2, 2, UInt64(address_slot));
            name_id++;
        }
    }

    return PeExportTable(bytes=bytes, bindings=bindings);
}
