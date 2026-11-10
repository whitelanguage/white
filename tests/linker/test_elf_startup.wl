// tests/linker/test_elf_startup.wl
import "file"
import ElfObject from "../../src/linker/elf/model.wl"
import ElfImage from "../../src/linker/elf/image_model.wl"
import ElfShared from "../../src/linker/elf/shared_model.wl"
import read_elf, elf_name_matches from "../../src/linker/elf/reader.wl"
import read_elf_shared from "../../src/linker/elf/shared.wl"
import write_dynamic_elf from "../../src/linker/elf/dynamic_writer.wl"
import elf_linux_start, elf_start_needs_handle from "../../src/linker/elf/startup.wl"
import elf_select_groups from "../../src/linker/elf/groups.wl"
import elf64_object from "../../src/compiler/machine/elf.wl"


func startup_read(path: String) -> Vector(Byte)? {
    let input = file.open(path)?;
    let text = input.read_all()?;
    input.close();
    let bytes: Vector(Byte) = [];
    for (let i = 0; i < text.length(); i++) { bytes.append(text[i]); }

    return bytes;
}

func startup_write(path: String, bytes: Vector(Byte)) -> Void? {
    let output = file.create(path)?;
    output.write_bytes(bytes)?;
    catch(err) { output.close(); throw err; }

    output.close_checked()?;
}

func main(argc: Int, ptr argv: String) -> Int {
    let bytes = elf64_object(elf_linux_start())?;
    catch(err) { return 1; }

    let decoded = read_elf(bytes);
    if (decoded.object is null) { return 1; }

    let start: ElfObject = decoded.object;
    let handle = false;

    for (let s = 0; s < start.symbols.length(); s++) {
        let symbol = start.symbols[s];
        if (elf_name_matches(start, symbol.name, "__dso_handle")) {
            if (symbol.binding != 1 || symbol.visibility != 2 || symbol.section <= 0) { return 1; }

            let data = start.sections[symbol.section];
            if (data.size != 8UL || data.alignment != 8UL || data.flags != 3UL) { return 1; }

            for (let b = 0; b < 8; b++) { if (start.bytes[data.data.offset + b] != Byte(0)) { return 1; } }

            handle = true;
        }
    }

    if (!handle || elf_start_needs_handle([start], elf_select_groups([start]))) { return 1; }

    let text = start.sections[1];
    if (start.machine != 62U || text.size != 51UL || text.flags != 6UL || text.relocs.length() != 2) { return 1; }

    let main_fix = text.relocs[0];
    let libc_fix = text.relocs[1];

    if (main_fix.offset != 39UL || main_fix.kind != 2U || main_fix.addend != -4L ||
        libc_fix.offset != 45UL || libc_fix.kind != 9U || libc_fix.addend != -4L ||
        !elf_name_matches(start, start.symbols[main_fix.symbol].name, "main") ||
        !elf_name_matches(start, start.symbols[libc_fix.symbol].name, "__libc_start_main@GLIBC_2.34")) { return 1; }

    if (argc == 3 && argv[2] == "--entry-only") {
        let bare = elf64_object(elf_linux_start(false))?;
        catch(err) { return 1; }
        startup_write(argv[1], bare)?;
        catch(err) { return 1; }
    } else if (argc == 2) {
        startup_write(argv[1], bytes)?;
        catch(err) { return 1; }
    } else if (argc > 2) {
        if (argc < 4) { return 1; }
        let inputs: Vector(ElfObject) = [];
        let libraries: Vector(ElfShared) = [];
        let shared = false;
        for (let a = 3; a < argc; a++) {
            if (argv[a] == "--shared") { shared = true; continue; }
            let input = startup_read(argv[a])?;
            catch(err) { return 1; }
            if shared {
                let read = read_elf_shared(input);
                if (read.library is null) { print("LinkError:", read.message); return 1; }
                libraries.append(read.library);
            } else {
                let read = read_elf(input);
                if (read.object is null) { print("LinkError:", read.message); return 1; }
                inputs.append(read.object);
            }
        }
        let selection = elf_select_groups(inputs);
        if (selection.message.length() != 0) { print("LinkError:", selection.message); return 1; }
        if (!elf_start_needs_handle(inputs, selection)) {
            let replacement = elf64_object(elf_linux_start(false))?;
            catch(err) { return 1; }
            let read = read_elf(replacement);
            if (read.object is null) { return 1; }
            start = read.object;
        }
        let objects: Vector(ElfObject) = [start];
        for (let i = 0; i < inputs.length(); i++) { objects.append(inputs[i]); }
        let result = write_dynamic_elf(objects, libraries, argv[2]);
        if (result.image is null) { print("LinkError:", result.message); return 1; }
        let image: ElfImage = result.image;
        startup_write(argv[1], image.bytes)?;
        catch(err) { return 1; }
    }

    print("PASS: Linux x64 startup");
    return 0;
}
