// tests/linker/test_elf_shared_startup.wl
import "file"
import elf_shared_start from "../../src/linker/elf/shared_startup.wl"
import ElfImage from "../../src/linker/elf/image_model.wl"
import elf_name_matches, elf_read_u32 from "../../src/linker/elf/reader.wl"
import elf_select_groups from "../../src/linker/elf/groups.wl"
import elf_start_needs_handle from "../../src/linker/elf/startup.wl"
import write_shared_elf from "../../src/linker/elf/shared_writer.wl"


func main(argc: Int, ptr argv: String) -> Int {
    let machine = 62U;
    if (argc == 3 && argv[2] == "aarch64") { machine = 183U; }

    let absolute = 1U;
    if (machine == 183U) { absolute = 257U; }

    let read = elf_shared_start(machine);
    if (read.object is null) { print(read.message); return 1; }

    let object = read.object;
    let handle = -1;
    let callback = -1;
    let done = -1;
    let finalize = -1;
    let array = -1;

    for (let s = 0; s < object.symbols.length(); s++) {
        let symbol = object.symbols[s];
        if (elf_name_matches(object, symbol.name, "__dso_handle")) { handle = s; }
        if (elf_name_matches(object, symbol.name, "__wl_dso_fini")) { callback = s; }
        if (elf_name_matches(object, symbol.name, "__wl_dso_done")) { done = s; }
        if (elf_name_matches(object, symbol.name, "__cxa_finalize")) { finalize = s; }
    }

    for (let n = 0; n < object.sections.length(); n++) {
        if (elf_name_matches(object, object.sections[n].name, ".fini_array")) { array = n; }
    }

    if (handle < 0 || callback < 0 || done < 0 || finalize < 0 || array < 0) { return 2; }
    if (object.symbols[handle].binding != 1 || object.symbols[handle].visibility != 2 ||
        object.symbols[callback].binding != 0 || object.symbols[done].binding != 0 ||
        object.symbols[finalize].binding != 2 || object.symbols[finalize].kind != 2) { return 3; }

    let data = object.sections[object.symbols[handle].section];
    if (data.size != 8UL || data.alignment != 8UL || data.relocs.length() != 1 ||
        data.relocs[0].symbol != handle || data.relocs[0].kind != absolute) { return 4; }
    if (object.sections[array].kind != 15U || object.sections[array].relocs.length() != 1 ||
        object.sections[array].relocs[0].symbol != callback) { return 5; }

    let code = object.sections[object.symbols[callback].section];

    // Both conditional jumps land on ret, PC32 fields ending in an immediate
    // use -5 rather than -4, otherwise they would address the next byte.
    if (machine == 183U) {
        if (object.machine != machine || code.size != 56UL || code.relocs.length() != 6 ||
            elf_read_u32(object.bytes, code.data.offset + 12) != 0x35000142U ||
            elf_read_u32(object.bytes, code.data.offset + 32) != 0xB40000B0U ||
            elf_read_u32(object.bytes, code.data.offset + 48) != 0xD61F0200U ||
            elf_read_u32(object.bytes, code.data.offset + 52) != 0xD65F03C0U) { return 6; }
    } else if (code.size != 38UL || object.bytes[code.data.offset + 37] != Byte(195) ||
        9 + Int(object.bytes[code.data.offset + 8]) != 37 ||
        28 + Int(object.bytes[code.data.offset + 27]) != 37 ||
        code.relocs[0].addend != -5L || code.relocs[1].addend != -5L) { return 6; }

    let selection = elf_select_groups([object]);
    if (selection.message.length() != 0 || elf_start_needs_handle([object], selection)) { return 7; }

    let first = write_shared_elf([], [], "libempty.so", machine);
    let second = write_shared_elf([], [], "libempty.so", machine);
    if (first.image is null || second.image is null) { return 8; }

    let left: ElfImage = first.image;
    let right: ElfImage = second.image;
    if (left.bytes.length() != right.bytes.length()) { return 9; }

    for (let b = 0; b < left.bytes.length(); b++) {
        if (left.bytes[b] != right.bytes[b]) { return 10; }
    }

    if (argc == 2 || (argc == 3 && machine == 183U)) {
        let output = file.create(argv[1])?;
        catch(err) { return 11; }
        output.write_bytes(object.bytes)?;
        catch(err) { return 12; }
        output.close_checked()?;
        catch(err) { return 13; }
    } else if (argc != 1) { return 14; }

    print("PASS: ELF shared startup");
    return 0;
}
