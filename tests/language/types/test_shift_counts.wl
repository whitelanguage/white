// Test: SHIFT_COUNTS
// File: tests/language/types/test_shift_counts.wl
// Focus: Variable and suffixed shift counts at legal boundary values.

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

    print("PASS: integer shift counts within the operand width");
    return 0;
}
