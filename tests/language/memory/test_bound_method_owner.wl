// tests/language/memory/test_bound_method_owner.wl
let dropped: Int = 0;

interface Value {
    func number() -> Int;
}

class Probe with Value {
    func number() -> Int { return 7; }
    func same<T>(value: T) -> T { return value; }
    deinit() { dropped += 1; }
}

func make() -> Value { return Probe(); }

func class_method() -> Int {
    let bound = Probe().number;
    return bound();
}

func interface_method() -> Int {
    let bound: Method() -> Int = make().number;
    return bound();
}

func generic_method() -> Int {
    let bound: Method(Int) -> Int = Probe().same<Int>;
    return bound(7);
}

func discard_method() -> Void {
    Probe().number;
    make().number;
    Probe().same<Int>;
}

func borrowed_class() -> Int {
    let receiver = Probe();
    let bound = receiver.number;
    let copy = bound;

    return copy();
}

func borrowed_interface() -> Int {
    let receiver: Value = Probe();
    let bound: Method() -> Int = receiver.number;
    let copy = bound;

    return copy();
}

func make_bound() -> Method() -> Int {
    return Probe().number;
}

func escaping_method() -> Int {
    let bound = make_bound();
    return bound();
}

func main() -> Int {
    if (class_method() != 7 || dropped != 1) { return 1; }
    if (interface_method() != 7 || dropped != 2) { return 2; }
    if (generic_method() != 7 || dropped != 3) { return 3; }

    discard_method();
    if (dropped != 6) { return 4; }
    if (borrowed_class() != 7 || dropped != 7) { return 5; }
    if (borrowed_interface() != 7 || dropped != 8) { return 6; }
    if (escaping_method() != 7 || dropped != 9) { return 7; }

    print("PASS: bound methods own temporary receivers until their last release");

    return 0;
}
