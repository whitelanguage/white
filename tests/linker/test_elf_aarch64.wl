// tests/linker/test_elf_aarch64.wl
import elf_a64_reloc_bits, elf_a64_reloc_width from "../../src/linker/elf/aarch64_relocs.wl"
import elf_got_reloc from "../../src/linker/elf/got.wl"


func encodes(kind: UInt32, word: UInt32, target: UInt64, place: UInt64, addend: Long, expected: UInt64) -> Bool {
    let result = elf_a64_reloc_bits(kind, word, target, place, addend);
    if (result.message.length() != 0 || result.bits != expected) {
        print("FAIL: AArch64 relocation", kind, result.bits, result.message);
        return false;
    }

    return true;
}

func rejects(kind: UInt32, word: UInt32, target: UInt64, place: UInt64, addend: Long, message: String) -> Bool {
    let result = elf_a64_reloc_bits(kind, word, target, place, addend);
    if (result.message != message) {
        print("FAIL: AArch64 relocation diagnostic", kind, result.message);
        return false;
    }

    return true;
}

func main() -> Int {
    if (elf_a64_reloc_width(257U) != 8 || elf_a64_reloc_width(275U) != 4 || elf_a64_reloc_width(1025U) != 0 ||
        !elf_got_reloc(311U, 183U) || !elf_got_reloc(312U, 183U) || elf_got_reloc(9U, 183U) || elf_got_reloc(311U)) {
        print("FAIL: AArch64 relocation widths or GOT kinds", elf_a64_reloc_width(257U), elf_a64_reloc_width(275U), elf_a64_reloc_width(1025U),
            elf_got_reloc(311U, 183U), elf_got_reloc(312U, 183U), elf_got_reloc(9U, 183U), elf_got_reloc(311U));
        return 1;
    }

    // Exercise large displacements without allocating a multi-gigabyte image.
    if (!encodes(275U, 0x90000009U, 4294963200UL, 0UL, 0L, 0xF07FFFE9UL) ||
        !encodes(275U, 0x90000009U, 0UL, 4294967296UL, 0L, 0x90800009UL) ||
        !encodes(275U, 0x90000009U, 8191UL, 4092UL, 1L, 0xD0000009UL) ||
        !encodes(275U, 0xF0FFFFE9U, 8191UL, 4096UL, -4096L, 0xF0FFFFE9UL) ||
        !encodes(311U, 0x9000000AU, 0x405FF8UL, 0x401000UL, 0L, 0x9000002AUL) ||
        !encodes(275U, 0x90000000U, 18446744073709547520UL, 0UL, 0L, 0xF0FFFFE0UL)) {
        return 1;
    }

    if (!encodes(277U, 0x913FFC49U, 4096UL, 0UL, -1L, 0x913FFC49UL) ||
        !encodes(277U, 0x913FFC49U, 4095UL, 0UL, 1L, 0x91000049UL) ||
        !encodes(312U, 0xF97FFD49U, 0x405FF8UL, 0x401000UL, 0L, 0xF947FD49UL)) {
        return 1;
    }

    if (!encodes(278U, 0x39400049U, 4095UL, 0UL, 0L, 0x397FFC49UL) ||
        !encodes(284U, 0x79400049U, 4094UL, 0UL, 0L, 0x795FFC49UL) ||
        !encodes(285U, 0xB9400049U, 4092UL, 0UL, 0L, 0xB94FFC49UL) ||
        !encodes(286U, 0xF9400049U, 4088UL, 0UL, 0L, 0xF947FC49UL) ||
        !encodes(299U, 0x3DC00049U, 4080UL, 0UL, 0L, 0x3DC3FC49UL) ||
        !encodes(278U, 0x39800049U, 4095UL, 0UL, 0L, 0x39BFFC49UL) ||
        !encodes(286U, 0xF97FFC49U, 4096UL, 0UL, 0L, 0xF9400049UL)) {
        return 1;
    }

    if (!rejects(278U, 0x79400049U, 0UL, 0UL, 0L, "AArch64 load/store relocation has the wrong access width") ||
        !rejects(286U, 0xF9400049U, 1UL, 0UL, 0L, "Unaligned AArch64 load/store relocation") ||
        !rejects(286U, 0xF8400C49U, 0UL, 0UL, 0L, "AArch64 load/store relocation requires an unsigned-offset instruction") ||
        !rejects(299U, 0xBD800049U, 0UL, 0UL, 0L, "Invalid AArch64 SIMD load/store encoding")) {
        return 1;
    }

    if (!encodes(283U, 0x97FFFFFFU, 134217724UL, 0UL, 0L, 0x95FFFFFFUL) ||
        !encodes(282U, 0x17FFFFFFU, 0UL, 134217728UL, 0L, 0x16000000UL) ||
        !encodes(283U, 0x94000000U, 4UL, 8UL, 0L, 0x97FFFFFFUL) ||
        !encodes(257U, 0U, 0UL, 1UL, -1L, 18446744073709551615UL) ||
        !encodes(257U, 0U, 18446744073709551615UL, 1UL, 2L, 1UL) ||
        !encodes(282U, 0x14000000U, 18446744073709551612UL, 0UL, 0L, 0x17FFFFFFUL)) {
        return 1;
    }

    // PREL32 is data, its place need not have instruction alignment.
    if (!encodes(261U, 0U, 2147483648UL, 1UL, 0L, 2147483647UL) ||
        !encodes(261U, 0U, 0UL, 2147483648UL, 0L, 2147483648UL) ||
        !encodes(261U, 0U, 1UL, 3UL, 0L, 4294967294UL) ||
        !rejects(261U, 0U, 2147483648UL, 0UL, 0L, "AArch64 PREL32 relocation overflow") ||
        !rejects(261U, 0U, 0UL, 2147483649UL, 0L, "AArch64 PREL32 relocation overflow")) {
        return 1;
    }

    if (!rejects(275U, 0x90000000U, 4294967296UL, 0UL, 0L, "AArch64 ADRP relocation overflow") ||
        !rejects(275U, 0x90000000U, 0UL, 4294971392UL, 0L, "AArch64 ADRP relocation overflow") ||
        !rejects(283U, 0x94000000U, 134217728UL, 0UL, 0L, "AArch64 branch relocation overflow") ||
        !rejects(282U, 0x14000000U, 0UL, 134217732UL, 0L, "AArch64 branch relocation overflow") ||
        !rejects(282U, 0x14000000U, 1UL, 0UL, 0L, "Unaligned AArch64 branch target") ||
        !rejects(275U, 0x90000000U, 0UL, 1UL, 0L, "Unaligned AArch64 instruction relocation")) {
        return 1;
    }

    if (!rejects(275U, 0x10000000U, 0UL, 0UL, 0L, "AArch64 page relocation requires ADRP") ||
        !rejects(277U, 0x91400000U, 0UL, 0UL, 0L, "AArch64 low-12 relocation requires unshifted ADD") ||
        !rejects(312U, 0xB9400000U, 0UL, 0UL, 0L, "AArch64 GOT low-12 relocation requires 64-bit LDR") ||
        !rejects(312U, 0xF9400000U, 1UL, 0UL, 0L, "Unaligned AArch64 GOT load relocation") ||
        !rejects(283U, 0x14000000U, 0UL, 0UL, 0L, "AArch64 branch relocation has an incompatible instruction") ||
        !rejects(311U, 0x90000000U, 0UL, 0UL, 1L, "AArch64 GOT relocation requires a zero addend") ||
        !rejects(312U, 0xF9400000U, 0UL, 0UL, -1L, "AArch64 GOT relocation requires a zero addend") ||
        !rejects(1025U, 0U, 0UL, 0UL, 0L, "Unsupported AArch64 ELF relocation")) {
        return 1;
    }

    print("PASS: AArch64 ELF relocation boundaries");
    return 0;
}
