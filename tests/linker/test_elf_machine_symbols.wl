// tests/linker/test_elf_machine_symbols.wl
import * from "../../src/compiler/machine/object.wl"
import elf64_object from "../../src/compiler/machine/elf.wl"
import elf_name_matches, read_elf from "../../src/linker/elf/reader.wl"


func main() -> Int {
    let input = MachineObject(62U, [
        MachineSection(".fini_array", [Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0)],
            8, false, true, elf_kind=MachineElfSectionKind.FiniArray),
        MachineSection(".text", [Byte(195)], 1, true, false)
    ], [
        MachineSymbol("entry", ".text", 0U, true, false),
        MachineSymbol("optional", "", 0U, true, false, elf_binding=MachineElfSymbolBinding.Weak, elf_type=MachineElfSymbolType.Func),
        MachineSymbol("cleanup", ".text", 0U, true, true, elf_binding=MachineElfSymbolBinding.Local)
    ], [MachineRelocation(".fini_array", 0U, 1U, "cleanup", 0L)]);
    let bytes = elf64_object(input)?;
    catch(err) { print("could not encode the object: ", err); return 1; }

    let decoded = read_elf(bytes);
    if (decoded.object is null) { print(decoded.message); return 2; }

    let object = decoded.object;

    if (object.symbols.length() != 4 || object.sections.length() < 3) { return 3; }

    let local = object.symbols[1];
    let entry = object.symbols[2];
    let weak = object.symbols[3];

    if (!elf_name_matches(object, local.name, "cleanup") || local.binding != 0 || local.kind != 2 ||
        !elf_name_matches(object, entry.name, "entry") || entry.binding != 1 ||
        !elf_name_matches(object, weak.name, "optional") || weak.binding != 2 || weak.kind != 2 || weak.section != 0 ||
        object.sections[local.table].info != 2U) {
        return 4;
    }

    let fini = object.sections[1];
    if (fini.kind != 15U || fini.relocs.length() != 1 || fini.relocs[0].symbol != 1) {
        return 5;
    }

    print("PASS: ELF writer orders local symbols before relocations");

    return 0;
}
