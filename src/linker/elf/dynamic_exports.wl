// src/linker/elf/dynamic_exports.wl
import ElfObject from "model.wl"
import ElfSelection, ElfNameIndex, ElfSymbolRef from "image_model.wl"
import elf_dynamic_visibility from "dynamic_visibility.wl"


struct ElfDynamicExports(items: Vector(ElfSymbolRef) = [], access: Vector(Int) = [], message: String = "")

func elf_dynamic_exports(objects: Vector(ElfObject), selection: ElfSelection, names: ElfNameIndex, movable: Bool) -> ElfDynamicExports {
// collect visible defined globals in deterministic .dynsym export order
    let result = ElfDynamicExports();
    let visibility = elf_dynamic_visibility(objects, selection, names);
    for (let e = 0; e < names.entries.length(); e++) {
        let target = names.entries[e].definition;
        if (target.object < 0) { continue; }
        let symbol = objects[target.object].symbols[target.symbol];
        let merged = visibility.lookup(e);
        if (merged is null) { continue; }
        let access: Int = merged;
        if (access == 1 || access == 2) { continue; }
        if (symbol.section > 0 && (objects[target.object].sections[symbol.section].flags & 2UL) == 0UL) { continue; }

        for (let b = 0; b < symbol.name.size; b++) {
            if (objects[target.object].bytes[symbol.name.offset + b] == Byte(64)) {
                if movable { return ElfDynamicExports(message="Versioned shared ELF exports are not supported yet"); }
                return ElfDynamicExports(message="Versioned executable ELF exports are not supported yet");
            }
        }

        if (symbol.kind != 0 && symbol.kind != 1 && symbol.kind != 2 && symbol.kind != 5) {
            if movable { return ElfDynamicExports(message="Unsupported shared ELF export type"); }
            return ElfDynamicExports(message="Unsupported executable ELF export type");
        }

        result.items.append(target);
        result.access.append(access);
    }

    return result;
}
