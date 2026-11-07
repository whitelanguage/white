// tests/linker/test_elf_archive.wl
import "file"
import read_elf_archive from "../../src/linker/elf/archive.wl"
import ElfArchive from "../../src/linker/elf/archive_model.wl"
import extract_elf_archives from "../../src/linker/elf/extract.wl"
import * from "../../src/compiler/machine/object.wl"
import elf64_object from "../../src/compiler/machine/elf.wl"


func add_archive_text(bytes: Vector(Byte), text: String) -> Void {
    for (let i = 0; i < text.length(); i++) { bytes.append(text[i]); }
}

func add_archive_member(bytes: Vector(Byte), name: String, data: Vector(Byte)) -> Void {
    let field = name;
    while (field.length() < 16) { field += " "; }

    let size = String(data.length());
    while (size.length() < 10) { size += " "; }

    add_archive_text(bytes, field + "0           0     0     0       " + size + "`\n");
    for (let i = 0; i < data.length(); i++) { bytes.append(data[i]); }

    if ((data.length() & 1) != 0) { bytes.append(Byte(10)); }
}

func check_extraction() -> Bool {
    let code = [Byte(184), Byte(42), Byte(0), Byte(0), Byte(0), Byte(195)];
    let object = elf64_object(MachineObject(62U, [MachineSection(".text", code, 16, true, false)],
        [MachineSymbol("answer", ".text", 0U, true, false)], []))?;
    catch(err) { return false; }

    let bytes: Vector(Byte) = [];

    add_archive_text(bytes, "!<arch>\n");
    let directory = [Byte(0), Byte(0), Byte(0), Byte(1), Byte(0), Byte(0), Byte(0), Byte(84)];
    add_archive_text(directory, "answer");
    directory.append(Byte(0));
    add_archive_member(bytes, "/", directory);
    add_archive_member(bytes, "answer.o/", object);
    let result = read_elf_archive(bytes);
    if (result.archive is null) { return false; }

    let libraries: Vector(ElfArchive) = [result.archive];
    let first = extract_elf_archives([], libraries, entry="answer");
    let second = extract_elf_archives([], libraries, entry="answer");
    if (first.message.length() != 0 || second.message.length() != 0 ||
        first.objects.length() != 1 || second.objects.length() != 1) { return false; }

    return first.objects[0].machine == 62U && first.objects[0].bytes.length() == object.length();
}

func main(argc: Int, ptr argv: String) -> Int {
    let raw = "!<arch>\n/               0           0     0     0       4         `\n";
    if (argc > 1) {
        let input = file.open(argv[1])?;
        catch(err) { return 1; }

        raw = input.read_all()?;
        catch(err) { input.close(); return 1; }

        input.close();
    }

    let bytes: Vector(Byte) = [];
    for (let b = 0; b < raw.length(); b++) { bytes.append(raw[b]); }

    if (argc == 1) {
        for (let b = 0; b < 4; b++) { bytes.append(Byte(0)); }
    }

    let result = read_elf_archive(bytes);
    if (result.archive is null) {
        print("ARCHIVE-ERROR:", result.offset, result.message);
        return 1;
    }

    let archive = result.archive;
    if (argc == 1 && !check_extraction()) { return 1; }

    print("ARCHIVE:", archive.members.length(), archive.symbols.length());
    if (argc > 2) {
        let machine = 62U;
        if (argc > 3 && argv[3] == "aarch64") { machine = 183U; }

        let libraries: Vector(ElfArchive) = [archive];
        let extracted = extract_elf_archives([], libraries, entry=argv[2], machine=machine);
        if (extracted.message.length() != 0) {
            print("EXTRACT-ERROR:", extracted.offset, extracted.message);
            return 1;
        }

        print("EXTRACTED:", extracted.objects.length());
        for (let i = 0; i < extracted.objects.length(); i++) {
            if (extracted.objects[i].machine != machine) { return 1; }
        }
    }

    print("PASS: ELF archive reader");
    return 0;
}
