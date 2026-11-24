// Test: VOID_TRY_CALLS
// File: tests/language/errors/test_void_try_calls.wl
// Focus: Void calls stay infallible, Void? calls retain success and catch behavior.

error Failure { Rejected }
let completed: Int = 0;

func plain() -> Void { completed++; }
func checked(fail: Bool) -> Void? {
    if fail { throw Failure.Rejected; }

    completed++;
}

class Worker {
    func plain() -> Void { completed++; }
    func checked(fail: Bool) -> Void? {
        checked(fail)?;
    }
}

func propagated() -> Void? {
    checked(false)?;
}

func main() -> Int {
    plain();
    let worker = Worker();
    worker.plain();
    let plain_func: Function() -> Void = plain;
    let plain_method: Method() -> Void = worker.plain;

    plain_func();
    plain_method();

    checked(false)?;
    catch(err) { return 1; }

    worker.checked(false)?;
    catch(err) { return 2; }

    let function: Function(Bool) -> Void? = checked;

    function(false)?;
    catch(err) { return 3; }

    let bound: Method(Bool) -> Void? = worker.checked;
    bound(false)?;
    catch(err) { return 4; }

    propagated()?;
    catch(err) { return 5; }

    let caught = 0;
    checked(true)?;
    catch(err) { caught++; }

    bound(true)?;
    catch(err) { caught++; }

    if (completed != 9 || caught != 2) { return 6; }

    print("PASS: Void and fallible Void calls");

    return 0;
}
