// src/linker/elf/dynamic_model.wl
import ElfSelection, ElfNameIndex from "image_model.wl"
import ElfImports, ElfResolved from "import_model.wl"
import ElfLifecycle from "lifecycle.wl"
import ElfFrames from "frame_model.wl"


struct ElfDynamicFixup(
    object: Int,
    section: Int,
    reloc: Int,
    target: ElfResolved,
    got: Int = -1,
    plt: Int = -1,
    relative: Bool = false
)
struct ElfDynamicPlan(
    selection: ElfSelection = ElfSelection(),
    names: ElfNameIndex = ElfNameIndex(),
    imports: ElfImports = ElfImports(),
    got: Vector(ElfResolved) = [],
    plt: Vector(Int) = [],
    import_got: Vector(Int) = [],
    fixups: Vector(ElfDynamicFixup) = [],
    runtime: Vector(Int) = [],
    arrays: ElfLifecycle = ElfLifecycle(),
    frames: ElfFrames = ElfFrames(),
    movable: Bool = false,
    message: String = ""
)
struct ElfDynamicRelocs(bytes: Vector(Byte) = [], message: String = "")
