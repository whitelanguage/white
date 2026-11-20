// src/linker/elf/shared_startup.wl
import MachineObject, MachineSection, MachineSymbol, MachineRelocation from "../../compiler/machine/object.wl"
import elf64_object from "../../compiler/machine/elf.wl"
import ElfResult from "model.wl"
import read_elf, elf_name_matches from "reader.wl"
import elf_a64_shared_start from "aarch64_startup.wl"


func elf_shared_start_object(machine: UInt32) -> MachineObject? {
    if (machine == 183U) { return elf_a64_shared_start()?; }

    // the callback tail-calls libc, so it needs neither a stack frame nor an FDE.
    // set completed before entering foreign code, recursive finalization must not
    // enter this callback again. libc owns the registration list and its locking.
    let code: Vector(Byte) = [
        Byte(0x80), Byte(0x3d), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), // cmp byte [done], 0
        Byte(0x75), Byte(0x1c),                                           // jne return
        Byte(0xc6), Byte(0x05), Byte(0), Byte(0), Byte(0), Byte(0), Byte(1), // mov byte [done], 1
        Byte(0x48), Byte(0x8b), Byte(0x05), Byte(0), Byte(0), Byte(0), Byte(0), // mov rax, [finalize GOT]
        Byte(0x48), Byte(0x85), Byte(0xc0),                                // test rax, rax
        Byte(0x74), Byte(9),                                              // je return
        Byte(0x48), Byte(0x8b), Byte(0x3d), Byte(0), Byte(0), Byte(0), Byte(0), // mov rdi, [handle]
        Byte(0xff), Byte(0xe0),                                          // jmp rax
        Byte(0xc3)
    ];

    let zero: Vector(Byte) = [Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0)];
    return MachineObject(62U, [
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
        MachineRelocation(".text", 2U, 2U, "__wl_dso_done", -5L),
        MachineRelocation(".text", 11U, 2U, "__wl_dso_done", -5L),
        MachineRelocation(".text", 19U, 9U, "__cxa_finalize", -4L),
        MachineRelocation(".text", 31U, 2U, "__dso_handle", -4L),
        MachineRelocation(".data.__dso_handle", 0U, 1U, "__dso_handle", 0L),
        MachineRelocation(".fini_array", 0U, 1U, "__wl_dso_fini", 0L)
    ]);
}

func elf_shared_start(machine: UInt32 = 62U) -> ElfResult {
// emit the ELF64 shared-library startup/cleanup object
    if (machine != 62U && machine != 183U) { return ElfResult(message="Unsupported ELF shared startup machine"); }

    let input = elf_shared_start_object(machine)?;
    catch(err) { return ElfResult(message="Cannot encode ELF shared startup instructions"); }

    let bytes = elf64_object(input)?;
    catch(err) { return ElfResult(message="Cannot encode ELF shared startup"); }

    let read = read_elf(bytes);
    if (read.object is null) { return read; }

    let object = read.object;

    // machineObject describes backend globals, CRT helpers need local binding.
    // patch the serialized records too; callers can write this object and read it
    // back without losing the array type or the optional runtime reference.
    for (let s = 0; s < object.symbols.length(); s++) {
        let symbol = object.symbols[s];
        if (elf_name_matches(object, symbol.name, "__cxa_finalize")) {
            bytes[symbol.record + 4] = Byte(34); // STB_WEAK, STT_FUNC
        } else if (elf_name_matches(object, symbol.name, "__wl_dso_fini") ||
                   elf_name_matches(object, symbol.name, "__wl_dso_done")) {
            bytes[symbol.record + 4] = Byte(symbol.kind);
        }
    }

    for (let n = 0; n < object.sections.length(); n++) {
        if (elf_name_matches(object, object.sections[n].name, ".fini_array")) {
            bytes[object.sections[n].header + 4] = Byte(15); // SHT_FINI_ARRAY
        } else if (object.sections[n].kind == 2U) {
            bytes[object.sections[n].header + 44] = Byte(3); // null symbol and two local helpers
        }
    }

    return read_elf(bytes);
}
