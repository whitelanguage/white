// src/linker/driver.wl
import "file"
import CoffObject from "coff/model.wl"
import read_coff from "coff/reader.wl"
import CoffArchive from "coff/archive_model.wl"
import read_archive from "coff/archive.wl"
import ArchiveSelection, begin_archive_work, resume_archive_work, extract_archives from "coff/extract.wl"
import coff_collect_directives from "coff/directives.wl"
import LinkLibraries, discover_default_libraries, active_link_libraries from "libraries.wl"
import PeImport, PeExport, PeOptions, PeImage, PeResource from "pe/model.wl"
import is_rc_name, read_rc, rc_resource_size from "rc.wl"
import write_pe from "pe/writer.wl"
import write_import_library from "pe/library.wl"
import LinkInput, is_archive_name, read_link_input, find_link_library from "inputs.wl"
import LinkOutput, write_link_outputs from "output.wl"
import coff_link_diagnostic from "coff/diagnostics.wl"
import LINK_BUFFER_MAX from "limits.wl"


func windows_implib_path(output: String) -> String {
    let len = output.length();
    if (len >= 4 && output[len - 4] == '.' && (output[len - 3] == 'd' || output[len - 3] == 'D') &&
        (output[len - 2] == 'l' || output[len - 2] == 'L') && (output[len - 1] == 'l' || output[len - 1] == 'L')) {
        return output.slice(0, len - 4) + ".lib";
    }

    return output + ".lib";
}

