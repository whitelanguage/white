// Test: INT128_REM_ZERO
// File: tests/diagnostics/failures/test_int128_rem_zero.wl
// Focus: Keep zero-divisor checks ahead of the software remainder hook.
// Expected Error: "RuntimeError: Division by zero"

func remainder(left: Int128, right: Int128) -> Int128 {
    return left % right;
}

func main() -> Int {
    print(remainder(-43LL, 0LL));
    return 0;
}
