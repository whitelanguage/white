// Test: SIGNED_MIN_LITERAL
// File: tests/language/types/test_signed_min_literal.wl
// Focus: The minus must count before checking the signed magnitude.


func long_min() -> Long {
    return -9_223_372_036_854_775_808L;
}

func main() -> Int {
    let narrow8: Int8 = -128;
    let narrow16: Int16 = -32768;
    let narrow32: Int = -2147483648;
    if (Int(narrow8) != -128 || Int(narrow16) != -32768 || narrow32 != -2147483647 - 1) {
        print("FAIL: narrow signed minimum literals");
        return 1;
    }

    let value: Long = -9223372036854775808L;
    let grouped: Long = -(9223372036854775808l);
    let hex: Long = -0x8000_0000_0000_0000L;
    let expected: Long = -9223372036854775807L - 1L;
    if (value != expected || grouped != expected || hex != expected || long_min() != expected) {
        print("FAIL: signed minimum literal");
        return 1;
    }

    let wide: Int128 = -170141183460469231731687303715884105728LL;
    let wide_expected: Int128 = -170141183460469231731687303715884105727LL - Int128(1);
    if (wide != wide_expected) {
        print("FAIL: Int128 minimum literal");
        return 1;
    }

    print("PASS: signed minimum literal");
    return 0;
}
