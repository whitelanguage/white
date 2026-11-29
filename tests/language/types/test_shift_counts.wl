// Test: SHIFT_COUNTS
// File: tests/language/types/test_shift_counts.wl
// Focus: Legal shift counts and the results at signed and unsigned width boundaries.

let calls: Int = 0;

func count() -> Int {
    calls += 1;
    return 31;
}

func signed_right(value: Int, amount: Int) -> Int {
    return value >> amount;
}

func wide_right(value: UInt128, amount: UInt128) -> UInt128 {
    return value >> amount;
}

func widened_left(value: Int, amount: Int64) -> Int64 {
    return value << amount;
}

func left_i8(value: Int8, amount: Int8) -> Int8 {
    return value << amount;
}

func left_i16(value: Int16, amount: Int16) -> Int16 {
    return value << amount;
}

func left_u8(value: Byte, amount: Byte) -> Byte {
    return value << amount;
}

func left_u16(value: UInt16, amount: UInt16) -> UInt16 {
    return value << amount;
}

func shift_back(value: Int8, amount: Int8) -> Int8 {
    return (value << amount) >> amount;
}

func main() -> Int {
    let sign: Int = 1;
    sign <<= count();
    if (calls != 1 || signed_right(sign, 31) != -1 || signed_right(sign, 0) != -2147483648) {
        print("FAIL: signed shift boundaries");
        return 1;
    }

    let top: UInt128 = 170141183460469231731687303715884105728ULL;
    if (wide_right(top, 127ULL) != 1ULL || wide_right(top, 0ULL) != top ||
        widened_left(1, 40L) != 1099511627776L) {
        print("FAIL: wide shift boundaries");
        return 1;
    }

    if (left_i8(Int8(1), Int8(7)) != Int8(-128) || left_i16(Int16(1), Int16(15)) != Int16(-32768) ||
        shift_back(Int8(1), Int8(7)) != Int8(-1)) {
        print("FAIL: narrow signed shifts");
        return 1;
    }

    if (left_u8(Byte(129), Byte(1)) != Byte(2) || left_u16(UInt16(32769), UInt16(1)) != UInt16(2)) {
        print("FAIL: narrow unsigned shifts");
        return 1;
    }

    print("PASS: integer shift counts within the operand width");
    return 0;
}
