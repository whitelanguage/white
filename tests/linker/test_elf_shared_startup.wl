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
        object.symbols[finalize].binding != 2 || object.symbols[finalize].kind != 2 ||
        object.symbols[finalize].section != 0) { return 3; }

    let symtab = object.sections[object.symbols[handle].table];
    if (symtab.kind != 2U || symtab.info != 3U) { return 3; }

    for (let index = 0; index < object.symbols.length(); index++) {
        let symbol = object.symbols[index];
        if ((UInt32(symbol.index) < symtab.info) != (symbol.binding == 0)) { return 3; }
    }

    let data = object.sections[object.symbols[handle].section];
    if (data.size != 8UL || data.alignment != 8UL || data.relocs.length() != 1 ||
        data.relocs[0].symbol != handle || data.relocs[0].kind != absolute) { return 4; }
    if (object.sections[array].kind != 15U || object.sections[array].entsize != 0UL ||
        object.sections[array].relocs.length() != 1 ||
        object.sections[array].relocs[0].symbol != callback || object.sections[array].relocs[0].kind != absolute) {
        return 5;
    }

    let code = object.sections[object.symbols[callback].section];
    if (machine == 183U) {
        // retain the original instruction stream as a golden, the encoder must
        // preserve the loader return address and both jumps must reach the same ret.
        let words: Vector(UInt32) = [
            0x90000001U, 0x91000021U, 0x39400022U, 0x35000142U,
            0x52800022U, 0x39000022U, 0x90000010U, 0xF9400210U,
            0xB40000B0U, 0x90000000U, 0x91000000U, 0xF9400000U,
            0xD61F0200U, 0xD65F03C0U
        ];
        if (object.machine != machine || code.size != UInt64(words.length() * 4) || code.relocs.length() != 6) { return 6; }
        for (let i = 0; i < words.length(); i++) {
            if (elf_read_u32(object.bytes, code.data.offset + i * 4) != words[i]) { return 6; }
        }
        let offsets: Vector(UInt64) = [0UL, 4UL, 24UL, 28UL, 36UL, 40UL];
        let kinds: Vector(UInt32) = [275U, 277U, 311U, 312U, 275U, 277U];
        let symbols: Vector(Int) = [done, done, finalize, finalize, handle, handle];
        for (let r = 0; r < code.relocs.length(); r++) {
            let reloc = code.relocs[r];
            if (reloc.offset != offsets[r] || reloc.kind != kinds[r] ||
                reloc.symbol != symbols[r] || reloc.addend != 0L) { return 6; }
        }
    } else {
        if (code.size != 38UL || code.relocs.length() != 4 || object.bytes[code.data.offset + 37] != Byte(195) ||
            9 + Int(object.bytes[code.data.offset + 8]) != 37 ||
            28 + Int(object.bytes[code.data.offset + 27]) != 37) { return 6; }
        let offsets: Vector(UInt64) = [2UL, 11UL, 19UL, 31UL];
        let kinds: Vector(UInt32) = [2U, 2U, 9U, 2U];
        let symbols: Vector(Int) = [done, done, finalize, handle];
        let addends: Vector(Long) = [-5L, -5L, -4L, -4L];
        for (let r = 0; r < code.relocs.length(); r++) {
            let reloc = code.relocs[r];
            if (reloc.offset != offsets[r] || reloc.kind != kinds[r] ||
                reloc.symbol != symbols[r] || reloc.addend != addends[r]) { return 6; }
        }
    }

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
