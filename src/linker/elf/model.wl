// src/linker/elf/model.wl

struct ElfSpan(offset: Int = 0, size: Int = 0)

struct ElfReloc(offset: UInt64, symbol: Int, kind: UInt32, addend: Long, record: Int, source: Int = -1)

struct ElfSection(
    name: ElfSpan,
    kind: UInt32,
    flags: UInt64,
    size: UInt64,
    alignment: UInt64,
    data: ElfSpan,
    link: UInt32,
    info: UInt32,
    entsize: UInt64,
    header: Int,
    symbols: Int = -1,
    symbol_count: Int = 0,
    extended_indices: Int = -1,
    group: Int = -1,
    relocs: Vector(ElfReloc) = []
)

struct ElfSymbol(
    name: ElfSpan,
    value: UInt64,
    size: UInt64,
    section: Int,
    binding: Int,
    kind: Int,
    visibility: Int,
    table: Int,
    index: Int,
    record: Int,
    other: Int = 0
)

// spans point into this backing buffer; section indices include SHT_NULL (0).
// special section numbers: -1 = SHN_ABS, -2 = SHN_COMMON, 0 = SHN_UNDEF.
struct ElfObject(
    bytes: Vector(Byte) = [],
    machine: UInt32 = 0U,
    osabi: Int = 0,
    abi_version: Int = 0,
    sections: Vector(ElfSection) = [],
    symbols: Vector(ElfSymbol) = []
)

enum ElfError { None, InvalidObject, UnsupportedObject }

struct ElfResult(
    object: Optional(ElfObject) = null,
    status: ElfError = ElfError.None,
    offset: Int = 0,
    message: String = ""
)
