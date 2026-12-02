// src/linker/elf/shared_tables.wl
// PT_DYNAMIC uses virtual addresses, section headers are optional for a DSO.
import * from "shared_model.wl"
import ElfSpan, ElfSymbol, ElfError from "model.wl"
import elf_range, elf_read_u16, elf_read_u32, elf_read_u64, elf_read_i64, elf_name from "reader.wl"
import * from "format.wl"
import LINK_BUFFER_MAX from "../limits.wl"


func elf_shared_error(at: Int, message: String, unsupported: Bool = false) -> ElfSharedResult {
    let status = ElfError.InvalidObject;
    if unsupported { status = ElfError.UnsupportedObject; }

    return ElfSharedResult(status=status, offset=at, message=message);
}

func elf_shared_span(library: ElfShared, address: UInt64, size: UInt64) -> ElfSpan {
// map a DSO virtual address range to a file offset within PT_LOAD filesz
    let result = ElfSpan(-1, 0);
    for (let i = 0; i < library.loads.length(); i++) {
        let load = library.loads[i];
        if (address < load.address) { continue; }
        let delta = address - load.address;
        if (delta > UInt64(load.data.size) || size > UInt64(load.data.size) - delta) { continue; }
        let offset = load.data.offset + Int(delta);
        if (result.offset >= 0 && result.offset != offset) { return ElfSpan(-1, 0); }

        result = ElfSpan(offset, Int(size));
    }

    return result;
}

func elf_shared_tail(library: ElfShared, address: UInt64) -> ElfSpan {
// bound a dynamic table span from vaddr to the end of its owning PT_LOAD segment
    let head = elf_shared_span(library, address, 1UL);
    if (head.offset < 0) { return head; }

    let size = 0;
    for (let i = 0; i < library.loads.length(); i++) {
        let load = library.loads[i];
        if (address < load.address || address - load.address >= UInt64(load.data.size)) { continue; }
        let available = load.data.size - Int(address - load.address);
        if (size == 0 || available < size) { size = available; }
    }

    return ElfSpan(head.offset, size);
}

func elf_shared_tag(library: ElfShared, tag: Long) -> UInt64 {
    let value = library.tags.lookup(tag);
    if (value is null) { return 0UL; }

    return value;
}

