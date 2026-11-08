// tests/linker/test_elf_dynamic_plan.wl
import "file"
import * from "../../src/linker/elf/model.wl"
import * from "../../src/linker/elf/image_model.wl"
import * from "../../src/linker/elf/shared_model.wl"
import * from "../../src/linker/elf/dynamic_model.wl"
import read_elf, elf_read_u32, elf_read_u64, elf_read_i64 from "../../src/linker/elf/reader.wl"
import read_elf_shared from "../../src/linker/elf/shared.wl"
import elf_plan_dynamic from "../../src/linker/elf/dynamic_plan.wl"
import elf_apply_dynamic, elf_signed_bits, elf_relocation_bits from "../../src/linker/elf/dynamic_relocs.wl"
import elf_image_layout from "../../src/linker/elf/layout.wl"
import * from "../../src/compiler/machine/object.wl"
import elf64_object from "../../src/compiler/machine/elf.wl"


func text(bytes: Vector(Byte), span: ElfSpan) -> String {
    let result = "";
    for (let i = 0; i < span.size; i++) { result += Char(bytes[span.offset + i]); }

    return result;
}

func name(bytes: Vector(Byte), value: String) -> ElfSpan {
    let span = ElfSpan(bytes.length(), value.length());
    for (let i = 0; i < value.length(); i++) { bytes.append(value[i]); }

    bytes.append(Byte(0));

    return span;
}

func library() -> ElfShared {
    let result = ElfShared(machine=62U);
    result.soname = name(result.bytes, "libanswer.so");
    let answer = name(result.bytes, "answer");
    let payload = name(result.bytes, "payload");

    result.symbols.append(ElfSharedSymbol(ElfSymbol(answer, 0UL, 1UL, 1, 1, 2, 0, 0, 0, 0)));
    result.symbols.append(ElfSharedSymbol(ElfSymbol(payload, 0UL, 8UL, 1, 1, 1, 0, 0, 1, 0)));

    return result;
}

func raw_file(path: String) -> Vector(Byte)? {
    let input = file.open(path)?;
    let raw = input.read_all()?;
    input.close();
    let bytes: Vector(Byte) = [];
    for (let i = 0; i < raw.length(); i++) { bytes.append(raw[i]); }

    return bytes;
}

