// Test: TRY_VOID_PROPAGATION
// File: tests/diagnostics/failures/test_try_void_propagation.wl
// Focus: A fallible caller cannot make an infallible call fallible.
// Expected Error: "TypeError: Cannot use '?' on a non-fallible value of type Void."

func done() -> Void {}
func caller() -> Void? {
    done()?;
}

func main() -> Int {
    caller()?;
    catch(err) { return 1; }

    return 0;
}
