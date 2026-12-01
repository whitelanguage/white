// src/linker/coff/model.wl

const COFF_MACHINE_AMD64: UInt32 = 0x8664U;
const PE_DOS_SIGNATURE: UInt32 = 0x5A4DU;

struct CoffSpan(offset: Int = 0, size: Int = 0)

struct CoffReloc(offset: UInt32, symbol: Int, kind: UInt32)

struct CoffSection(
    name: CoffSpan,
    size: UInt32,
    address: UInt32,
    data: CoffSpan,
    flags: UInt32,
    alignment: Int,
    relocs: Vector(CoffReloc),
    lines: CoffSpan,
    selection: UInt32 = 0U,
    leader: Int = -1,
    parent: Int = -1,
    root: Int = -1,
    selected: Bool = false,
    discarded: Bool = false,
    collected: Bool = false
)

struct CoffSymbol(
    name: CoffSpan,
    value: UInt32,
    section: Int,
    type: UInt32,
    storage: Byte,
    table_index: Int,
    aux: CoffSpan,
    weak_target: Int = -1,
    weak_search: UInt32 = 0U
)

// spans across decoded tables point into this backing buffer;
// callers must keep it immutable for the lifetime of the CoffObject.
struct CoffObject(
    bytes: Vector(Byte) = [],
    sections: Vector(CoffSection) = [],
    symbols: Vector(CoffSymbol) = [],
    symbol_map: Vector(Int) = [],
    timestamp: UInt32 = 0U,
    flags: UInt32 = 0U,
    source: String = "",
    symbol_size: Int = 18
)

enum CoffError {
    None,
    InvalidObject,
    UnsupportedObject
}

struct CoffResult(
    object: Optional(CoffObject) = null,
    status: CoffError = CoffError.None,
    offset: Int = 0,
    message: String = ""
)
