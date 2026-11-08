// tests/linker/test_elf_imports.wl
import "file"
import * from "../../src/linker/elf/model.wl"
import * from "../../src/linker/elf/shared_model.wl"
import * from "../../src/linker/elf/import_model.wl"
import read_elf from "../../src/linker/elf/reader.wl"
import read_elf_shared from "../../src/linker/elf/shared.wl"
import resolve_elf_imports from "../../src/linker/elf/imports.wl"
import elf_link_slot, elf_object_link_name from "../../src/linker/elf/export_names.wl"
import elf_common_key from "../../src/linker/elf/symbols.wl"
import ElfSymbolRef from "../../src/linker/elf/image_model.wl"
import * from "../../src/compiler/machine/object.wl"
import elf64_object from "../../src/compiler/machine/elf.wl"


func add_text(bytes: Vector(Byte), value: String) -> ElfSpan {
    let span = ElfSpan(bytes.length(), value.length());
    for (let i = 0; i < value.length(); i++) { bytes.append(value[i]); }

    bytes.append(Byte(0));

    return span;
}

func library(version: String = "", hidden: Bool = false, binding: Int = 1, visibility: Int = 0, kind: Int = 2, soname: String = "libanswer.so") -> ElfShared {
    let result = ElfShared(machine=62U);
    let name = add_text(result.bytes, "answer");
    let ver = add_text(result.bytes, version);
    result.soname = add_text(result.bytes, soname);
    let index = 1;

    if (version.length() != 0) {
        index = 2;
        result.version_map.put(2, 0);
        result.versions.append(ElfVersion(2, ver, ElfSpan(), 0, true));
    }

    result.symbols.append(ElfSharedSymbol(ElfSymbol(name, 0UL, 4UL, 1, binding, kind, visibility, 0, 0, 0), index, hidden));
    return result;
}

func object(name: String = "answer", definition: Bool = false, weak: Bool = false, visibility: Int = 0) -> ElfObject? {
    let bytes = elf64_object(MachineObject(62U, [MachineSection(".data", [Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0)], 8, false, true)],
        [MachineSymbol(name, ".data", 0U, definition, false)], [MachineRelocation(".data", 0U, 1U, name, 0L)]))?;
    let read = read_elf(bytes);
    if (read.object is null) { throw Error.InvalidArgument; }

    let result: ElfObject = read.object;
    for (let i = 0; i < result.symbols.length(); i++) {
        if (result.symbols[i].name.size == name.length()) {
            let symbol = result.symbols[i];
            if (!definition) { symbol.section = 0; }

            symbol.binding = 1;
            if weak { symbol.binding = 2; }

            symbol.visibility = visibility;
            symbol.other = visibility;
            result.symbols[i] = symbol;
        }
    }

    return result;
}

func unit() -> Bool? {
    let keys = ElfLinkIndex(limit=128UL);
    keys.buffers.append([Byte(97), Byte(98)]);
    keys.hashes.append(Dict());
    let first = elf_link_slot(ref keys, ElfLinkName(0, ElfSpan(0, 1), ElfSpan(0, 1)));
    let second = elf_link_slot(ref keys, ElfLinkName(0, ElfSpan(1, 1), ElfSpan(1, 1)));
    if (first == second || keys.buckets.length() != 2 || keys.bytes != 2UL) { return false; }

    let default_version = true;
    let named = elf_object_link_name(ref keys, 0, ElfSpan(0, 1), ref default_version);
    if (default_version || named.name.size != 1) { return false; }

    let request = object()?;
    let exact = object("answer@OLD")?;

    let older = library("OLD", true, soname="libold.so");
    let newer = library("NEW");
    let plain = resolve_elf_imports([request], [older, newer]);
    if (plain.message.length() != 0 || plain.imports.length() != 1 || plain.imports[0].library != 1) { return false; }

    let versioned = resolve_elf_imports([exact, request, request], [older, newer]);
    if (versioned.message.length() != 0 || versioned.imports.length() != 2 ||
        versioned.imports[0].library != 0 || versioned.imports[1].library != 1 || versioned.bindings.length() != 3) { return false; }
    if (resolve_elf_imports([exact], [newer]).message != "Undefined ELF symbol") { return false; }
    if (resolve_elf_imports([request], [library(visibility=2)]).message != "Undefined ELF symbol") { return false; }
    if (resolve_elf_imports([request], [library(visibility=1)]).message != "Undefined ELF symbol") { return false; }
    if (resolve_elf_imports([request], [library(visibility=3)]).imports.length() != 1) { return false; }

    if (resolve_elf_imports([request], [library(binding=2), library(soname="libstrong.so")]).imports[0].library != 0) { return false; }

    let weak = object(weak=true)?;
    if (resolve_elf_imports([weak], []).message.length() != 0 || resolve_elf_imports([weak], []).imports.length() != 0) { return false; }

    let restricted = object(visibility=2)?;
    if (resolve_elf_imports([request, restricted], [newer]).message.length() == 0) { return false; }

    let weak_restricted = object(weak=true, visibility=2)?;
    if (resolve_elf_imports([weak_restricted], [newer]).imports.length() != 0) { return false; }

    let defined = object(definition=true, weak=true)?;
    if (resolve_elf_imports([request, defined], [newer]).imports.length() != 0) { return false; }

    let default_definition = object("answer@@NEW", definition=true)?;
    let exact_new = object("answer@NEW")?;
    let local = resolve_elf_imports([request, exact_new, default_definition], [newer]);
    if (local.message.length() != 0 || local.imports.length() != 0) { return false; }

    if (resolve_elf_imports([request], [library(kind=6)]).message != "ELF TLS imports are not supported yet") { return false; }
    if (resolve_elf_imports([request], [library(kind=10)]).message != "ELF IFUNC imports are not supported yet") { return false; }
    if (resolve_elf_imports([], [library(kind=10)]).message.length() != 0) { return false; }

    let ignored = object()?;
    for (let section = 0; section < ignored.sections.length(); section++) { ignored.sections[section].flags = 0UL; }

    if (resolve_elf_imports([ignored], []).message.length() != 0) { return false; }
    if (resolve_elf_imports([ignored], [library(kind=6)]).imports.length() != 0) { return false; }

    let unspecified = library();

    unspecified.symbols[0].symbol.section = 0;
    if (resolve_elf_imports([request], [unspecified, newer]).message.length() == 0) { return false; }

    unspecified.soname = ElfSpan();
    if (resolve_elf_imports([request], [unspecified, newer]).imports[0].library != 1) { return false; }
    if (resolve_elf_imports([request], [library(binding=10)]).message.length() == 0) { return false; }
    if (resolve_elf_imports([request], [library("OLD", true), newer]).message.length() == 0) { return false; }
    if (resolve_elf_imports([request], [newer], machine=183U).message.length() == 0) { return false; }

    return true;
}

