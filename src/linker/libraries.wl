// src/linker/libraries.wl
import CoffArchive from "coff/archive_model.wl"
import read_archive from "coff/archive.wl"
import CoffDirectives from "coff/directives.wl"
import find_link_library from "inputs.wl"
import CoffObject from "coff/model.wl"
import coff_object_source from "coff/diagnostics.wl"


struct LinkLibraries(
    archives: Vector(CoffArchive) = [],
    paths: Vector(String) = [],
    default_keys: Vector(String) = [],
    supplied: Dict(String, Bool) = Dict(),
    cursor: Int = 0
)

func discover_default_libraries(ref libs: LinkLibraries, directives: CoffDirectives, paths: Vector(String), verbose: Bool, objects: Vector(CoffObject)) -> Bool {
// track visited library keys so cyclic /DEFAULTLIB directives terminate
    while (libs.cursor < directives.libraries.length()) {
        let request = directives.libraries[libs.cursor];
        libs.cursor++;
        if (directives.no_libraries || directives.excluded.contains_key(request.key)) { continue; }
        if (libs.cursor > 4096) {
            print("LinkError: Too many COFF default library requests.");
            return false;
        }

        let input = find_link_library(request.name, paths);
        if (input.message.length() != 0) {
            print("LinkError: Default library '" + request.name + "' from " + coff_object_source(objects, request.object) + ": " + input.message);
            return false;
        }

        if (libs.supplied.contains_key(input.path)) { continue; }
        let decoded = read_archive(input.bytes);
        if (decoded.archive is null) {
            print("LinkError: '" + input.path + "': " + decoded.message + " at byte " + decoded.offset);
            return false;
        }

        let archive: CoffArchive = decoded.archive;
        archive.source = input.path;
        libs.archives.append(archive);
        libs.paths.append(input.path);
        libs.default_keys.append(request.key);
        libs.supplied.put(input.path, true);
        if verbose { print("Found default library: " + input.path); }
    }

    return true;
}

func active_link_libraries(libs: LinkLibraries, directives: CoffDirectives) -> Vector(Bool) {
// respect late /NODEFAULTLIB exclusions without dropping already-loaded members
    let enabled: Vector(Bool) = [];
    for (let i = 0; i < libs.default_keys.length(); i++) {
        let key = libs.default_keys[i];
        enabled.append(key.length() == 0 || (!directives.no_libraries && !directives.excluded.contains_key(key)));
    }

    return enabled;
}
