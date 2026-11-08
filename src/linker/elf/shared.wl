// src/linker/elf/shared.wl
import * from "shared_model.wl"
import elf_shared_headers, elf_shared_symbols from "shared_tables.wl"
import elf_shared_versions from "shared_versions.wl"


func read_elf_shared(bytes: Vector(Byte)) -> ElfSharedResult {
// decode an ELF64 shared library (.so) for symbol/version resolution
    let library = ElfShared(bytes=bytes);
    let header = elf_shared_headers(ref library);
    if (header.message.length() != 0) { return header; }

    let symbols = elf_shared_symbols(ref library);
    if (symbols.message.length() != 0) { return symbols; }

    let versions = elf_shared_versions(ref library);
    if (versions.message.length() != 0) { return versions; }

    return ElfSharedResult(library=library);
}
