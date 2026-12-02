// tests/linker/test_elf_ordered.wl
import "file"
import discover_elf_inputs from "../../src/linker/elf/inputs.wl"
import ElfInput, ElfInputKind from "../../src/linker/elf/input_model.wl"
import resolve_ordered_elf from "../../src/linker/elf/ordered.wl"
import read_elf from "../../src/linker/elf/reader.wl"
import write_dynamic_elf from "../../src/linker/elf/dynamic_writer.wl"
import * from "../../src/compiler/machine/object.wl"
import elf64_object from "../../src/compiler/machine/elf.wl"


func ordered_unit() -> Bool {
    let bytes = elf64_object(MachineObject(62U, [MachineSection(".text", [Byte(195)], 16, true, false)],
        [MachineSymbol("_start", ".text", 0U, true, false)], []))?;
    catch(err) { return false; }

    let decoded = read_elf(bytes);
    if (decoded.object is null) { return false; }

    let object = decoded.object;
    let ordinary = ElfInput(ElfInputKind.Object, "memory.o", object=object);
    let result = resolve_ordered_elf([ordinary]);
    if (result.message.length() != 0 || result.objects.length() != 1 || result.object_inputs[0] != 0) { return false; }

    let shared = resolve_ordered_elf([ordinary], "");
    if (shared.message.length() != 0 || shared.objects.length() != 1 || shared.object_inputs[0] != 0 ||
        resolve_ordered_elf([], "").message.length() != 0) { return false; }

    let begin = ElfInput(ElfInputKind.GroupBegin, "memory.ld");
    let end = ElfInput(ElfInputKind.GroupEnd, "memory.ld");
    if (resolve_ordered_elf([begin, ordinary, end]).message.length() != 0 ||
        resolve_ordered_elf([end]).message != "Unmatched ELF input group end" ||
        resolve_ordered_elf([begin]).message != "Unclosed ELF input group" ||
        resolve_ordered_elf([]).message != "Undefined ELF entry symbol" ||
        resolve_ordered_elf([ordinary, ordinary]).message != "ELF symbol is defined more than once") { return false; }

    return true;
}

func main(argc: Int, ptr argv: String) -> Int {
    if (argc == 1) {
        if (!ordered_unit()) { print("FAIL: ordered ELF unit"); return 1; }
    } else {
        let requests: Vector(String) = [];
        let paths: Vector(String) = [];
        let root = "";
        let entry = "_start";
        let output = "";
        let interpreter = "/lib64/ld-linux-x86-64.so.2";
        let machine = 62U;
        for (let a = 1; a < argc; a++) {
            if (argv[a] == "--aarch64") { machine = 183U; }
            else if (argv[a] == "-L" || argv[a] == "--sysroot" || argv[a] == "--entry" || argv[a] == "-o" || argv[a] == "--interpreter") {
                if (a + 1 == argc) { return 2; }
                let option = argv[a];
                a++;
                if (option == "-L") { paths.append(argv[a]); }
                else if (option == "--sysroot") { root = argv[a]; }
                else if (option == "--entry") { entry = argv[a]; }
                else if (option == "-o") { output = argv[a]; }
                else { interpreter = argv[a]; }
            } else { requests.append(argv[a]); }
        }
        let discovered = discover_elf_inputs(requests, paths, root, machine);
        if (discovered.message.length() != 0) { print("LinkError:", discovered.message); return 1; }
        let result = resolve_ordered_elf(discovered.items, entry, machine);
        if (result.message.length() != 0) { print("LinkError:", result.message); return 1; }
        for (let obj = 0; obj < result.objects.length(); obj++) {
            print("OBJECT:", result.object_inputs[obj], result.object_members[obj], discovered.items[result.object_inputs[obj]].path);
        }
        for (let lib = 0; lib < result.libraries.length(); lib++) {
            print("LIBRARY:", result.library_inputs[lib], discovered.items[result.library_inputs[lib]].path);
        }
        print("IMPORTS:", result.imports.imports.length());
        for (let binding = 0; binding < result.imports.imports.length(); binding++) {
            let provider = result.imports.imports[binding];
            print("IMPORT-LIBRARY:", result.library_inputs[provider.library]);
        }
        if (output.length() != 0) {
            let image = write_dynamic_elf(result.objects, result.libraries, interpreter, entry);
            if (image.image is null) { print("LinkError:", image.message); return 1; }
            let emitted = image.image;
            let handle = file.create(output)?;
            catch(err) { return 1; }
            handle.write_bytes(emitted.bytes)?;
            catch(err) { handle.close(); return 1; }
            handle.close_checked()?;
            catch(err) { return 1; }
        }
    }

    print("PASS: ordered ELF resolution");
    return 0;
}
