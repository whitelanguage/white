// Test: GLOBAL_CONSTANT_FOLDED_UNSIGNED_OVERFLOW
// File: tests/diagnostics/failures/test_const_folded_unsigned_overflow.wl
// Focus: An unsigned expression must fit even when both operands do.
// Expected Error: "OverflowError: Global constant overflows UInt32 valid range."


const MAX: UInt32 = 4294967295U;
const SUM: UInt32 = MAX + 1U;

func main() -> Int {
    return Int(SUM);
}
