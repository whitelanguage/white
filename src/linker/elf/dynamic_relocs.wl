// src/linker/elf/dynamic_relocs.wl
import * from "model.wl"
import * from "image_model.wl"
import * from "dynamic_model.wl"
import elf_common_key from "symbols.wl"
import elf_got_reloc from "got.wl"
import elf_range from "reader.wl"
import elf_put, ElfAddress from "writer.wl"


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
        if (value < Int128(-2147483647L - 1L) || value > Int128(2147483647L)) {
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

func elf_relative_rela(bytes: Vector(Byte), address: UInt64, value: UInt64) -> Void {
// append an Elf64_Rela entry preserving the full 64-bit addend bit pattern
    let at = bytes.length();
    for (let i = 0; i < 24; i++) {
        bytes.append(Byte(0));
    }

    elf_put(bytes, at, 8, address);
    elf_put(bytes, at + 8, 8, 8UL);
    elf_put(bytes, at + 16, 8, value);
}

func elf_apply_dynamic(objects: Vector(ElfObject), plan: ElfDynamicPlan, layout: ElfLayout, got: ElfPlacement, plt: ElfPlacement, bytes: Vector(Byte)) -> ElfDynamicRelocs {
// apply static link-time relocations, emit GOT/PLT stubs, and collect dynamic .rela.dyn entries
    if (plan.message.length() != 0) { return ElfDynamicRelocs(message=plan.message); }
    if (plan.got.length() > 2147483647 / 8 || plan.plt.length() > 2147483647 / 8 ||
        (plan.got.length() != 0 && (got.file < 0 || !elf_range(bytes.length(), UInt64(got.file), UInt64(plan.got.length()), 8))) ||
        (plan.plt.length() != 0 && (plt.file < 0 || !elf_range(bytes.length(), UInt64(plt.file), UInt64(plan.plt.length()), 8)))) {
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
            elf_dynamic_rela(result.bytes, got.address + UInt64(g) * 8UL, plan.got_symbols[g], 6U, 0L);
        } else if (plan.movable && target.definition.object >= 0 &&
            objects[target.definition.object].symbols[target.definition.symbol].section != -1) {
            elf_relative_rela(result.bytes, got.address + UInt64(g) * 8UL, address.value);
        }
    }

    for (let p = 0; p < plan.plt.length(); p++) {
        let slot = plan.plt_got[p];
        if (slot < 0) { return ElfDynamicRelocs(message="ELF PLT entry has no GOT slot"); }

        let at = plt.file + p * 8;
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
        if (place.file < 0 || !elf_range(bytes.length(), UInt64(place.file) + reloc.offset, 1UL, width)) {
            return ElfDynamicRelocs(message="ELF relocation field is outside image storage");
        }

        let address = ElfAddress();
        if (fixup.plt >= 0) { address.value = plt.address + UInt64(fixup.plt) * 8UL; }
        else if (fixup.got >= 0) { address.value = got.address + UInt64(fixup.got) * 8UL; }
        else if (fixup.symbol > 0) {
            elf_put(bytes, place.file + Int(reloc.offset), 8, 0UL);
            elf_dynamic_rela(result.bytes, place.address + reloc.offset, fixup.symbol, 1U, reloc.addend);
            continue;
        } else {
            address = elf_defined_address(objects, layout, plan.names, fixup.target.definition);
        }

        if (address.message.length() != 0) { return ElfDynamicRelocs(message=address.message); }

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
