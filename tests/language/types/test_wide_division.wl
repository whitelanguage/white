// Test: WIDE_DIVISION
// File: tests/language/types/test_wide_division.wl
// Focus: Signed magnitudes must survive checked conversions in the division runtime.

func check_division(left: Int128, right: Int128, quotient: Int128, remainder: Int128) -> Bool {
    return left / right == quotient && left % right == remainder;
}

func check_signs(left: Int128, right: Int128, quotient: Int128, remainder: Int128) -> Bool {
    return check_division(left, right, quotient, remainder) &&
           check_division(-left, right, -quotient, -remainder) &&
           check_division(left, -right, -quotient, remainder) &&
           check_division(-left, -right, quotient, -remainder);
}

func main() -> Int {
    if (!check_signs(4294967296LL, 4096LL, 1048576LL, 0LL) ||
        !check_signs(43LL, 6LL, 7LL, 1LL) ||
        !check_signs(3LL, 7LL, 0LL, 3LL) ||
        !check_signs(0LL, 7LL, 0LL, 0LL) ||
        !check_signs(43LL, 1LL, 43LL, 0LL)) {
        print("FAIL: signed Int128 division and remainder");
        return 1;
    }

    // both operands span two limbs, including a nonzero remainder larger than UInt64.
    if (!check_signs(1267650600228229401496703217721LL, 36893488147419103235LL,
                    34359738367LL, 36893488044339900476LL)) {
        print("FAIL: full-width signed division");
        return 1;
    }

    let min: Int128 = (-1LL) << 127LL;
    let max: Int128 = -(min + 1LL);
    if (!check_division(min, 1LL, min, 0LL) ||
        !check_division(min, 2LL, -(1LL << 126LL), 0LL) ||
        !check_division(min, -2LL, 1LL << 126LL, 0LL) ||
        !check_division(min, min, 1LL, 0LL) ||
        !check_division(max, min, 0LL, max) ||
        !check_division(min, max, -1LL, -1LL) ||
        !check_division(min, -max, 1LL, -1LL) ||
        !check_signs(max, 1LL, max, 0LL)) {
        print("FAIL: Int128 minimum and maximum");
        return 1;
    }

    let unsigned_max: UInt128 = ~0ULL;
    if (unsigned_max / 3ULL != 113427455640312821154458202477256070485ULL ||
        unsigned_max % 3ULL != 0ULL || unsigned_max / unsigned_max != 1ULL ||
        unsigned_max % unsigned_max != 0ULL) {
        print("FAIL: unsigned division regression");
        return 1;
    }

    let failures = 0;
    let negative: Int128 = -1LL;
    let unsigned = UInt128(negative)?;
    catch(err) {
        if (err != Error.Overflow) { return 1; }

        failures++;
    }

    let signed = Int128(unsigned_max)?;
    catch(err) {
        if (err != Error.Overflow) { return 1; }

        failures++;
    }

    if (failures != 2) {
        print("FAIL: division must not weaken numeric conversion checks");
        return 1;
    }

    print("PASS: checked Int128 division runtime");
    return 0;
}
