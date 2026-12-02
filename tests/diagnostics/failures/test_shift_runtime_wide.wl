// Test: SHIFT_RUNTIME_WIDE
// File: tests/diagnostics/failures/test_shift_runtime_wide.wl
// Focus: Reject a wide count even when its low limb is zero.
// Expected Error: "RuntimeError: Invalid shift count"

const HIGH_COUNT: UInt128 = 18446744073709551616ULL;

func shift(amount: UInt128) -> UInt128 {
    return 1ULL << amount;
}

func main() -> Int {
    print(shift(HIGH_COUNT));
    return 0;
}
