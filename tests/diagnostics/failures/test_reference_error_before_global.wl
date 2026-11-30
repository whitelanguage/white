// Test: REFERENCE_ERROR_BEFORE_GLOBAL
// File: tests/diagnostics/failures/test_reference_error_before_global.wl
// Focus: A failed body check must leave later declarations at module scope.
// Expected Error: "TypeError: Cannot call 'append' while element reference 'first' is active."

func invalid() -> Int {
    let values: Vector(Int) = [1];
    let first = ref values[0];
    values.append(2);

    return first;
}

const AFTER: Int = 42;

func main() -> Int {
    return AFTER;
}
