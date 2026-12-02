// src/linker/elf/order_model.wl
import ElfObject from "model.wl"
import ElfShared from "shared_model.wl"
import ElfArchive from "archive_model.wl"
import ElfNameIndex, ElfSelection from "image_model.wl"
import ElfLinkIndex, ElfExportSlots, ElfImports from "import_model.wl"


struct ElfArchiveIndex(
    archive: ElfArchive,
    source: Int,
    providers: Dict(Int, Vector(Int)) = Dict(),
    loaded: Vector(Int) = [],
    decoded: Vector(Optional(ElfObject)) = []
)

struct ElfOrderState(
    objects: Vector(ElfObject) = [],
    object_inputs: Vector(Int) = [],
    object_members: Vector(Int) = [],
    selection: ElfSelection = ElfSelection(),
    signatures: ElfNameIndex = ElfNameIndex(),
    names: ElfNameIndex = ElfNameIndex(),
    index: ElfLinkIndex = ElfLinkIndex(),
    work: Vector(Int) = [],
    queued: Dict(Int, Bool) = Dict(),
    ordinary: Dict(Int, Bool) = Dict(),
    shared: Dict(Int, Bool) = Dict(),
    archives: Vector(ElfArchiveIndex) = [],
    archive_ids: Vector(Int) = [],
    exports: Vector(ElfExportSlots) = [],
    input_sources: Vector(Int) = [],
    done: Vector(Bool) = [],
    groups: Vector(Int) = [],
    libraries: Vector(ElfShared) = [],
    library_inputs: Vector(Int) = [],
    library_ids: Vector(Int) = [],
    sonames: Dict(Int, Bool) = Dict(),
    dependencies: Dict(Int, Bool) = Dict(),
    machine: UInt32 = 62U,
    message: String = ""
)

struct ElfOrdered(
    objects: Vector(ElfObject) = [],
    object_inputs: Vector(Int) = [],
    object_members: Vector(Int) = [],
    libraries: Vector(ElfShared) = [],
    library_inputs: Vector(Int) = [],
    imports: ElfImports = ElfImports(),
    message: String = ""
)
