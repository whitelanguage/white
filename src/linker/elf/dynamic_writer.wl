// src/linker/elf/dynamic_writer.wl
import * from "model.wl"
import * from "image_model.wl"
import ElfShared from "shared_model.wl"
import elf_plan_dynamic from "dynamic_plan.wl"
import ElfDynamicTables, elf_dynamic_tables from "dynamic_tables.wl"
import zero_bytes from "../bytes.wl"
import elf_apply_dynamic, elf_defined_address from "dynamic_relocs.wl"
import elf_image_layout, elf_image_align, elf_load_alignment from "layout.wl"
import ElfDynamicPlan, elf_plt_entry_size from "dynamic_model.wl"
import elf_entry_symbol from "symbols.wl"
import elf_put, elf_program_header, ElfAddress from "writer.wl"
import elf_name_matches from "reader.wl"
import elf_frame_bytes from "frames.wl"
import elf_frame_header from "frame_header.wl"
import ElfDynamicSlots, elf_dynamic_array_slot, elf_dynamic_sections from "image_sections.wl"
import * from "format.wl"
import LINK_BUFFER_MAX from "../limits.wl"


func elf_image_section(ref object: ElfObject, name: String, data: Vector(Byte), flags: UInt64, alignment: UInt64) -> Int {
// map payload bytes only; section name sits at the tail of the backing buffer.
    let at = object.bytes.length();
    for (let i = 0; i < data.length(); i++) {
        object.bytes.append(data[i]);
    }

    let name_at = object.bytes.length();

    for (let b = 0; b < name.length(); b++) {
        object.bytes.append(name[b]);
    }

    let slot = object.sections.length();

    object.sections.append(ElfSection(name=ElfSpan(name_at, name.length()), kind=SHT_PROGBITS, flags=flags, size=UInt64(data.length()),
        alignment=alignment, data=ElfSpan(at, data.length()), link=0U, info=0U, entsize=0UL, header=0));

    return slot;
}

func elf_dynamic_tag(bytes: Vector(Byte), ref at: Int, tag: Long, value: UInt64) -> Void {
    elf_put(bytes, at, 8, UInt64(tag));
    elf_put(bytes, at + 8, 8, value);
    at += 16;
}

struct __ElfDynamicStorage(
    object: ElfObject = ElfObject(),
    slots: ElfDynamicSlots = ElfDynamicSlots(),
    rela_count: Int = 0,
    dynamic_size: Int = 0,
    protected_size: UInt64 = 0UL,
    frame_header_size: Int = 0,
    message: String = ""
)

