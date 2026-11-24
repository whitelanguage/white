// Test: TRY_VOID_FUNCTION_VALUE
// File: tests/diagnostics/failures/test_try_void_function_value.wl
// Focus: The try operand rule also applies to indirect function calls.
// Expected Error: "TypeError: Cannot use '?' on a non-fallible value of type Void."

func done() -> Void {}

func main() -> Int {
    let call: Function() -> Void = done;
    call()?;
    catch(err) { return 1; }

    return 0;
}
