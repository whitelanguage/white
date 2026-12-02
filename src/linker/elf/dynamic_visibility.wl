// src/linker/elf/dynamic_visibility.wl
import ElfObject from "model.wl"
import ElfSelection, ElfNameIndex, ElfSymbolRef from "image_model.wl"
import elf_symbol_slot from "symbols.wl"


func elf_dynamic_visibility(objects: Vector(ElfObject), selection: ElfSelection, names: ElfNameIndex) -> Dict(Int, Int) {
// merge symbol visibility across objects (hidden overrides default)
    let visibility: Dict(Int, Int) = Dict();
    for (let o = 0; o < objects.length(); o++) {
        for (let s = 0; s < objects[o].symbols.length(); s++) {
            let symbol = objects[o].symbols[s];
            if (symbol.binding == 0 || !selection.kept[o][symbol.table]) { continue; }
            let slot = elf_symbol_slot(objects, ref names, ElfSymbolRef(o, s));
            let old = visibility.lookup(slot);
            let merged = symbol.visibility;

            if (old is !null) {
                if (old == 1 || merged == 1) { merged = 1; }
                else if (old == 2 || merged == 2) { merged = 2; }
                else if (old == 3) { merged = 3; }
            }

            visibility.put(slot, merged);
        }
    }

    return visibility;
}