func __elf_reserve_dynamic(objects: Vector(ElfObject), plan: ElfDynamicPlan, tables: ElfDynamicTables, interp: Vector(Byte),
    page: UInt64, shared_output: Bool, machine: UInt32) -> __ElfDynamicStorage {
    let rela_count = plan.runtime.length();
    for (let g = 0; g < plan.got.length(); g++) {
        let target = plan.got[g];
        if (plan.got_symbols[g] > 0 || (shared_output && target.definition.object >= 0 &&
            objects[target.definition.object].symbols[target.definition.symbol].section != -1)) { rela_count++; }
    }
    if (rela_count > LINK_BUFFER_MAX / 24 || tables.needed.length() > LINK_BUFFER_MAX / 16 - 22) {
        return __ElfDynamicStorage(message="ELF dynamic records exceed the image size limit");
    }

    let tag_count = tables.needed.length() + 13;
    if (tables.need_count != 0) { tag_count += 3; }
    for (let array = 0; array < 3; array++) {
        if (plan.arrays.sizes[array] != 0) { tag_count += 2; }
    }

    let dynamic_size = tag_count * 16;
    let got_size = plan.got.length() * 8;
    let arrays_size = UInt64(plan.arrays.sizes[0]) + UInt64(plan.arrays.sizes[1]) + UInt64(plan.arrays.sizes[2]);
    let protected_size = elf_image_align(UInt64(dynamic_size) + UInt64(got_size) + arrays_size, page);
    if (protected_size > UInt64(LINK_BUFFER_MAX)) { return __ElfDynamicStorage(message="ELF GOT exceeds the image size limit"); }

    // lay out synthetic sections with normal segment rules; the trailing writable
    // section pads RELRO to a page boundary so original BSS stays outside PT_GNU_RELRO.
    let metadata = ElfObject(machine=machine);
    let slots: ElfDynamicSlots = ElfDynamicSlots();
    slots.plt = elf_image_section(ref metadata, ".plt", zero_bytes(plan.plt.length() * elf_plt_entry_size(machine)), 6UL, 16UL);
    slots.interp = elf_image_section(ref metadata, ".interp", interp, 2UL, 1UL);
    slots.dynstr = elf_image_section(ref metadata, ".dynstr", tables.strings, 2UL, 1UL);
    slots.dynsym = elf_image_section(ref metadata, ".dynsym", tables.symbols, 2UL, 8UL);
    slots.hash = elf_image_section(ref metadata, ".hash", tables.hashes, 2UL, 8UL);
    slots.versym = elf_image_section(ref metadata, ".gnu.version", tables.versym, 2UL, 2UL);
    slots.verneed = elf_image_section(ref metadata, ".gnu.version_r", tables.verneed, 2UL, 8UL);
    slots.rela = elf_image_section(ref metadata, ".rela.dyn", zero_bytes(rela_count * 24), 2UL, 8UL);

    // keep empty lifecycle/metadata sections so alignments and indices stay uniform.
    slots.dynamic = elf_image_section(ref metadata, ".dynamic", zero_bytes(dynamic_size), 3UL, page);
    slots.got = elf_image_section(ref metadata, ".got", zero_bytes(got_size), 3UL, 8UL);
    slots.preinit_array = elf_image_section(ref metadata, ".preinit_array", zero_bytes(plan.arrays.sizes[0]), 3UL, 8UL);
    slots.init_array = elf_image_section(ref metadata, ".init_array", zero_bytes(plan.arrays.sizes[1]), 3UL, 8UL);
    slots.fini_array = elf_image_section(ref metadata, ".fini_array", zero_bytes(plan.arrays.sizes[2]), 3UL, 8UL);
    slots.relro_padding = elf_image_section(ref metadata, ".relro.padding",
        zero_bytes(Int(protected_size) - dynamic_size - got_size - Int(arrays_size)), 3UL, 1UL);

    let frame_header_size = 0;
    if (plan.frames.size != 0) { frame_header_size = 12 + plan.frames.fdes.length() * 8; }
    slots.eh_frame = elf_image_section(ref metadata, ".eh_frame", elf_frame_bytes(objects, plan.frames), 2UL, 8UL);
    slots.eh_frame_hdr = elf_image_section(ref metadata, ".eh_frame_hdr", zero_bytes(frame_header_size), 2UL, 4UL);

    return __ElfDynamicStorage(metadata, slots, rela_count, dynamic_size, protected_size, frame_header_size);
}

func __elf_place_dynamic_bytes(bytes: Vector(Byte), inputs: Vector(ElfObject), ref layout: ElfLayout, plan: ElfDynamicPlan,
    places: Vector(ElfPlacement), slots: ElfDynamicSlots) -> Void {
    for (let input = 0; input < inputs.length(); input++) {
        let source = inputs[input].bytes;
        for (let s = 0; s < inputs[input].sections.length(); s++) {
            let place = layout.placements[input][s];
            if (place.file < 0) { continue; }
            let data = inputs[input].sections[s].data;
            for (let b = 0; b < data.size; b++) {
                bytes[place.file + b] = source[data.offset + b];
            }
        }
    }

    for (let contribution = 0; contribution < plan.arrays.parts.length(); contribution++) {
        let part = plan.arrays.parts[contribution];
        let array = places[elf_dynamic_array_slot(slots, part.kind)];
        let place = ElfPlacement(array.file + part.offset, array.address + UInt64(part.offset));
        layout.placements[part.object][part.section] = place;
        let data = inputs[part.object].sections[part.section].data;
        for (let b = 0; b < data.size; b++) {
            bytes[place.file + b] = inputs[part.object].bytes[data.offset + b];
        }
    }

    let frames = places[slots.eh_frame];
    for (let frame = 0; frame < plan.frames.parts.length(); frame++) {
        let part = plan.frames.parts[frame];
        layout.placements[part.object][part.section] = ElfPlacement(frames.file + part.offset, frames.address + UInt64(part.offset));
    }
}

