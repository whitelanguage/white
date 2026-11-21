// Test: INT128_REM_OVERFLOW
// File: tests/diagnostics/failures/test_int128_rem_overflow.wl
// Focus: Remainder uses the same signed division overflow rule as ordinary integers.
// Expected Error: "RuntimeError: Signed division overflow"

func remainder(left: Int128, right: Int128) -> Int128 {
    return left % right;
}

func main() -> Int {
    let min: Int128 = (-1LL) << 127LL;
    print(remainder(min, -1LL));

    return 0;
}
