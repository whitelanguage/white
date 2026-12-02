// Test: INT128_DIV_ZERO
// File: tests/diagnostics/failures/test_int128_div_zero.wl
// Focus: Keep zero-divisor checks ahead of the software division hook.
// Expected Error: "RuntimeError: Division by zero"

func divide(left: Int128, right: Int128) -> Int128 {
    return left / right;
}

func main() -> Int {
    print(divide(-43LL, 0LL));
    return 0;
}
