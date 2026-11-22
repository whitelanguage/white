// src/linker/elf/driver.wl
import "sys"
import Builder from "strings"
import ExternLibrary from "../../compiler/context.wl"
import ElfObject from "model.wl"
import read_elf from "reader.wl"
import ElfInput, ElfInputKind from "input_model.wl"
import discover_elf_inputs from "inputs.wl"
import resolve_ordered_elf from "ordered.wl"
import elf_select_groups from "groups.wl"
import elf_linux_start, elf_start_needs_handle from "startup.wl"
import elf_a64_linux_start from "aarch64_startup.wl"
import write_dynamic_elf from "dynamic_writer.wl"
import write_shared_elf from "shared_writer.wl"
import ElfImageResult from "image_model.wl"
import elf64_object from "../../compiler/machine/elf.wl"
import write_link_output from "../driver.wl"


extern func chmod(path: AnyPtr, mode: UInt32) -> Int from "C";

func linux_output_name(path: String) -> String {
    for (let at = path.length() - 1; at >= 0; at--) {
        if (path[at] == '/' || (sys.OS == sys.Os.Windows && path[at] == '\\')) {
            return path.slice(at + 1, path.length());
        }
    }

    return path;
}

func link_linux(bytes: Vector(Byte), extra_files: Vector(String), output: String, shared: Bool, verbose: Bool, paths: Vector(String), libraries: Vector(ExternLibrary), sysroot: String) -> Bool {
// link an ELF64 executable or shared library from machine output and target libraries
    let decoded = read_elf(bytes);
    if (decoded.object is null) {
        print("LinkError: Generated Linux ELF object: " + decoded.message);
        return false;
    }

    let primary: ElfObject = decoded.object;
    let machine = primary.machine;
    if (machine != 62U && machine != 183U) {
        print("LinkError: Generated ELF object is not Linux x64 or AArch64.");
        return false;
    }

    let requests: Vector(String) = [];
    for (let i = 0; i < extra_files.length(); i++) {
        requests.append(extra_files[i]);
    }

    // declarations from both platform modules are loaded; only emitted undefined symbols need providers.
    let undefined: Dict(String, Bool) = Dict();
    for (let s = 0; s < primary.symbols.length(); s++) {
        let symbol = primary.symbols[s];
        if (symbol.section != 0 || symbol.binding == 0 || symbol.name.size == 0) { continue; }
        let name = Builder(symbol.name.size);

        for (let b = 0; b < symbol.name.size; b++) {
            name.write_byte(primary.bytes[symbol.name.offset + b])?;
        }
        catch(err) {
            print("LinkError: Could not read ELF symbol name.");
            return false;
        }

        let text = name.build()?;
        catch(err) {
            print("LinkError: Could not read ELF symbol name.");
            return false;
        }

        undefined.put(text, true);
    }

    let supplied: Dict(String, Bool) = Dict();
    for (let lib = 0; lib < libraries.length(); lib++) {
        let declaration = libraries[lib];
        if (!undefined.contains_key(declaration.symbol) || supplied.contains_key(declaration.library)) { continue; }
        let name = declaration.library;
        if (name == "C") { name = "c"; }
        if (name.ends_with(".a")) { name = ":" + name; }
        requests.append("-l" + name);
        supplied.put(declaration.library, true);
    }

    let bundled = sysroot.length() == 0 && paths.length() == 0;
    if (!bundled) { requests.append("-lm"); }

    requests.append("-lc");

    // explicit -L / --sysroot searches are authoritative; default SDK-free links
    // rely on the built-in glibc import contract across all hosts.
    let root = sysroot;
    if (!bundled && root.length() == 0 && sys.OS == sys.Os.Linux &&
        ((machine == 62U && sys.ARCH == sys.Arch.X86_64) ||
         (machine == 183U && sys.ARCH == sys.Arch.AArch64))) {
        root = "/";
    }

    let discovered = discover_elf_inputs(requests, paths, root, machine, bundled);
    if (discovered.message.length() != 0) {
        print("LinkError: " + discovered.message);
        return false;
    }

    let inputs: Vector(ElfInput) = [ElfInput(ElfInputKind.Object, "<generated>", object=primary)];
    for (let item = 0; item < discovered.items.length(); item++) {
        inputs.append(discovered.items[item]);
    }

    let entry = "main";
    if shared { entry = ""; }
    let selected = resolve_ordered_elf(inputs, entry, machine);
    if (selected.message.length() != 0) {
        print("LinkError: " + selected.message);
        return false;
    }

    let linked = ElfImageResult();
    if shared {
        linked = write_shared_elf(selected.objects, selected.libraries, linux_output_name(output), machine);
    } else {
        let groups = elf_select_groups(selected.objects);
        if (groups.message.length() != 0) {
            print("LinkError: " + groups.message);
            return false;
        }

        let with_handle = elf_start_needs_handle(selected.objects, groups);
        let startup: Vector(Byte) = [];
        if (machine == 183U) {
            startup = elf64_object(elf_a64_linux_start(with_handle)?)?;
        } else {
            startup = elf64_object(elf_linux_start(with_handle))?;
        }
        catch(err) {
            print("LinkError: Could not encode Linux startup.");
            return false;
        }

        let start = read_elf(startup);
        if (start.object is null) {
            print("LinkError: " + start.message);
            return false;
        }

        let objects: Vector(ElfObject) = [start.object];
        for (let o = 0; o < selected.objects.length(); o++) {
            objects.append(selected.objects[o]);
        }
        let interpreter = "/lib64/ld-linux-x86-64.so.2";
        if (machine == 183U) { interpreter = "/lib/ld-linux-aarch64.so.1"; }
        linked = write_dynamic_elf(objects, selected.libraries, interpreter, machine=machine);
    }

    if (linked.image is null) {
        print("LinkError: " + linked.message);
        return false;
    }

    let image = linked.image;
    if verbose {
        let arch = "x64";
        if (machine == 183U) { arch = "AArch64"; }
        print("Linking Linux ", arch, " ELF image with White", sep="");
    }

    if (!write_link_output(output, image.bytes)) { return false; }

    // isolate the POSIX target call behind a compile-time OS guard so Windows builds drop it.
    if (sys.OS == sys.Os.Linux) {
        if (!shared) {
            let name: Vector(Byte) = [];
            for (let byte = 0; byte < output.length(); byte++) {
                name.append(output[byte]);
            }

            name.append(Byte(0));
            if (chmod(AnyPtr(ref name[0]), 493U) != 0) {
                print("LinkError: Could not set executable permissions on '" + output + "'.");
                return false;
            }
        }
    }

    return true;
}
