// Test: COFF_BIGOBJ_BOUNDS
// File: tests/linker/test_coff_bigobj.wl
// Focus: Header and symbol strides remain checked for truncated and malformed bigobj inputs.
import CoffError from "../../src/linker/coff/model.wl"
import read_coff from "../../src/linker/coff/reader.wl"
import coff_emit_u16, coff_emit_u32, coff_emit_name from "../../src/compiler/machine/x86_64/coff.wl"


func fixture() -> Vector(Byte) {
    let bytes: Vector(Byte) = [];
    coff_emit_u16(ref bytes, 0U);
    coff_emit_u16(ref bytes, 65535U);
    coff_emit_u16(ref bytes, 2U);
    coff_emit_u16(ref bytes, 34404U);
    coff_emit_u32(ref bytes, 0U);
    coff_emit_u32(ref bytes, 0xD1BAA1C7U);
    coff_emit_u32(ref bytes, 0x4BA9BAEEU);
    coff_emit_u32(ref bytes, 0xF6FA20AFU);
    coff_emit_u32(ref bytes, 0xB8DCA46AU);
    for (let field = 0; field < 4; field++) { coff_emit_u32(ref bytes, 0U); }

    coff_emit_u32(ref bytes, 1U);
    coff_emit_u32(ref bytes, 102U);
    coff_emit_u32(ref bytes, 1U);

    coff_emit_name(ref bytes, ".text", 8);
    coff_emit_u32(ref bytes, 0U);
    coff_emit_u32(ref bytes, 0U);
    coff_emit_u32(ref bytes, 6U);
    coff_emit_u32(ref bytes, 96U);
    coff_emit_u32(ref bytes, 0U);
    coff_emit_u32(ref bytes, 0U);
    coff_emit_u16(ref bytes, 0U);
    coff_emit_u16(ref bytes, 0U);
    coff_emit_u32(ref bytes, 0x60500020U);
    bytes.append(Byte(184));
    coff_emit_u32(ref bytes, 42U);
    bytes.append(Byte(195));

    coff_emit_name(ref bytes, "answer", 8);
    coff_emit_u32(ref bytes, 0U);
    coff_emit_u32(ref bytes, 1U);
    coff_emit_u16(ref bytes, 32U);
    bytes.append(Byte(2));
    bytes.append(Byte(0));
    coff_emit_u32(ref bytes, 4U);

    return bytes;
}

func prefix(bytes: Vector(Byte), size: Int) -> Vector(Byte) {
    let copy: Vector(Byte) = [];
    for (let i = 0; i < size; i++) { copy.append(bytes[i]); }

    return copy;
}

func main() -> Int {
    let bytes = fixture();
    let good = read_coff(bytes);
    if (good.status != CoffError.None || good.object is null || bytes.length() != 126) { return 1; }

    for (let size = 0; size < bytes.length(); size++) {
        let result = read_coff(prefix(bytes, size));
        if (result.status == CoffError.None || result.object is !null) { return 2; }
    }

    let state = 12345U;
    for (let trial = 0; trial < 2000; trial++) {
        let copy = prefix(bytes, bytes.length());
        for (let change = 0; change < 4; change++) {
            state = state * 1664525U + 1013904223U;
            let offset = Int(state % UInt32(copy.length()));
            state = state * 1664525U + 1013904223U;
            copy[offset] = Byte(state & 255U);
        }

        let result = read_coff(copy);
        if ((result.status == CoffError.None) != (result.object is !null)) { return 3; }
    }

    print("PASS: bigobj truncation, symbol strides and malformed counts");
    return 0;
}
