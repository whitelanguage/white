// tests/linker/test_elf_lifecycle.wl
import * from "../../src/linker/elf/model.wl"
import ElfSelection from "../../src/linker/elf/image_model.wl"
import elf_lifecycle from "../../src/linker/elf/lifecycle.wl"


func add_array(ref object: ElfObject, name: String, kind: UInt32, count: Int = 1) -> Void {
    let span = ElfSpan(object.bytes.length(), name.length());
    for (let b = 0; b < name.length(); b++) { object.bytes.append(name[b]); }

    object.bytes.append(Byte(0));
    let data = ElfSpan(object.bytes.length(), count * 8);

    for (let zero = 0; zero < count * 8; zero++) { object.bytes.append(Byte(0)); }

    object.sections.append(ElfSection(span, kind, 3UL, UInt64(count * 8), 8UL, data, 0U, 0U, 8UL, 0));
}

func selected(object: ElfObject) -> ElfSelection {
    let flags: Vector(Bool) = [];
    for (let s = 0; s < object.sections.length(); s++) { flags.append(true); }

    return ElfSelection(kept=[flags]);
}

func main() -> Int {
    let object = ElfObject(machine=62U);
    add_array(ref object, ".init_array", 14U);
    add_array(ref object, ".init_array.200", 14U, 2);
    add_array(ref object, ".fini_array.200", 15U);
    add_array(ref object, ".init_array.100", 14U);
    add_array(ref object, ".preinit_array", 16U);
    add_array(ref object, ".init_array.200", 14U);
    add_array(ref object, ".fini_array", 15U);
    add_array(ref object, ".init_array.100", 14U, 0);
    let selection = selected(object);
    let result = elf_lifecycle([object], selection);
    if (result.message.length() != 0 || result.parts.length() != 7 ||
        result.sizes[0] != 8 || result.sizes[1] != 40 || result.sizes[2] != 16) { return 1; }

    let sections = [4, 3, 1, 5, 0, 2, 6];

    let offsets = [0, 0, 8, 24, 32, 0, 8];
    for (let p = 0; p < sections.length(); p++) {
        if (result.parts[p].section != sections[p] || result.parts[p].offset != offsets[p]) { return 2; }
    }

    // discarded COMDAT members must not contribute, even when their metadata is invalid.
    object.sections[1].flags = 6UL;
    if (elf_lifecycle([object], selection).message != "Invalid ELF initializer array storage") { return 3; }

    selection.kept[0][1] = false;
    if (elf_lifecycle([object], selection).parts.length() != 6) { return 4; }

    object.sections[1].flags = 3UL;
    selection.kept[0][1] = true;
    object.sections[1].alignment = 16UL;
    if (elf_lifecycle([object], selection).message.length() == 0) { return 5; }

    object.sections[1].alignment = 8UL;
    object.sections[1].entsize = 4UL;
    if (elf_lifecycle([object], selection).message.length() == 0) { return 6; }

    object.sections[1].entsize = 0UL;

    if (elf_lifecycle([object], selection).message.length() != 0) { return 13; }

    object.sections[1].size = 7UL;
    if (elf_lifecycle([object], selection).message.length() == 0) { return 7; }

    object.sections[1].size = 16UL;
    object.sections[1].relocs.append(ElfReloc(0UL, 0, 2U, 0L, 0));
    if (elf_lifecycle([object], selection).message != "ELF initializer array requires aligned 64-bit pointer relocations") { return 8; }

    object.sections[1].relocs[0].kind = 1U;
    object.sections[1].relocs[0].offset = 1UL;
    if (elf_lifecycle([object], selection).message.length() == 0) { return 9; }

    object.sections[1].relocs[0].offset = 0UL;
    if (elf_lifecycle([object], selection).message.length() != 0) { return 10; }

    let bad = ElfObject(machine=62U);
    add_array(ref bad, ".init_array.65536", 14U);
    if (elf_lifecycle([bad], selected(bad)).message != "Invalid ELF initializer array priority") { return 11; }

    let legacy = ElfObject(machine=62U);

    add_array(ref legacy, ".ctors", 1U);
    if (elf_lifecycle([legacy], selected(legacy)).message != "Legacy ELF initializer sections are not supported yet") { return 12; }

    print("PASS: ELF initializer array ordering and validation");

    return 0;
}
