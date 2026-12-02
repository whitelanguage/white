// tests/linker/test_elf_system.wl
import ElfSpan, ElfObject from "../../src/linker/elf/model.wl"
import ElfShared from "../../src/linker/elf/shared_model.wl"
import elf_system_libc from "../../src/linker/elf/system.wl"
import discover_elf_inputs from "../../src/linker/elf/inputs.wl"
import resolve_elf_imports from "../../src/linker/elf/imports.wl"
import read_elf from "../../src/linker/elf/reader.wl"
import * from "../../src/compiler/machine/object.wl"
import elf64_object from "../../src/compiler/machine/elf.wl"


func text(bytes: Vector(Byte), name: ElfSpan) -> String {
    let result = "";
    for (let i = 0; i < name.size; i++) { result += Char(bytes[name.offset + i]); }

    return result;
}

func bind(library: ElfShared, name: String, success: Bool) -> Bool? {
    let kind = 1U;
    if (library.machine == 183U) { kind = 257U; }
    let bytes = elf64_object(MachineObject(library.machine,
        [MachineSection(".data", [Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0)], 8, false, true)],
        [MachineSymbol(name, "", 0U, true, false)], [MachineRelocation(".data", 0U, kind, name, 0L)]))?;
    let decoded = read_elf(bytes);
    if (decoded.object is null) { return false; }

    let object: ElfObject = decoded.object;
    let result = resolve_elf_imports([object], [library], library.machine);

    return (result.message.length() == 0 && result.imports.length() == 1) == success;
}

func check(machine: UInt32) -> Bool? {
    let described = elf_system_libc(machine);
    if (described.library is null) { return false; }

    let library: ElfShared = described.library;
    if (library.machine != machine || library.symbols.length() != 27 || library.bytes.length() > 1024 ||
        library.loads.length() != 0 || text(library.bytes, library.soname) != "libc.so.6") { return false; }

    let baseline = "GLIBC_2.2.5";
    if (machine == 183U) { baseline = "GLIBC_2.17"; }

    for (let i = 0; i < library.symbols.length(); i++) {
        let item = library.symbols[i];
        let name = text(library.bytes, item.symbol.name);
        let expected = baseline;
        if (name == "__libc_start_main") { expected = "GLIBC_2.34"; }

        let version = library.version_map.lookup(item.version);
        if (version is null) { return false; }
        if (text(library.bytes, library.versions[version].name) != expected || item.symbol.kind != 2 ||
            item.symbol.value != 0UL || item.symbol.size != 0UL || item.hidden_version) { return false; }
        if (!bind(library, name, true)?) { return false; }

        print("IMPORT:", machine, name, expected);
    }

    if (!bind(library, "__libc_start_main@GLIBC_2.34", true)? ||
        !bind(library, "__libc_start_main@GLIBC_2.2.5", false)? ||
        !bind(library, "malloc@WHITE_NOT_A_GLIBC_VERSION", false)? ||
        !bind(library, "white_missing_system_import", false)?) { return false; }

    let bundled = discover_elf_inputs(["-lc"], [], "", machine, true);
    if (bundled.message.length() != 0 || bundled.items.length() != 1 || bundled.items[0].library is null) { return false; }
    if (discover_elf_inputs(["-lc"], ["/not-a-target-library-root"], "", machine, true).message.length() == 0) { return false; }
    if (discover_elf_inputs(["-lc"], [], "/not-a-target-library-root", machine, true).message.length() == 0) { return false; }

    return true;
}

func main() -> Int {
    if (!check(62U)? || !check(183U)?) { return 1; }
    catch(err) { return 1; }

    if (elf_system_libc(40U).library is !null) { return 1; }

    print("PASS: bundled glibc import descriptions");

    return 0;
}
