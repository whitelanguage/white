// Test: TRY_VALUE
// File: tests/diagnostics/failures/test_try_value.wl
// Focus: Non-Void infallible values follow the same rule in both lowering paths.
// Expected Error: "TypeError: Cannot use '?' on a non-fallible value of type Int."

func value() -> Int { return 42; }

func main() -> Int {
    let result = value()?;
    catch(err) { return 1; }

    return result;
}