func patched(objects: Vector(ElfObject), plan: ElfDynamicPlan, verbose: Bool = false) -> Bool {
    let layout = elf_image_layout(objects, plan.selection, plan.names, 4194304UL);
    if (layout.message.length() != 0) { return false; }

    let got = ElfPlacement(layout.file_size, 4194304UL + UInt64(layout.file_size));
    let plt = ElfPlacement(got.file + plan.got.length() * 8, got.address + UInt64(plan.got.length()) * 8UL);
    let bytes: Vector(Byte) = [];
    for (let b = 0; b < plt.file + plan.plt.length() * 8; b++) { bytes.append(Byte(0)); }

    for (let o = 0; o < objects.length(); o++) {
        for (let s = 0; s < objects[o].sections.length(); s++) {
            let place = layout.placements[o][s];
            if (place.file < 0) { continue; }
            let data = objects[o].sections[s].data;
            for (let i = 0; i < data.size; i++) { bytes[place.file + i] = objects[o].bytes[data.offset + i]; }
        }
    }

    // This buffer is only a patching fixture, it has no dynamic table or loadable ELF headers yet.
    let relocs = elf_apply_dynamic(objects, plan, layout, got, plt, bytes);
    if (relocs.message.length() != 0) { print("PATCH-ERROR:", relocs.message); return false; }

    let imported_got = 0;

    for (let g = 0; g < plan.got.length(); g++) {
        if (plan.got[g].import_id >= 0) { imported_got++; }
    }

    if (relocs.bytes.length() != (imported_got + plan.runtime.length()) * 24) { return false; }

    for (let p = 0; p < plan.plt.length(); p++) {
        let at = plt.file + p * 8;
        let slot = plan.import_got[plan.plt[p]];
        let expected = elf_relocation_bits(Int128(got.address + UInt64(slot) * 8UL) - Int128(plt.address + UInt64(p) * 8UL + 6UL), 2U);
        if (bytes[at] != Byte(255) || bytes[at + 1] != Byte(37) || bytes[at + 6] != Byte(102) ||
            bytes[at + 7] != Byte(144) || elf_read_u32(bytes, at + 2) != UInt32(expected.value)) { return false; }
    }

    if verbose {
        print("LAYOUT:", got.address, plt.address);
        for (let g = 0; g < plan.got.length(); g++) {
            print("SLOT:", g, elf_read_u64(bytes, got.file + g * 8));
        }

        for (let p = 0; p < plan.plt.length(); p++) {
            let at = plt.file + p * 8;
            print("STUB:", p, Int(bytes[at]), Int(bytes[at + 1]), elf_read_u32(bytes, at + 2), Int(bytes[at + 6]), Int(bytes[at + 7]));
        }

        for (let r = 0; r < relocs.bytes.length(); r += 24) {
            print("RELA:", elf_read_u64(relocs.bytes, r), elf_read_u64(relocs.bytes, r + 8), elf_read_i64(relocs.bytes, r + 16));
        }

        for (let f = 0; f < plan.fixups.length(); f++) {
            let fixup = plan.fixups[f];
            let reloc = objects[fixup.object].sections[fixup.section].relocs[fixup.reloc];
            let place = layout.placements[fixup.object][fixup.section];
            let value = UInt64(elf_read_u32(bytes, place.file + Int(reloc.offset)));
            if (reloc.kind == 1U) { value = elf_read_u64(bytes, place.file + Int(reloc.offset)); }
            print("PATCH:", f, place.address + reloc.offset, value);
        }
    }

    // Applying the same plan to a fresh output must produce identical bytes and records.
    let second: Vector(Byte) = [];
    for (let pad = 0; pad < bytes.length(); pad++) { second.append(Byte(0)); }

    let again = elf_apply_dynamic(objects, plan, layout, got, plt, second);
    if (again.message.length() != 0 || again.bytes.length() != relocs.bytes.length()) { return false; }

    for (let f = 0; f < plan.fixups.length(); f++) {
        let fixup = plan.fixups[f];
        let reloc = objects[fixup.object].sections[fixup.section].relocs[fixup.reloc];
        let at = layout.placements[fixup.object][fixup.section].file + Int(reloc.offset);
        let width = 4;
        if (reloc.kind == 1U) { width = 8; }
        for (let i = 0; i < width; i++) { if (bytes[at + i] != second[at + i]) { return false; } }
    }

    for (let i = 0; i < relocs.bytes.length(); i++) { if (relocs.bytes[i] != again.bytes[i]) { return false; } }

    return true;
}

