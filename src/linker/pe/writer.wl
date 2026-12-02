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
import pad_zeros from "../bytes.wl"
import LINK_BUFFER_MAX from "../limits.wl"


const PE_SIGNATURE: UInt64 = 0x00004550UL;
const PE32_PLUS_MAGIC: UInt64 = 0x20BUL;
const PE_DIRECTORY_OFFSET: Int = 112;
const PE_DIRECTORY_COUNT: UInt64 = 16UL;
const PE_DIR_EXPORT: Int = 0;
const PE_DIR_IMPORT: Int = 1;
const PE_DIR_RESOURCE: Int = 2;
const PE_DIR_EXCEPTION: Int = 3;
const PE_DIR_BASERELOC: Int = 5;
const PE_DIR_IAT: Int = 12;

const PE_FILE_RELOCS_STRIPPED: UInt64 = 0x0001UL;
const PE_FILE_EXECUTABLE: UInt64 = 0x0002UL;
const PE_FILE_LARGE_ADDRESS_AWARE: UInt64 = 0x0020UL;
const PE_FILE_DLL: UInt64 = 0x2000UL;
const PE_DLL_HIGH_ENTROPY_VA: UInt64 = 0x0020UL;
const PE_DLL_DYNAMIC_BASE: UInt64 = 0x0040UL;
const PE_DLL_NX_COMPAT: UInt64 = 0x0100UL;
const PE_DLL_TERMINAL_SERVER_AWARE: UInt64 = 0x8000UL;

const PE_SECTION_INITIALIZED_DATA: UInt32 = 0x00000040U;
const PE_SECTION_DISCARDABLE: UInt32 = 0x02000000U;
const PE_SECTION_READ: UInt32 = 0x40000000U;

struct PeDirectory(rva: UInt32 = 0U, size: UInt32 = 0U)

struct PeDirectories(
    exports: PeDirectory = PeDirectory(),
    imports: PeDirectory = PeDirectory(),
    resources: PeDirectory = PeDirectory(),
    exceptions: PeDirectory = PeDirectory(),
    relocs: PeDirectory = PeDirectory(),
    iat: PeDirectory = PeDirectory()
)

func pe_image_error(status: CoffLinkStatus, object: Int, section: Int, message: String) -> PeImageResult {
    return PeImageResult(errors=[CoffLinkError(status=status, object=object, section=section, message=message)]);
}

func pe_append_section(ref layout: PeLayout, data: Vector(Vector(Byte)), image_base: UInt64,
    name: String, flags: UInt32, payload: Vector(Byte)) -> Optional(PeDirectory) {
// append a synthesized loader section after layout; its RVA is the previous image_size.
    let raw_size = pe_align(Long(payload.length()), PE_FILE_ALIGN);
    let image_size = pe_align(Long(layout.image_size) + Long(payload.length()), PE_SECTION_ALIGN);
    if (Long(layout.file_size) + raw_size > Long(LINK_BUFFER_MAX) || image_size > PE_IMAGE_MAX ||
        Int128(UInt128(image_base)) + Int128(image_size) > Int128(UInt128(18446744073709551615UL))) {
        return null;
    }

    let directory = PeDirectory(layout.image_size, UInt32(payload.length()));
    let encoded_name: Vector(Byte) = [];
    for (let b = 0; b < name.length(); b++) {
        encoded_name.append(name[b]);
    }
    layout.sections.append(PeSection(name=encoded_name, flags=flags, size=directory.size, initialized_size=directory.size,
        rva=directory.rva, raw_offset=layout.file_size, raw_size=UInt32(raw_size)));
    data.append(payload);
    layout.file_size += UInt32(raw_size);
    layout.image_size = UInt32(image_size);
    return directory;
}

