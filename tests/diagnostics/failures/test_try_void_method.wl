// Test: TRY_VOID_METHOD
// File: tests/diagnostics/failures/test_try_void_method.wl
// Focus: A Void method cannot create a catch failure edge.
// Expected Error: "TypeError: Cannot use '?' on a non-fallible value of type Void."

class Worker {
    func done() -> Void {}
}

func main() -> Int {
    let worker = Worker();
    worker.done()?;
    catch(err) { return 1; }

    return 0;
}
