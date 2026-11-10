// src/linker/elf/dynamic_model.wl
import ElfSelection, ElfNameIndex from "image_model.wl"
import ElfImports, ElfResolved from "import_model.wl"
import ElfLifecycle from "lifecycle.wl"


struct ElfDynamicFixup(
    object: Int,
    section: Int,
    reloc: Int,
    target: ElfResolved,
    got: Int = -1,
    plt: Int = -1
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
    message: String = ""
)
struct ElfDynamicRelocs(bytes: Vector(Byte) = [], message: String = "")
