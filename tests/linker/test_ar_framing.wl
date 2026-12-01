// tests/linker/test_ar_framing.wl
import read_archive from "../../src/linker/coff/archive.wl"
import CoffError from "../../src/linker/coff/model.wl"
import read_elf_archive from "../../src/linker/elf/archive.wl"
import ElfError from "../../src/linker/elf/model.wl"


func archive_bytes(raw: String) -> Vector(Byte) {
    let bytes: Vector(Byte) = [];
    for (let i = 0; i < raw.length(); i++) { bytes.append(raw[i]); }

    return bytes;
}

func archive_member(name: String, size: String, ending: String, data: String) -> String {
    let name_field = name;
    while (name_field.length() < 16) { name_field += " "; }

    let size_field = size;
    while (size_field.length() < 10) { size_field += " "; }

    return name_field + "0           0     0     0       " + size_field + ending + data;
}

func archive_diagnostics(raw: String, offset: Int, coff_message: String, elf_message: String) -> Bool {
    let bytes = archive_bytes(raw);
    let coff = read_archive(bytes);
    let elf = read_elf_archive(bytes);
    if (coff.archive is null && coff.offset == offset && coff.message == coff_message &&
        elf.archive is null && elf.offset == offset && elf.message == elf_message) {
        return true;
    }

    print("COFF: ", coff.offset, ": ", coff.message);
    print("ELF: ", elf.offset, ": ", elf.message);

    return false;
}

func main() -> Int {
    let magic = "!<arch>\n";
    let end = "`\n";
    if (!archive_diagnostics(magic + "x", 8, "Truncated archive member header", "Truncated ELF archive member header") ||
        !archive_diagnostics(magic + archive_member("/", "0", "??", ""), 66,
            "Invalid archive member header terminator", "Invalid ELF archive header terminator") ||
        !archive_diagnostics(magic + archive_member("/", "1 2", end, "a\n"), 56,
            "Invalid archive member size", "Invalid ELF archive member size") ||
        !archive_diagnostics(magic + archive_member("/", "2", end, "a"), 56,
            "Invalid archive member size", "Invalid ELF archive member size") ||
        !archive_diagnostics(magic + archive_member("", "0", end, ""), 8,
            "Empty archive member name", "Empty ELF archive member name") ||
        !archive_diagnostics(magic + archive_member("/", "1", end, "a"), 69,
            "Missing archive alignment padding", "Missing ELF archive alignment padding") ||
        !archive_diagnostics(magic + archive_member("/", "1", end, "a?"), 69,
            "Missing archive alignment padding", "Missing ELF archive alignment padding")) {
        return 1;
    }

    let duplicate = archive_member("//", "0", end, "") + archive_member("//", "1", end, "a");
    if (!archive_diagnostics(magic + duplicate, 68,
        "Duplicate archive long-name table", "Duplicate ELF archive long-name table")) {
        return 2;
    }

    // ELF classifies BSD names during framing, COFF rejects them only after the scan.
    let bsd = archive_bytes(magic + archive_member("#1/0", "1", end, "a"));
    let coff_bsd = read_archive(bsd);
    let elf_bsd = read_elf_archive(bsd);

    if (coff_bsd.status != CoffError.InvalidObject || coff_bsd.message != "Missing archive alignment padding" ||
        elf_bsd.status != ElfError.UnsupportedObject || elf_bsd.message != "BSD ELF archive directories and names are not supported") {
        return 3;
    }

    let thin = archive_bytes("!<thin>\n");
    if (read_archive(thin).status != CoffError.InvalidObject ||
        read_elf_archive(thin).status != ElfError.UnsupportedObject) {
        return 4;
    }

    print("PASS: COFF and ELF ar framing diagnostics");
    return 0;
}
