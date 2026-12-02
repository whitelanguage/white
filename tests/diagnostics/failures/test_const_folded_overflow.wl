// Test: GLOBAL_CONSTANT_FOLDED_OVERFLOW
// File: tests/diagnostics/failures/test_const_folded_overflow.wl
// Focus: Check the result of the expression before encoding the global value.
// Expected Error: "OverflowError: Global constant overflows Int valid range."


const SUM: Int = 2147483647 + 1;

func main() -> Int {
    return SUM;
}
