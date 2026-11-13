// src/linker/elf/got.wl
import * from "model.wl"
import * from "image_model.wl"
import elf_symbol_slot, elf_common_key from "symbols.wl"


func elf_got_reloc(kind: UInt32, machine: UInt32 = 62U) -> Bool {
    if (machine == 183U) { return kind == 311U || kind == 312U; }
    if (machine != 62U) { return false; }

    return kind == 9U || kind == 41U || kind == 42U;
}

func elf_got_key(objects: Vector(ElfObject), ref names: ElfNameIndex, symbol: ElfSymbolRef) -> UInt64 {
// build a canonical key identifying a global or object-local GOT target
    let target = symbol;
    if (objects[symbol.object].symbols[symbol.symbol].binding != 0) {
        let slot = elf_symbol_slot(objects, ref names, symbol);
        target = names.entries[slot].definition;
        if (target.object < 0) { target = names.entries[slot].name; }
    }

    return elf_common_key(target);
}

func elf_collect_got(objects: Vector(ElfObject), selection: ElfSelection, ref names: ElfNameIndex, machine: UInt32 = 62U) -> ElfGot {
// collect GOT slots only from live retained relocations
    let got = ElfGot();
    for (let o = 0; o < objects.length(); o++) {
        for (let s = 0; s < objects[o].sections.length(); s++) {
            let section = objects[o].sections[s];
            if (!selection.kept[o][s] || (section.flags & 2UL) == 0UL) { continue; }
            for (let r = 0; r < section.relocs.length(); r++) {
                let reloc = section.relocs[r];
                if (!elf_got_reloc(reloc.kind, machine) || (reloc.source >= 0 && !selection.kept[o][reloc.source])) { continue; }
                if (machine == 183U && reloc.addend != 0L) {
                    return ElfGot(message="AArch64 GOT relocation requires a zero addend");
                }

                let symbol = objects[o].symbols[reloc.symbol];
                if (!selection.kept[o][symbol.table]) {
                    return ElfGot(message="ELF relocation references a discarded symbol table");
                }

                let source = ElfSymbolRef(o, reloc.symbol);
                if (symbol.binding != 0 && symbol.binding != 2) {
                    let slot = elf_symbol_slot(objects, ref names, source);
                    if (names.entries[slot].definition.object < 0) { return ElfGot(message="Undefined ELF symbol"); }
                }

                let key = elf_got_key(objects, ref names, source);
                if (!got.index.contains_key(key)) {
                    got.index.put(key, got.slots.length());
                    got.slots.append(source);
                }
            }
        }
    }

    return got;
}
