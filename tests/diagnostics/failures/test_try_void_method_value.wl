// Test: TRY_VOID_METHOD_VALUE
// File: tests/diagnostics/failures/test_try_void_method_value.wl
// Focus: An indirect method keeps its declared infallible result.
// Expected Error: "TypeError: Cannot use '?' on a non-fallible value of type Void."

class Worker {
    func done() -> Void {}
}

func main() -> Int {
    let worker = Worker();
    let call: Method() -> Void = worker.done;
    call()?;
    catch(err) { return 1; }

    return 0;
}
