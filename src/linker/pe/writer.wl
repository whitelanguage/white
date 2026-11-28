// src/linker/pe/writer.wl
// PE32+ field offsets: https://learn.microsoft.com/en-us/windows/win32/debug/pe-format
import * from "model.wl"
import * from "layout.wl"
import * from "reloc.wl"
import * from "imports.wl"
import pe_export_table from "exports.wl"
import pe_forwarder_valid from "forwarders.wl"
import pe_exception_table from "unwind.wl"
import pe_resource_table from "resources.wl"
import * from "../coff/model.wl"
import * from "../coff/link_model.wl"
import coff_name_matches from "../coff/reader.wl"
import coff_resolve_symbols from "../coff/symbols.wl"
import coff_select_objects from "../coff/comdat.wl"
import coff_allocate_common from "../coff/common.wl"
import coff_collect_directives, coff_directive_export from "../coff/directives.wl"
import coff_alternate_queries from "../coff/alternates.wl"
import coff_collect_sections, coff_has_gc_sections from "../coff/gc.wl"
import coff_apply_section, coff_put_word from "../coff/reloc.wl"


func pe_image_error(status: CoffLinkStatus, object: Int, section: Int, message: String) -> PeImageResult {
    return PeImageResult(errors=[CoffLinkError(status=status, object=object, section=section, message=message)]);
}

func pe_zeros(ref bytes: Vector(Byte), size: Int) -> Void {
    while (bytes.length() < size) {
        bytes.append(Byte(0));
    }
}

func pe_entry(objects: Vector(CoffObject), symbols: CoffSymbolResult, name: String) -> CoffSymbolRef {
// look up the PE entry point among external/weak-external symbols
    for (let i = 0; i < objects.length(); i++) {
        let object = objects[i];
        for (let j = 0; j < object.symbols.length(); j++) {
            let symbol = object.symbols[j];
            if ((symbol.storage == Byte(2) || symbol.storage == Byte(105)) && coff_name_matches(object, symbol.name, name)) {
                let target = symbols.targets[i][j];
                if (target.object >= 0) { return target; }
            }
        }
    }

    return CoffSymbolRef();
}

