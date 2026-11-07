// src/linker/elf/groups.wl
import * from "model.wl"
import * from "image_model.wl"
import elf_read_u32 from "reader.wl"
import elf_symbol_slot from "symbols.wl"


func elf_select_groups(objects: Vector(ElfObject)) -> ElfSelection {
// select COMDAT SHT_GROUP sections without mutating input ElfObjects
    let selection = ElfSelection();
    let signatures = ElfNameIndex();
    for (let o = 0; o < objects.length(); o++) {
        let kept: Vector(Bool) = [];
        for (let s = 0; s < objects[o].sections.length(); s++) { kept.append(true); }

        selection.kept.append(kept);

        for (let g = 1; g < objects[o].sections.length(); g++) {
            let group = objects[o].sections[g];
            if (group.kind != 17U || elf_read_u32(objects[o].bytes, group.data.offset) == 0U) { continue; }
            let signature = ElfSymbolRef(o, objects[o].sections[Int(group.link)].symbols + Int(group.info));
            if (objects[o].symbols[signature.symbol].name.size == 0) {
                return ElfSelection(message="ELF COMDAT signature has no name");
            }

            let slot = elf_symbol_slot(objects, ref signatures, signature);
            if (signatures.entries[slot].definition.object < 0) {
                signatures.entries[slot].definition = signature;
                continue;
            }

            selection.kept[o][g] = false;
            for (let m = 1; m < Int(group.size / 4UL); m++) {
                selection.kept[o][Int(elf_read_u32(objects[o].bytes, group.data.offset + m * 4))] = false;
            }
        }
    }

    // reject discarded reloc sections that target a kept section.
    for (let check = 0; check < objects.length(); check++) {
        for (let sec = 1; sec < objects[check].sections.length(); sec++) {
            let section = objects[check].sections[sec];
            if (section.kind == 4U && !selection.kept[check][sec] && selection.kept[check][Int(section.info)]) {
                return ElfSelection(message="Discarded ELF relocation table has a retained target");
            }
        }
    }

    return selection;
}
