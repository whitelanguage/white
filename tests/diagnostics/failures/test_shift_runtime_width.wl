// Test: SHIFT_RUNTIME_WIDTH
// File: tests/diagnostics/failures/test_shift_runtime_width.wl
// Focus: Reject an unsigned runtime count equal to the bit width.
// Expected Error: "RuntimeError: Invalid shift count"

func shift(amount: UInt32) -> UInt32 {
    return 1U << amount;
}

func main(argc: Int, ptr argv: String) -> Int {
    print(shift(UInt32(argc) + 31U));
    return 0;
}
