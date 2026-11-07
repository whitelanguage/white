// tests/linker/test_elf_reader.wl
import * from "../../src/linker/elf/model.wl"
import * from "../../src/linker/elf/reader.wl"
import * from "../../src/compiler/machine/object.wl"
import elf64_object from "../../src/compiler/machine/elf.wl"


func clone_bytes(bytes: Vector(Byte), count: Int) -> Vector(Byte) {
    let result: Vector(Byte) = [];
    for (let i = 0; i < count; i++) { result.append(bytes[i]); }

    return result;
}

func put(bytes: Vector(Byte), at: Int, width: Int, value: UInt64) -> Void {
    for (let byte = 0; byte < width; byte++) {
        bytes[at + byte] = Byte((value >> UInt64(byte * 8)) & 255UL);
    }
}

func rejects(bytes: Vector(Byte), at: Int, width: Int, value: UInt64) -> Bool {
    let bad = clone_bytes(bytes, bytes.length());
    put(bad, at, width, value);
    let result = read_elf(bad);

    return result.object is null && result.status != ElfError.None && result.message.length() != 0;
}

func check(machine: UInt32) -> Bool {
    let code = [Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0)];
    let kind = 1U;
    if (machine == 183U) { kind = 257U; }
    let bytes = elf64_object(MachineObject(machine,
        [MachineSection(".text", code, 16, true, false)],
        [MachineSymbol("target", "", 0U, true, false), MachineSymbol("entry", ".text", 0U, true, true)],
        [MachineRelocation(".text", 0U, kind, "target", -4L)]))?;
    catch(err) { return false; }

    let result = read_elf(bytes);
    if (result.object is null || result.status != ElfError.None) { print(result.message); return false; }

    let object: ElfObject = result.object;
    if (object.machine != machine || object.sections.length() != 7 || object.symbols.length() != 3 ||
        !elf_name_matches(object, object.sections[1].name, ".text") ||
        !elf_name_matches(object, object.symbols[1].name, "target") || object.symbols[2].visibility != 2 ||
        object.sections[1].relocs.length() != 1 || object.sections[1].relocs[0].symbol != 1 ||
        object.sections[1].relocs[0].addend != -4L || object.sections[1].relocs[0].kind != kind) {
        return false;
    }

    let headers = Int(elf_read_u64(bytes, 40));
    let sym = object.sections[4];
    let rela = object.sections[3];
    if (!rejects(bytes, 40, 8, 18446744073709551615UL) ||
        !rejects(bytes, 60, 2, 65534UL) || !rejects(bytes, 62, 2, 65534UL) ||
        !rejects(bytes, headers + 64 + 24, 8, 18446744073709551615UL) ||
        !rejects(bytes, headers + 64 + 48, 8, 3UL) ||
        !rejects(bytes, sym.header + 40, 4, 1UL) || !rejects(bytes, sym.header + 44, 4, 0UL) ||
        !rejects(bytes, sym.header + 56, 8, 23UL) || !rejects(bytes, sym.data.offset, 4, 1UL) ||
        !rejects(bytes, sym.data.offset + 24, 4, 4294967295UL) ||
        !rejects(bytes, sym.data.offset + 24 + 4, 1, 0UL) ||
        !rejects(bytes, sym.data.offset + 48 + 6, 2, 100UL) ||
        !rejects(bytes, sym.data.offset + 48 + 8, 8, 9UL) ||
        !rejects(bytes, rela.header + 40, 4, 1UL) || !rejects(bytes, rela.header + 44, 4, 0UL) ||
        !rejects(bytes, rela.data.offset, 8, 8UL) ||
        !rejects(bytes, rela.data.offset + 8, 8, 0x10000000000UL)) {
        return false;
    }

    for (let size = 0; size < bytes.length(); size++) {
        let bad = read_elf(clone_bytes(bytes, size));
        if (bad.object is !null || bad.status == ElfError.None) { return false; }
    }

    let addend = clone_bytes(bytes, bytes.length());
    put(addend, rela.data.offset + 16, 8, 0x8000000000000000UL);
    let signed_result = read_elf(addend);
    if (signed_result.object is null) { return false; }

    let signed_object: ElfObject = signed_result.object;
    if (signed_object.sections[1].relocs[0].addend != -9223372036854775807L - 1L) { return false; }

    // NOBITS carries virtual storage, the reader must not allocate its declared size.
    let bss = clone_bytes(bytes, bytes.length());
    put(bss, headers + 64 + 4, 4, 8UL);
    put(bss, headers + 64 + 24, 8, 18446744073709551615UL);
    put(bss, headers + 64 + 32, 8, 1UL << 40UL);
    let bss_result = read_elf(bss);
    if (bss_result.object is null) { return false; }

    let bss_object: ElfObject = bss_result.object;
    if (bss_object.sections[1].data.size != 0 || bss_object.sections[1].size != (1UL << 40UL)) { return false; }

    return true;
}

func main() -> Int {
    if (!check(62U) || !check(183U)) { print("FAIL: ELF64 reader"); return 1; }

    print("PASS: ELF64 reader");

    return 0;
}
