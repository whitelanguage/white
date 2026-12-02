// src/linker/elf/dynamic_model.wl
import ElfSelection, ElfNameIndex from "image_model.wl"
import ElfImports, ElfResolved from "import_model.wl"
import ElfLifecycle from "lifecycle.wl"
import ElfFrames from "frame_model.wl"
import ElfDynamicExports from "dynamic_exports.wl"


struct ElfDynamicFixup(
    object: Int,
    section: Int,
    reloc: Int,
    target: ElfResolved,
    got: Int = -1,
    plt: Int = -1,
    relative: Bool = false,
    // .dynsym index (0 = local/undefined, >0 = .dynsym slot)
    symbol: Int = 0
)
struct ElfDynamicPlan(
    selection: ElfSelection = ElfSelection(),
    names: ElfNameIndex = ElfNameIndex(),
    imports: ElfImports = ElfImports(),
    got: Vector(ElfResolved) = [],
    // map a dynamic plan import/export ref to its final .dynsym index
    plt: Vector(Int) = [],
    import_got: Vector(Int) = [],
    got_symbols: Vector(Int) = [],
    // size of one target PLT stub jumping through its eager GOT slot
    plt_got: Vector(Int) = [],
    exports: ElfDynamicExports = ElfDynamicExports(),
    fixups: Vector(ElfDynamicFixup) = [],
    runtime: Vector(Int) = [],
    arrays: ElfLifecycle = ElfLifecycle(),
    frames: ElfFrames = ElfFrames(),
    movable: Bool = false,
    message: String = "",
    machine: UInt32 = 62U
)
struct ElfDynamicRelocs(bytes: Vector(Byte) = [], message: String = "")

func elf_plt_entry_size(machine: UInt32) -> Int {
    if (machine == 183U) { return 16; }

    return 8;
}