func elf_shared_headers(ref library: ElfShared) -> ElfSharedResult {
    let bytes = library.bytes;
    if (bytes.length() < 64) { return elf_shared_error(0, "Truncated ELF64 shared header"); }
    if (!elf_has_magic(bytes)) {
        return elf_shared_error(0, "Invalid ELF magic");
    }
    if (bytes[4] != Byte(2) || bytes[5] != Byte(1)) {
        return elf_shared_error(4, "Only little-endian ELF64 shared libraries are supported", true);
    }
    if (bytes[6] != Byte(1) || elf_read_u32(bytes, 20) != 1U || elf_read_u16(bytes, 52) != 64U) {
        return elf_shared_error(6, "Invalid ELF64 shared header");
    }

    if (elf_read_u16(bytes, 16) != ET_DYN) { return elf_shared_error(16, "Expected an ELF shared library", true); }

    library.machine = elf_read_u16(bytes, 18);
    if (library.machine != 62U && library.machine != 183U) {
        return elf_shared_error(18, "Unsupported ELF shared machine", true);
    }
    if ((bytes[7] != Byte(0) && bytes[7] != Byte(3)) || bytes[8] != Byte(0) || elf_read_u32(bytes, 48) != 0U) {
        return elf_shared_error(7, "Unsupported ELF shared ABI", true);
    }

    let start = elf_read_u64(bytes, 32);
    let count = elf_read_u16(bytes, 56);
    if (count == 65535U) { return elf_shared_error(56, "Extended ELF program counts are unsupported", true); }
    if (count == 0U || elf_read_u16(bytes, 54) != 56U || !elf_range(bytes.length(), start, UInt64(count), 56)) {
        return elf_shared_error(32, "Invalid ELF program header table");
    }

    let dynamic = ElfSpan(-1, 0);
    let dynamic_address = 0UL;
    let last_address = 0UL;
    let covered = ElfLoad(0UL, ElfSpan(), 0UL);
    let have_load = false;

    for (let i = 0; i < Int(count); i++) {
        let at = Int(start) + i * 56;
        let kind = elf_read_u32(bytes, at);
        let offset = elf_read_u64(bytes, at + 8);
        let address = elf_read_u64(bytes, at + 16);
        let filesz = elf_read_u64(bytes, at + 32);
        let memsz = elf_read_u64(bytes, at + 40);
        let align = elf_read_u64(bytes, at + 48);

        if (filesz > memsz || !elf_range(bytes.length(), offset, filesz, 1) || memsz > 18446744073709551615UL - address ||
            (align > 1UL && ((align & (align - 1UL)) != 0UL || address % align != offset % align))) {
            return elf_shared_error(at, "Invalid ELF program segment");
        }

        if (kind == PT_LOAD) {
            if (have_load && address < last_address) { return elf_shared_error(at, "ELF load segments must follow virtual address order"); }

            // reject overlapping PT_LOAD segments that map different file offsets.
            if (filesz != 0UL && address < covered.address + UInt64(covered.data.size) &&
                covered.data.offset + Int(address - covered.address) != Int(offset)) {
                return elf_shared_error(at, "Conflicting ELF load mappings");
            }

            let load = ElfLoad(address, ElfSpan(Int(offset), Int(filesz)), memsz);
            if (address + filesz > covered.address + UInt64(covered.data.size)) { covered = load; }

            last_address = address;
            have_load = true;
            library.loads.append(load);
        }

        // allow PT_INTERP inside DSOs (e.g. libc.so itself carries one)
        if (kind == PT_INTERP) {
            if (library.interpreter.size != 0 || filesz < 2UL || bytes[Int(offset + filesz - 1UL)] != Byte(0)) {
                return elf_shared_error(at, "Invalid ELF interpreter path");
            }

            for (let b = Int(offset); b < Int(offset + filesz - 1UL); b++) {
                if (bytes[b] == Byte(0)) { return elf_shared_error(at, "Invalid ELF interpreter path"); }
            }

            library.interpreter = ElfSpan(Int(offset), Int(filesz) - 1);
        }

        if (kind == PT_DYNAMIC) {
            if (dynamic.offset >= 0 || filesz == 0UL || filesz % 16UL != 0UL) {
                return elf_shared_error(at, "Invalid ELF dynamic segment");
            }

            dynamic = ElfSpan(Int(offset), Int(filesz));
            dynamic_address = address;
        }
    }

    if (dynamic.offset < 0 || elf_shared_span(library, dynamic_address, UInt64(dynamic.size)).offset != dynamic.offset) {
        return elf_shared_error(32, "ELF dynamic segment is not file-backed by PT_LOAD");
    }

    let terminated = false;
    let dependencies: Vector(UInt64) = [];
    for (let at = dynamic.offset; at < dynamic.offset + dynamic.size; at += 16) {
        let tag = elf_read_i64(bytes, at);
        let value = elf_read_u64(bytes, at + 8);
        if (tag == DT_NULL) {
            terminated = true;
            break;
        }

        if (tag == DT_NEEDED) {
            dependencies.append(value);
            continue;
        }

        // reject duplicate singleton DT_* tags we consume
        if (tag == DT_HASH || tag == DT_STRTAB || tag == DT_SYMTAB || tag == DT_STRSZ || tag == DT_SYMENT || tag == DT_SONAME ||
            tag == DT_GNU_HASH || tag == DT_VERSYM || tag == DT_VERDEF || tag == DT_VERDEFNUM ||
            tag == DT_VERNEED || tag == DT_VERNEEDNUM || tag == DT_FLAGS_1) {
            if (library.tags.contains_key(tag)) { return elf_shared_error(at, "Duplicate ELF dynamic table tag"); }
            library.tags.put(tag, value);
        }
    }

    if (!terminated) { return elf_shared_error(dynamic.offset, "ELF dynamic table has no DT_NULL terminator"); }
    if ((elf_shared_tag(library, DT_FLAGS_1) & DF_1_PIE) != 0UL) {
        return elf_shared_error(dynamic.offset, "An ELF PIE is not a shared library input", true);
    }
    if (!library.tags.contains_key(DT_STRTAB) || !library.tags.contains_key(DT_STRSZ) || !library.tags.contains_key(DT_SYMTAB) ||
        elf_shared_tag(library, DT_SYMENT) != 24UL) {
        return elf_shared_error(dynamic.offset, "ELF dynamic symbols require DT_STRTAB, DT_STRSZ, DT_SYMTAB and DT_SYMENT");
    }

    let strings = elf_shared_span(library, elf_shared_tag(library, DT_STRTAB), elf_shared_tag(library, DT_STRSZ));
    if (strings.offset < 0 || strings.size == 0 || bytes[strings.offset] != Byte(0) || bytes[strings.offset + strings.size - 1] != Byte(0)) {
        return elf_shared_error(dynamic.offset, "Invalid ELF dynamic string table");
    }

    library.strings = strings;

    for (let str_at = strings.offset; str_at < strings.offset + strings.size; str_at++) {
        if (bytes[str_at] == Byte(0)) { library.string_ends.append(str_at); }
    }

    if (library.tags.contains_key(DT_SONAME)) {
        let offset = elf_shared_tag(library, DT_SONAME);
        if (offset >= UInt64(strings.size)) { return elf_shared_error(dynamic.offset, "Invalid ELF SONAME"); }

        library.soname = elf_name(UInt32(offset), strings, library.string_ends);
        if (library.soname.size == 0) { return elf_shared_error(dynamic.offset, "Empty ELF SONAME"); }
    }

    for (let dep = 0; dep < dependencies.length(); dep++) {
        if (dependencies[dep] >= UInt64(strings.size)) { return elf_shared_error(dynamic.offset, "Invalid ELF dependency name"); }

        let name = elf_name(UInt32(dependencies[dep]), strings, library.string_ends);
        if (name.size == 0) { return elf_shared_error(dynamic.offset, "Empty ELF dependency name"); }

        library.needed.append(name);
    }

    return ElfSharedResult();
}