func link_windows(bytes: Vector(Byte), extra_files: Vector(String), imports: Vector(PeImport), exports: Vector(PeExport), output: String, shared: Bool, verbose: Bool, library_paths: Vector(String), libraries: Vector(String), gc_sections: Bool = false, windows_gui: Bool = false) -> Bool {
// decode all inputs before touching the output file so errors leave any existing image intact
    let objects: Vector(CoffObject) = [];
    let archives: Vector(CoffArchive) = [];
    let archive_paths: Vector(String) = [];
    let generated = read_coff(bytes);
    if (generated.object is null) {
        print("LinkError: Generated COFF object at byte " + generated.offset + ": " + generated.message);
        return false;
    }

    let primary: CoffObject = generated.object;
    primary.source = "<machine output>";
    objects.append(primary);

    let inputs: Vector(LinkInput) = [];
    let supplied: Dict(String, Bool) = Dict();
    let resources: Vector(PeResource) = [];
    let next_icon = 1U;
    let resource_size = 0L;

    for (let extra = 0; extra < extra_files.length(); extra++) {
        if (is_rc_name(extra_files[extra])) {
            let loaded = read_rc(extra_files[extra], next_icon);
            if (loaded.message.length() != 0) {
                print("LinkError: " + loaded.message);
                return false;
            }

            if (loaded.resources.length() > 65535 - resources.length()) {
                print("LinkError: PE resource count exceeds 65535 in '" + extra_files[extra] + "'");
                return false;
            }

            resource_size += rc_resource_size(loaded.resources);
            if (resource_size > Long(LINK_BUFFER_MAX)) {
                print("LinkError: Resource payload exceeds the image range in '" + extra_files[extra] + "'");
                return false;
            }

            for (let item = 0; item < loaded.resources.length(); item++) { resources.append(loaded.resources[item]); }

            next_icon = loaded.next_icon;
            continue;
        }

        let input = read_link_input(extra_files[extra]);
        if (input.missing || input.message.length() != 0) {
            let message = input.message;
            if (input.missing) { message = "Could not open '" + input.path + "'."; }
            print("LinkError: " + message);

            return false;
        }

        inputs.append(input);
        supplied.put(input.path, true);
    }

    let requested: Dict(String, Bool) = Dict();
    for (let lib = 0; lib < libraries.length(); lib++) {
        let name = libraries[lib];
        if (!is_archive_name(name) || requested.contains_key(name)) { continue; }
        requested.put(name, true);
        let input = find_link_library(name, library_paths);
        if (input.message.length() != 0) {
            print("LinkError: " + input.message);
            return false;
        }

        if (supplied.contains_key(input.path)) { continue; }
        if verbose { print("Found library: " + input.path); }

        inputs.append(input);
        supplied.put(input.path, true);
    }

    for (let i = 0; i < inputs.length(); i++) {
        let path = inputs[i].path;
        let data = inputs[i].bytes;
        if (is_archive_name(path)) {
            let decoded = read_archive(data);
            if (decoded.archive is null) {
                print("LinkError: '" + path + "': " + decoded.message + " at byte " + decoded.offset);
                return false;
            }

            let archive: CoffArchive = decoded.archive;
            archive.source = path;
            archives.append(archive);
            archive_paths.append(path);
        } else {
            let decoded = read_coff(data);
            if (decoded.object is null) {
                print("LinkError: '" + path + "': " + decoded.message + " at byte " + decoded.offset);
                return false;
            }

            let object: CoffObject = decoded.object;
            object.source = path;
            objects.append(object);
        }
    }

    let initial = coff_collect_directives(objects);
    if (initial.errors.length() != 0) {
        for (let bad = 0; bad < initial.errors.length(); bad++) {
            print("LinkError: " + coff_link_diagnostic(objects, initial.errors[bad]));
        }

        return false;
    }

    let selected = ArchiveSelection();
    if (archives.length() == 0 && initial.libraries.length() == 0) {
        selected = extract_archives(objects, archives);
    } else {
        let state = begin_archive_work(objects);
        if (state.errors.length() != 0) { selected = ArchiveSelection(errors=state.errors); }
        else {
            let discovery = LinkLibraries(archives=archives, paths=archive_paths, supplied=supplied);
            for (let explicit = 0; explicit < archives.length(); explicit++) {
                discovery.default_keys.append("");
            }

            while true {
                if (!discover_default_libraries(ref discovery, state.directives, library_paths, verbose, state.objects)) { return false; }
                let enabled = active_link_libraries(discovery, state.directives);
                selected = resume_archive_work(ref state, discovery.archives, enabled);
                if (!selected.pending_libraries || selected.errors.length() != 0) { break; }
            }
            archive_paths = discovery.paths;
            if (selected.errors.length() != 0) { selected.objects = state.objects; }
        }
    }

    if (selected.errors.length() != 0) {
        for (let e = 0; e < selected.errors.length(); e++) {
            let diagnostic = selected.errors[e];
            if (selected.library >= 0) {
                if (selected.objects.length() != 0 && (diagnostic.symbol >= 0 || diagnostic.section >= 0)) {
                    print("LinkError: In archive '" + archive_paths[selected.library] + "': " + coff_link_diagnostic(selected.objects, diagnostic));
                } else {
                    print("LinkError: '" + archive_paths[selected.library] + "' at byte " + diagnostic.offset + ": " + diagnostic.message);
                }
            } else {
                let sources = objects;
                if (selected.objects.length() != 0) { sources = selected.objects; }
                print("LinkError: " + coff_link_diagnostic(sources, diagnostic));
            }
        }

        return false;
    }

    objects = selected.objects;
    let requests: Vector(PeImport) = [];
    for (let src = 0; src < imports.length(); src++) {
        requests.append(imports[src]);
    }

    for (let imp = 0; imp < selected.imports.length(); imp++) {
        requests.append(selected.imports[imp]);
    }

    let entry = "mainCRTStartup";
    if shared { entry = "DllMainCRTStartup"; }

    let image_name = output;

    for (let part = output.length() - 1; part >= 0; part--) {
        if (output[part] == '/' || output[part] == '\\') {
            image_name = output.slice(part + 1, output.length());
            break;
        }
    }

    if verbose { print("Linking PE image with White"); }

    let subsystem = 3U;
    if windows_gui { subsystem = 2U; }
    let linked = write_pe(objects, PeOptions(entry=entry, imports=requests, exports=exports, image_name=image_name, is_dll=shared, libraries_ready=true, gc_sections=gc_sections, subsystem=subsystem, resources=resources));
    if (linked.errors.length() != 0) {
        for (let e = 0; e < linked.errors.length(); e++) {
            let diagnostic = linked.errors[e];
            print("LinkError: " + coff_link_diagnostic(objects, diagnostic));
        }

        return false;
    }

    let image = linked.image;
    if (image is null) {
        print("LinkError: No PE image was produced.");
        return false;
    }

    let ready: PeImage = image;
    let library: Vector(Byte) = [];
    let library_path = "";
    if shared {
        let encoded = write_import_library(image_name, ready.exports);
        if (encoded.message.length() != 0) {
            print("LinkError: " + encoded.message);
            return false;
        }

        library = encoded.bytes;
        library_path = windows_implib_path(output);
    }

    let outputs = [LinkOutput(output, ready.bytes)];
    if shared { outputs.append(LinkOutput(library_path, library)); }

    return write_link_outputs(outputs);
}
