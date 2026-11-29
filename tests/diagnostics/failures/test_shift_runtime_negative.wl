// Test: SHIFT_RUNTIME_NEGATIVE
// File: tests/diagnostics/failures/test_shift_runtime_negative.wl
// Focus: Reject a negative runtime count for compound right shift.
// Expected Error: "RuntimeError: Invalid shift count"

func shift(amount: Int) -> Int {
    let value: Int = 1;
    value >>= amount;

    return value;
}

func main(argc: Int, ptr argv: String) -> Int {
    return shift(argc - 2);
}
