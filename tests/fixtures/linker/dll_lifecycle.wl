// tests/fixtures/linker/dll_lifecycle.wl
let ptr events: Int = nullptr;
let first: Optional(Probe) = null;
let second: Optional(Probe) = null;
let label: String = "initial";
let bundle: Optional(Bundle) = null;
let vector: Optional(Vector(Probe)) = null;
let table: Optional(Dict(Int, Probe)) = null;
let protocol: Optional(Identified) = null;
let bound: Optional(Method() -> Int) = null;
let callback: Optional(Function() -> Int) = null;
let defaults: Optional(Bundle) = Bundle(item=null, text="base");
let fixed: Optional(Probe[2]) = null;
const WIDE: UInt128 = 340282366920938463463374607431768211455ULL;
let aligned: Optional(Aligned) = Aligned(item=null, wide=WIDE);

struct Bundle(item: Optional(Probe), text: String)
struct Aligned(item: Optional(Probe), wide: UInt128)

interface Identified {
    func number() -> Int;
}

class Probe with Identified {
    let id: Int;

    init(id: Int) {
        self.id = id;
    }

    func number() -> Int {
        return self.id;
    }

    deinit() {
        if (events is nullptr) { return; }

        let at = events[0];
        events[at + 1] = self.id;
        events[0] = at + 1;
        if (events[62] == 1) {
            if ((self.id == 10 || self.id == 30) && first is !null) { events[63] = 1; }
            if (self.id == 20 && second is !null) { events[63] = 2; }
            if (self.id == 100 && check_defaults() != 0) { events[63] = 3; }
            if (self.id == 120) {
                let value = aligned;
                if (value is null) { events[63] = 4; }
                else if (value.item is !null || value.wide != WIDE) { events[63] = 5; }
            }
        }
    }
}

func make_callback() -> Function() -> Int {
    let item = Probe(90);
    func read() -> Int {
        return item.number();
    }

    return read;
}

@ExportLib
func set_events(ptr storage: Int) -> Void {
    events = storage;
}

@ExportLib
func check_defaults() -> Int {
    let value = defaults;
    if (value is null) { return -1; }
    if (value.item is !null) { return -2; }
    if (value.text != "base") { return -3; }

    return 0;
}

@ExportLib
func install(mode: Int) -> Void {
    label = "dynamic " + String(mode);
    if (mode == 0) {
        first = Probe(10);
        second = Probe(20);
    } else if (mode == 1) {
        let shared = Probe(30);
        first = shared;
        second = shared;
    } else if (mode == 2) {
        bundle = Bundle(Probe(40), "owned text");
        vector = [Probe(50), Probe(51)];
        let values: Dict(Int, Probe) = Dict();
        values.put(1, Probe(60));
        table = values;
        protocol = Probe(70);
        bound = Probe(80).number;
        callback = make_callback();
        defaults = Bundle(Probe(100), "changed");
        fixed = [Probe(110), Probe(111)];
        aligned = Aligned(Probe(120), 0ULL);
    }
}

@ExportLib
func shutdown() -> Void {
// this is an ordinary library export, no compiler-recognized name or annotation
    if (events is !nullptr) { events[60] = events[60] + 1; }

    first = null;
    second = null;
    label = "initial";
    bundle = null;
    vector = null;
    table = null;
    protocol = null;
    bound = null;
    callback = null;
    defaults = Bundle(item=null, text="base");
    fixed = null;
    aligned = Aligned(item=null, wide=WIDE);
}
