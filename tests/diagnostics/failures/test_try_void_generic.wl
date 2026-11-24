// Test: TRY_VOID_GENERIC
// File: tests/diagnostics/failures/test_try_void_generic.wl
// Focus: Generic instance results receive the same try operand check.
// Expected Error: "TypeError: Cannot use '?' on a non-fallible value of type Void."

func consume<T>(value: T) -> Void {}

func main() -> Int {
    consume(42)?;
    catch(err) { return 1; }

    return 0;
}
