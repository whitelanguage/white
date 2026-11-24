// Test: AARCH64_NARROW_CONSTANTS
// File: tests/machine/aarch64/test_narrow_constants.wl
// Focus: Constants use the same extended W-register representation as narrow loads.

import * from "../../../src/compiler/wir/model.wl"
import * from "../../../src/compiler/wir/builder.wl"
import A64Register from "../../../src/compiler/machine/aarch64/model.wl"
import a64_new_code_buffer, a64_mov_immediate from "../../../src/compiler/machine/aarch64/encoder.wl"
import a64_new_value_map, A64ValueRange from "../../../src/compiler/machine/aarch64/allocator.wl"
import a64_stack_index from "../../../src/compiler/machine/aarch64/stack.wl"
import a64_materialize from "../../../src/compiler/machine/aarch64/values.wl"


func check(bits: Int, signed: Bool, raw: UInt64, expected: UInt64) -> Bool {
    let program = new_wir_module("aarch64-unknown-linux-gnu", 64);
    let type_id = wir_unsigned_int_type(ref program, bits);
    if signed { type_id = wir_signed_int_type(ref program, bits); }
    let value = wir_const_int(ref program, type_id, UInt128(raw));
    let function = wir_add_function(ref program, "constant", [], type_id, false, WirLinkage.Internal, WirABI.White);
    let entry = wir_add_block(ref program, function, "entry", []);

    wir_return(ref program, entry, value, no_wir_location());

    let values = a64_new_value_map(ref program, [entry]);
    let homes = a64_stack_index([], A64ValueRange(0, 0));
    let output = a64_new_code_buffer();
    let register = a64_materialize(ref program, value, homes, ref values, ref output);
    let reference = a64_new_code_buffer();
    if (register == A64Register.None || !a64_mov_immediate(ref reference, register, expected, bits == 64)) { return false; }
    if (output.bytes.length() != reference.bytes.length()) { return false; }

    for (let i = 0; i < output.bytes.length(); i++) {
        if (output.bytes[i] != reference.bytes[i]) { return false; }
    }

    let size = output.bytes.length();
    if (a64_materialize(ref program, value, homes, ref values, ref output) != register || output.bytes.length() != size) {
        return false;
    }

    return true;
}

func main() -> Int {
    if (!check(8, true, 249UL, 4294967289UL) || !check(8, true, 128UL, 4294967168UL) ||
        !check(8, true, 255UL, 4294967295UL) || !check(8, true, 127UL, 127UL)) { return 1; }
    if (!check(16, true, 35536UL, 4294937296UL) || !check(16, true, 32768UL, 4294934528UL) ||
        !check(16, true, 65535UL, 4294967295UL) || !check(16, true, 32767UL, 32767UL)) { return 2; }
    if (!check(8, false, 255UL, 255UL) || !check(16, false, 65535UL, 65535UL) ||
        !check(32, true, 4294967289UL, 4294967289UL) ||
        !check(64, true, 18446744073709551609UL, 18446744073709551609UL)) { return 3; }

    print("PASS: AArch64 narrow constant materialization");

    return 0;
}
