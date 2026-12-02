// src/linker/elf/shared_writer.wl
import ElfObject from "model.wl"
import ElfShared from "shared_model.wl"
import ElfImageResult from "image_model.wl"
import elf_dynamic_image from "dynamic_writer.wl"
import elf_select_groups from "groups.wl"
import elf_start_needs_handle from "startup.wl"
import elf_shared_start from "shared_startup.wl"


func write_shared_elf(objects: Vector(ElfObject), libraries: Vector(ElfShared), soname: String, machine: UInt32 = 62U) -> ElfImageResult {
// write an ELF64 shared library (.so) with synthesized unload cleanup
    let selection = elf_select_groups(objects);
    if (selection.message.length() != 0) { return ElfImageResult(message=selection.message); }
    if (!elf_start_needs_handle(objects, selection)) {
        return elf_dynamic_image(objects, libraries, "", "", 0UL, true, soname, machine);
    }

    let start = elf_shared_start(machine);
    if (start.object is null) { return ElfImageResult(message=start.message); }

    // .fini_array executes in reverse order, so placing CRT first makes user
    // destructors run before __wl_dso_fini—matching standard crtbegin/crtend order.
    let inputs: Vector(ElfObject) = [start.object];

    for (let i = 0; i < objects.length(); i++) {
        inputs.append(objects[i]);
    }

    return elf_dynamic_image(inputs, libraries, "", "", 0UL, true, soname, machine);
}
