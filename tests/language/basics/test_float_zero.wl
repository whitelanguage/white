// Test: FLOAT_ZERO_DIVISOR
// File: tests/language/basics/test_float_zero.wl
// Focus: A floating-point zero divisor is not an integer division error.


func check64(zero: Float) -> Bool {
    let positive = 1.0 / zero;
    let negative = 1.0 / -zero;
    let invalid = zero / zero;
    let rem = 1.0 % zero;

    return positive > 0.0 && positive + positive == positive &&
        negative < 0.0 && negative + negative == negative && invalid != invalid && rem != rem;
}

func check32(zero: Float32) -> Bool {
    let positive = 1.0f / zero;
    let negative = 1.0f / -zero;
    let invalid = zero / zero;
    let rem = 1.0f % zero;

    return positive > 0.0f && positive + positive == positive &&
        negative < 0.0f && negative + negative == negative && invalid != invalid && rem != rem;
}

func main() -> Int {
    if (!check64(0.0) || !check32(0.0f)) {
        print("FAIL: floating-point zero divisor");
        return 1;
    }

    print("PASS: floating-point zero divisor");
    return 0;
}
