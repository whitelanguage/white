// src/linker/elf/symbols.wl
import * from "model.wl"
import * from "image_model.wl"
import elf_name_matches from "reader.wl"


func elf_same_name(objects: Vector(ElfObject), left: ElfSymbolRef, right: ElfSymbolRef) -> Bool {
    let a = objects[left.object].symbols[left.symbol].name;
    let b = objects[right.object].symbols[right.symbol].name;
    if (a.size != b.size) { return false; }

    for (let i = 0; i < a.size; i++) {
        if (objects[left.object].bytes[a.offset + i] != objects[right.object].bytes[b.offset + i]) { return false; }
    }

    return true;
}

func elf_symbol_slot(objects: Vector(ElfObject), ref names: ElfNameIndex, name: ElfSymbolRef) -> Int {
// 64-bit FNV-1a hash over an ELF symbol name span
    let object = objects[name.object];
    let span = object.symbols[name.symbol].name;
    let hash = 14695981039346656037UL;

    for (let b = 0; b < span.size; b++) {
        hash = (hash ^ UInt64(object.bytes[span.offset + b])) * 1099511628211UL;
    }

    let head = -1;
    let found = names.buckets.lookup(hash);
    if (found is !null) { head = found; }
    let current = head;
    while (current >= 0) {
        if (elf_same_name(objects, names.entries[current].name, name)) { return current; }

        current = names.entries[current].next;
    }

    let index = names.entries.length();
    names.entries.append(ElfNameEntry(name=name, next=head));
    names.buckets.put(hash, index);

    return index;
}

func elf_define_symbols(objects: Vector(ElfObject), ref names: ElfNameIndex) -> String {
// register global ELF definitions (strong beats weak; duplicate strong errors)
    for (let o = 0; o < objects.length(); o++) {
        for (let s = 0; s < objects[o].symbols.length(); s++) {
            let symbol = objects[o].symbols[s];
            if (symbol.section == -2) { return "ELF common symbols are not supported yet"; }
            if (symbol.kind == 6 || symbol.kind == 10 || symbol.binding > 2 || (symbol.other & ~3) != 0) {
                return "Unsupported ELF symbol type, binding or calling convention";
            }
            if (symbol.binding == 0) { continue; }
            if (symbol.name.size == 0) { return "ELF global symbol has no name"; }

            let slot = elf_symbol_slot(objects, ref names, ElfSymbolRef(o, s));

            if (symbol.section == 0) { continue; }
            let previous = names.entries[slot].definition;
            if (previous.object < 0) {
                names.entries[slot].definition = ElfSymbolRef(o, s);
                continue;
            }

            let old = objects[previous.object].symbols[previous.symbol];
            if (symbol.binding == 1 && old.binding == 1) { return "ELF symbol is defined more than once"; }
            if (symbol.binding == 1) { names.entries[slot].definition = ElfSymbolRef(o, s); }
        }
    }

    return "";
}

func elf_entry_symbol(objects: Vector(ElfObject), names: ElfNameIndex, entry: String) -> ElfSymbolRef {
    for (let n = 0; n < names.entries.length(); n++) {
        let name = names.entries[n].name;
        if (elf_name_matches(objects[name.object], objects[name.object].symbols[name.symbol].name, entry)) {
            return names.entries[n].definition;
        }
    }

    return ElfSymbolRef();
}
