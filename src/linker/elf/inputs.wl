// src/linker/elf/inputs.wl
import "sys"
import Builder from "strings"
import LinkInput, read_link_input from "../inputs.wl"
import * from "input_model.wl"
import read_elf, elf_read_u16 from "reader.wl"
import read_elf_archive, elf_archive_magic from "archive.wl"
import read_elf_shared from "shared.wl"
import parse_elf_script from "script.wl"
import elf_system_libc from "system.wl"


struct ElfSearch(
    paths: Vector(String) = [],
    sysroot: String = "",
    machine: UInt32 = 62U,
    active: Dict(String, Bool) = Dict(),
    files: Int = 0,
    bytes: UInt64 = 0UL,
    system_imports: Bool = false
)

func elf_path_sep(byte: Byte) -> Bool {
    return byte == '/' || (sys.OS == sys.Os.Windows && byte == '\\');
}

func elf_absolute_path(path: String) -> Bool {
    return path.length() > 0 && (elf_path_sep(path[0]) || (sys.OS == sys.Os.Windows &&
        path.length() >= 3 && path[1] == ':' && elf_path_sep(path[2])));
}

func elf_path_join(directory: String, name: String) -> String {
    if (directory.length() == 0) { return name; }
    if (elf_path_sep(directory[directory.length() - 1])) { return directory + name; }

    return directory + "/" + name;
}

func elf_input_directory(path: String) -> String {
    for (let at = path.length() - 1; at >= 0; at--) {
        if (elf_path_sep(path[at])) {
            if (at == 0) { return path.slice(0, 1); }
            if (sys.OS == sys.Os.Windows && at == 2 && path[1] == ':') { return path.slice(0, 3); }

            return path.slice(0, at);
        }
    }

    return ".";
}

func elf_path_under(path: String, root: String) -> Bool {
// check whether path sits under root (handling Windows separators/case)
    if (root.length() == 0 || path.length() < root.length()) { return false; }

    for (let i = 0; i < root.length(); i++) {
        let left = path[i];
        let right = root[i];
        if (elf_path_sep(left) && elf_path_sep(right)) { continue; }
        if (sys.OS == sys.Os.Windows) {
            if (left >= 'A' && left <= 'Z') { left = Byte(Int(left) + 32); }
            if (right >= 'A' && right <= 'Z') { right = Byte(Int(right) + 32); }
        }

        if (left != right) { return false; }
    }

    return path.length() == root.length() || elf_path_sep(root[root.length() - 1]) || elf_path_sep(path[root.length()]);
}

func elf_target_path(root: String, path: String) -> String {
    let at = 0;
    while (at < path.length() && path[at] == '/') {
        at++;
    }

    return elf_path_join(root, path.slice(at, path.length()));
}

func elf_find_library(name: String, paths: Vector(String)) -> LinkInput {
// search library paths in order, preferring .so over .a within each directory
    let exact = name.starts_with(":");
    let file = name;
    if exact { file = name.slice(1, name.length()); }
    if (file.length() == 0) { return LinkInput(path=name, message="Empty ELF library name"); }

    for (let c = 0; c < file.length(); c++) {
        if (file[c] == '/' || file[c] == '\\' || file[c] == ':' || file[c] == Byte(0)) {
            return LinkInput(path=name, message="ELF library name must not contain a path");
        }
    }

    for (let dir = 0; dir < paths.length(); dir++) {
        let stem = file;
        if (!exact) { stem = "lib" + file + ".so"; }
        let found = read_link_input(elf_path_join(paths[dir], stem));
        if (!found.missing) { return found; }
        if (!exact) {
            found = read_link_input(elf_path_join(paths[dir], "lib" + file + ".a"));
            if (!found.missing) { return found; }
        }
    }

    return LinkInput(path=name, message="Could not find ELF library '" + name + "' in the target search paths");
}

func elf_script_text(bytes: Vector(Byte)) -> String? {
    let buffer = Builder(bytes.length());
    for (let i = 0; i < bytes.length(); i++) {
        buffer.write_byte(bytes[i])?;
    }

    return buffer.build()?;
}