func pe_headers(layout: PeLayout, options: PeOptions, entry: UInt32, reloc_rva: UInt32, reloc_size: UInt32, fixed: Bool, import_rva: UInt32 = 0U, import_size: UInt32 = 0U, iat_rva: UInt32 = 0U, iat_size: UInt32 = 0U, export_rva: UInt32 = 0U, export_size: UInt32 = 0U, exception_rva: UInt32 = 0U, exception_size: UInt32 = 0U, resource_rva: UInt32 = 0U, resource_size: UInt32 = 0U) -> Vector(Byte) {
// zero timestamps and checksums for reproducible PE builds
    let bytes: Vector(Byte) = [];
    pe_zeros(ref bytes, Int(layout.headers_size));
    coff_put_word(bytes, 0, 2, 23117UL);
    coff_put_word(bytes, 2, 2, 64UL);
    coff_put_word(bytes, 8, 2, 4UL);
    coff_put_word(bytes, 24, 2, 64UL);
    coff_put_word(bytes, 60, 4, 64UL);

    coff_put_word(bytes, 64, 4, 17744UL);
    coff_put_word(bytes, 68, 2, 34404UL);
    coff_put_word(bytes, 70, 2, UInt64(layout.sections.length()));
    coff_put_word(bytes, 84, 2, 240UL);
    let flags = 34UL; // executable and large-address aware
    if fixed { flags |= 1UL; }
    if (options.is_dll) { flags |= 8192UL; }
    coff_put_word(bytes, 86, 2, flags);

    let code = 0UL;
    let initialized = 0UL;
    let uninitialized = 0UL;
    let first_code = 0U;

    let i = 0;
    for (; i < layout.sections.length(); i++) {
        let section = layout.sections[i];
        if ((section.flags & 32U) != 0U) {
            code += UInt64(section.raw_size);
            if (first_code == 0U) { first_code = section.rva; }
        } else if (section.raw_size != 0U) {
            initialized += UInt64(section.raw_size);
        }
        else { uninitialized += UInt64(section.size); }
    }

    let header = 88;
    coff_put_word(bytes, header, 2, 523UL);
    coff_put_word(bytes, header + 4, 4, code);
    coff_put_word(bytes, header + 8, 4, initialized);
    coff_put_word(bytes, header + 12, 4, uninitialized);
    coff_put_word(bytes, header + 16, 4, UInt64(entry));
    coff_put_word(bytes, header + 20, 4, UInt64(first_code));
    coff_put_word(bytes, header + 24, 8, options.image_base);
    coff_put_word(bytes, header + 32, 4, 4096UL);
    coff_put_word(bytes, header + 36, 4, 512UL);
    coff_put_word(bytes, header + 40, 2, 6UL);
    coff_put_word(bytes, header + 48, 2, 6UL);
    coff_put_word(bytes, header + 56, 4, UInt64(layout.image_size));
    coff_put_word(bytes, header + 60, 4, UInt64(layout.headers_size));

    coff_put_word(bytes, header + 68, 2, UInt64(options.subsystem));
    let dll_flags = 33024UL; // NX and terminal-server aware
    if (!fixed) { dll_flags |= 96UL; } // ASLR and high-entropy VA, only DIR64 fields reach this case
    coff_put_word(bytes, header + 70, 2, dll_flags);
    coff_put_word(bytes, header + 72, 8, options.stack_reserve);
    coff_put_word(bytes, header + 80, 8, options.stack_commit);
    coff_put_word(bytes, header + 88, 8, options.heap_reserve);
    coff_put_word(bytes, header + 96, 8, options.heap_commit);
    coff_put_word(bytes, header + 108, 4, 16UL);

    coff_put_word(bytes, header + 112, 4, UInt64(export_rva));
    coff_put_word(bytes, header + 116, 4, UInt64(export_size));
    coff_put_word(bytes, header + 112 + 8, 4, UInt64(import_rva));
    coff_put_word(bytes, header + 116 + 8, 4, UInt64(import_size));
    coff_put_word(bytes, header + 112 + 2 * 8, 4, UInt64(resource_rva));
    coff_put_word(bytes, header + 116 + 2 * 8, 4, UInt64(resource_size));
    coff_put_word(bytes, header + 112 + 3 * 8, 4, UInt64(exception_rva));
    coff_put_word(bytes, header + 116 + 3 * 8, 4, UInt64(exception_size));
    coff_put_word(bytes, header + 112 + 5 * 8, 4, UInt64(reloc_rva));
    coff_put_word(bytes, header + 116 + 5 * 8, 4, UInt64(reloc_size));
    coff_put_word(bytes, header + 112 + 12 * 8, 4, UInt64(iat_rva));
    coff_put_word(bytes, header + 116 + 12 * 8, 4, UInt64(iat_size));

    for (i = 0; i < layout.sections.length(); i++) {
        let section = layout.sections[i];
        let offset = 328 + i * 40;
        for (let j = 0; j < section.name.length(); j++) {
            bytes[offset + j] = section.name[j];
        }

        coff_put_word(bytes, offset + 8, 4, UInt64(section.size));
        coff_put_word(bytes, offset + 12, 4, UInt64(section.rva));
        coff_put_word(bytes, offset + 16, 4, UInt64(section.raw_size));
        coff_put_word(bytes, offset + 20, 4, UInt64(section.raw_offset));
        coff_put_word(bytes, offset + 36, 4, UInt64(section.flags));
    }

    return bytes;
}

