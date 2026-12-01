// tests/linker/test_elf_startup_handle.wl
import ElfObject, ElfSymbol, ElfSpan from "../../src/linker/elf/model.wl"
import ElfSelection from "../../src/linker/elf/image_model.wl"
import elf_select_groups from "../../src/linker/elf/groups.wl"
import elf_linux_start, elf_start_needs_handle from "../../src/linker/elf/startup.wl"
import elf64_object from "../../src/compiler/machine/elf.wl"
import read_elf from "../../src/linker/elf/reader.wl"


func main() -> Int {
    let source = elf_linux_start()?;
    catch(err) { return 1; }

    let bytes = elf64_object(source)?;
    catch(err) { return 1; }

    let decoded = read_elf(bytes);
    if (decoded.object is null) { return 2; }

    let object: ElfObject = decoded.object;
    if (elf_start_needs_handle([object], elf_select_groups([object])) ||
        !elf_start_needs_handle([], ElfSelection())) { return 3; }

    let bare = elf64_object(elf_linux_start(false)?)?;
    catch(err) { return 4; }

    let entry = read_elf(bare);
    if (entry.object is null || !elf_start_needs_handle([entry.object], elf_select_groups([entry.object]))) { return 5; }

    let names: Vector(Byte) = [];
    for (let i = 0; i < 12; i++) { names.append("__dso_handle"[i]); }

    let symbol = ElfSymbol(ElfSpan(0, 12), 0UL, 8UL, 0, 1, 1, 2, 0, 1, 0);
    let input = ElfObject(bytes=names, symbols=[symbol]);
    let selection = ElfSelection(kept=[[true, true]]);
    if (!elf_start_needs_handle([input], selection)) { return 6; }

    input.symbols[0].section = 1;
    input.symbols[0].binding = 0;
    if (!elf_start_needs_handle([input], selection)) { return 7; }

    input.symbols[0].binding = 1;
    if (elf_start_needs_handle([input], selection)) { return 8; }

    input.symbols[0].binding = 2;

    if (elf_start_needs_handle([input], selection)) { return 9; }

    selection.kept[0][1] = false;
    if (!elf_start_needs_handle([input], selection)) { return 10; }

    selection.kept[0][1] = true;
    selection.kept[0][0] = false;
    if (!elf_start_needs_handle([input], selection)) { return 11; }

    selection.kept[0][0] = true;
    input.symbols[0].section = -1;
    if (elf_start_needs_handle([input], selection)) { return 12; }

    input.symbols[0].section = -2;
    if (elf_start_needs_handle([input], selection)) { return 13; }

    print("PASS: ELF executable handle ownership");
    return 0;
}
