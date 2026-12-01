// src/linker/elf/dynamic_relocs.wl
import * from "model.wl"
import * from "image_model.wl"
import * from "dynamic_model.wl"
import elf_common_key from "symbols.wl"
import elf_got_reloc from "got.wl"
import elf_range, elf_read_u32 from "reader.wl"
import elf_put, ElfAddress from "writer.wl"
import elf_a64_reloc_width, elf_a64_reloc_bits from "aarch64_relocs.wl"
import LINK_BUFFER_MAX, LINK_SIGNED_I32_MIN, LINK_SIGNED_I32_MAX from "../limits.wl"


func elf_defined_address(objects: Vector(ElfObject), layout: ElfLayout, names: ElfNameIndex, target: ElfSymbolRef) -> ElfAddress {
// resolve final runtime value of an already-bound relocation target
    if (target.object < 0) { return ElfAddress(); }

    let symbol = objects[target.object].symbols[target.symbol];
    if (symbol.section == -1) { return ElfAddress(symbol.value); }
    if (symbol.section == -2) {
        let common = names.common_map.lookup(elf_common_key(target));
        if (common is null) { return ElfAddress(message="ELF COMMON has no allocation"); }

        return ElfAddress(layout.commons[common]);
    }

    if (symbol.section <= 0) { return ElfAddress(message="Undefined local ELF symbol"); }

    let section = objects[target.object].sections[symbol.section];
    let place = layout.placements[target.object][symbol.section];
    if ((section.flags & 2UL) == 0UL) { return ElfAddress(message="ELF relocation references a non-allocated section"); }
    if (place.address == 0UL) { return ElfAddress(message="ELF relocation references a discarded local symbol"); }

    return ElfAddress(place.address + symbol.value);
}

func elf_signed_bits(value: Long) -> UInt64 {
    if (value >= 0L) { return UInt64(value); }

    // negating INT64_MIN is not representable in Long.

    return ~UInt64(-(value + 1L));
}

func elf_relocation_bits(value: Int128, kind: UInt32) -> ElfAddress {
    let modulus = Int128(18446744073709551615UL) + Int128(1);
    if (value < Int128(0)) { value += modulus; }
    else if (value >= modulus) { value -= modulus; }
    if (kind == 10U) {
        if (value > Int128(4294967295UL)) { return ElfAddress(message="ELF unsigned 32-bit relocation overflow"); }
    } else if (kind != 1U) {
        if (value >= Int128(9223372036854775807UL) + Int128(1)) { value -= modulus; }
        if (value < Int128(LINK_SIGNED_I32_MIN) || value > Int128(LINK_SIGNED_I32_MAX)) {
            return ElfAddress(message="ELF signed 32-bit relocation overflow");
        }
    }

    if (value < Int128(0)) { return ElfAddress(4294967296UL - UInt64(-value)); }

    return ElfAddress(UInt64(value));
}

func elf_dynamic_rela(bytes: Vector(Byte), address: UInt64, symbol: Int, kind: UInt32, addend: Long) -> Void {
    let at = bytes.length();
    for (let i = 0; i < 24; i++) {
        bytes.append(Byte(0));
    }

    elf_put(bytes, at, 8, address);
    elf_put(bytes, at + 8, 8, (UInt64(symbol) << 32UL) | UInt64(kind));
    elf_put(bytes, at + 16, 8, elf_signed_bits(addend));
}

func elf_relative_rela(bytes: Vector(Byte), address: UInt64, value: UInt64, machine: UInt32 = 62U) -> Void {
// append an Elf64_Rela entry preserving the full 64-bit addend bit pattern
    let at = bytes.length();
    for (let i = 0; i < 24; i++) {
        bytes.append(Byte(0));
    }

    elf_put(bytes, at, 8, address);
    let kind = 8UL;
    if (machine == 183U) { kind = 1027UL; }
    elf_put(bytes, at + 8, 8, kind);
    elf_put(bytes, at + 16, 8, value);
}

