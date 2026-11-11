// src/linker/elf/shared_writer.wl
import ElfObject from "model.wl"
import ElfShared from "shared_model.wl"
import ElfImageResult from "image_model.wl"
import elf_dynamic_image from "dynamic_writer.wl"


func write_shared_elf(objects: Vector(ElfObject), libraries: Vector(ElfShared), soname: String) -> ElfImageResult {
// write an ELF64 shared library (.so) with synthesized unload cleanup
    return elf_dynamic_image(objects, libraries, "", "", 0UL, true, soname);
}
