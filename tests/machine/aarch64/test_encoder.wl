// Test: AARCH64_ENCODER
// File: tests/machine/aarch64/test_encoder.wl
// Focus: Encode the fixed-width integer, move, branch and return instructions used by initial lowering.

import * from "../../../src/compiler/machine/aarch64/model.wl"
import * from "../../../src/compiler/machine/aarch64/encoder.wl"


func read_u32(bytes: Vector(Byte), offset: Int) -> UInt32 {
    return UInt32(bytes[offset]) |
        (UInt32(bytes[offset + 1]) << 8U) |
        (UInt32(bytes[offset + 2]) << 16U) |
        (UInt32(bytes[offset + 3]) << 24U);
}

func main() -> Int {
    let code: A64CodeBuffer = a64_new_code_buffer();

    if (!a64_mov_wide(ref code, A64Register.X0, 42U, 0, false, true) ||
        !a64_mov_wide(ref code, A64Register.X0, 1U, 16, true, true) ||
        !a64_add_register(ref code, A64Register.X0, A64Register.X0, A64Register.X1, true) ||
        !a64_sub_immediate(ref code, A64Register.SP, A64Register.SP, 16, true) ||
        !a64_add_immediate(ref code, A64Register.SP, A64Register.SP, 16, true) ||
        !a64_branch(ref code, -4, false) ||
        !a64_return(ref code, A64Register.X30)) {
        print("FAIL: a valid AArch64 instruction was rejected");
        return 1;
    }

    let expected: Vector(UInt32) = [
        0xD2800540U,
        0xF2A00020U,
        0x8B010000U,
        0xD10043FFU,
        0x910043FFU,
        0x17FFFFFFU,
        0xD65F03C0U
    ];
    let i: Int = 0;
    while (i < expected.length()) {
        if (read_u32(code.bytes, i * 4) != expected[i]) {
            print("FAIL: unexpected AArch64 instruction word at ", i);
            return 1;
        }

        i++;
    }

    if (!a64_add_immediate(ref code, A64Register.X0, A64Register.X1, 4096, true) ||
        read_u32(code.bytes, expected.length() * 4) != 0x91400420U) {
        print("FAIL: shifted ADD immediate was not encoded");
        return 1;
    }

    if (a64_add_immediate(ref code, A64Register.X0, A64Register.X1, 4097, true) ||
        a64_branch(ref code, 2, false) ||
        a64_mov_register(ref code, A64Register.SP, A64Register.X0, true)) {
        print("FAIL: an invalid AArch64 encoding was accepted");
        return 1;
    }

    if (!a64_branch_symbol(ref code, "puts", true) || code.relocations.length() != 1 ||
        code.relocations[0].kind != A64RelocationKind.Call26 || code.relocations[0].offset != UInt32((expected.length() + 1) * 4)) {
        print("FAIL: call relocation was not recorded");
        return 1;
    }

    if (!a64_symbol_got_address(ref code, A64Register.X9, "exported_value") || code.relocations.length() != 3 ||
        code.relocations[1].kind != A64RelocationKind.GotPage21 ||
        code.relocations[2].kind != A64RelocationKind.GotOffset12 ||
        code.relocations[1].addend != 0L || code.relocations[2].addend != 0L) {
        print("FAIL: GOT address relocations were not recorded");
        return 1;
    }

    let branches = a64_new_code_buffer();
    if (!a64_compare_branch(ref branches, A64Register.X2, 40, true, false) ||
        !a64_compare_branch(ref branches, A64Register.X16, 20, false, true) ||
        !a64_compare_branch(ref branches, A64Register.X30, -4, true, true) ||
        !a64_compare_branch(ref branches, A64Register.ZR, -1048576, false, false) ||
        !a64_compare_branch(ref branches, A64Register.X0, 1048572, false, true) ||
        read_u32(branches.bytes, 0) != 0x35000142U ||
        read_u32(branches.bytes, 4) != 0xB40000B0U ||
        read_u32(branches.bytes, 8) != 0xB5FFFFFEU ||
        read_u32(branches.bytes, 12) != 0x3480001FU ||
        read_u32(branches.bytes, 16) != 0xB47FFFE0U) {
        print("FAIL: compare branch encoding");
        return 1;
    }

    let length = branches.bytes.length();
    if (a64_compare_branch(ref branches, A64Register.SP, 0, false, true) ||
        a64_compare_branch(ref branches, A64Register.None, 0, false, true) ||
        a64_compare_branch(ref branches, A64Register.V0, 0, false, true) ||
        a64_compare_branch(ref branches, A64Register.X0, 2, false, true) ||
        a64_compare_branch(ref branches, A64Register.X0, -1048580, false, true) ||
        a64_compare_branch(ref branches, A64Register.X0, 1048576, false, true) ||
        branches.bytes.length() != length) {
        print("FAIL: invalid compare branch changed the code buffer");
        return 1;
    }

    // patch both directions after emission, including a replacement of a nonzero immediate.
    if (!a64_patch_compare_branch(ref branches, 0, 16) ||
        !a64_patch_compare_branch(ref branches, 4, 0) ||
        !a64_patch_compare_branch(ref branches, 8, 8) ||
        read_u32(branches.bytes, 0) != 0x35000082U ||
        read_u32(branches.bytes, 4) != 0xB4FFFFF0U ||
        read_u32(branches.bytes, 8) != 0xB500001EU ||
        a64_patch_compare_branch(ref branches, -4, 0) ||
        a64_patch_compare_branch(ref branches, 2, 0) ||
        a64_patch_compare_branch(ref branches, length, 0) ||
        a64_patch_compare_branch(ref branches, 0, -4) ||
        a64_patch_compare_branch(ref branches, 0, 2) ||
        a64_patch_compare_branch(ref branches, 0, length + 4) ||
        read_u32(branches.bytes, 0) != 0x35000082U) {
        print("FAIL: compare branch target patch");
        return 1;
    }

    if (!a64_return(ref branches, A64Register.X30) ||
        a64_patch_compare_branch(ref branches, length, 0) ||
        read_u32(branches.bytes, length) != 0xD65F03C0U) {
        print("FAIL: compare branch patch accepted another instruction");
        return 1;
    }

    print("PASS: AArch64 instruction encoding");
    return 0;
}
