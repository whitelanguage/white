// src/linker/elf/extract.wl
import * from "model.wl"
import * from "image_model.wl"
import * from "archive_model.wl"
import read_elf from "reader.wl"
import elf_select_object from "groups.wl"
import elf_name_hash, elf_symbol_slot, elf_register_object, elf_same_name from "symbols.wl"


struct ElfArchiveProvider(library: Int, symbol: Int, next: Int = -1, member_next: Int = -1)
struct ElfProviders(buckets: Dict(UInt64, Int) = Dict(), entries: Vector(ElfArchiveProvider) = [])

func elf_archive_providers(archives: Vector(ElfArchive)) -> ElfProviders {
// extract archive members needed by initial object inputs
    let providers = ElfProviders();
    for (let lib = archives.length() - 1; lib >= 0; lib--) {
        let members: Vector(Int) = [];
        for (let m = 0; m < archives[lib].members.length(); m++) {
            members.append(-1);
        }

        for (let s = 0; s < archives[lib].symbols.length(); s++) {
            let member = archives[lib].symbols[s].member;
            let id = providers.entries.length();
            providers.entries.append(ElfArchiveProvider(lib, s, member_next=members[member]));
            members[member] = id;
        }

        // archive directory order need not match file offset order; pre-index once
        // to avoid sorting names or rescanning libraries per dependency.
        for (let member = members.length() - 1; member >= 0; member--) {
            let current = members[member];
            while (current >= 0) {
                let item = providers.entries[current];
                let hash = elf_name_hash(archives[lib].bytes, archives[lib].symbols[item.symbol].name);
                let previous = providers.buckets.lookup(hash);
                if (previous is !null) { providers.entries[current].next = previous; }

                providers.buckets.put(hash, current);
                current = item.member_next;
            }
        }
    }

    return providers;
}

func elf_provider_matches(archive: ElfArchive, symbol: Int, objects: Vector(ElfObject), demand: ElfSymbolRef) -> Bool {
    let name = archive.symbols[symbol].name;
    let other = objects[demand.object].symbols[demand.symbol].name;
    if (name.size != other.size) { return false; }

    for (let b = 0; b < name.size; b++) {
        if (archive.bytes[name.offset + b] != objects[demand.object].bytes[other.offset + b]) { return false; }
    }

    return true;
}

func elf_archive_defines(objects: Vector(ElfObject), id: Int, demand: ElfSymbolRef) -> Bool {
// treat symbols in discarded COMDAT groups as valid archive hits
    for (let s = 0; s < objects[id].symbols.length(); s++) {
        let symbol = objects[id].symbols[s];
        if ((symbol.binding == 1 || symbol.binding == 2) && symbol.section != 0 &&
            elf_same_name(objects, ElfSymbolRef(id, s), demand)) { return true; }
    }

    return false;
}

func elf_archive_demands(objects: Vector(ElfObject), id: Int, selection: ElfSelection, work: Vector(ElfSymbolRef)) -> Void {
// keep unresolved weak symbols at 0 instead of pulling archive members
    for (let s = 0; s < objects[id].symbols.length(); s++) {
        let symbol = objects[id].symbols[s];
        if (symbol.binding != 1 || !selection.kept[id][symbol.table]) { continue; }
        if (symbol.section == 0 || (symbol.section > 0 && !selection.kept[id][symbol.section])) {
            work.append(ElfSymbolRef(id, s));
        }
    }
}

func extract_elf_archives(inputs: Vector(ElfObject), archives: Vector(ElfArchive), entry: String = "_start", machine: UInt32 = 62U) -> ElfExtraction {
// extract archive members lazily in a worklist until no new objects are pulled
    let objects: Vector(ElfObject) = [];
    let selection = ElfSelection();
    let signatures = ElfNameIndex();
    let names = ElfNameIndex();
    let work: Vector(ElfSymbolRef) = [];

    for (let o = 0; o < inputs.length(); o++) {
        if (inputs[o].machine != machine) { return ElfExtraction(message="ELF archive inputs have different target machines"); }

        objects.append(inputs[o]);
        let message = elf_select_object(objects, o, ref selection, ref signatures);
        if (message.length() == 0) { message = elf_register_object(objects, selection, o, ref names); }
        if (message.length() != 0) { return ElfExtraction(message=message); }

        elf_archive_demands(objects, o, selection, work);
    }

    // seed the worklist with the entry symbol before scanning relocations.
    let root = objects.length();
    let query = ElfObject();

    for (let b = 0; b < entry.length(); b++) {
        query.bytes.append(entry[b]);
    }

    query.symbols.append(ElfSymbol(ElfSpan(0, entry.length()), 0UL, 0UL, 0, 1, 0, 0, 0, 0, 0));
    objects.append(query);
    selection.kept.append([]);
    work.append(ElfSymbolRef(root, 0));
    let providers = elf_archive_providers(archives);
    let loaded: Vector(Vector(Int)) = [];

    for (let lib = 0; lib < archives.length(); lib++) {
        let members: Vector(Int) = [];
        for (let m = 0; m < archives[lib].members.length(); m++) {
            members.append(-1);
        }

        loaded.append(members);
    }

    let queried: Dict(Int, Bool) = Dict();
    let cursor = 0;
    while (cursor < work.length()) {
        let demand = work[cursor];
        cursor++;
        let slot = elf_symbol_slot(objects, ref names, demand);
        if (names.entries[slot].definition.object >= 0 || queried.contains_key(slot)) { continue; }
        queried.put(slot, true);
        let hash = elf_name_hash(objects[demand.object].bytes, objects[demand.object].symbols[demand.symbol].name);
        let head = providers.buckets.lookup(hash);
        if (head is null) { continue; }
        let current: Int = head;
        while (current >= 0 && names.entries[slot].definition.object < 0) {
            let provider = providers.entries[current];
            current = provider.next;
            let archive = archives[provider.library];
            if (!elf_provider_matches(archive, provider.symbol, objects, demand)) { continue; }
            let member = archive.symbols[provider.symbol].member;
            let id = loaded[provider.library][member];
            let span = archive.members[member].data;

            if (id < 0) {
                let bytes: Vector(Byte) = [];
                for (let copy = 0; copy < span.size; copy++) {
                    bytes.append(archive.bytes[span.offset + copy]);
                }

                let decoded = read_elf(bytes);
                if (decoded.object is null) {
                    return ElfExtraction(library=provider.library, offset=span.offset + decoded.offset,
                        message="Selected ELF archive member: " + decoded.message);
                }

                let object: ElfObject = decoded.object;
                if (object.machine != machine) {
                    return ElfExtraction(library=provider.library, offset=span.offset,
                        message="Selected ELF archive member has a different target machine");
                }

                id = objects.length();
                objects.append(object);
                loaded[provider.library][member] = id;
                let message = elf_select_object(objects, id, ref selection, ref signatures);
                if (message.length() == 0) { message = elf_register_object(objects, selection, id, ref names); }
                if (message.length() != 0) {
                    return ElfExtraction(library=provider.library, offset=span.offset, message=message);
                }

                elf_archive_demands(objects, id, selection, work);
            }

            if (!elf_archive_defines(objects, id, demand)) {
                return ElfExtraction(library=provider.library, offset=archive.members[member].header,
                    message="ELF archive directory names a symbol its selected member does not define");
            }
        }
    }

    let selected: Vector(ElfObject) = [];
    for (let id = 0; id < objects.length(); id++) {
        if (id != root) { selected.append(objects[id]); }
    }

    return ElfExtraction(objects=selected);
}
