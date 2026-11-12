// src/linker/elf/archive.wl
import * from "model.wl"
import * from "archive_model.wl"
import elf_range from "reader.wl"


func elf_archive_error(offset: Int, message: String, unsupported: Bool = false) -> ElfArchiveResult {
    let status = ElfError.InvalidObject;
    if unsupported { status = ElfError.UnsupportedObject; }

    return ElfArchiveResult(status=status, offset=offset, message=message);
}

func elf_archive_magic(bytes: Vector(Byte), signature: String) -> Bool {
    if (bytes.length() < signature.length()) { return false; }

    for (let i = 0; i < signature.length(); i++) {
        if (bytes[i] != signature[i]) { return false; }
    }

    return true;
}

func elf_archive_name(bytes: Vector(Byte), span: ElfSpan, name: String) -> Bool {
    if (span.size != name.length()) { return false; }

    for (let i = 0; i < span.size; i++) {
        if (bytes[span.offset + i] != name[i]) { return false; }
    }

    return true;
}

func elf_archive_decimal(bytes: Vector(Byte), span: ElfSpan) -> Int {
// parse space-padded decimal header fields with overflow protection
    let value = 0;
    let digits = 0;
    let padding = false;

    for (let i = 0; i < span.size; i++) {
        let byte = Int(bytes[span.offset + i]);
        if (byte == 32) { padding = true; }
        else {
            if (padding || byte < 48 || byte > 57 || value > (2147483647 - byte + 48) / 10) { return -1; }
            value = value * 10 + byte - 48;
            digits++;
        }
    }

    if (digits == 0) { return -1; }

    return value;
}

func elf_archive_be(bytes: Vector(Byte), at: Int, width: Int) -> UInt64 {
    let value = 0UL;
    for (let i = 0; i < width; i++) {
        value = (value << 8UL) | UInt64(bytes[at + i]);
    }

    return value;
}

func elf_archive_directory(ref archive: ElfArchive, table: ElfSpan, width: Int) -> String {
// index ELF archive symbols; all offsets must point to valid member headers
    if (table.size < width) { return "Truncated ELF archive directory"; }

    let count = elf_archive_be(archive.bytes, table.offset, width);
    if (!elf_range(table.size, UInt64(width), count, width)) { return "Truncated ELF archive symbol offsets"; }

    let cursor = width + Int(count) * width;
    for (let s = 0; s < Int(count); s++) {
        let offset = elf_archive_be(archive.bytes, table.offset + width + s * width, width);
        if (offset > 2147483647UL) { return "ELF archive member offset exceeds the file size limit"; }

        let member = archive.offsets.lookup(Int(offset));
        if (member is null) { return "ELF archive directory does not point to an object member header"; }

        let member_id: Int = member;
        let start = cursor;

        while (cursor < table.size && archive.bytes[table.offset + cursor] != Byte(0)) {
            cursor++;
        }

        if (start == cursor || cursor == table.size) { return "Empty or unterminated ELF archive symbol name"; }

        archive.symbols.append(ElfArchiveSymbol(ElfSpan(table.offset + start, cursor - start), member_id));
        cursor++;
    }

    // GNU ar may include a single trailing NUL byte to keep directory size even.
    if (cursor != table.size && (cursor + 1 != table.size || archive.bytes[table.offset + cursor] != Byte(0))) {
        return "Unexpected trailing ELF archive directory bytes";
    }

    return "";
}

