// tests/linker/test_elf_file.wl
import "file"
import * from "../../src/linker/elf/model.wl"
import * from "../../src/linker/elf/reader.wl"
import * from "../../src/compiler/machine/object.wl"
import elf64_object from "../../src/compiler/machine/elf.wl"


func main(argc: Int, ptr argv: String) -> Int {
    let bytes: Vector(Byte) = [];
    if (argc == 1) {
        bytes = elf64_object(MachineObject(62U, [], [], []))?;
        catch(err) { return 1; }
    } else {
        let input = file.open(argv[1])?;
        catch(err) { print("FAIL: open ELF fixture"); return 1; }
        let raw = input.read_all()?;
        catch(err) { input.close(); return 1; }
        input.close();
        for (let b = 0; b < raw.length(); b++) { bytes.append(raw[b]); }
    }

    let result = read_elf(bytes);
    if (result.object is null) {
        print("ELF-ERROR:", Int(result.status), result.offset, result.message);
        return 1;
    }

    let object: ElfObject = result.object;
    let relocs = 0;
    for (let s = 0; s < object.sections.length(); s++) { relocs += object.sections[s].relocs.length(); }

    print("ELF:", object.machine, object.sections.length(), object.symbols.length(), relocs);
    print("PASS: ELF file reader");

    return 0;
}