func __elf_write_dynamic_tags(bytes: Vector(Byte), plan: ElfDynamicPlan, tables: ElfDynamicTables, places: Vector(ElfPlacement),
    slots: ElfDynamicSlots, shared_output: Bool, soname_at: Int, rela_size: Int) -> Void {
    let dynamic = places[slots.dynamic];
    let at = dynamic.file;
    for (let n = 0; n < tables.needed.length(); n++) {
        elf_dynamic_tag(bytes, ref at, DT_NEEDED, UInt64(tables.needed[n]));
    }
    if shared_output { elf_dynamic_tag(bytes, ref at, DT_SONAME, UInt64(soname_at)); }
    elf_dynamic_tag(bytes, ref at, DT_HASH, places[slots.hash].address);
    elf_dynamic_tag(bytes, ref at, DT_STRTAB, places[slots.dynstr].address);
    elf_dynamic_tag(bytes, ref at, DT_STRSZ, UInt64(tables.strings.length()));
    elf_dynamic_tag(bytes, ref at, DT_SYMTAB, places[slots.dynsym].address);
    elf_dynamic_tag(bytes, ref at, DT_SYMENT, 24UL);
    elf_dynamic_tag(bytes, ref at, DT_RELA, places[slots.rela].address);
    elf_dynamic_tag(bytes, ref at, DT_RELASZ, UInt64(rela_size));
    elf_dynamic_tag(bytes, ref at, DT_RELAENT, 24UL);

    for (let lifecycle = 0; lifecycle < 3; lifecycle++) {
        if (plan.arrays.sizes[lifecycle] == 0) { continue; }
        let address_tag = DT_PREINIT_ARRAY;
        let size_tag = DT_PREINIT_ARRAYSZ;
        if (lifecycle == 1) {
            address_tag = DT_INIT_ARRAY;
            size_tag = DT_INIT_ARRAYSZ;
        }
        if (lifecycle == 2) {
            address_tag = DT_FINI_ARRAY;
            size_tag = DT_FINI_ARRAYSZ;
        }
        elf_dynamic_tag(bytes, ref at, address_tag, places[elf_dynamic_array_slot(slots, lifecycle)].address);
        elf_dynamic_tag(bytes, ref at, size_tag, UInt64(plan.arrays.sizes[lifecycle]));
    }
    if (tables.need_count != 0) {
        // glibc allocates its version map from DT_VERNEED/DT_VERDEF; emitting
        // DT_VERSYM alone would make relocation lookup index an unallocated map.
        elf_dynamic_tag(bytes, ref at, DT_VERSYM, places[slots.versym].address);
        elf_dynamic_tag(bytes, ref at, DT_VERNEED, places[slots.verneed].address);
        elf_dynamic_tag(bytes, ref at, DT_VERNEEDNUM, UInt64(tables.need_count));
    }

    // include DT_DEBUG for executables and DT_BIND_NOW / DF_1_NOW for eager RELRO binding.
    if (!shared_output) { elf_dynamic_tag(bytes, ref at, DT_DEBUG, 0UL); }
    elf_dynamic_tag(bytes, ref at, DT_BIND_NOW, 0UL);
    elf_dynamic_tag(bytes, ref at, DT_FLAGS, DF_BIND_NOW);
    elf_dynamic_tag(bytes, ref at, DT_FLAGS_1, DF_1_NOW);
    elf_dynamic_tag(bytes, ref at, DT_NULL, 0UL);
}

