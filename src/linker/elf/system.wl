// src/linker/elf/system.wl
import ElfSpan, ElfSymbol from "model.wl"
import ElfShared, ElfSharedSymbol, ElfVersion, ElfSharedResult from "shared_model.wl"


func __elf_system_name(ref library: ElfShared, text: String) -> ElfSpan {
    let name = ElfSpan(library.bytes.length(), text.length());
    for (let i = 0; i < text.length(); i++) {
        library.bytes.append(text[i]);
    }

    library.bytes.append(Byte(0));

    return name;
}

func elf_system_libc(machine: UInt32) -> ElfSharedResult {
// build a synthetic libc.so/libm.so stub from the standard library import contract
    if (machine != 62U && machine != 183U) {
        return ElfSharedResult(message="No bundled glibc imports for this ELF machine");
    }

    // stub DSOs hold only symbol and version names (no code or vaddrs)
    // so the standard resolver and dynamic writer can handle them uniformly.
    let library = ElfShared(machine=machine);
    library.soname = __elf_system_name(ref library, "libc.so.6");
    let baseline = "GLIBC_2.2.5";
    if (machine == 183U) { baseline = "GLIBC_2.17"; }
    let base_name = __elf_system_name(ref library, baseline);
    let entry_name = __elf_system_name(ref library, "GLIBC_2.34");

    library.versions.append(ElfVersion(2, base_name, ElfSpan(), 0, true));
    library.versions.append(ElfVersion(3, entry_name, ElfSpan(), 0, true));
    library.version_map.put(2, 0);
    library.version_map.put(3, 1);

    // keep in sync with internal/platform/posix.wl and ELF startup hooks;
    // custom extern "C" symbols still require explicit -l flags.
    let names = [
        "malloc", "calloc", "realloc", "free", "write", "read", "getenv", "system", "exit",
        "__errno_location", "getpid", "fork", "execvp", "waitpid", "_exit", "fopen", "fclose",
        "fread", "fwrite", "fseek", "ftell", "rewind", "remove", "rename", "chmod", "__cxa_finalize", "__libc_start_main"
    ];
    for (let i = 0; i < names.length(); i++) {
        let name = __elf_system_name(ref library, names[i]);
        let version = 2;
        if (names[i] == "__libc_start_main") { version = 3; }
        library.symbols.append(ElfSharedSymbol(ElfSymbol(name, 0UL, 0UL, 1, 1, 2, 0, 0, i, 0), version));
    }

    return ElfSharedResult(library=library);
}