func elf_discover_file(ref search: ElfSearch, ref result: ElfInputs, request: String, origin: String, needed: Bool, depth: Int) -> Void {
// expand CLI files, -l libraries, linker scripts, and --sysroot paths in order
    if (result.message.length() != 0) { return; }
    if (depth > 64 || search.files >= 4096) {
        result.message = "ELF input expansion exceeds its file or nesting limit";
        return;
    }

    if (request.length() == 0) {
        result.message = "Empty ELF input path";
        return;
    }

    if (search.system_imports && origin.length() == 0 && request == "-lc") {
        let described = elf_system_libc(search.machine);
        if (described.library is null) {
            result.message = described.message;
            return;
        }

        result.items.append(ElfInput(ElfInputKind.Shared, "<White glibc imports>", needed, library=described.library));
        return;
    }

    let input = LinkInput(path=request);
    if (request.starts_with("-l")) {
        input = elf_find_library(request.slice(2, request.length()), search.paths);
    } else {
        let path = request;
        if (path.starts_with("=") || path.starts_with("$SYSROOT")) {
            if (search.sysroot.length() == 0) {
                result.message = "ELF input requires a sysroot";
                return;
            }

            let skip = 1;
            if (path.starts_with("$SYSROOT")) { skip = 8; }
            path = elf_target_path(search.sysroot, path.slice(skip, path.length()));
        } else if (origin.length() != 0 && path[0] == '/' && search.sysroot.length() != 0 &&
            elf_path_under(origin, search.sysroot)) {
            path = elf_target_path(search.sysroot, path);
        }
        if (origin.length() == 0 || elf_absolute_path(path)) { input = read_link_input(path); }
        else {
            input = read_link_input(elf_path_join(elf_input_directory(origin), path));
            if (input.missing) { input = read_link_input(path); }
            for (let dir = 0; input.missing && dir < search.paths.length(); dir++) {
                input = read_link_input(elf_path_join(search.paths[dir], path));
            }
        }
    }

    if (input.missing || input.message.length() != 0) {
        result.message = input.message;
        if (input.missing) { result.message = "Could not open ELF input '" + input.path + "'"; }

        return;
    }

    search.files++;
    search.bytes += UInt64(input.bytes.length());
    if (search.bytes > 1073741824UL) {
        result.message = "ELF inputs exceed the 1 GiB discovery limit";
        return;
    }

    let data = input.bytes;
    let path = input.path;
    if (data.length() >= 4 && data[0] == Byte(127) && data[1] == 'E' && data[2] == 'L' && data[3] == 'F') {
        if (data.length() >= 18 && elf_read_u16(data, 16) == 3U) {
            let decoded = read_elf_shared(data);
            if (decoded.library is null) {
                result.message = "'" + path + "': " + decoded.message;
                return;
            }

            let library = decoded.library;
            if (library.machine != search.machine) {
                result.message = "ELF shared input has a different target machine: '" + path + "'";
                return;
            }
            result.items.append(ElfInput(ElfInputKind.Shared, path, needed, library=library));
        } else {
            let decoded = read_elf(data);
            if (decoded.object is null) {
                result.message = "'" + path + "': " + decoded.message;
                return;
            }

            let object = decoded.object;
            if (object.machine != search.machine) {
                result.message = "ELF object input has a different target machine: '" + path + "'";
                return;
            }
            result.items.append(ElfInput(ElfInputKind.Object, path, needed, object=object));
        }

        return;
    }

    if (elf_archive_magic(data, "!<arch>\n") || elf_archive_magic(data, "!<thin>\n")) {
        let decoded = read_elf_archive(data);
        if (decoded.archive is null) {
            result.message = "'" + path + "': " + decoded.message;
            return;
        }

        result.items.append(ElfInput(ElfInputKind.Archive, path, needed, archive=decoded.archive));
        return;
    }

    if (data.length() > 1048576) {
        result.message = "ELF input script exceeds 1 MiB: '" + path + "'";
        return;
    }

    // leave '..' for the OS to resolve in case symlinks redirect it;
    // guard against direct cycles here (indirect loops hit the depth cap above).
    if (search.active.contains_key(path)) {
        result.message = "ELF input script cycle: '" + path + "'";
        return;
    }

    let text = "";
    text = elf_script_text(data)?;
    catch(err) {
        result.message = "ELF input is neither a supported binary nor a UTF-8 script: '" + path + "'";
        return;
    }

    let script = parse_elf_script(text, search.machine);
    if (script.message.length() != 0) {
        result.message = "'" + path + "': " + script.message;
        return;
    }

    search.active.put(path, true);
    for (let s = 0; s < script.items.length(); s++) {
        let item = script.items[s];
        if (item.group != 0) {
            let kind = ElfInputKind.GroupBegin;
            if (item.group == 2) { kind = ElfInputKind.GroupEnd; }
            result.items.append(ElfInput(kind, path, needed));
        } else {
            elf_discover_file(ref search, ref result, item.name, path, needed || item.as_needed, depth + 1);
        }

        if (result.message.length() != 0) { break; }
    }

    search.active.remove(path);
}

func discover_elf_inputs(requests: Vector(String), paths: Vector(String), sysroot: String = "", machine: UInt32 = 62U, system_imports: Bool = false) -> ElfInputs {
// search explicit -L paths before target sysroot directories
    if (machine != 62U && machine != 183U) { return ElfInputs(message="ELF discovery requires an x64 or AArch64 target"); }

    if (system_imports && (paths.length() != 0 || sysroot.length() != 0)) {
        return ElfInputs(message="Bundled ELF imports cannot override explicit target library paths");
    }

    let search = ElfSearch(machine=machine, system_imports=system_imports);

    if (sysroot.length() != 0) {
        if (!elf_absolute_path(sysroot)) { return ElfInputs(message="ELF sysroot must be an absolute host path"); }

        search.sysroot = sysroot;
    }

    for (let p = 0; p < paths.length(); p++) {
        if (paths[p].length() == 0) { return ElfInputs(message="Empty ELF library search path"); }

        let directory = paths[p];
        if (directory.starts_with("=") || directory.starts_with("$SYSROOT")) {
            if (search.sysroot.length() == 0) { return ElfInputs(message="ELF search path requires a sysroot"); }

            let skip = 1;
            if (directory.starts_with("$SYSROOT")) { skip = 8; }
            directory = elf_target_path(search.sysroot, directory.slice(skip, directory.length()));
        }

        search.paths.append(directory);
    }

    if (search.sysroot.length() != 0) {
        let arch = "x86_64-linux-gnu";
        if (machine == 183U) { arch = "aarch64-linux-gnu"; }
        let defaults = ["/lib/" + arch, "/usr/lib/" + arch, "/lib64", "/usr/lib64", "/lib", "/usr/lib"];
        for (let d = 0; d < defaults.length(); d++) {
            search.paths.append(elf_target_path(search.sysroot, defaults[d]));
        }
    }

    let result = ElfInputs();
    for (let r = 0; r < requests.length(); r++) {
        elf_discover_file(ref search, ref result, requests[r], "", false, 0);
        if (result.message.length() != 0) { return ElfInputs(message=result.message); }
    }

    return result;
}