func __elf_write_dynamic_headers(bytes: Vector(Byte), layout: ElfLayout, storage: __ElfDynamicStorage, places: Vector(ElfPlacement),
    page: UInt64, base: UInt64, entry: UInt64, shared_output: Bool, interp_size: Int) -> Void {
    let dynamic = places[storage.slots.dynamic];
    let frame_header = places[storage.slots.eh_frame_hdr];

    elf_put(bytes, 0, 4, UInt64(ELF_MAGIC));
    bytes[4] = Byte(2);
    bytes[5] = Byte(1);
    bytes[6] = Byte(1);

    let image_kind = ET_EXEC;
    if shared_output { image_kind = ET_DYN; }
    elf_put(bytes, 16, 2, UInt64(image_kind));
    elf_put(bytes, 18, 2, UInt64(storage.object.machine));
    elf_put(bytes, 20, 4, 1UL);
    elf_put(bytes, 24, 8, entry);
    elf_put(bytes, 32, 8, 64UL);
    elf_put(bytes, 52, 2, 64UL);
    elf_put(bytes, 54, 2, 56UL);

    let phnum = layout.segments.length() + 5;
    if shared_output { phnum--; }
    if (storage.frame_header_size != 0) { phnum++; }
    elf_put(bytes, 56, 2, UInt64(phnum));
    elf_program_header(bytes, 64, PT_PHDR, 4U, 64UL, base + 64UL, UInt64(phnum * 56), UInt64(phnum * 56), 8UL);
    let load_headers = 120;
    if (!shared_output) {
        let interpreter_place = places[storage.slots.interp];
        elf_program_header(bytes, 120, PT_INTERP, 4U, UInt64(interpreter_place.file), interpreter_place.address,
            UInt64(interp_size), UInt64(interp_size), 1UL);
        load_headers = 176;
    }

    for (let p = 0; p < layout.segments.length(); p++) {
        let segment = layout.segments[p];
        elf_program_header(bytes, load_headers + p * 56, PT_LOAD, segment.flags, UInt64(segment.offset), segment.address,
            UInt64(segment.filesz), segment.memsz, page);
    }

    let ph = load_headers + layout.segments.length() * 56;
    elf_program_header(bytes, ph, PT_DYNAMIC, 6U, UInt64(dynamic.file), dynamic.address, UInt64(storage.dynamic_size), UInt64(storage.dynamic_size), 8UL);
    elf_program_header(bytes, ph + 56, PT_GNU_RELRO, 4U, UInt64(dynamic.file), dynamic.address, storage.protected_size, storage.protected_size, 1UL);
    elf_program_header(bytes, ph + 112, PT_GNU_STACK, 6U, 0UL, 0UL, 0UL, 0UL, 16UL);
    if (storage.frame_header_size != 0) {
        elf_program_header(bytes, ph + 168, PT_GNU_EH_FRAME, 4U, UInt64(frame_header.file), frame_header.address,
            UInt64(storage.frame_header_size), UInt64(storage.frame_header_size), 4UL);
    }
}

func write_dynamic_elf(objects: Vector(ElfObject), libraries: Vector(ElfShared), interpreter: String, entry: String = "_start", base: UInt64 = 4194304UL, machine: UInt32 = 62U) -> ElfImageResult {
// write a dynamically linked ELF64 executable
    return elf_dynamic_image(objects, libraries, interpreter, entry, base, false, "", machine);
}

