// src/linker/elf/import_model.wl
import ElfSpan from "model.wl"
import ElfSymbolRef from "image_model.wl"


struct ElfSharedRef(library: Int = -1, symbol: Int = -1)
struct ElfExportSlots(slots: Vector(Int) = [], symbols: Vector(Int) = [], message: String = "")
struct ElfLinkName(source: Int, name: ElfSpan, version: ElfSpan = ElfSpan())
struct ElfLinkEntry(
    name: ElfLinkName,
    definition: ElfSymbolRef = ElfSymbolRef(),
    shared: ElfSharedRef = ElfSharedRef(),
    next: Int = -1,
    local: Bool = false,
    strong: Bool = false
)
struct ElfLinkIndex(
    buffers: Vector(Vector(Byte)) = [],
    hashes: Vector(Dict(UInt64, UInt64)) = [],
    buckets: Dict(UInt64, Int) = Dict(),
    entries: Vector(ElfLinkEntry) = [],
    bytes: UInt64 = 0UL,
    limit: UInt64 = 0UL,
    message: String = ""
)
struct ElfResolved(definition: ElfSymbolRef = ElfSymbolRef(), import_id: Int = -1)
struct ElfImports(
    bindings: Dict(UInt64, ElfResolved) = Dict(),
    imports: Vector(ElfSharedRef) = [],
    weak: Vector(Bool) = [],
    reference: ElfSymbolRef = ElfSymbolRef(),
    message: String = ""
)