func elf_shared_sysv_count(library: ElfShared) -> Int {
    // validate SysV DT_HASH table and derive .dynsym symbol count from nchain
    let tail = elf_shared_tail(library, elf_shared_tag(library, DT_HASH));
    if (tail.offset < 0 || tail.size < 8) { return -1; }

    let buckets = UInt64(elf_read_u32(library.bytes, tail.offset));
    let count = UInt64(elf_read_u32(library.bytes, tail.offset + 4));
    if (buckets == 0UL || count == 0UL || !elf_range(tail.size, 8UL, buckets + count, 4)) { return -1; }

    for (let i = 0; i < Int(buckets + count); i++) {
        if (UInt64(elf_read_u32(library.bytes, tail.offset + 8 + i * 4)) >= count) { return -1; }
    }

    let chains = tail.offset + 8 + Int(buckets) * 4;
    if (elf_read_u32(library.bytes, chains) != 0U) { return -1; }

    // walk hash chains once to detect cycles in malformed DSOs.
    let marks: Vector(UInt32) = [];

    for (let pad = 0; pad < Int(count); pad++) {
        marks.append(0U);
    }

    for (let root = 1; root < Int(count); root++) {
        let symbol = root;
        while (symbol != 0 && marks[symbol] == 0U) {
            marks[symbol] = UInt32(root);
            symbol = Int(elf_read_u32(library.bytes, chains + symbol * 4));
        }

        if (symbol != 0 && marks[symbol] == UInt32(root)) { return -1; }

        symbol = root;
        while (symbol != 0 && marks[symbol] == UInt32(root)) {
            marks[symbol] = 4294967295U;
            symbol = Int(elf_read_u32(library.bytes, chains + symbol * 4));
        }
    }

    return Int(count);
}

