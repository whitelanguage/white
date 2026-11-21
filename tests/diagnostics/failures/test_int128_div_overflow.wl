// Test: INT128_DIV_OVERFLOW
// File: tests/diagnostics/failures/test_int128_div_overflow.wl
// Focus: Reject the one signed quotient that cannot fit Int128 before the runtime call.
// Expected Error: "RuntimeError: Signed division overflow"

func divide(left: Int128, right: Int128) -> Int128 {
    return left / right;
}

func main() -> Int {
    let min: Int128 = (-1LL) << 127LL;
    print(divide(min, -1LL));

    return 0;
}
