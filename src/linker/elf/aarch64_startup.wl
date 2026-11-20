// src/linker/elf/aarch64_startup.wl
import MachineObject, MachineSection, MachineSymbol, MachineRelocation from "../../compiler/machine/object.wl"
import A64Register from "../../compiler/machine/aarch64/model.wl"
import * from "../../compiler/machine/aarch64/encoder.wl"
import a64_elf_reloc_type from "../../compiler/machine/aarch64/elf.wl"


func elf_a64_shared_start() -> MachineObject? {
// build the AArch64 __wl_dso_fini stub that tail-calls __cxa_finalize once
    let code = a64_new_code_buffer();
    if (!a64_symbol_address(ref code, A64Register.X1, "__wl_dso_done", 0L) ||
        !a64_load_integer(ref code, A64Register.X2, A64Register.X1, 0, 8)) {
        throw Error.InvalidArgument;
    }

    // set __wl_dso_done before calling __cxa_finalize to block re-entrant unload.
    let already_done = code.bytes.length();
    if (!a64_compare_branch(ref code, A64Register.X2, 0, true, false) ||
        !a64_mov_immediate(ref code, A64Register.X2, 1UL, false) ||
        !a64_store_integer(ref code, A64Register.X2, A64Register.X1, 0, 8) ||
        !a64_symbol_got_address(ref code, A64Register.X16, "__cxa_finalize")) {
        throw Error.InvalidArgument;
    }

    let no_finalize = code.bytes.length();
    if (!a64_compare_branch(ref code, A64Register.X16, 0, false, true) ||
        !a64_symbol_address(ref code, A64Register.X0, "__dso_handle", 0L) ||
        !a64_load_integer(ref code, A64Register.X0, A64Register.X0, 0, 64) ||
        !a64_branch_register(ref code, A64Register.X16, false)) {
        throw Error.InvalidArgument;
    }

    let done = code.bytes.length();
    if (!a64_return(ref code, A64Register.X30) ||
        !a64_patch_compare_branch(ref code, already_done, done) ||
        !a64_patch_compare_branch(ref code, no_finalize, done)) {
        throw Error.InvalidArgument;
    }

    let relocs: Vector(MachineRelocation) = [];
    for (let i = 0; i < code.relocations.length(); i++) {
        let reloc = code.relocations[i];
        let kind = a64_elf_reloc_type(reloc.kind);
        if (kind == 0U) { throw Error.InvalidArgument; }

        relocs.append(MachineRelocation(reloc.section, reloc.offset, kind, reloc.symbol, reloc.addend));
    }

    relocs.append(MachineRelocation(".data.__dso_handle", 0U, 257U, "__dso_handle", 0L));
    relocs.append(MachineRelocation(".fini_array", 0U, 257U, "__wl_dso_fini", 0L));
    let zero: Vector(Byte) = [Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0)];

    return MachineObject(183U, [
        MachineSection(".text", code.bytes, 16, true, false),
        MachineSection(".data.__dso_handle", zero, 8, false, true),
        MachineSection(".data.__wl_dso_done", [Byte(0)], 1, false, true),
        MachineSection(".fini_array", zero, 8, false, true)
    ], [
        MachineSymbol("__wl_dso_fini", ".text", 0U, true, true),
        MachineSymbol("__wl_dso_done", ".data.__wl_dso_done", 0U, true, true),
        MachineSymbol("__dso_handle", ".data.__dso_handle", 0U, true, true),
        MachineSymbol("__cxa_finalize", "", 0U, true, false)
    ], relocs);
}
