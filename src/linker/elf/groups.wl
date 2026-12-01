// src/linker/elf/groups.wl
import * from "model.wl"
import * from "image_model.wl"
import elf_read_u32 from "reader.wl"
import elf_symbol_slot from "symbols.wl"
import SHT_GROUP, SHT_RELA from "format.wl"


func elf_select_object(objects: Vector(ElfObject), o: Int, ref selection: ElfSelection, ref signatures: ElfNameIndex) -> String {
// select COMDAT SHT_GROUP sections (first-seen signature wins)
    let kept: Vector(Bool) = [];
    for (let s = 0; s < objects[o].sections.length(); s++) {
        kept.append(true);
    }

    selection.kept.append(kept);

    for (let g = 1; g < objects[o].sections.length(); g++) {
        let group = objects[o].sections[g];
        if (group.kind != SHT_GROUP || elf_read_u32(objects[o].bytes, group.data.offset) == 0U) { continue; }
        let signature = ElfSymbolRef(o, objects[o].sections[Int(group.link)].symbols + Int(group.info));
        if (objects[o].symbols[signature.symbol].name.size == 0) {
            return "ELF COMDAT signature has no name";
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

    // reject discarded reloc sections that target a kept section.
    for (let sec = 1; sec < objects[o].sections.length(); sec++) {
        let section = objects[o].sections[sec];
        if (section.kind == SHT_RELA && !selection.kept[o][sec] && selection.kept[o][Int(section.info)]) {
            return "Discarded ELF relocation table has a retained target";
        }
    }

    return "";
}

func elf_select_groups(objects: Vector(ElfObject)) -> ElfSelection {
// record keep/discard flags externally so input ElfObjects stay immutable
    let selection = ElfSelection();
    let signatures = ElfNameIndex();
    for (let o = 0; o < objects.length(); o++) {
        let message = elf_select_object(objects, o, ref selection, ref signatures);
        if (message.length() != 0) { return ElfSelection(message=message); }
    }

    return selection;
}