func elf_shared_gnu_count(library: ElfShared) -> Int {
    // validate DT_GNU_HASH and derive .dynsym symbol count from the highest chain
    let tail = elf_shared_tail(library, elf_shared_tag(library, DT_GNU_HASH));
    if (tail.offset < 0 || tail.size < 16) { return -1; }

    let buckets = UInt64(elf_read_u32(library.bytes, tail.offset));
    let first = UInt64(elf_read_u32(library.bytes, tail.offset + 4));
    let bloom = UInt64(elf_read_u32(library.bytes, tail.offset + 8));
    if (buckets == 0UL || bloom == 0UL || (bloom & (bloom - 1UL)) != 0UL || first == 0UL || first > UInt64(LINK_BUFFER_MAX) ||
        !elf_range(tail.size, 16UL, bloom, 8)) { return -1; }

    let bucket_start = 16UL + bloom * 8UL;
    if (!elf_range(tail.size, bucket_start, buckets, 4)) { return -1; }

    let chain_start = Int(bucket_start + buckets * 4UL);
    let last = first;
    let nonempty = false;

    for (let bucket = 0; bucket < Int(buckets); bucket++) {
        let symbol = UInt64(elf_read_u32(library.bytes, tail.offset + Int(bucket_start) + bucket * 4));
        if (symbol == 0UL) { continue; }
        if (symbol < first || !elf_range(tail.size, UInt64(chain_start), symbol - first + 1UL, 4)) { return -1; }

        nonempty = true;
        if (symbol > last) { last = symbol; }
    }

    if (!nonempty) { return Int(first); }

    let end = Int(last - first);
    while (elf_range(tail.size, UInt64(chain_start), UInt64(end) + 1UL, 4)) {
        let chain = elf_read_u32(library.bytes, tail.offset + chain_start + end * 4);
        end++;
        if ((chain & 1U) != 0U) { break; }
    }

    if (end == 0 || !elf_range(tail.size, UInt64(chain_start), UInt64(end), 4) ||
        (elf_read_u32(library.bytes, tail.offset + chain_start + (end - 1) * 4) & 1U) == 0U ||
        first + UInt64(end) > UInt64(LINK_BUFFER_MAX)) { return -1; }

    // ensure GNU hash bucket chains cover contiguous symbol runs without gaps.
    let starts: Vector(Bool) = [];

    for (let pad = 0; pad < end; pad++) {
        starts.append(false);
    }

    for (let i = 0; i < Int(buckets); i++) {
        let symbol = UInt64(elf_read_u32(library.bytes, tail.offset + Int(bucket_start) + i * 4));
        if (symbol == 0UL) { continue; }
        if (symbol >= first + UInt64(end) || starts[Int(symbol - first)] || (symbol != first &&
            (elf_read_u32(library.bytes, tail.offset + chain_start + Int(symbol - first - 1UL) * 4) & 1U) == 0U)) { return -1; }

        starts[Int(symbol - first)] = true;
    }

    for (let chain = 0; chain < end; chain++) {
        let expected = chain == 0;
        if (chain > 0) {
            expected = (elf_read_u32(library.bytes, tail.offset + chain_start + (chain - 1) * 4) & 1U) != 0U;
        }
        if (starts[chain] != expected) { return -1; }
    }

    return Int(first) + end;
}

func elf_shared_symbols(ref library: ElfShared) -> ElfSharedResult {
    let count = -1;
    if (library.tags.contains_key(DT_HASH)) {
        count = elf_shared_sysv_count(library);
        if (count < 0) { return elf_shared_error(0, "Invalid ELF SysV hash table"); }
    }

    if (library.tags.contains_key(DT_GNU_HASH)) {
        let gnu = elf_shared_gnu_count(library);
        if (gnu < 0 || (count >= 0 && count != gnu)) { return elf_shared_error(0, "Invalid ELF GNU hash symbol count"); }

        count = gnu;
    }

    if (count < 1) { return elf_shared_error(0, "ELF dynamic symbols require a SysV or GNU hash table"); }

    let table = elf_shared_span(library, elf_shared_tag(library, DT_SYMTAB), UInt64(count) * 24UL);
    if (table.offset < 0) { return elf_shared_error(0, "Truncated ELF dynamic symbol table"); }

    for (let i = 0; i < count; i++) {
        let at = table.offset + i * 24;
        if (i == 0) {
            for (let b = 0; b < 24; b++) {
                if (library.bytes[at + b] != Byte(0)) { return elf_shared_error(at, "ELF null dynamic symbol must be zero"); }
            }
        }

        let name = elf_name(elf_read_u32(library.bytes, at), library.strings, library.string_ends);
        if (name.offset < 0) { return elf_shared_error(at, "Invalid ELF dynamic symbol name"); }

        let section = Int(elf_read_u16(library.bytes, at + 6));
        if (section == 65521) { section = -1; }
        else if (section >= 65280) { return elf_shared_error(at + 6, "Unsupported ELF dynamic symbol section", true); }

        let info = Int(library.bytes[at + 4]);
        let other = Int(library.bytes[at + 5]);

        library.symbols.append(ElfSharedSymbol(ElfSymbol(name, elf_read_u64(library.bytes, at + 8),
            elf_read_u64(library.bytes, at + 16), section, info >> 4, info & 15, other & 3, 0, i, at, other)));
    }

    return ElfSharedResult();
}