func write_pe(raw_objects: Vector(CoffObject), options: PeOptions) -> PeImageResult {
// link COFF objects in memory into a PE32+ image without touching the filesystem
    if (options.subsystem != 2U && options.subsystem != 3U) {
        return pe_image_error(CoffLinkStatus.InvalidLayout, -1, -1, "Unsupported PE subsystem, expected Windows GUI or console");
    }
    if ((options.entry.length() == 0 && !options.is_dll) || (options.image_base & 65535UL) != 0UL || options.stack_commit == 0UL ||
        options.stack_reserve < options.stack_commit || options.heap_commit == 0UL || options.heap_reserve < options.heap_commit) {
        return pe_image_error(CoffLinkStatus.InvalidLayout, -1, -1, "Invalid PE image options");
    }

    let selected = coff_select_objects(raw_objects);
    if (selected.errors.length() != 0) { return PeImageResult(errors=selected.errors); }

    let allocated = coff_allocate_common(selected.objects);
    if (allocated.errors.length() != 0) { return PeImageResult(errors=allocated.errors); }

    let objects = allocated.objects;
    let collect = options.gc_sections && coff_has_gc_sections(objects);
    let directives = coff_collect_directives(objects);
    if (directives.errors.length() != 0) { return PeImageResult(errors=directives.errors); }
    if (!options.libraries_ready && !directives.no_libraries) {
        for (let lib = 0; lib < directives.libraries.length(); lib++) {
            if (!directives.excluded.contains_key(directives.libraries[lib].key)) {
                return pe_image_error(CoffLinkStatus.Unsupported, directives.libraries[lib].object, directives.libraries[lib].section,
                    "COFF default libraries require driver discovery before PE layout");
            }
        }
    }

    let explicit_names: Dict(String, Bool) = Dict();
    let explicit_ordinals: Dict(UInt32, Bool) = Dict();
    for (let exp = 0; exp < options.exports.length(); exp++) {
        let item = options.exports[exp];
        if (item.symbol.length() == 0) { item.symbol = item.name; }
        if (item.forwarder.length() != 0 && !pe_forwarder_valid(item.forwarder)) {
            return pe_image_error(CoffLinkStatus.InvalidLayout, -1, -1, "Invalid PE export forwarder");
        }
        if (item.name.length() != 0) {
            if (explicit_names.contains_key(item.name)) {
                return pe_image_error(CoffLinkStatus.InvalidLayout, -1, -1, "Duplicate PE export name '" + item.name + "'");
            }

            explicit_names.put(item.name, true);
        }

        let ordinal = item.ordinal;
        if (ordinal is !null) {
            if (explicit_ordinals.contains_key(ordinal)) {
                return pe_image_error(CoffLinkStatus.InvalidLayout, -1, -1, "Duplicate PE export ordinal");
            }

            explicit_ordinals.put(ordinal, true);
        }

        if (!coff_directive_export(ref directives, item)) {
            return pe_image_error(CoffLinkStatus.InvalidLayout, -1, -1, "Conflicting PE export declarations");
        }
    }

    let inputs: Vector(CoffObject) = [];
    for (let n = 0; n < objects.length(); n++) {
        inputs.append(objects[n]);
    }

    let query = CoffObject();
    let required: Vector(CoffSymbolRef) = [];
    let query_id = inputs.length();
    if (collect && options.entry.length() != 0) {
        let entry_symbol = pe_import_symbol(ref query, options.entry, 0, 0U, true);
        required.append(CoffSymbolRef(query_id, entry_symbol));
    }

    for (let root = 0; root < directives.roots.length(); root++) {
        let symbol = pe_import_symbol(ref query, directives.roots[root], 0, 0U, true);
        required.append(CoffSymbolRef(query_id, symbol));
    }

    let alternates = coff_alternate_queries(ref query, directives, 0, query_id);
    if (query.symbols.length() != 0) { inputs.append(query); }
    if collect {
        let preliminary = coff_resolve_symbols(inputs, required, alternates);
        for (let bad = 0; bad < preliminary.errors.length(); bad++) {
            if (preliminary.errors[bad].status != CoffLinkStatus.UndefinedSymbol) {
                return PeImageResult(errors=[preliminary.errors[bad]]);
            }
        }

        // defer undefined-symbol errors until after GC; dead references need no imports.
        let collected = coff_collect_sections(inputs, preliminary, required);
        if (collected.errors.length() != 0) { return PeImageResult(errors=collected.errors); }

        inputs = collected.objects;
    }

    let imported = PeImports();
    let import_id = -1;
    if (options.imports.length() != 0) {
        let selected = pe_select_imports(inputs, options.imports, required, alternates);
        if (selected.errors.length() != 0) { return PeImageResult(errors=selected.errors); }

        imported = pe_make_imports(selected.entries, selected.direct);
        if (imported.errors.length() != 0) { return PeImageResult(errors=imported.errors); }
        if (imported.object is !null) {
            let generated: CoffObject = imported.object;
            import_id = inputs.length();
            inputs.append(generated);
        }
    }

    let symbols = coff_resolve_symbols(inputs, required, alternates);
    if (symbols.errors.length() != 0) { return PeImageResult(errors=symbols.errors); }

    let spare = 1;
    if (directives.exports.length() != 0) { spare++; }
    if (options.resources.length() != 0) { spare++; }
    let planned = plan_pe(inputs, import_id, spare, true);
    if (planned.layout is null) { return PeImageResult(errors=planned.errors); }

    let layout: PeLayout = planned.layout;
    if (Int128(UInt128(options.image_base)) + Int128(layout.image_size) > Int128(UInt128(18446744073709551615UL))) {
        return pe_image_error(CoffLinkStatus.InvalidLayout, -1, -1, "PE image address range exceeds 64-bit addressing");
    }

    let entry_rva = 0U;
    if (options.entry.length() != 0) {
        let entry = pe_entry(inputs, symbols, options.entry);
        if (entry.object < 0) {
            return pe_image_error(CoffLinkStatus.UndefinedSymbol, -1, -1, "PE entry symbol '" + options.entry + "' is not defined");
        }
        if (entry.object == import_id) {
            return pe_image_error(CoffLinkStatus.InvalidLayout, -1, -1, "PE entry must be defined by an input object, not a DLL import");
        }

        let definition = inputs[entry.object].symbols[entry.symbol];
        if (definition.section <= 0) {
            return pe_image_error(CoffLinkStatus.InvalidLayout, entry.object, -1, "PE entry must point into initialized executable storage");
        }

        let input = inputs[entry.object].sections[definition.section - 1];
        let place = layout.placements[entry.object][definition.section - 1];
        if (place.section == 0 || definition.value >= input.size || (input.flags & 0x20000000U) == 0U || input.data.size == 0) {
            return pe_image_error(CoffLinkStatus.InvalidLayout, entry.object, definition.section - 1, "PE entry must point into initialized executable storage");
        }

        entry_rva = place.rva + definition.value;
    }

    let data: Vector(Vector(Byte)) = [];
    let fixups: Vector(CoffBaseReloc) = [];
    let fixed = false;

    let i = 0;
    for (; i < layout.sections.length(); i++) {
        let section = layout.sections[i];
        let bytes: Vector(Byte) = [];
        for (let j = 0; j < section.parts.length(); j++) {
            let part = section.parts[j];
            let patched = coff_apply_section(inputs, symbols, layout.placements, options.image_base, part.object, part.section);
            if (patched.patch is null) {
                if (patched.diagnostic is !null) { return PeImageResult(errors=[patched.diagnostic]); }

                return pe_image_error(CoffLinkStatus.InvalidObject, part.object, part.section, "Relocation application produced no section");
            }

            let patch: CoffPatch = patched.patch;
            let offset = Int(layout.placements[part.object][part.section].offset);
            let k = 0;
            if (patch.bytes.length() != 0) {
                // contributions are sorted by offset; reuse the first buffer when offset == 0
                // and zero-pad only alignment gaps before appending subsequent chunks.
                if (bytes.length() == 0 && offset == 0) {
                    bytes = patch.bytes;
                } else {
                    pe_zeros(ref bytes, offset);
                    while (k < patch.bytes.length()) {
                        bytes.append(patch.bytes[k]);
                        k++;
                    }
                }
            }

            for (k = 0; k < patch.base_relocs.length(); k++) {
                let fixup = patch.base_relocs[k];
                // a 32-bit absolute address cannot survive high-address rebasing on AMD64.
                if (fixup.kind == 3U) { fixed = true; }

                fixups.append(fixup);
            }

            if (patch.fixed_base) { fixed = true; }
        }

        // stop raw file output at initialized_size; trailing BSS needs no disk bytes.
        pe_zeros(ref bytes, Int(section.initialized_size));
        data.append(bytes);
    }

    let exceptions = pe_exception_table(inputs, layout, data);
    if (exceptions.errors.length() != 0) { return PeImageResult(errors=exceptions.errors); }

    let export_rva = 0U;
    let export_size = 0U;
    let export_bindings: Vector(PeExportBinding) = [];
    if (directives.exports.length() != 0) {
        let exported = pe_export_table(inputs, layout, directives.exports, options.image_name, layout.image_size, import_id, alternates);
        if (exported.errors.length() != 0) { return PeImageResult(errors=exported.errors); }

        export_bindings = exported.bindings;
        let raw_size = pe_align(Long(exported.bytes.length()), 512);
        let image_size = pe_align(Long(layout.image_size) + Long(exported.bytes.length()), 4096);
        if (Long(layout.file_size) + raw_size > 2147483647L || image_size > 2147483647L ||
            Int128(UInt128(options.image_base)) + Int128(image_size) > Int128(UInt128(18446744073709551615UL))) {
            return pe_image_error(CoffLinkStatus.InvalidLayout, -1, -1, "PE export section exceeds the image range");
        }

        export_rva = layout.image_size;
        export_size = UInt32(exported.bytes.length());
        layout.sections.append(PeSection(name=[Byte(46), Byte(101), Byte(100), Byte(97), Byte(116), Byte(97)], flags=0x40000040U,
            size=export_size, initialized_size=export_size, rva=export_rva, raw_offset=layout.file_size, raw_size=UInt32(raw_size)));
        data.append(exported.bytes);
        layout.file_size += UInt32(raw_size);
        layout.image_size = UInt32(image_size);
    }

    let reloc_rva = 0U;
    let reloc_size = 0U;
    // omit .reloc when there are no base relocations; the image stays ASLR-capable.
    if (!fixed && fixups.length() != 0) {
        let encoded = pe_base_relocs(fixups);
        if (encoded.message.length() != 0) {
            return pe_image_error(CoffLinkStatus.InvalidObject, -1, -1, encoded.message);
        }

        let raw_size = pe_align(Long(encoded.bytes.length()), 512);
        let image_size = pe_align(Long(layout.image_size) + Long(encoded.bytes.length()), 4096);
        if (Long(layout.file_size) + raw_size > 2147483647L || image_size > 2147483647L ||
            Int128(UInt128(options.image_base)) + Int128(image_size) > Int128(UInt128(18446744073709551615UL))) {
            return pe_image_error(CoffLinkStatus.InvalidLayout, -1, -1, "PE relocation section exceeds the image range");
        }

        reloc_rva = layout.image_size;
        reloc_size = UInt32(encoded.bytes.length());
        layout.sections.append(PeSection(name=[Byte(46), Byte(114), Byte(101), Byte(108), Byte(111), Byte(99)], flags=0x42000040U,
            size=reloc_size, initialized_size=reloc_size, rva=reloc_rva, raw_offset=layout.file_size, raw_size=UInt32(raw_size)));
        data.append(encoded.bytes);
        layout.file_size += UInt32(raw_size);
        layout.image_size = UInt32(image_size);
    }

    let resource_rva = 0U;
    let resource_size = 0U;
    if (options.resources.length() != 0) {
        let encoded = pe_resource_table(options.resources, layout.image_size);
        if (encoded.message.length() != 0) {
            return pe_image_error(CoffLinkStatus.InvalidLayout, -1, -1, encoded.message);
        }

        let raw_size = pe_align(Long(encoded.bytes.length()), 512);
        let image_size = pe_align(Long(layout.image_size) + Long(encoded.bytes.length()), 4096);
        if (Long(layout.file_size) + raw_size > 2147483647L || image_size > 2147483647L ||
            Int128(UInt128(options.image_base)) + Int128(image_size) > Int128(UInt128(18446744073709551615UL))) {
            return pe_image_error(CoffLinkStatus.InvalidLayout, -1, -1, "PE resource section exceeds the image range");
        }

        resource_rva = layout.image_size;
        resource_size = UInt32(encoded.bytes.length());
        layout.sections.append(PeSection(name=[Byte(46), Byte(114), Byte(115), Byte(114), Byte(99)], flags=0x40000040U,
            size=resource_size, initialized_size=resource_size, rva=resource_rva, raw_offset=layout.file_size, raw_size=UInt32(raw_size)));
        data.append(encoded.bytes);
        layout.file_size += UInt32(raw_size);
        layout.image_size = UInt32(image_size);
    }

    let import_rva = 0U;
    let iat_rva = 0U;
    if (import_id >= 0) {
        import_rva = layout.placements[import_id][0].rva;
        iat_rva = import_rva + imported.iat_offset;
    }

    let bytes = pe_headers(layout, options, entry_rva, reloc_rva, reloc_size, fixed,
        import_rva, imported.directory_size, iat_rva, imported.iat_size, export_rva, export_size, exceptions.rva, exceptions.size, resource_rva, resource_size);
    for (i = 0; i < layout.sections.length(); i++) {
        let section = layout.sections[i];
        if (section.raw_size != 0U) {
            pe_zeros(ref bytes, Int(section.raw_offset));
            for (let j = 0; j < data[i].length(); j++) {
                bytes.append(data[i][j]);
            }

            pe_zeros(ref bytes, Int(section.raw_offset + section.raw_size));
        }
    }

    return PeImageResult(image=PeImage(bytes, layout, entry_rva, fixed, export_bindings));
}
