// src/linker/elf/startup.wl
import MachineObject, MachineSection, MachineSymbol, MachineRelocation from "../../compiler/machine/object.wl"


func elf_linux_start() -> MachineObject {
// build the x86-64 _start stub passing argc/argv/rtld_fini to __libc_start_main
    // the kernel stack has argc followed by argv; this entry has no return address.
    // RDX belongs to the loader until it reaches __libc_start_main as argument six.
    let code: Vector(Byte) = [
        Byte(0x31), Byte(0xed),                                         // xor ebp, ebp
        Byte(0x49), Byte(0x89), Byte(0xd1),                             // mov r9, rdx
        Byte(0x48), Byte(0x8b), Byte(0x34), Byte(0x24),                 // mov rsi, [rsp]
        Byte(0x48), Byte(0x8d), Byte(0x54), Byte(0x24), Byte(8),        // lea rdx, [rsp+8]
        Byte(0x48), Byte(0x83), Byte(0xe4), Byte(0xf0),                 // and rsp, -16
        Byte(0x48), Byte(0x83), Byte(0xec), Byte(16),                   // sub rsp, 16
        Byte(0x48), Byte(0x8d), Byte(0x44), Byte(0x24), Byte(8),        // lea rax, [rsp+8]
        Byte(0x48), Byte(0x89), Byte(0x04), Byte(0x24),                 // mov [rsp], rax
        Byte(0x31), Byte(0xc9),                                         // xor ecx, ecx
        Byte(0x45), Byte(0x31), Byte(0xc0),                             // xor r8d, r8d
        Byte(0x48), Byte(0x8d), Byte(0x3d), Byte(0), Byte(0), Byte(0), Byte(0),
        Byte(0xff), Byte(0x15), Byte(0), Byte(0), Byte(0), Byte(0),
        Byte(0x0f), Byte(0x0b)                                        // ud2, libc must not return
    ];

    // reference main via RIP-relative LEA and __libc_start_main via GOT.
    // the stack slot holds argument seven, with RSP aligned before the call.
    // zero init uses glibc's dynamic-table startup since 2.34. Older entry versions
    // expect an init callback, bind the matching version rather than letting an
    // older libc accept the symbol and fail after the executable has started.

    return MachineObject(62U, [MachineSection(".text", code, 16, true, false)], [
        MachineSymbol("_start", ".text", 0U, true, true),
        MachineSymbol("main", "", 0U, true, false),
        MachineSymbol("__libc_start_main@GLIBC_2.34", "", 0U, true, false)
    ], [
        MachineRelocation(".text", 39U, 2U, "main", -4L),
        MachineRelocation(".text", 45U, 9U, "__libc_start_main@GLIBC_2.34", -4L)
    ]);
}
