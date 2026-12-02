// src/compiler/machine/object.wl
enum MachineElfSectionKind {
    ProgBits = 1,
    FiniArray = 15,
}

enum MachineElfSymbolBinding {
    Local = 0,
    Global = 1,
    Weak = 2,
}

enum MachineElfSymbolType {
    Inferred = 0,
    Func = 2,
}

struct MachineSection(
    name: String,
    bytes: Vector(Byte),
    alignment: Int,
    executable: Bool,
    writable: Bool,
    elf_kind: MachineElfSectionKind = MachineElfSectionKind.ProgBits
)

struct MachineSymbol(
    name: String,
    section: String,
    offset: UInt32,
    external: Bool,
    hidden: Bool,
    elf_binding: MachineElfSymbolBinding = MachineElfSymbolBinding.Global,
    elf_type: MachineElfSymbolType = MachineElfSymbolType.Inferred
)

struct MachineRelocation(
    section: String,
    offset: UInt32,
    kind: UInt32,
    symbol: String,
    addend: Long
)

struct MachineObject(
    machine: UInt32,
    sections: Vector(MachineSection),
    symbols: Vector(MachineSymbol),
    relocations: Vector(MachineRelocation)
)
