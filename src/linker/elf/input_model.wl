// src/linker/elf/input_model.wl
import ElfObject from "model.wl"
import ElfArchive from "archive_model.wl"
import ElfShared from "shared_model.wl"


enum ElfInputKind { Object, Archive, Shared, GroupBegin, GroupEnd }

struct ElfInput(
    kind: ElfInputKind,
    path: String,
    as_needed: Bool = false,
    object: Optional(ElfObject) = null,
    archive: Optional(ElfArchive) = null,
    library: Optional(ElfShared) = null
)
struct ElfInputs(items: Vector(ElfInput) = [], message: String = "")

struct ElfScriptToken(text: String, quoted: Bool = false)
struct ElfScriptTokens(items: Vector(ElfScriptToken) = [], message: String = "")
struct ElfScriptRef(name: String = "", group: Int = 0, as_needed: Bool = false)
struct ElfScript(items: Vector(ElfScriptRef) = [], message: String = "")
