// src/linker/elf/shared_model.wl
import ElfSpan, ElfSymbol, ElfError from "model.wl"


struct ElfLoad(address: UInt64, data: ElfSpan, memsz: UInt64)
struct ElfVersion(index: Int, name: ElfSpan, file: ElfSpan, flags: Int, definition: Bool)
struct ElfSharedSymbol(symbol: ElfSymbol, version: Int = 1, hidden_version: Bool = false)
struct ElfVersionScan(hashes: Dict(Int, UInt32) = Dict(), bytes: UInt64 = 0UL)

struct ElfShared(
    bytes: Vector(Byte) = [],
    machine: UInt32 = 0U,
    loads: Vector(ElfLoad) = [],
    tags: Dict(Long, UInt64) = Dict(),
    strings: ElfSpan = ElfSpan(),
    string_ends: Vector(Int) = [],
    soname: ElfSpan = ElfSpan(),
    interpreter: ElfSpan = ElfSpan(),
    needed: Vector(ElfSpan) = [],
    versions: Vector(ElfVersion) = [],
    version_map: Dict(Int, Int) = Dict(),
    symbols: Vector(ElfSharedSymbol) = []
)

struct ElfSharedResult(
    library: Optional(ElfShared) = null,
    status: ElfError = ElfError.None,
    offset: Int = 0,
    message: String = ""
)
