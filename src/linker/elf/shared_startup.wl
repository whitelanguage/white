// src/linker/elf/shared_startup.wl
import * from "../../compiler/machine/object.wl"
import elf64_object from "../../compiler/machine/elf.wl"
import X86Opcode, X86Register from "../../compiler/machine/x86_64/model.wl"
import * from "../../compiler/machine/x86_64/encoder.wl"
import ElfResult from "model.wl"
import read_elf from "reader.wl"
import elf_a64_code_relocs, elf_a64_shared_code from "aarch64_startup.wl"
import elf_x86_start_relocs from "startup.wl"


func elf_x86_shared_code() -> X86CodeBuffer? {
// tail-calls __cxa_finalize with no stack frame.
    let code = x86_new_code_buffer();
    let done_flag = "__wl_dso_done";
    if (!x86_byte_symbol_imm(ref code, X86Opcode.Cmp, done_flag, Byte(0))) {
        throw Error.InvalidArgument;
    }

    let already_done = x86_jump_if_rel8(ref code, X86Opcode.Jne);

    // guard against re-entrant unload before calling __cxa_finalize.
    if (!x86_byte_symbol_imm(ref code, X86Opcode.Mov, done_flag, Byte(1)) ||
        !x86_got_symbol(ref code, X86Register.RAX, "__cxa_finalize", 0L)) {
        throw Error.InvalidArgument;
    }

    x86_test_register_width(ref code, X86Register.RAX, X86Register.RAX, true);
    let no_finalize = x86_jump_if_rel8(ref code, X86Opcode.Je);
    if (!x86_load_qword_symbol(ref code, X86Register.RDI, "__dso_handle") ||
        !x86_jump_register(ref code, X86Register.RAX)) {
        throw Error.InvalidArgument;
    }

    let done = code.bytes.length();
    x86_return(ref code);
    if (!x86_patch_rel8(ref code, already_done, done) || !x86_patch_rel8(ref code, no_finalize, done)) {
        throw Error.InvalidArgument;
    }

    return code;
}

func elf_shared_start_object(machine: UInt32) -> MachineObject? {
// build the shared-library unload MachineObject for x86-64 or AArch64
    let code_bytes: Vector(Byte) = [];
    let relocs: Vector(MachineRelocation) = [];
    let absolute = 1U;
    if (machine == 183U) {
        let arm_code = elf_a64_shared_code()?;
        code_bytes = arm_code.bytes;
        relocs = elf_a64_code_relocs(arm_code)?;
        absolute = 257U;
    } else {
        let x86_code = elf_x86_shared_code()?;
        code_bytes = x86_code.bytes;
        relocs = elf_x86_start_relocs(x86_code)?;
    }

    relocs.append(MachineRelocation(".data.__dso_handle", 0U, absolute, "__dso_handle", 0L));
    relocs.append(MachineRelocation(".fini_array", 0U, absolute, "__wl_dso_fini", 0L));
    let zero: Vector(Byte) = [Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0)];

    return MachineObject(machine, [
        MachineSection(".text", code_bytes, 16, true, false),
        MachineSection(".data.__dso_handle", zero, 8, false, true),
        MachineSection(".data.__wl_dso_done", [Byte(0)], 1, false, true),
        MachineSection(".fini_array", zero, 8, false, true, elf_kind=MachineElfSectionKind.FiniArray)
    ], [
        MachineSymbol("__wl_dso_fini", ".text", 0U, true, true, elf_binding=MachineElfSymbolBinding.Local),
        MachineSymbol("__wl_dso_done", ".data.__wl_dso_done", 0U, true, true, elf_binding=MachineElfSymbolBinding.Local),
        MachineSymbol("__dso_handle", ".data.__dso_handle", 0U, true, true),
        MachineSymbol("__cxa_finalize", "", 0U, true, false, elf_binding=MachineElfSymbolBinding.Weak,
            elf_type=MachineElfSymbolType.Func)
    ], relocs);
}

func elf_shared_start(machine: UInt32 = 62U) -> ElfResult {
// emit the ELF64 shared-library startup/cleanup object
    if (machine != 62U && machine != 183U) { return ElfResult(message="Unsupported ELF shared startup machine"); }

    let input = elf_shared_start_object(machine)?;
    catch(err) { return ElfResult(message="Cannot encode ELF shared startup instructions"); }

    let bytes = elf64_object(input)?;
    catch(err) { return ElfResult(message="Cannot encode ELF shared startup"); }

    return read_elf(bytes);
}