func pe_write_directory(bytes: Vector(Byte), header: Int, index: Int, directory: PeDirectory) -> Void {
    let offset = header + PE_DIRECTORY_OFFSET + index * 8;
    coff_put_word(bytes, offset, 4, UInt64(directory.rva));
    coff_put_word(bytes, offset + 4, 4, UInt64(directory.size));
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

func pe_headers(layout: PeLayout, options: PeOptions, entry: UInt32, fixed: Bool, directories: PeDirectories) -> Vector(Byte) {
// zero timestamps and checksums for reproducible PE builds
    let bytes: Vector(Byte) = [];
    pad_zeros(ref bytes, Int(layout.headers_size));
    coff_put_word(bytes, 0, 2, UInt64(PE_DOS_SIGNATURE));
    coff_put_word(bytes, 2, 2, 64UL);
    coff_put_word(bytes, 8, 2, 4UL);
    coff_put_word(bytes, 24, 2, 64UL);
    coff_put_word(bytes, 60, 4, UInt64(PE_DOS_HEADER_SIZE));

    let coff = PE_DOS_HEADER_SIZE + PE_SIGNATURE_SIZE;
    coff_put_word(bytes, PE_DOS_HEADER_SIZE, PE_SIGNATURE_SIZE, PE_SIGNATURE);
    coff_put_word(bytes, coff, 2, UInt64(COFF_MACHINE_AMD64));
    coff_put_word(bytes, coff + 2, 2, UInt64(layout.sections.length()));
    coff_put_word(bytes, coff + 16, 2, UInt64(PE_OPTIONAL_HEADER_SIZE));
    let flags = PE_FILE_EXECUTABLE | PE_FILE_LARGE_ADDRESS_AWARE;
    if fixed { flags |= PE_FILE_RELOCS_STRIPPED; }
    if (options.is_dll) { flags |= PE_FILE_DLL; }
    coff_put_word(bytes, coff + 18, 2, flags);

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

    let header = coff + PE_COFF_HEADER_SIZE;
    coff_put_word(bytes, header, 2, PE32_PLUS_MAGIC);
    coff_put_word(bytes, header + 4, 4, code);
    coff_put_word(bytes, header + 8, 4, initialized);
    coff_put_word(bytes, header + 12, 4, uninitialized);
    coff_put_word(bytes, header + 16, 4, UInt64(entry));
    coff_put_word(bytes, header + 20, 4, UInt64(first_code));
    coff_put_word(bytes, header + 24, 8, options.image_base);
    coff_put_word(bytes, header + 32, 4, UInt64(PE_SECTION_ALIGN));
    coff_put_word(bytes, header + 36, 4, UInt64(PE_FILE_ALIGN));
    coff_put_word(bytes, header + 40, 2, 6UL);
    coff_put_word(bytes, header + 48, 2, 6UL);
    coff_put_word(bytes, header + 56, 4, UInt64(layout.image_size));
    coff_put_word(bytes, header + 60, 4, UInt64(layout.headers_size));

    coff_put_word(bytes, header + 68, 2, UInt64(options.subsystem));
    let dll_flags = PE_DLL_NX_COMPAT | PE_DLL_TERMINAL_SERVER_AWARE;
    // high-entropy ASLR is safe when no 32-bit absolute (DIR32) fixups exist.
    if (!fixed) { dll_flags |= PE_DLL_DYNAMIC_BASE | PE_DLL_HIGH_ENTROPY_VA; }
    coff_put_word(bytes, header + 70, 2, dll_flags);
    coff_put_word(bytes, header + 72, 8, options.stack_reserve);
    coff_put_word(bytes, header + 80, 8, options.stack_commit);
    coff_put_word(bytes, header + 88, 8, options.heap_reserve);
    coff_put_word(bytes, header + 96, 8, options.heap_commit);
    coff_put_word(bytes, header + 108, 4, PE_DIRECTORY_COUNT);

    pe_write_directory(bytes, header, PE_DIR_EXPORT, directories.exports);
    pe_write_directory(bytes, header, PE_DIR_IMPORT, directories.imports);
    pe_write_directory(bytes, header, PE_DIR_RESOURCE, directories.resources);
    pe_write_directory(bytes, header, PE_DIR_EXCEPTION, directories.exceptions);
    pe_write_directory(bytes, header, PE_DIR_BASERELOC, directories.relocs);
    pe_write_directory(bytes, header, PE_DIR_IAT, directories.iat);

    for (i = 0; i < layout.sections.length(); i++) {
        let section = layout.sections[i];
        let offset = header + PE_OPTIONAL_HEADER_SIZE + i * PE_SECTION_HEADER_SIZE;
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

struct __PeInputs(
    objects: Vector(CoffObject) = [],
    symbols: CoffSymbolResult = CoffSymbolResult(),
    exports: Vector(PeExport) = [],
    alternates: Vector(CoffAlias) = [],
    imported: PeImports = PeImports(),
    import_id: Int = -1
)

struct __PeSectionData(
    data: Vector(Vector(Byte)) = [],
    fixups: Vector(CoffBaseReloc) = [],
    fixed: Bool = false
)

func __pe_prepare_inputs(raw_objects: Vector(CoffObject), options: PeOptions, ref prepared: __PeInputs) -> Vector(CoffLinkError) {
// run section GC before resolving DLL imports so dead code never pulls unused DLLs.
    let selected = coff_select_objects(raw_objects);
    if (selected.errors.length() != 0) { return selected.errors; }

    let allocated = coff_allocate_common(selected.objects);
    if (allocated.errors.length() != 0) { return allocated.errors; }

    let objects = allocated.objects;
    let collect = options.gc_sections && coff_has_gc_sections(objects);
    let directives = coff_collect_directives(objects);
    if (directives.errors.length() != 0) { return directives.errors; }
    if (!options.libraries_ready && !directives.no_libraries) {
        for (let lib = 0; lib < directives.libraries.length(); lib++) {
            if (!directives.excluded.contains_key(directives.libraries[lib].key)) {
                return [CoffLinkError(status=CoffLinkStatus.Unsupported,
                    object=directives.libraries[lib].object, section=directives.libraries[lib].section,
                    message="COFF default libraries require driver discovery before PE layout")];
            }
        }
    }

    let explicit_names: Dict(String, Bool) = Dict();
    let explicit_ordinals: Dict(UInt32, Bool) = Dict();
    for (let exp = 0; exp < options.exports.length(); exp++) {
        let item = options.exports[exp];
        if (item.symbol.length() == 0) { item.symbol = item.name; }
        if (item.forwarder.length() != 0 && !pe_forwarder_valid(item.forwarder)) {
            return [CoffLinkError(status=CoffLinkStatus.InvalidLayout, object=-1, message="Invalid PE export forwarder")];
        }
        if (item.name.length() != 0) {
            if (explicit_names.contains_key(item.name)) {
                return [CoffLinkError(status=CoffLinkStatus.InvalidLayout, object=-1,
                    message="Duplicate PE export name '" + item.name + "'")];
            }

            explicit_names.put(item.name, true);
        }

        let ordinal = item.ordinal;
        if (ordinal is !null) {
            if (explicit_ordinals.contains_key(ordinal)) {
                return [CoffLinkError(status=CoffLinkStatus.InvalidLayout, object=-1, message="Duplicate PE export ordinal")];
            }

            explicit_ordinals.put(ordinal, true);
        }

        if (!coff_directive_export(ref directives, item)) {
            return [CoffLinkError(status=CoffLinkStatus.InvalidLayout, object=-1, message="Conflicting PE export declarations")];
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
                return [preliminary.errors[bad]];
            }
        }

        // defer undefined-symbol errors until after GC; dead references need no imports.
        let collected = coff_collect_sections(inputs, preliminary, required);
        if (collected.errors.length() != 0) { return collected.errors; }

        inputs = collected.objects;
    }

    let imported = PeImports();
    let import_id = -1;
    if (options.imports.length() != 0) {
        let selected = pe_select_imports(inputs, options.imports, required, alternates);
        if (selected.errors.length() != 0) { return selected.errors; }

        imported = pe_make_imports(selected.entries, selected.direct);
        if (imported.errors.length() != 0) { return imported.errors; }
        if (imported.object is !null) {
            let generated: CoffObject = imported.object;
            import_id = inputs.length();
            inputs.append(generated);
        }
    }

    let symbols = coff_resolve_symbols(inputs, required, alternates);
    if (symbols.errors.length() != 0) { return symbols.errors; }

    prepared = __PeInputs(inputs, symbols, directives.exports, alternates, imported, import_id);
    return [];
}

func __pe_entry_rva(inputs: Vector(CoffObject), symbols: CoffSymbolResult, layout: PeLayout,
    import_id: Int, name: String, ref entry_rva: UInt32) -> Optional(CoffLinkError) {
    if (name.length() == 0) {
        return null;
    }

    let entry = pe_entry(inputs, symbols, name);
    if (entry.object < 0) {
        return CoffLinkError(status=CoffLinkStatus.UndefinedSymbol, object=-1, message="PE entry symbol '" + name + "' is not defined");
    }
    if (entry.object == import_id) {
        return CoffLinkError(status=CoffLinkStatus.InvalidLayout, object=-1, message="PE entry must be defined by an input object, not a DLL import");
    }

    let definition = inputs[entry.object].symbols[entry.symbol];
    if (definition.section <= 0) {
        return CoffLinkError(status=CoffLinkStatus.InvalidLayout, object=entry.object, message="PE entry must point into initialized executable storage");
    }

    let input = inputs[entry.object].sections[definition.section - 1];
    let place = layout.placements[entry.object][definition.section - 1];
    if (place.section == 0 || definition.value >= input.size || (input.flags & 0x20000000U) == 0U || input.data.size == 0) {
        return CoffLinkError(status=CoffLinkStatus.InvalidLayout, object=entry.object, section=definition.section - 1, message="PE entry must point into initialized executable storage");
    }
    entry_rva = place.rva + definition.value;

    return null;
}

func __pe_patch_sections(inputs: Vector(CoffObject), symbols: CoffSymbolResult, layout: PeLayout,
    image_base: UInt64, ref content: __PeSectionData) -> Optional(CoffLinkError) {
// keep 1:1 indexing between layout.sections and data payloads (empty for pure BSS).
    for (let i = 0; i < layout.sections.length(); i++) {
        let section = layout.sections[i];
        let bytes: Vector(Byte) = [];
        for (let j = 0; j < section.parts.length(); j++) {
            let part = section.parts[j];
            let patched = coff_apply_section(inputs, symbols, layout.placements, image_base, part.object, part.section);
            if (patched.patch is null) {
                if (patched.diagnostic is !null) { return patched.diagnostic; }
                return CoffLinkError(status=CoffLinkStatus.InvalidObject, object=part.object,
                    section=part.section, message="Relocation application produced no section");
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
                    pad_zeros(ref bytes, offset);
                    while (k < patch.bytes.length()) {
                        bytes.append(patch.bytes[k]);
                        k++;
                    }
                }
            }

            for (k = 0; k < patch.base_relocs.length(); k++) {
                let fixup = patch.base_relocs[k];
                // a 32-bit absolute address cannot survive high-address rebasing on AMD64.
                if (fixup.kind == 3U) { content.fixed = true; }
                content.fixups.append(fixup);
            }
            if (patch.fixed_base) { content.fixed = true; }
        }
        // stop raw file output at initialized_size; trailing BSS needs no disk bytes.
        pad_zeros(ref bytes, Int(section.initialized_size));
        content.data.append(bytes);
    }

    return null;
}

func __pe_image_bytes(layout: PeLayout, options: PeOptions, entry_rva: UInt32, fixed: Bool,
    directories: PeDirectories, data: Vector(Vector(Byte))) -> Vector(Byte) {
    let bytes = pe_headers(layout, options, entry_rva, fixed, directories);
    for (let i = 0; i < layout.sections.length(); i++) {
        let section = layout.sections[i];
        if (section.raw_size != 0U) {
            pad_zeros(ref bytes, Int(section.raw_offset));
            for (let j = 0; j < data[i].length(); j++) {
                bytes.append(data[i][j]);
            }
            pad_zeros(ref bytes, Int(section.raw_offset + section.raw_size));
        }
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

    let prepared = __PeInputs();
    let errors = __pe_prepare_inputs(raw_objects, options, ref prepared);
    if (errors.length() != 0) { return PeImageResult(errors=errors); }

    let inputs = prepared.objects;
    let import_id = prepared.import_id;
    let spare = 1;
    if (prepared.exports.length() != 0) { spare++; }
    if (options.resources.length() != 0) { spare++; }
    let planned = plan_pe(inputs, import_id, spare, true);
    if (planned.layout is null) { return PeImageResult(errors=planned.errors); }

    let layout: PeLayout = planned.layout;
    if (Int128(UInt128(options.image_base)) + Int128(layout.image_size) > Int128(UInt128(18446744073709551615UL))) {
        return pe_image_error(CoffLinkStatus.InvalidLayout, -1, -1, "PE image address range exceeds 64-bit addressing");
    }

    let entry_rva = 0U;
    let entry_error = __pe_entry_rva(inputs, prepared.symbols, layout, import_id, options.entry, ref entry_rva);
    if (entry_error is !null) { return PeImageResult(errors=[entry_error]); }

    let content = __PeSectionData();
    let patch_error = __pe_patch_sections(inputs, prepared.symbols, layout, options.image_base, ref content);
    if (patch_error is !null) { return PeImageResult(errors=[patch_error]); }

    let data = content.data;
    let exceptions = pe_exception_table(inputs, layout, data);
    if (exceptions.errors.length() != 0) { return PeImageResult(errors=exceptions.errors); }

    let directories = PeDirectories(exceptions=PeDirectory(exceptions.rva, exceptions.size));
    let export_bindings: Vector(PeExportBinding) = [];
    if (prepared.exports.length() != 0) {
        let exported = pe_export_table(inputs, layout, prepared.exports, options.image_name, layout.image_size, import_id, prepared.alternates);
        if (exported.errors.length() != 0) { return PeImageResult(errors=exported.errors); }

        export_bindings = exported.bindings;
        let directory = pe_append_section(ref layout, data, options.image_base, ".edata",
            PE_SECTION_READ | PE_SECTION_INITIALIZED_DATA, exported.bytes);
        if (directory is null) {
            return pe_image_error(CoffLinkStatus.InvalidLayout, -1, -1, "PE export section exceeds the image range");
        }

        directories.exports = directory;
    }

    // omit .reloc when there are no base relocations; the image stays ASLR-capable.
    if (!content.fixed && content.fixups.length() != 0) {
        let encoded = pe_base_relocs(content.fixups);
        if (encoded.message.length() != 0) {
            return pe_image_error(CoffLinkStatus.InvalidObject, -1, -1, encoded.message);
        }

        let directory = pe_append_section(ref layout, data, options.image_base, ".reloc",
            PE_SECTION_READ | PE_SECTION_INITIALIZED_DATA | PE_SECTION_DISCARDABLE, encoded.bytes);
        if (directory is null) {
            return pe_image_error(CoffLinkStatus.InvalidLayout, -1, -1, "PE relocation section exceeds the image range");
        }

        directories.relocs = directory;
    }

    if (options.resources.length() != 0) {
        let encoded = pe_resource_table(options.resources, layout.image_size);
        if (encoded.message.length() != 0) {
            return pe_image_error(CoffLinkStatus.InvalidLayout, -1, -1, encoded.message);
        }

        let directory = pe_append_section(ref layout, data, options.image_base, ".rsrc",
            PE_SECTION_READ | PE_SECTION_INITIALIZED_DATA, encoded.bytes);
        if (directory is null) {
            return pe_image_error(CoffLinkStatus.InvalidLayout, -1, -1, "PE resource section exceeds the image range");
        }

        directories.resources = directory;
    }

    let import_rva = 0U;
    let iat_rva = 0U;
    if (import_id >= 0) {
        import_rva = layout.placements[import_id][0].rva;
        iat_rva = import_rva + prepared.imported.iat_offset;
    }

    directories.imports = PeDirectory(import_rva, prepared.imported.directory_size);
    directories.iat = PeDirectory(iat_rva, prepared.imported.iat_size);

    let bytes = __pe_image_bytes(layout, options, entry_rva, content.fixed, directories, data);
    return PeImageResult(image=PeImage(bytes, layout, entry_rva, content.fixed, export_bindings));
}
