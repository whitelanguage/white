// src/linker/elf/image_model.wl

struct ElfSymbolRef(object: Int = -1, symbol: Int = -1)
struct ElfNameEntry(name: ElfSymbolRef, definition: ElfSymbolRef = ElfSymbolRef(), next: Int = -1)
struct ElfNameIndex(buckets: Dict(UInt64, Int) = Dict(), entries: Vector(ElfNameEntry) = [])

struct ElfPlacement(file: Int = -1, address: UInt64 = 0UL)
struct ElfSegment(offset: Int, address: UInt64, filesz: Int, memsz: UInt64, flags: UInt32)
struct ElfLayout(
    placements: Vector(Vector(ElfPlacement)) = [],
    segments: Vector(ElfSegment) = [],
    file_size: Int = 0,
    message: String = ""
)
struct ElfImage(bytes: Vector(Byte), entry: UInt64)
struct ElfImageResult(image: Optional(ElfImage) = null, message: String = "")
