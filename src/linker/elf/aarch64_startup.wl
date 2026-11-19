// src/linker/elf/aarch64_startup.wl
import MachineObject, MachineSection, MachineSymbol, MachineRelocation from "../../compiler/machine/object.wl"
import elf_u32 from "../../compiler/machine/elf.wl"


func elf_a64_shared_start() -> MachineObject {
// build the AArch64 __wl_dso_fini stub that tail-calls __cxa_finalize once
    let words: Vector(UInt32) = [
        0x90000001U, // adrp x1, done
        0x91000021U, // add x1, x1, :lo12:done
        0x39400022U, // ldrb w2, [x1]
        0x35000142U, // cbnz w2, return
        0x52800022U, // mov w2, #1
        0x39000022U, // strb w2, [x1]
        0x90000010U, // adrp x16, :got:__cxa_finalize
        0xF9400210U, // ldr x16, [x16, :got_lo12:__cxa_finalize]
        0xB40000B0U, // cbz x16, return
        0x90000000U, // adrp x0, __dso_handle
        0x91000000U, // add x0, x0, :lo12:__dso_handle
        0xF9400000U, // ldr x0, [x0]
        0xD61F0200U, // br x16
        0xD65F03C0U  // ret
    ];

    let code: Vector(Byte) = [];
    for (let i = 0; i < words.length(); i++) {
        elf_u32(ref code, words[i]);
    }

    let zero: Vector(Byte) = [Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0)];

    // set __wl_dso_done before calling __cxa_finalize to block re-entrant unload.
    return MachineObject(183U, [
        MachineSection(".text", code, 16, true, false),
        MachineSection(".data.__dso_handle", zero, 8, false, true),
        MachineSection(".data.__wl_dso_done", [Byte(0)], 1, false, true),
        MachineSection(".fini_array", zero, 8, false, true)
    ], [
        MachineSymbol("__wl_dso_fini", ".text", 0U, true, true),
        MachineSymbol("__wl_dso_done", ".data.__wl_dso_done", 0U, true, true),
        MachineSymbol("__dso_handle", ".data.__dso_handle", 0U, true, true),
        MachineSymbol("__cxa_finalize", "", 0U, true, false)
    ], [
        MachineRelocation(".text", 0U, 275U, "__wl_dso_done", 0L),
        MachineRelocation(".text", 4U, 277U, "__wl_dso_done", 0L),
        MachineRelocation(".text", 24U, 311U, "__cxa_finalize", 0L),
        MachineRelocation(".text", 28U, 312U, "__cxa_finalize", 0L),
        MachineRelocation(".text", 36U, 275U, "__dso_handle", 0L),
        MachineRelocation(".text", 40U, 277U, "__dso_handle", 0L),
        MachineRelocation(".data.__dso_handle", 0U, 257U, "__dso_handle", 0L),
        MachineRelocation(".fini_array", 0U, 257U, "__wl_dso_fini", 0L)
    ]);
}
