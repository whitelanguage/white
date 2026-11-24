// Test: TRY_VOID
// File: tests/diagnostics/failures/test_try_void.wl
// Focus: An infallible Void call still needs a source diagnostic for '?'.
// Expected Error: "TypeError: Cannot use '?' on a non-fallible value of type Void."

func done() -> Void {}

func main() -> Int {
    done()?;
    catch(err) { return 1; }

    return 0;
}
