// src/linker/elf/shared_versions.wl
// https://refspecs.linuxfoundation.org/LSB_5.0.0/LSB-Core-generic/LSB-Core-generic/symversion.html
import * from "shared_model.wl"
import ElfSpan from "model.wl"
import elf_range, elf_read_u16, elf_read_u32, elf_name from "reader.wl"
import elf_shared_error, elf_shared_tag, elf_shared_tail, elf_shared_span from "shared_tables.wl"
import DT_VERNEED, DT_VERNEEDNUM, DT_VERDEF, DT_VERDEFNUM, DT_VERSYM from "format.wl"


func elf_version_hash(bytes: Vector(Byte), name: ElfSpan) -> UInt32 {
    // standard SysV ELF hash (used by DT_VERDEF/DT_VERNEED hash fields)
    let hash = 0UL;
    for (let i = 0; i < name.size; i++) {
        hash = ((hash << 4UL) + UInt64(bytes[name.offset + i])) & 4294967295UL;
        let high = hash & 4026531840UL;
        if (high != 0UL) { hash ^= high >> 24UL; }
        hash &= ~high;
    }

    return UInt32(hash);
}

func elf_read_versions(ref library: ElfShared, definitions: Bool, ref scan: ElfVersionScan) -> ElfSharedResult {
// parse ELF .gnu.version_d / .gnu.version_r tables

    // require monotonically increasing offsets to prevent malformed table cycles.
    let tag = DT_VERNEED;
    let count_tag = DT_VERNEEDNUM;
    let width = 16;
    let aux_width = 16;

    if definitions {
        tag = DT_VERDEF;
        count_tag = DT_VERDEFNUM;
        width = 20;
        aux_width = 8;
    }

    if (library.tags.contains_key(tag) != library.tags.contains_key(count_tag)) {
        return elf_shared_error(0, "ELF version table requires both its address and count");
    }
    if (!library.tags.contains_key(tag)) { return ElfSharedResult(); }

    let tail = elf_shared_tail(library, elf_shared_tag(library, tag));
    let count = elf_shared_tag(library, count_tag);
    if (tail.offset < 0 || count == 0UL || count > UInt64(tail.size / width)) {
        return elf_shared_error(0, "Invalid ELF version table count");
    }

    let offset = 0UL;
    for (let i = 0; i < Int(count); i++) {
        if (!elf_range(tail.size, offset, 1UL, width)) { return elf_shared_error(tail.offset, "Truncated ELF version record"); }

        let at = tail.offset + Int(offset);
        if (elf_read_u16(library.bytes, at) != 1U) { return elf_shared_error(at, "Unsupported ELF version revision", true); }

        let aux_count = elf_read_u16(library.bytes, at + 2);
        let flags = 0;
        let index = 0;
        let file = ElfSpan();
        let hash = 0U;

        if definitions {
            flags = Int(elf_read_u16(library.bytes, at + 2));
            index = Int(elf_read_u16(library.bytes, at + 4));
            aux_count = elf_read_u16(library.bytes, at + 6);
            hash = elf_read_u32(library.bytes, at + 8);
            if (index == 0 || index >= 32768 || (flags & ~3) != 0 || ((flags & 1) != 0 && index != 1)) {
                return elf_shared_error(at, "Invalid ELF version definition index or flags");
            }
        } else {
            file = elf_name(elf_read_u32(library.bytes, at + 4), library.strings, library.string_ends);
            if (file.offset < 0 || file.size == 0) { return elf_shared_error(at + 4, "Invalid ELF version dependency name"); }
        }

        let next = UInt64(elf_read_u32(library.bytes, at + width - 4));
        let limit = UInt64(tail.size);
        if (i + 1 < Int(count)) {
            if (next < UInt64(width) || next > UInt64(tail.size) - offset) {
                return elf_shared_error(at, "Invalid ELF version record link");
            }
            limit = offset + next;
        } else if (next != 0UL) {
            return elf_shared_error(at, "ELF final version record must terminate");
        }

        let aux = UInt64(elf_read_u32(library.bytes, at + width - 8));
        if (aux < UInt64(width) || aux > limit - offset || aux_count == 0U ||
            UInt64(aux_count) > (limit - offset - aux) / UInt64(aux_width)) {
            return elf_shared_error(at, "Invalid ELF version auxiliary span");
        }

        aux += offset;

        for (let j = 0; j < Int(aux_count); j++) {
            if (!elf_range(Int(limit), aux, 1UL, aux_width)) { return elf_shared_error(at, "Truncated ELF version auxiliary record"); }

            let record = tail.offset + Int(aux);
            let name_offset = elf_read_u32(library.bytes, record);
            if (!definitions) {
                hash = name_offset;
                flags = Int(elf_read_u16(library.bytes, record + 4));
                index = Int(elf_read_u16(library.bytes, record + 6)) & 32767;
                name_offset = elf_read_u32(library.bytes, record + 8);
                if (index < 2 || (flags & ~2) != 0) { return elf_shared_error(record, "Invalid ELF version requirement index or flags"); }
            }

            let name = elf_name(name_offset, library.strings, library.string_ends);
            if (name.offset < 0 || name.size == 0) { return elf_shared_error(record, "Invalid ELF version name"); }
            if (!definitions || j == 0) {
                if (library.version_map.contains_key(index)) {
                    return elf_shared_error(record, "Invalid or duplicate ELF version identity");
                }

                let computed = 0U;
                let cached = scan.hashes.lookup(name.offset);
                if (cached is null) {
                    // bound total string verification work when names share suffixes.
                    if (UInt64(name.size) > UInt64(library.bytes.length()) * 8UL - scan.bytes) {
                        return elf_shared_error(record, "ELF version name verification exceeds the input work limit", true);
                    }
                    scan.bytes += UInt64(name.size);
                    computed = elf_version_hash(library.bytes, name);
                    scan.hashes.put(name.offset, computed);
                } else {
                    computed = cached;
                }

                if (hash != computed) { return elf_shared_error(record, "Invalid ELF version name hash"); }

                library.version_map.put(index, library.versions.length());
                library.versions.append(ElfVersion(index, name, file, flags, definitions));
            }

            let step = UInt64(elf_read_u32(library.bytes, record + aux_width - 4));
            if (j + 1 < Int(aux_count)) {
                if (step < UInt64(aux_width) || step > limit - aux) { return elf_shared_error(record, "Invalid ELF version auxiliary link"); }
                aux += step;
            } else if (step != 0UL) {
                return elf_shared_error(record, "ELF final version auxiliary record must terminate");
            }
        }

        offset += next;
    }

    return ElfSharedResult();
}