func unit() -> Bool? {
    let code = [Byte(232), Byte(0), Byte(0), Byte(0), Byte(0), Byte(232), Byte(0), Byte(0), Byte(0), Byte(0),
        Byte(72), Byte(139), Byte(5), Byte(0), Byte(0), Byte(0), Byte(0), Byte(195)];
    let data: Vector(Byte) = [];
    for (let b = 0; b < 24; b++) { data.append(Byte(0)); }

    let encoded = elf64_object(MachineObject(62U,
        [MachineSection(".text", code, 16, true, false), MachineSection(".data", data, 8, false, true)],
        [MachineSymbol("_start", ".text", 0U, true, false), MachineSymbol("answer", "", 0U, false, false),
         MachineSymbol("payload", "", 0U, false, false), MachineSymbol("missing", "", 0U, false, false)],
        [MachineRelocation(".text", 1U, 4U, "answer", -4L), MachineRelocation(".text", 6U, 4U, "answer", -4L),
         MachineRelocation(".text", 13U, 42U, "payload", -4L), MachineRelocation(".data", 0U, 1U, "answer", 0L),
         MachineRelocation(".data", 8U, 1U, "payload", -9223372036854775807L - 1L), MachineRelocation(".data", 16U, 1U, "missing", 0L)]))?;
    let decoded = read_elf(encoded);
    if (decoded.object is null) { return false; }

    let input: ElfObject = decoded.object;
    for (let s = 0; s < input.symbols.length(); s++) {
        if (text(input.bytes, input.symbols[s].name) == "missing") { input.symbols[s].binding = 2; }
    }

    let provider = library();
    let plan = elf_plan_dynamic([input], [provider]);
    if (plan.message.length() != 0 || plan.imports.imports.length() != 2 || plan.got.length() != 2 ||
        plan.plt.length() != 1 || plan.runtime.length() != 2 || plan.fixups.length() != 6 ||
        plan.fixups[0].got != plan.fixups[1].got || plan.fixups[0].plt != plan.fixups[1].plt || plan.imports.weak[0]) { return false; }
    if (!patched([input], plan)) { return false; }

    let layout = elf_image_layout([input], plan.selection, plan.names, 4194304UL);

    let small: Vector(Byte) = [Byte(0)];
    if (elf_apply_dynamic([input], plan, layout, ElfPlacement(), ElfPlacement(), small).message.length() == 0) { return false; }

    let space: Vector(Byte) = [];
    for (let pad = 0; pad < layout.file_size + 24; pad++) { space.append(Byte(0)); }

    let distant = elf_apply_dynamic([input], plan, layout, ElfPlacement(layout.file_size, 4299161600UL),
        ElfPlacement(layout.file_size + 16, 4194304UL), space);
    if (distant.message != "ELF signed 32-bit relocation overflow") { return false; }
    if (elf_signed_bits(-9223372036854775807L - 1L) != 9223372036854775808UL || elf_signed_bits(-1L) != 18446744073709551615UL) { return false; }
    if (elf_relocation_bits(Int128(2147483648UL), 2U).message.length() == 0 ||
        elf_relocation_bits(Int128(4294967296UL), 10U).message.length() == 0 ||
        elf_relocation_bits(Int128(-1), 1U).value != 18446744073709551615UL) { return false; }

    for (let section = 0; section < input.sections.length(); section++) {
        for (let r = 0; r < input.sections[section].relocs.length(); r++) {
            let reloc = input.sections[section].relocs[r];
            if (input.bytes[input.sections[section].data.offset + Int(reloc.offset)] != Byte(0)) { return false; }
        }
    }

    // A data symbol cannot be called through a PLT entry.
    provider.symbols[0].symbol.kind = 1;
    if (elf_plan_dynamic([input], [provider]).message != "ELF PLT relocation requires a function import") { return false; }

    provider.symbols[0].symbol.kind = 2;

    for (let readonly_section = 0; readonly_section < input.sections.length(); readonly_section++) {
        if (text(input.bytes, input.sections[readonly_section].name) == ".data") { input.sections[readonly_section].flags &= ~1UL; }
    }

    if (elf_plan_dynamic([input], [provider]).message != "ELF dynamic relocation requires writable storage, text relocations are not supported") { return false; }

    return true;
}

func main(argc: Int, ptr argv: String) -> Int {
    if (argc == 1) {
        let ok = unit()?;
        catch(err) { return 1; }

        if (!ok) { print("FAIL: ELF dynamic relocation unit"); return 1; }

        print("PASS: ELF dynamic relocation plan");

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

    let plan = elf_plan_dynamic(objects, libraries);
    if (plan.message.length() != 0) { print("PLAN-ERROR:", plan.message); return 1; }

    print("PLAN:", plan.imports.imports.length(), plan.got.length(), plan.plt.length(), plan.runtime.length());

    for (let i = 0; i < plan.imports.imports.length(); i++) {
        let source = plan.imports.imports[i];
        let library = libraries[source.library];
        let symbol = library.symbols[source.symbol];
        let version = "";

        if (symbol.version >= 2) {
            let at = library.version_map.lookup(symbol.version);
            if (at is null) { return 1; }

            version = text(library.bytes, library.versions[at].name);
        }

        print("IMPORT:", i, text(library.bytes, symbol.symbol.name), version, text(library.bytes, library.soname), plan.imports.weak[i]);
    }

    for (let g = 0; g < plan.got.length(); g++) {
        let slot = plan.got[g];
        print("GOT:", g, slot.import_id, slot.definition.object, slot.definition.symbol);
    }

    for (let p = 0; p < plan.plt.length(); p++) { print("PLT:", p, plan.plt[p]); }
    for (let f = 0; f < plan.fixups.length(); f++) {
        let fixup = plan.fixups[f];
        let reloc = objects[fixup.object].sections[fixup.section].relocs[fixup.reloc];
        print("FIX:", fixup.object, fixup.section, reloc.offset, reloc.kind, fixup.target.import_id, fixup.got, fixup.plt,
            fixup.target.definition.object, fixup.target.definition.symbol);
    }

    if (!patched(objects, plan, verbose=true)) { return 1; }

    print("PASS: ELF dynamic relocation plan");

    return 0;
}
