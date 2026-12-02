// tests/linker/test_weak_search.wl
import * from "../../src/linker/coff/model.wl"
import * from "../../src/linker/coff/archive_model.wl"
import CoffLinkStatus from "../../src/linker/coff/link_model.wl"
import coff_resolve_symbols, coff_name_hash from "../../src/linker/coff/symbols.wl"
import begin_archive_work, resume_archive_work from "../../src/linker/coff/extract.wl"
import * from "../../src/compiler/machine/x86_64/model.wl"
import coff_object from "../../src/compiler/machine/x86_64/coff.wl"
import PeOptions from "../../src/linker/pe/model.wl"
import write_pe from "../../src/linker/pe/writer.wl"


func weak_object() -> CoffObject {
    let bytes: Vector(Byte) = [Byte(195), Byte(0), Byte(0), Byte(0)];
    for (let i = 0; i < 19; i++) { bytes.append(".textanswerfallback"[i]); }

    let aux = bytes.length();
    for (let z = 0; z < 18; z++) { bytes.append(Byte(0)); }

    return CoffObject(bytes=bytes,
        sections=[CoffSection(name=CoffSpan(4, 5), size=4U, address=0U, data=CoffSpan(0, 4),
            flags=0x60500020U, alignment=1, relocs=[CoffReloc(0U, 0, 4U)], lines=CoffSpan())],
        symbols=[CoffSymbol(name=CoffSpan(9, 6), value=0U, section=0, type=32U, storage=Byte(105),
            table_index=0, aux=CoffSpan(aux, 18), weak_target=1, weak_search=2U),
            CoffSymbol(name=CoffSpan(15, 8), value=0U, section=1, type=32U, storage=Byte(2), table_index=2, aux=CoffSpan())]);
}

func one_archive(payload: Vector(Byte)) -> CoffArchive {
    let size = payload.length();
    for (let n = 0; n < 6; n++) { payload.append("answer"[n]); }

    let name = CoffSpan(size, 6);
    let archive = CoffArchive(bytes=payload, members=[ArchiveMember(0, CoffSpan(0, size), CoffSpan())],
        symbols=[ArchiveSymbol(name, 0)]);

    archive.buckets.put(coff_name_hash(payload, name), 0);
    return archive;
}

func main() -> Int {
    let payload = coff_object(X86Object(
        sections=[X86CodeSection(name=".text", bytes=[Byte(195)], alignment=1, executable=true, writable=false)],
        symbols=[X86Symbol(name="answer", section=".text", offset=0U, external=true)], relocations=[]))?;
    catch(err) { return 1; }

    let archive = one_archive(payload);
    let weak = weak_object();

    let state = begin_archive_work([weak]);
    let selected = resume_archive_work(ref state, []);
    if (selected.errors.length() != 0 || selected.objects.length() != 1 || state.unresolved.length() != 1) {
        print("FAIL: SEARCH_LIBRARY lost its unresolved primary name");
        return 1;
    }

    let bound = coff_resolve_symbols(selected.objects);
    if (bound.errors.length() != 0 || bound.targets[0][0].object != 0 || bound.targets[0][0].symbol != 1) { return 1; }

    // A default library can arrive after the fallback was already found locally.
    // It still gets a chance to define the primary name before final alias binding.
    selected = resume_archive_work(ref state, [archive]);
    if (selected.errors.length() != 0 || selected.objects.length() != 2) { return 1; }

    bound = coff_resolve_symbols(selected.objects);
    if (bound.errors.length() != 0 || bound.targets[0][0].object != 1 || state.loaded[0][0] < 0) { return 1; }

    let member = state.loaded[0][0];

    selected = resume_archive_work(ref state, [archive]);
    if (selected.objects.length() != 2 || state.loaded[0][0] != member) { return 1; }

    let unused = weak_object();
    unused.sections[0].relocs = [];
    state = begin_archive_work([unused]);
    selected = resume_archive_work(ref state, [archive]);
    if (selected.objects.length() != 1 || state.loaded[0][0] != -1) { return 1; }

    for (let mode = 1U; mode <= 3U; mode += 2U) {
        let no_search = weak_object();
        no_search.symbols[0].weak_search = mode;
        no_search.sections[0].relocs = weak.sections[0].relocs;
        state = begin_archive_work([no_search]);
        selected = resume_archive_work(ref state, [archive]);
        if (selected.errors.length() != 0 || selected.objects.length() != 1 || state.loaded[0][0] != -1) { return 1; }
    }

    // Identical fallbacks with incompatible search rules must not depend on input order.
    let other = weak_object();
    other.symbols[0].weak_search = 3U;
    other.sections[0].relocs = [];
    bound = coff_resolve_symbols([weak, other]);
    if (bound.errors.length() != 1 || bound.errors[0].status != CoffLinkStatus.DuplicateSymbol) { return 1; }

    bound = coff_resolve_symbols([other, weak]);
    if (bound.errors.length() != 1 || bound.errors[0].status != CoffLinkStatus.DuplicateSymbol) { return 1; }

    let short: Vector(Byte) = [Byte(0), Byte(0), Byte(255), Byte(255), Byte(0), Byte(0), Byte(100), Byte(134),
        Byte(0), Byte(0), Byte(0), Byte(0), Byte(20), Byte(0), Byte(0), Byte(0), Byte(0), Byte(0), Byte(4), Byte(0)];
    let texts = ["answer", "kernel32.dll"];
    for (let t = 0; t < texts.length(); t++) {
        let text = texts[t];
        for (let b = 0; b < text.length(); b++) { short.append(text[b]); }

        short.append(Byte(0));
    }

    let import_archive = one_archive(short);
    state = begin_archive_work([weak]);
    selected = resume_archive_work(ref state, [import_archive]);
    if (selected.errors.length() != 0 || selected.imports.length() != 1 || selected.objects[0].symbols[0].storage != Byte(2)) {
        print("FAIL: selected primary import reverted to its weak fallback, errors=", selected.errors.length(),
            " imports=", selected.imports.length());
        for (let e = 0; e < selected.errors.length(); e++) { print(selected.errors[e].message, selected.errors[e].offset); }

        return 1;
    }

    if (weak.symbols[0].storage != Byte(105) || state.objects[0].symbols[0].storage != Byte(105)) { return 1; }

    let image = write_pe(selected.objects, PeOptions(entry="fallback", imports=selected.imports));
    if (image.image is null) { return 1; }

    selected = resume_archive_work(ref state, [import_archive]);
    if (selected.imports.length() != 1 || selected.objects[0].symbols[0].storage != Byte(2)) { return 1; }

    print("PASS: Weak library search, fallback priority and resumed discovery");

    return 0;
}
