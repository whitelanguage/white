// src/linker/elf/order_archives.wl
import * from "model.wl"
import * from "archive_model.wl"
import * from "order_model.wl"
import elf_order_source, elf_order_pending, elf_order_object from "order_symbols.wl"
import elf_link_slot, elf_object_link_name from "export_names.wl"
import read_elf from "reader.wl"


func elf_order_archive(ref state: ElfOrderState, archive: ElfArchive) -> Int {
// index ELF archive symbols sorted by physical member order
    let source = elf_order_source(ref state, archive.bytes);
    let indexed = ElfArchiveIndex(archive, source);
    let heads: Vector(Int) = [];
    let next: Vector(Int) = [];

    for (let m = 0; m < archive.members.length(); m++) {
        heads.append(-1);
        indexed.loaded.append(-1);
        indexed.decoded.append(null);
    }

    for (let s = 0; s < archive.symbols.length(); s++) {
        let member = archive.symbols[s].member;
        next.append(heads[member]);
        heads[member] = s;
    }

    for (let member = 0; member < heads.length(); member++) {
        let symbol = heads[member];
        while (symbol >= 0) {
            let default_version = false;
            let name = elf_object_link_name(ref state.index, source, archive.symbols[symbol].name, ref default_version);
            let slot = elf_link_slot(ref state.index, name);
            if (slot < 0) {
                state.message = state.index.message;
                return -1;
            }

            let candidates: Vector(Int) = [];
            let found = indexed.providers.lookup(slot);
            if (found is !null) { candidates = found; }
            candidates.append(symbol);
            indexed.providers.put(slot, candidates);
            if default_version {
                name.version = ElfSpan();
                let plain = elf_link_slot(ref state.index, name);
                if (plain < 0) {
                    state.message = state.index.message;
                    return -1;
                }

                let aliases: Vector(Int) = [];
                let previous = indexed.providers.lookup(plain);
                if (previous is !null) { aliases = previous; }
                aliases.append(symbol);
                indexed.providers.put(plain, aliases);
            }

            symbol = next[symbol];
        }
    }

    let id = state.archives.length();
    state.archives.append(indexed);

    return id;
}

func elf_order_member_symbol(archive: ElfArchive, directory: Int, object: ElfObject) -> Int {
// match against raw archive symbol spelling before version aliasing
    let name = archive.symbols[directory].name;
    for (let s = 0; s < object.symbols.length(); s++) {
        let symbol = object.symbols[s];
        if ((symbol.binding != 1 && symbol.binding != 2) || symbol.section == 0 || symbol.name.size != name.size) { continue; }
        let same = true;

        for (let b = 0; b < name.size; b++) {
            if (archive.bytes[name.offset + b] != object.bytes[symbol.name.offset + b]) {
                same = false;
                break;
            }
        }

        if same { return s; }
    }

    return -1;
}

func elf_order_extract(ref state: ElfOrderState, id: Int, input: Int) -> Void {
// scan an archive once against pending demands (re-entered only inside GROUP)
    let indexed = state.archives[id];
    let archive = indexed.archive;
    let cursor = 0;
    while (cursor < state.work.length()) {
        let slot = state.work[cursor];
        cursor++;
        if (!elf_order_pending(state, slot, true)) { continue; }
        let found = indexed.providers.lookup(slot);
        if (found is null) { continue; }
        let candidates: Vector(Int) = found;
        for (let c = 0; c < candidates.length(); c++) {
            if (!elf_order_pending(state, slot, true)) { break; }

            let directory = candidates[c];
            let member = archive.symbols[directory].member;
            let span = archive.members[member].data;
            let cached = indexed.decoded[member];
            if (cached is null) {
                let bytes: Vector(Byte) = [];
                for (let b = 0; b < span.size; b++) {
                    bytes.append(archive.bytes[span.offset + b]);
                }

                let decoded = read_elf(bytes);
                if (decoded.object is null) {
                    state.message = "Selected ELF archive member: " + decoded.message;
                    return;
                }

                let object: ElfObject = decoded.object;
                if (object.machine != state.machine) {
                    state.message = "Selected ELF archive member has a different target machine";
                    return;
                }

                indexed.decoded[member] = object;
                cached = object;
            }

            if (cached is null) {
                state.message = "Missing decoded ELF archive member";
                return;
            }

            let object: ElfObject = cached;
            let symbol = elf_order_member_symbol(archive, directory, object);
            if (symbol < 0) {
                state.message = "ELF archive directory names a symbol its selected member does not define";
                return;
            }

            let winner = state.index.entries[slot].definition;
            if (winner.object >= 0 && state.objects[winner.object].symbols[winner.symbol].section == -2 &&
                (object.symbols[symbol].binding != 1 || object.symbols[symbol].section == -2)) { continue; }

            if (indexed.loaded[member] < 0) {
                indexed.loaded[member] = state.objects.length();
                elf_order_object(ref state, object, input, member);
                if (state.message.length() != 0) { return; }
            }
        }
    }
}
