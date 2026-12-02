// tests/linker/test_elf_shared.wl
import "file"
import * from "../../src/linker/elf/shared_model.wl"
import read_elf_shared from "../../src/linker/elf/shared.wl"
import ElfSpan from "../../src/linker/elf/model.wl"


func put(ref bytes: Vector(Byte), at: Int, value: UInt64, width: Int) -> Void {
    for (let i = 0; i < width; i++) { bytes[at + i] = Byte((value >> UInt64(i * 8)) & 255UL); }
}

func fixture() -> Vector(Byte) {
    let bytes: Vector(Byte) = [];
    for (let i = 0; i < 512; i++) { bytes.append(Byte(0)); }

    put(ref bytes, 0, 1179403647UL, 4);
    bytes[4] = Byte(2); bytes[5] = Byte(1); bytes[6] = Byte(1);
    put(ref bytes, 16, 3UL, 2); put(ref bytes, 18, 62UL, 2); put(ref bytes, 20, 1UL, 4);
    put(ref bytes, 32, 64UL, 8); put(ref bytes, 52, 64UL, 2); put(ref bytes, 54, 56UL, 2); put(ref bytes, 56, 2UL, 2);
    put(ref bytes, 64, 1UL, 4); put(ref bytes, 96, 512UL, 8); put(ref bytes, 104, 512UL, 8);
    put(ref bytes, 120, 2UL, 4); put(ref bytes, 128, 176UL, 8); put(ref bytes, 136, 176UL, 8);
    put(ref bytes, 152, 96UL, 8); put(ref bytes, 160, 96UL, 8);
    put(ref bytes, 176, 4UL, 8); put(ref bytes, 184, 272UL, 8);
    put(ref bytes, 192, 5UL, 8); put(ref bytes, 200, 300UL, 8);
    put(ref bytes, 208, 10UL, 8); put(ref bytes, 216, 7UL, 8);
    put(ref bytes, 224, 6UL, 8); put(ref bytes, 232, 320UL, 8);
    put(ref bytes, 240, 11UL, 8); put(ref bytes, 248, 24UL, 8);
    put(ref bytes, 272, 1UL, 4); put(ref bytes, 276, 2UL, 4); put(ref bytes, 280, 1UL, 4);

    let name = "value";
    for (let n = 0; n < name.length(); n++) { bytes[301 + n] = name[n]; }

    put(ref bytes, 344, 1UL, 4); bytes[348] = Byte(17);
    put(ref bytes, 350, 1UL, 2); put(ref bytes, 352, 400UL, 8); put(ref bytes, 360, 8UL, 8);

    return bytes;
}

func text(bytes: Vector(Byte), name: ElfSpan) -> String {
    let result = "";
    for (let i = 0; i < name.size; i++) { result += Char(bytes[name.offset + i]); }

    return result;
}

func main(argc: Int, ptr argv: String) -> Int {
    let bytes = fixture();
    if (argc > 1) {
        let input = file.open(argv[1])?;
        catch(err) { return 1; }

        let raw = input.read_all()?;
        catch(err) { input.close(); return 1; }

        input.close();
        bytes = [];
        for (let i = 0; i < raw.length(); i++) { bytes.append(raw[i]); }
    }

    let result = read_elf_shared(bytes);
    if (result.library is null) {
        print("ELF-ERROR:", Int(result.status), result.offset, result.message);
        return 1;
    }

    let library: ElfShared = result.library;
    let repeated = read_elf_shared(bytes);
    if (repeated.library is null) { return 1; }

    let second: ElfShared = repeated.library;
    if (second.symbols.length() != library.symbols.length() || second.versions.length() != library.versions.length()) { return 1; }

    print("SHARED:", library.machine, library.symbols.length(), text(bytes, library.soname));
    for (let i = 0; i < library.needed.length(); i++) { print("NEEDED:", text(bytes, library.needed[i])); }

    for (let v = 0; v < library.versions.length(); v++) {
        let version = library.versions[v];
        print("VERSION:", version.index, text(bytes, version.name), text(bytes, version.file), version.flags, version.definition);
    }

    for (let s = 0; s < library.symbols.length(); s++) {
        let item = library.symbols[s];
        let symbol = item.symbol;
        print("SYMBOL:", s, text(bytes, symbol.name), symbol.section, symbol.binding, symbol.kind,
            symbol.visibility, symbol.value, symbol.size, item.version, item.hidden_version);
    }

    if (argc == 1 && (library.symbols.length() != 2 || text(bytes, library.symbols[1].symbol.name) != "value" ||
        read_elf_shared([]).message.length() == 0)) { return 1; }

    print("PASS: ELF shared reader");

    return 0;
}
