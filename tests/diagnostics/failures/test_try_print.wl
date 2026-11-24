// Test: TRY_PRINT
// File: tests/diagnostics/failures/test_try_print.wl
// Focus: Compiler-provided Void operations cannot bypass the try operand check.
// Expected Error: "TypeError: Cannot use '?' on a non-fallible value of type Void."

func main() -> Int {
    print("message")?;
    catch(err) { return 1; }

    return 0;
}
