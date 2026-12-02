// tests/linker/test_elf_startup.wl
import "file"
import ElfObject from "../../src/linker/elf/model.wl"
import ElfImage from "../../src/linker/elf/image_model.wl"
import ElfShared from "../../src/linker/elf/shared_model.wl"
import read_elf, elf_name_matches, elf_read_u32 from "../../src/linker/elf/reader.wl"
import read_elf_shared from "../../src/linker/elf/shared.wl"
import write_dynamic_elf from "../../src/linker/elf/dynamic_writer.wl"
import elf_linux_start, elf_start_needs_handle from "../../src/linker/elf/startup.wl"
import elf_a64_linux_start from "../../src/linker/elf/aarch64_startup.wl"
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

func startup_bytes(machine: UInt32, with_handle: Bool = true) -> Vector(Byte)? {
    if (machine == 183U) {
        return elf64_object(elf_a64_linux_start(with_handle)?)?;
    }

    return elf64_object(elf_linux_start(with_handle)?)?;
}

func main(argc: Int, ptr argv: String) -> Int {
    let machine = 62U;
    let first = 1;
    if (argc > 1 && argv[1] == "--aarch64") {
        machine = 183U;
        first++;
    }

    let count = argc - first;
    let bytes = startup_bytes(machine)?;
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
    if (start.machine != machine || text.flags != 6UL) { return 1; }
    if (machine == 183U) {
        let words: Vector(UInt32) = [
            0xD280001DU, 0xD280001EU, 0xAA0003E5U, 0xF94003E1U,
            0x910023E2U, 0x910003E6U, 0xD2800003U, 0xD2800004U,
            0x90000000U, 0x91000000U, 0x90000010U, 0xF9400210U,
            0xD63F0200U, 0xD4200000U
        ];
        if (text.size != UInt64(words.length() * 4) || text.relocs.length() != 4) { return 1; }
        for (let word = 0; word < words.length(); word++) {
            if (elf_read_u32(start.bytes, text.data.offset + word * 4) != words[word]) { return 1; }
        }
        let kinds: Vector(UInt32) = [275U, 277U, 311U, 312U];
        for (let r = 0; r < 4; r++) {
            let reloc = text.relocs[r];
            let name = "main";
            if (r >= 2) { name = "__libc_start_main@GLIBC_2.34"; }
            if (reloc.offset != UInt64(32 + r * 4) || reloc.kind != kinds[r] || reloc.addend != 0L ||
                !elf_name_matches(start, start.symbols[reloc.symbol].name, name)) { return 1; }
        }
    } else {
        if (text.size != 51UL || text.relocs.length() != 2) { return 1; }
        let main_fix = text.relocs[0];
        let libc_fix = text.relocs[1];
        if (main_fix.offset != 39UL || main_fix.kind != 2U || main_fix.addend != -4L ||
            libc_fix.offset != 45UL || libc_fix.kind != 9U || libc_fix.addend != -4L ||
            !elf_name_matches(start, start.symbols[main_fix.symbol].name, "main") ||
            !elf_name_matches(start, start.symbols[libc_fix.symbol].name, "__libc_start_main@GLIBC_2.34")) { return 1; }
    }

    if (count == 2 && argv[first + 1] == "--entry-only") {
        let bare = startup_bytes(machine, false)?;
        catch(err) { return 1; }
        let read_bare = read_elf(bare);
        if (read_bare.object is null) { return 1; }
        let bare_object: ElfObject = read_bare.object;
        if (bare_object.sections.length() != start.sections.length() - 1 ||
            !elf_start_needs_handle([bare_object], elf_select_groups([bare_object]))) { return 1; }
        startup_write(argv[first], bare)?;
        catch(err) { return 1; }
    } else if (count == 1) {
        startup_write(argv[first], bytes)?;
        catch(err) { return 1; }
    } else if (count > 1) {
        if (count < 3) { return 1; }
        let inputs: Vector(ElfObject) = [];
        let libraries: Vector(ElfShared) = [];
        let shared = false;
        for (let a = first + 2; a < argc; a++) {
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
            let replacement = startup_bytes(machine, false)?;
            catch(err) { return 1; }
            let read = read_elf(replacement);
            if (read.object is null) { return 1; }
            start = read.object;
        }
        let objects: Vector(ElfObject) = [start];
        for (let i = 0; i < inputs.length(); i++) { objects.append(inputs[i]); }
        let result = write_dynamic_elf(objects, libraries, argv[first + 1], machine=machine);
        if (result.image is null) { print("LinkError:", result.message); return 1; }
        let image: ElfImage = result.image;
        startup_write(argv[first], image.bytes)?;
        catch(err) { return 1; }
    }

    print("PASS: Linux startup, ELF machine ", machine);
    return 0;
}