func elf_shared_versions(ref library: ElfShared) -> ElfSharedResult {
    let scan = ElfVersionScan();
    let definitions = elf_read_versions(ref library, true, ref scan);
    if (definitions.message.length() != 0) { return definitions; }

    let requirements = elf_read_versions(ref library, false, ref scan);
    if (requirements.message.length() != 0) { return requirements; }
    if (!library.tags.contains_key(DT_VERSYM)) {
        if (library.versions.length() != 0) { return elf_shared_error(0, "ELF version records require DT_VERSYM"); }

        return ElfSharedResult();
    }

    let table = elf_shared_span(library, elf_shared_tag(library, DT_VERSYM), UInt64(library.symbols.length()) * 2UL);
    if (table.offset < 0) { return elf_shared_error(0, "Truncated ELF symbol version table"); }

    for (let i = 0; i < library.symbols.length(); i++) {
        let bits = Int(elf_read_u16(library.bytes, table.offset + i * 2));
        let index = bits & 32767;
        if (i == 0 && bits != 0) { return elf_shared_error(table.offset, "ELF null symbol version must be zero"); }
        if (index >= 2 && !library.version_map.contains_key(index)) { return elf_shared_error(table.offset + i * 2, "Unknown ELF symbol version index"); }

        let symbol = library.symbols[i];

        symbol.version = index;
        symbol.hidden_version = (bits & 32768) != 0;
        library.symbols[i] = symbol;
    }

    return ElfSharedResult();
}