func raw_file(path: String) -> Vector(Byte)? {
    let input = file.open(path)?;
    let raw = input.read_all()?;
    input.close();
    let bytes: Vector(Byte) = [];
    for (let i = 0; i < raw.length(); i++) { bytes.append(raw[i]); }

    return bytes;
}

func text(bytes: Vector(Byte), name: ElfSpan) -> String {
    let result = "";
    for (let i = 0; i < name.size; i++) { result += Char(bytes[name.offset + i]); }

    return result;
}

func main(argc: Int, ptr argv: String) -> Int {
    if (argc == 1) {
        let ok = unit()?;
        catch(err) { return 1; }

        if (!ok) { return 1; }

        print("PASS: ELF import binding");

        return 0;
    }

    let objects: Vector(ElfObject) = [];
    let libraries: Vector(ElfShared) = [];
    let shared = false;

    for (let a = 1; a < argc; a++) {
        if (argv[a] == "--shared") { shared = true; continue; }
        let bytes = raw_file(argv[a])?;
        catch(err) { return 1; }

        if shared {
            let read = read_elf_shared(bytes);
            if (read.library is null) { print("READ-ERROR:", read.message); return 1; }
            libraries.append(read.library);
        } else {
            let read = read_elf(bytes);
            if (read.object is null) { print("READ-ERROR:", read.message); return 1; }
            objects.append(read.object);
        }
    }

    let machine = 62U;
    if (objects.length() != 0) { machine = objects[0].machine; }
    let result = resolve_elf_imports(objects, libraries, machine);
    if (result.message.length() != 0) {
        print("IMPORT-ERROR:", result.reference.object, result.reference.symbol, result.message);
        return 1;
    }

    for (let o = 0; o < objects.length(); o++) {
        for (let s = 0; s < objects[o].symbols.length(); s++) {
            let found = result.bindings.lookup(elf_common_key(ElfSymbolRef(o, s)));
            if (found is null) { continue; }
            let resolved: ElfResolved = found;
            let name = text(objects[o].bytes, objects[o].symbols[s].name);

            if (resolved.definition.object >= 0) {
                print("BIND:", o, name, "LOCAL", resolved.definition.object, resolved.definition.symbol);
            } else if (resolved.import_id >= 0) {
                let target = result.imports[resolved.import_id];
                let library = libraries[target.library];
                let symbol = library.symbols[target.symbol];
                let version = "";
                if (symbol.version >= 2) {
                    let at = library.version_map.lookup(symbol.version);
                    if (at is null) { return 1; }
                    version = text(library.bytes, library.versions[at].name);
                }
                print("BIND:", o, name, "SHARED", target.library, target.symbol, version, text(library.bytes, library.soname));
            } else {
                print("BIND:", o, name, "ZERO");
            }
        }
    }

    print("PASS: ELF import binding", result.imports.length());
    return 0;
}
