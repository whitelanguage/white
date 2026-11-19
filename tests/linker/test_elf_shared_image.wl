// tests/linker/test_elf_shared_image.wl
import "file"
import ElfObject from "../../src/linker/elf/model.wl"
import ElfImage from "../../src/linker/elf/image_model.wl"
import ElfShared from "../../src/linker/elf/shared_model.wl"
import read_elf, elf_read_u16, elf_read_u64, elf_name_matches from "../../src/linker/elf/reader.wl"
import read_elf_shared from "../../src/linker/elf/shared.wl"
import write_shared_elf from "../../src/linker/elf/shared_writer.wl"
import elf_plan_dynamic from "../../src/linker/elf/dynamic_plan.wl"
import MachineObject, MachineSection, MachineSymbol, MachineRelocation from "../../src/compiler/machine/object.wl"
import elf64_object from "../../src/compiler/machine/elf.wl"


func shared_read(path: String) -> Vector(Byte)? {
    let input = file.open(path)?;
    let text = input.read_all()?;
    input.close();
    let bytes: Vector(Byte) = [];
    for (let i = 0; i < text.length(); i++) { bytes.append(text[i]); }

    return bytes;
}

func shared_fixture() -> ElfObject? {
    let bytes = elf64_object(MachineObject(62U, [
        MachineSection(".text", [Byte(184), Byte(42), Byte(0), Byte(0), Byte(0), Byte(195)], 16, true, false),
        MachineSection(".data", [Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0)], 8, false, true)
    ], [MachineSymbol("answer", ".text", 0U, true, false), MachineSymbol("anchor", ".data", 0U, true, true)],
       [MachineRelocation(".data", 0U, 1U, "anchor", 0L)]))?;
    let read = read_elf(bytes);
    if (read.object is null) { throw Error.InvalidArgument; }

    return read.object;
}

func main(argc: Int, ptr argv: String) -> Int {
    let objects: Vector(ElfObject) = [];
    let libraries: Vector(ElfShared) = [];
    let soname = "libanswer.so";
    if (argc == 1) {
        let object = shared_fixture()?;
        catch(err) { return 1; }
        objects.append(object);
        let plan = elf_plan_dynamic(objects, libraries, true);
        if (plan.message.length() != 0 || plan.runtime.length() != 1 || !plan.fixups[0].relative) { return 2; }
    } else {
        if (argc < 4) { return 3; }
        soname = argv[2];
        let library = false;
        for (let a = 3; a < argc; a++) {
            if (argv[a] == "--shared") { library = true; continue; }
            let bytes = shared_read(argv[a])?;
            catch(err) { return 4; }
            if library {
                let read = read_elf_shared(bytes);
                if (read.library is null) { print("LinkError:", read.message); return 5; }
                libraries.append(read.library);
            } else {
                let read = read_elf(bytes);
                if (read.object is null) { print("LinkError:", read.message); return 6; }
                objects.append(read.object);
            }
        }
    }

    let machine = 62U;
    if (objects.length() != 0) { machine = objects[0].machine; }
    let result = write_shared_elf(objects, libraries, soname, machine);
    if (result.image is null) { print("LinkError:", result.message); return 7; }

    let image: ElfImage = result.image;
    if (elf_read_u16(image.bytes, 16) != 3U || elf_read_u16(image.bytes, 18) != machine || elf_read_u64(image.bytes, 24) != 0UL) { return 8; }

    let read = read_elf_shared(image.bytes);
    if (read.library is null) { print("LinkError:", read.message); return 9; }

    let parsed: ElfShared = read.library;
    let name = ElfObject(bytes=parsed.bytes);
    if (!elf_name_matches(name, parsed.soname, soname)) { return 10; }

    let again = write_shared_elf(objects, libraries, soname, machine);
    if (again.image is null) { return 11; }

    let second: ElfImage = again.image;
    if (image.bytes.length() != second.bytes.length()) { return 12; }

    for (let b = 0; b < image.bytes.length(); b++) { if (image.bytes[b] != second.bytes[b]) { return 13; } }

    if (argc == 1) {
        if (write_shared_elf(objects, libraries, "").image is !null ||
            write_shared_elf(objects, libraries, "lib" + Char(0) + ".so").image is !null) { return 14; }
        let preemptible = shared_fixture()?;
        catch(err) { return 20; }
        for (let s = 0; s < preemptible.symbols.length(); s++) {
            if (elf_name_matches(preemptible, preemptible.symbols[s].name, "anchor")) {
                preemptible.symbols[s].visibility = 0;
            }
        }
        let dynamic = elf_plan_dynamic([preemptible], libraries, true);
        if (dynamic.message.length() != 0 || dynamic.runtime.length() != 1 ||
            dynamic.fixups[0].relative || dynamic.fixups[0].symbol <= 0) { return 21; }
        if (write_shared_elf([preemptible], libraries, soname).image is null) { return 22; }
        let object = objects[0];
        object.sections[2].relocs[0].kind = 10U;
        if (elf_plan_dynamic([object], libraries, true).message != "ELF shared output requires position-independent references") { return 15; }
        object.sections[2].relocs[0].kind = 1U;
        object.sections[2].flags = 2UL;
        if (elf_plan_dynamic([object], libraries, true).message !=
            "ELF relative relocation requires writable storage, text relocations are not supported") { return 16; }
    } else {
        let output = file.create(argv[1])?;
        catch(err) { return 17; }
        output.write_bytes(image.bytes)?;
        catch(err) { output.close(); return 18; }
        output.close_checked()?;
        catch(err) { return 19; }
    }

    print("PASS: ELF shared image");
    return 0;
}
