// src/linker/elf/aarch64_relocs.wl
import LINK_SIGNED_I32_MIN, LINK_SIGNED_I32_MAX from "../limits.wl"


struct ElfA64Reloc(bits: UInt64 = 0UL, message: String = "")

func elf_a64_ldst_scale(kind: UInt32) -> Int {
    if (kind == 278U) { return 0; }
    if (kind == 284U) { return 1; }
    if (kind == 285U) { return 2; }
    if (kind == 286U) { return 3; }
    if (kind == 299U) { return 4; }

    return -1;
}

func elf_a64_reloc_width(kind: UInt32) -> Int {
    if (kind == 257U) { return 8; }
    if (kind == 261U || kind == 275U || kind == 277U || kind == 282U || kind == 283U || kind == 311U || kind == 312U ||
        elf_a64_ldst_scale(kind) >= 0) {
        return 4;
    }

    return 0;
}

func elf_a64_delta(target: UInt64, place: UInt64) -> Int128 {
// sign-extend 64-bit wrapping ELF displacement to Int128
    let delta = Int128(target) - Int128(place);
    let modulus = Int128(18446744073709551615UL) + Int128(1);
    if (delta >= Int128(9223372036854775807UL) + Int128(1)) { delta -= modulus; }
    else if (delta < -Int128(9223372036854775807UL) - Int128(1)) { delta += modulus; }

    return delta;
}

func elf_a64_reloc_bits(kind: UInt32, word: UInt32, address: UInt64, place: UInt64, addend: Long) -> ElfA64Reloc {
// patch one AArch64 static ELF relocation
    let modulus = Int128(18446744073709551615UL) + Int128(1);
    let target = Int128(address) + Int128(addend);
    if (target < Int128(0)) { target += modulus; }
    else if (target >= modulus) { target -= modulus; }
    let bits = UInt64(target);

    if (kind == 257U) { return ElfA64Reloc(bits); }
    if (kind == 261U) {
        let delta = elf_a64_delta(bits, place);
        if (delta < Int128(LINK_SIGNED_I32_MIN) || delta > Int128(LINK_SIGNED_I32_MAX)) {
            return ElfA64Reloc(message="AArch64 PREL32 relocation overflow");
        }
        if (delta < Int128(0)) { delta += Int128(4294967296UL); }

        return ElfA64Reloc(UInt64(delta));
    }

    if (elf_a64_reloc_width(kind) == 0) {
        return ElfA64Reloc(message="Unsupported AArch64 ELF relocation");
    }
    if ((place & 3UL) != 0UL) {
        return ElfA64Reloc(message="Unaligned AArch64 instruction relocation");
    }

    // GOT entries store S; ABI requires addend == 0.
    if ((kind == 311U || kind == 312U) && addend != 0L) {
        return ElfA64Reloc(message="AArch64 GOT relocation requires a zero addend");
    }

    let scale = elf_a64_ldst_scale(kind);
    if (scale >= 0) {
        if ((word & 0x3B000000U) != 0x39000000U) {
            return ElfA64Reloc(message="AArch64 load/store relocation requires an unsigned-offset instruction");
        }

        let size = Int(word >> 30U);

        if ((word & 0x04000000U) != 0U && (word & 0x00800000U) != 0U) {
            if (size != 0) { return ElfA64Reloc(message="Invalid AArch64 SIMD load/store encoding"); }

            size = 4;
        }

        if (size != scale) { return ElfA64Reloc(message="AArch64 load/store relocation has the wrong access width"); }

        let low = UInt32(bits & 4095UL);
        if ((low & ((1U << UInt32(scale)) - 1U)) != 0U) {
            return ElfA64Reloc(message="Unaligned AArch64 load/store relocation");
        }

        return ElfA64Reloc(UInt64((word & ~0x003FFC00U) | ((low >> UInt32(scale)) << 10U)));
    }

    if (kind == 275U || kind == 311U) {
        if ((word & 0x9F000000U) != 0x90000000U) {
            return ElfA64Reloc(message="AArch64 page relocation requires ADRP");
        }

        // compute Page(S+A) - Page(P) separately so low-bit carries update the page.
        let pages = elf_a64_delta(bits & ~4095UL, place & ~4095UL) >> Int128(12);
        if (pages < Int128(-1048576) || pages > Int128(1048575)) {
            return ElfA64Reloc(message="AArch64 ADRP relocation overflow");
        }
        if (pages < Int128(0)) { pages += Int128(2097152); }
        let imm = UInt32(pages);
        let encoded = (word & ~0x60FFFFE0U) | ((imm & 3U) << 29U) | ((imm >> 2U) << 5U);

        return ElfA64Reloc(UInt64(encoded));
    }

    if (kind == 277U || kind == 312U) {
        let low = UInt32(bits & 4095UL);
        if (kind == 277U) {
            if ((word & 0x7FC00000U) != 0x11000000U) {
                return ElfA64Reloc(message="AArch64 low-12 relocation requires unshifted ADD");
            }
        } else {
            if ((word & 0xFFC00000U) != 0xF9400000U) {
                return ElfA64Reloc(message="AArch64 GOT low-12 relocation requires 64-bit LDR");
            }
            if ((low & 7U) != 0U) {
                return ElfA64Reloc(message="Unaligned AArch64 GOT load relocation");
            }
            low >>= 3U;
        }

        return ElfA64Reloc(UInt64((word & ~0x003FFC00U) | (low << 10U)));
    }

    let opcode = 0x14000000U;
    if (kind == 283U) { opcode = 0x94000000U; }
    if ((word & 0xFC000000U) != opcode) {
        return ElfA64Reloc(message="AArch64 branch relocation has an incompatible instruction");
    }
    if ((bits & 3UL) != 0UL) {
        return ElfA64Reloc(message="Unaligned AArch64 branch target");
    }

    let delta = elf_a64_delta(bits, place);
    if (delta < Int128(-134217728) || delta > Int128(134217724)) {
        return ElfA64Reloc(message="AArch64 branch relocation overflow");
    }
    if (delta < Int128(0)) { delta += Int128(268435456); }

    return ElfA64Reloc(UInt64(opcode | UInt32(delta >> Int128(2))));
}
