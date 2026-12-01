// src/linker/elf/startup.wl
import MachineObject, MachineSection, MachineSymbol, MachineRelocation from "../../compiler/machine/object.wl"
import X86Register, X86Opcode from "../../compiler/machine/x86_64/model.wl"
import * from "../../compiler/machine/x86_64/encoder.wl"
import x86_elf_relocations from "../../compiler/machine/x86_64/elf.wl"
import ElfObject from "model.wl"
import ElfSelection from "image_model.wl"
import elf_name_matches from "reader.wl"


func elf_start_needs_handle(objects: Vector(ElfObject), selection: ElfSelection) -> Bool {
// check whether an input CRT already defines __dso_handle
    for (let o = 0; o < objects.length(); o++) {
        let object = objects[o];
        for (let s = 0; s < object.symbols.length(); s++) {
            let symbol = object.symbols[s];
            if (!selection.kept[o][symbol.table] ||
                (symbol.section > 0 && !selection.kept[o][symbol.section])) { continue; }
            if (symbol.binding != 0 && symbol.section != 0 &&
                elf_name_matches(object, symbol.name, "__dso_handle")) {
                return false;
            }
        }
    }

    return true;
}

func elf_x86_start_relocs(code: X86CodeBuffer) -> Vector(MachineRelocation)? {
// only emit ABS/REL/GOT relocations here, never direct PLT calls.
    return x86_elf_relocations(code.relocations, [])?;
}

func elf_linux_start(with_handle: Bool = true) -> MachineObject? {
// build the x86-64 _start stub passing argc/argv/rtld_fini to __libc_start_main

    // the kernel stack has argc followed by argv; this entry has no return address.
    // RDX belongs to the loader until it reaches __libc_start_main as argument six.
    let code = x86_new_code_buffer();
    x86_xor_register_width(ref code, X86Register.RBP, X86Register.RBP, false);
    x86_mov_register64(ref code, X86Register.R9, X86Register.RDX);
    if (!x86_qword_base(ref code, X86Opcode.Mov, X86Register.RSI, X86Register.RSP, 0) ||
        !x86_qword_base(ref code, X86Opcode.Lea, X86Register.RDX, X86Register.RSP, 8) ||
        !x86_and_imm8(ref code, X86Register.RSP, -16)) {
        throw Error.InvalidArgument;
    }

    x86_sub_register_imm(ref code, X86Register.RSP, 16U, true);

    // the stack slot holds argument seven, with RSP aligned before the call.
    if (!x86_qword_base(ref code, X86Opcode.Lea, X86Register.RAX, X86Register.RSP, 8) ||
        !x86_qword_base(ref code, X86Opcode.Mov, X86Register.RAX, X86Register.RSP, 0, true)) {
        throw Error.InvalidArgument;
    }

    // zero init uses glibc's dynamic-table startup since 2.34. Older entry versions
    // expect an init callback, bind the matching version rather than letting an
    // older libc accept the symbol and fail after the executable has started.
    x86_xor_register_width(ref code, X86Register.RCX, X86Register.RCX, false);
    x86_xor_register_width(ref code, X86Register.R8, X86Register.R8, false);
    let start_main = "__libc_start_main@GLIBC_2.34";
    if (!x86_lea_symbol(ref code, X86Register.RDI, "main", 0L) || !x86_call_got(ref code, start_main)) {
        throw Error.InvalidArgument;
    }

    x86_trap(ref code);

    let start = MachineObject(62U, [MachineSection(".text", code.bytes, 16, true, false)], [
        MachineSymbol("_start", ".text", 0U, true, true),
        MachineSymbol("main", "", 0U, true, false),
        MachineSymbol(start_main, "", 0U, true, false)
    ], elf_x86_start_relocs(code)?);

    if with_handle {
        // __dso_handle is passed to __cxa_atexit (0 in executables, self-address in DSOs).
        start.sections.append(MachineSection(".data.__dso_handle", [Byte(0), Byte(0), Byte(0), Byte(0),
            Byte(0), Byte(0), Byte(0), Byte(0)], 8, false, true));
        start.symbols.append(MachineSymbol("__dso_handle", ".data.__dso_handle", 0U, true, true));
    }

    return start;
}