func elf_dynamic_image(objects: Vector(ElfObject), libraries: Vector(ElfShared), interpreter: String, entry: String, base: UInt64, shared_output: Bool, soname: String, machine: UInt32 = 62U) -> ElfImageResult {
// emit a dynamic ELF64 executable or shared library sharing one layout pass
    let page = elf_load_alignment(machine);
    if (objects.length() == 0 || (base & (page - 1UL)) != 0UL ||
        (!shared_output && (entry.length() == 0 || base < page || base > 140737488355328UL - UInt64(LINK_BUFFER_MAX))) ||
        (shared_output && base != 0UL)) {
        return ElfImageResult(message="Invalid ELF entry or image base");
    }

    if (!shared_output && (interpreter.length() == 0 || interpreter.length() >= 4096 || interpreter[0] != Byte('/'))) {
        return ElfImageResult(message="ELF interpreter must be an absolute path shorter than 4096 bytes");
    }

    let interp: Vector(Byte) = [];
    for (let c = 0; c < interpreter.length(); c++) {
        if (interpreter[c] == Byte(0)) { return ElfImageResult(message="ELF interpreter contains a NUL byte"); }

        interp.append(interpreter[c]);
    }

    if (!shared_output) { interp.append(Byte(0)); }

    let plan = elf_plan_dynamic(objects, libraries, shared_output, machine);
    if (plan.message.length() != 0) { return ElfImageResult(message=plan.message); }

    let tables = elf_dynamic_tables(objects, libraries, plan);
    if (tables.message.length() != 0) { return ElfImageResult(message=tables.message); }

    let soname_at = 0;
    if shared_output {
        if (soname.length() == 0 || soname.length() >= 4096 || tables.strings.length() > LINK_BUFFER_MAX - 1 - soname.length()) {
            return ElfImageResult(message="ELF shared output requires a nonempty SONAME shorter than 4096 bytes");
        }

        soname_at = tables.strings.length();

        for (let b = 0; b < soname.length(); b++) {
            if (soname[b] == Byte(0)) { return ElfImageResult(message="ELF SONAME contains a NUL byte"); }

            tables.strings.append(soname[b]);
        }

        tables.strings.append(Byte(0));
    }

    let entry_ref = ElfSymbolRef();
    if (!shared_output) {
        entry_ref = elf_entry_symbol(objects, plan.names, entry);
        if (entry_ref.object < 0) { return ElfImageResult(message="Undefined ELF entry symbol"); }

        let symbol = objects[entry_ref.object].symbols[entry_ref.symbol];
        if (symbol.section <= 0) { return ElfImageResult(message="ELF entry must belong to executable storage"); }

        let section = objects[entry_ref.object].sections[symbol.section];
        if ((section.flags & 4UL) == 0UL || symbol.value >= section.size || section.kind != SHT_PROGBITS) {
            return ElfImageResult(message="ELF entry must belong to initialized executable storage");
        }
    }

    let storage = __elf_reserve_dynamic(objects, plan, tables, interp, page, shared_output, machine);
    if (storage.message.length() != 0) { return ElfImageResult(message=storage.message); }

    let slots = storage.slots;

    let inputs: Vector(ElfObject) = [];
    let kept = ElfSelection();
    for (let o = 0; o < objects.length(); o++) {
        inputs.append(objects[o]);
        let flags: Vector(Bool) = [];
        for (let sec = 0; sec < objects[o].sections.length(); sec++) {
            let kind = objects[o].sections[sec].kind;
            let frame = (objects[o].sections[sec].flags & 2UL) != 0UL && elf_name_matches(objects[o], objects[o].sections[sec].name, ".eh_frame");
            flags.append(plan.selection.kept[o][sec] && kind != SHT_INIT_ARRAY && kind != SHT_FINI_ARRAY && kind != SHT_PREINIT_ARRAY && !frame);
        }

        kept.kept.append(flags);
    }

    let synthetic = inputs.length();
    inputs.append(storage.object);
    let live: Vector(Bool) = [];

    for (let s = 0; s < storage.object.sections.length(); s++) {
        live.append(true);
    }

    kept.kept.append(live);

    let layout = elf_image_layout(inputs, kept, plan.names, base, machine=machine);
    if (layout.message.length() != 0) { return ElfImageResult(message=layout.message); }

    let places = layout.placements[synthetic];
    let start = ElfAddress();
    if (!shared_output) { start = elf_defined_address(objects, layout, plan.names, entry_ref); }
    if (start.message.length() != 0) { return ElfImageResult(message=start.message); }
    if (machine == 183U && (start.value & 3UL) != 0UL) {
        return ElfImageResult(message="Unaligned AArch64 ELF entry");
    }

    let bytes = zero_bytes(layout.file_size);
    __elf_place_dynamic_bytes(bytes, inputs, ref layout, plan, places, slots);

    // merged init/fini arrays and .eh_frame now have final addresses; update
    // placements before applying relocations and building .eh_frame_hdr.
    let relocs = elf_apply_dynamic(objects, plan, layout, places[slots.got], places[slots.plt], bytes);
    if (relocs.message.length() != 0) { return ElfImageResult(message=relocs.message); }
    if (storage.frame_header_size != 0) {
        let frames = places[slots.eh_frame];
        let frame_header = places[slots.eh_frame_hdr];
        let header = elf_frame_header(plan.frames, layout, frames, frame_header, bytes);
        if (header.message.length() != 0) { return ElfImageResult(message=header.message); }

        for (let h = 0; h < header.bytes.length(); h++) {
            bytes[frame_header.file + h] = header.bytes[h];
        }
    }

    if (relocs.bytes.length() != storage.rela_count * 24) { return ElfImageResult(message="ELF dynamic relocation count changed after layout"); }

    for (let r = 0; r < relocs.bytes.length(); r++) {
        bytes[places[slots.rela].file + r] = relocs.bytes[r];
    }

    for (let e = 0; e < tables.exports.length(); e++) {
        let address = elf_defined_address(objects, layout, plan.names, tables.exports[e]);
        if (address.message.length() != 0) { return ElfImageResult(message=address.message); }

        let sym = plan.imports.imports.length() + 1 + e;
        elf_put(bytes, places[slots.dynsym].file + sym * 24 + 8, 8, address.value);
    }

    __elf_write_dynamic_tags(bytes, plan, tables, places, slots, shared_output, soname_at, relocs.bytes.length());
    __elf_write_dynamic_headers(bytes, layout, storage, places, page, base, start.value, shared_output, interp.length());

    let section_error = elf_dynamic_sections(bytes, inputs, kept, layout, plan, tables, synthetic, slots);
    if (section_error.length() != 0) { return ElfImageResult(message=section_error); }

    return ElfImageResult(image=ElfImage(bytes, start.value));
}
