// src/linker/elf/archive_model.wl
import ElfSpan, ElfError, ElfObject from "model.wl"


struct ElfArchiveMember(header: Int, data: ElfSpan, name: ElfSpan)
struct ElfArchiveSymbol(name: ElfSpan, member: Int)
struct ElfArchive(
    bytes: Vector(Byte),
    members: Vector(ElfArchiveMember) = [],
    symbols: Vector(ElfArchiveSymbol) = [],
    offsets: Dict(Int, Int) = Dict()
)
struct ElfArchiveResult(archive: Optional(ElfArchive) = null, status: ElfError = ElfError.None,
    offset: Int = 0, message: String = "")
struct ElfExtraction(objects: Vector(ElfObject) = [], library: Int = -1, offset: Int = 0, message: String = "")