func elf_apply_dynamic(objects: Vector(ElfObject), plan: ElfDynamicPlan, layout: ElfLayout, got: ElfPlacement, plt: ElfPlacement, bytes: Vector(Byte)) -> ElfDynamicRelocs {
// apply static link-time relocations, emit GOT/PLT stubs, and collect dynamic .rela.dyn entries
    if (plan.message.length() != 0) { return ElfDynamicRelocs(message=plan.message); }
    if (plan.machine != 62U && plan.machine != 183U) {
        return ElfDynamicRelocs(message="Unsupported ELF dynamic target machine");
    }

    let plt_size = elf_plt_entry_size(plan.machine);
    let glob_dat = 6U;
    let abs64 = 1U;

    if (plan.machine == 183U) {
        glob_dat = 1025U;
        abs64 = 257U;
    }

    if (plan.got.length() > LINK_BUFFER_MAX / 8 || plan.plt.length() > LINK_BUFFER_MAX / plt_size ||
        (plan.got.length() != 0 && (got.file < 0 || !elf_range(bytes.length(), UInt64(got.file), UInt64(plan.got.length()), 8))) ||
        (plan.plt.length() != 0 && (plt.file < 0 || !elf_range(bytes.length(), UInt64(plt.file), UInt64(plan.plt.length()), plt_size)))) {
        return ElfDynamicRelocs(message="ELF dynamic GOT or PLT is outside image storage");
    }

    let result = ElfDynamicRelocs();
    for (let g = 0; g < plan.got.length(); g++) {
        let target = plan.got[g];
        let address = elf_defined_address(objects, layout, plan.names, target.definition);
        if (address.message.length() != 0) { return ElfDynamicRelocs(message=address.message); }

        elf_put(bytes, got.file + g * 8, 8, address.value);
        if (plan.got_symbols[g] > 0) {
            // populate eager GOT slots via R_*_GLOB_DAT; no lazy PLT resolver needed.
            elf_dynamic_rela(result.bytes, got.address + UInt64(g) * 8UL, plan.got_symbols[g], glob_dat, 0L);
        } else if (plan.movable && target.definition.object >= 0 &&
            objects[target.definition.object].symbols[target.definition.symbol].section != -1) {
            elf_relative_rela(result.bytes, got.address + UInt64(g) * 8UL, address.value, plan.machine);
        }
    }

    for (let p = 0; p < plan.plt.length(); p++) {
        let slot = plan.plt_got[p];
        if (slot < 0) { return ElfDynamicRelocs(message="ELF PLT entry has no GOT slot"); }

        let at = plt.file + p * plt_size;
        if (plan.machine == 183U) {
            let pc = plt.address + UInt64(p) * UInt64(plt_size);
            let target = got.address + UInt64(slot) * 8UL;
            // jump via IP0 (X16), which AAPCS64 reserves for veneers so args stay intact.
            let page = elf_a64_reloc_bits(311U, 0x90000010U, target, pc, 0L);
            let low = elf_a64_reloc_bits(312U, 0xF9400210U, target, pc + 4UL, 0L);

            if (page.message.length() != 0) { return ElfDynamicRelocs(message=page.message); }
            if (low.message.length() != 0) { return ElfDynamicRelocs(message=low.message); }

            elf_put(bytes, at, 4, page.bits);
            elf_put(bytes, at + 4, 4, low.bits);
            elf_put(bytes, at + 8, 4, 0xD61F0200UL);
            elf_put(bytes, at + 12, 4, 0xD503201FUL);

            continue;
        }

        let displacement = elf_relocation_bits(Int128(got.address + UInt64(slot) * 8UL) - Int128(plt.address + UInt64(p) * 8UL + 6UL), 2U);
        if (displacement.message.length() != 0) { return ElfDynamicRelocs(message=displacement.message); }

        // ff 25 disp32, followed by a two-byte NOP. The stub only jumps, it preserves ABI arguments.
        bytes[at] = Byte(255);
        bytes[at + 1] = Byte(37);
        elf_put(bytes, at + 2, 4, displacement.value);
        bytes[at + 6] = Byte(102);
        bytes[at + 7] = Byte(144);
    }

    for (let f = 0; f < plan.fixups.length(); f++) {
        let fixup = plan.fixups[f];
        let reloc = objects[fixup.object].sections[fixup.section].relocs[fixup.reloc];
        let place = layout.placements[fixup.object][fixup.section];
        let width = 4;
        if (reloc.kind == 1U) { width = 8; }
        if (plan.machine == 183U) {
            width = elf_a64_reloc_width(reloc.kind);
            if (width == 0) { return ElfDynamicRelocs(message="Unsupported AArch64 ELF relocation"); }
        }

        if (place.file < 0 || !elf_range(bytes.length(), UInt64(place.file) + reloc.offset, 1UL, width)) {
            return ElfDynamicRelocs(message="ELF relocation field is outside image storage");
        }

        let address = ElfAddress();
        if (fixup.plt >= 0) { address.value = plt.address + UInt64(fixup.plt) * UInt64(plt_size); }
        else if (fixup.got >= 0) { address.value = got.address + UInt64(fixup.got) * 8UL; }
        else if (fixup.symbol > 0) {
            if (plan.machine == 183U && ((place.address + reloc.offset) & 7UL) != 0UL) {
                return ElfDynamicRelocs(message="Unaligned AArch64 dynamic relocation");
            }
            elf_put(bytes, place.file + Int(reloc.offset), 8, 0UL);
            elf_dynamic_rela(result.bytes, place.address + reloc.offset, fixup.symbol, abs64, reloc.addend);
            continue;
        } else {
            address = elf_defined_address(objects, layout, plan.names, fixup.target.definition);
            if (plan.machine == 183U && reloc.kind == 261U && fixup.target.definition.object < 0 &&
                objects[fixup.object].symbols[reloc.symbol].binding == 2) {
                // for PREL32 against an undefined weak symbol, S is P.
                address.value = place.address + reloc.offset;
            }
        }

        if (address.message.length() != 0) { return ElfDynamicRelocs(message=address.message); }
        if (plan.machine == 183U) {
            let at = place.file + Int(reloc.offset);
            let word = 0U;
            if (width == 4) { word = elf_read_u32(bytes, at); }
            let patched = elf_a64_reloc_bits(reloc.kind, word, address.value, place.address + reloc.offset, reloc.addend);
            if (patched.message.length() != 0) { return ElfDynamicRelocs(message=patched.message); }

            elf_put(bytes, at, width, patched.bits);
            if (fixup.relative) {
                if (((place.address + reloc.offset) & 7UL) != 0UL) {
                    return ElfDynamicRelocs(message="Unaligned AArch64 dynamic relocation");
                }

                elf_relative_rela(result.bytes, place.address + reloc.offset, patched.bits, plan.machine);
            }

            continue;
        }

        let value = Int128(address.value) + Int128(reloc.addend);
        if (reloc.kind == 2U || reloc.kind == 4U || elf_got_reloc(reloc.kind)) { value -= Int128(place.address + reloc.offset); }
        let bits = elf_relocation_bits(value, reloc.kind);
        if (bits.message.length() != 0) { return ElfDynamicRelocs(message=bits.message); }

        elf_put(bytes, place.file + Int(reloc.offset), width, bits.value);
        if (fixup.relative) {
            elf_relative_rela(result.bytes, place.address + reloc.offset, bits.value);
        }
    }

    return result;
}
