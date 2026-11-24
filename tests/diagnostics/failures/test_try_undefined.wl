// Test: TRY_UNDEFINED
// File: tests/diagnostics/failures/test_try_undefined.wl
// Focus: An unresolved call must not produce a second try operand or WIR error.
// Expected Error: "NameError: Undefined variable or function 'absent_call'."

func main() -> Int {
    absent_call()?;
    catch(err) { return 1; }

    return 0;
}