func read_elf_archive(bytes: Vector(Byte)) -> ElfArchiveResult {
// parse ELF archive framing and symbol directory; members stay lazy until extracted
    if (elf_archive_magic(bytes, "!<thin>\n")) {
        return elf_archive_error(0, "Thin ELF archives are not supported", true);
    }
    if (!elf_archive_magic(bytes, "!<arch>\n")) { return elf_archive_error(0, "Expected a regular ELF archive"); }

    let archive = ElfArchive(bytes);
    let directory = ElfSpan();
    let longnames = ElfSpan();
    let width = 4;
    let has_directory = false;
    let has_longnames = false;
    let cursor = 8;
    while (cursor < bytes.length()) {
        if (!elf_range(bytes.length(), UInt64(cursor), 1UL, 60)) { return elf_archive_error(cursor, "Truncated ELF archive member header"); }
        if (bytes[cursor + 58] != Byte(96) || bytes[cursor + 59] != Byte(10)) {
            return elf_archive_error(cursor + 58, "Invalid ELF archive header terminator");
        }

        let length = elf_archive_decimal(bytes, ElfSpan(cursor + 48, 10));
        if (length < 0 || !elf_range(bytes.length(), UInt64(cursor) + 60UL, UInt64(length), 1)) {
            return elf_archive_error(cursor + 48, "Invalid ELF archive member size");
        }

        let name = ElfSpan(cursor, 16);
        while (name.size > 0 && bytes[cursor + name.size - 1] == Byte(32)) {
            name.size--;
        }

        if (name.size == 0) { return elf_archive_error(cursor, "Empty ELF archive member name"); }

        let data = ElfSpan(cursor + 60, length);

        if (elf_archive_name(bytes, name, "/") || elf_archive_name(bytes, name, "/SYM64/")) {
            if has_directory { return elf_archive_error(cursor, "Duplicate ELF archive symbol directory"); }
            if (name.size != 1) { width = 8; }
            directory = data;
            has_directory = true;
        } else if (elf_archive_name(bytes, name, "//")) {
            if has_longnames { return elf_archive_error(cursor, "Duplicate ELF archive long-name table"); }
            longnames = data;
            has_longnames = true;
        } else {
            if ((name.size >= 3 && bytes[cursor] == Byte(35) && bytes[cursor + 1] == Byte(49) && bytes[cursor + 2] == Byte(47)) ||
                (name.size >= 9 && elf_archive_name(bytes, ElfSpan(cursor, 9), "__.SYMDEF"))) {
                return elf_archive_error(cursor, "BSD ELF archive directories and names are not supported", true);
            }
            archive.offsets.put(cursor, archive.members.length());
            archive.members.append(ElfArchiveMember(cursor, data, name));
        }

        cursor += 60 + length;
        if ((length & 1) != 0) {
            if (cursor == bytes.length() || bytes[cursor] != Byte(10)) {
                return elf_archive_error(cursor, "Missing ELF archive alignment padding");
            }

            cursor++;
        }
    }

    let starts: Dict(Int, Int) = Dict();
    let begin = 0;
    for (let p = 0; p < longnames.size; p++) {
        let byte = bytes[longnames.offset + p];
        if (byte == Byte(10) || byte == Byte(0)) {
            let end = p;
            if (byte == Byte(10) && p > begin && bytes[longnames.offset + p - 1] == Byte(47)) { end--; }
            starts.put(begin, end - begin);
            begin = p + 1;
        }
    }

    if (begin != longnames.size) { return elf_archive_error(longnames.offset + begin, "Unterminated ELF archive long name"); }

    for (let m = 0; m < archive.members.length(); m++) {
        let member = archive.members[m];
        if (bytes[member.name.offset] == Byte(47)) {
            let offset = elf_archive_decimal(bytes, ElfSpan(member.name.offset + 1, member.name.size - 1));
            let size = starts.lookup(offset);
            if (offset < 0 || size is null) { return elf_archive_error(member.name.offset, "Invalid ELF archive long-name offset or special member"); }
            let name_size: Int = size;
            member.name = ElfSpan(longnames.offset + offset, name_size);
        } else if (bytes[member.name.offset + member.name.size - 1] == Byte(47)) {
            member.name.size--;
        }

        if (member.name.size == 0) { return elf_archive_error(member.name.offset, "Empty ELF archive object name"); }

        archive.members[m] = member;
    }

    if (!has_directory) {
        if (archive.members.length() == 0) { return ElfArchiveResult(archive=archive); }

        return elf_archive_error(8, "ELF archive has no symbol directory", true);
    }

    let message = elf_archive_directory(ref archive, directory, width);
    if (message.length() != 0) { return elf_archive_error(directory.offset, message); }

    return ElfArchiveResult(archive=archive);
}
