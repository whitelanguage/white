// src/linker/elf/frames.wl
import * from "model.wl"
import * from "frame_model.wl"
import ElfSelection from "image_model.wl"
import elf_name_matches, elf_read_u32, elf_read_u64 from "reader.wl"
import elf_put from "writer.wl"
import SHT_PROGBITS, SHT_X86_64_UNWIND from "format.wl"
import LINK_BUFFER_MAX, LINK_SIGNED_I32_MAX from "../limits.wl"


func elf_frame_uleb(bytes: Vector(Byte), at: Int, end: Int) -> ElfFrameLeb {
// read an unsigned LEB128 integer within a bounded byte span
    let value = 0UL;
    for (let n = 0; n < 10 && at < end; n++) {
        let b = UInt64(bytes[at]);
        at++;
        if (n == 9 && b > 1UL) { return ElfFrameLeb(); }

        value |= (b & 127UL) << UInt64(n * 7);
        if (b < 128UL) { return ElfFrameLeb(at, value); }
    }

    return ElfFrameLeb();
}

func elf_frame_skip_sleb(bytes: Vector(Byte), at: Int, end: Int) -> Int {
    for (let n = 0; n < 10 && at < end; n++) {
        let b = Int(bytes[at]);
        at++;
        if (n == 9 && b != 0 && b != 127) { return -1; }
        if (b < 128) { return at; }
    }

    return -1;
}

func elf_frame_cie(bytes: Vector(Byte), at: Int, end: Int) -> ElfCie {
// parse CIE header to extract FDE pointer encoding
    if (at >= end) { return ElfCie(message="Truncated ELF CIE"); }

    let version = Int(bytes[at]);
    at++;
    if (version != 1 && version != 3) { return ElfCie(message="Unsupported ELF CIE version"); }

    let result = ElfCie();
    if (at < end && bytes[at] == Byte(0)) {
        at++;
    } else if (end - at >= 3 && bytes[at] == Byte('z') && bytes[at + 1] == Byte('R') && bytes[at + 2] == Byte(0)) {
        result.augmented = true;
        at += 3;
    } else {
        return ElfCie(message="Unsupported ELF CIE augmentation");
    }

    let code = elf_frame_uleb(bytes, at, end);
    if (code.end < 0 || code.value == 0UL) { return ElfCie(message="Invalid ELF CIE code alignment"); }

    at = elf_frame_skip_sleb(bytes, code.end, end);
    if (at < 0 || at >= end) { return ElfCie(message="Truncated ELF CIE register fields"); }
    if (version == 1) {
        at++;
    } else {
        let reg = elf_frame_uleb(bytes, at, end);
        if (reg.end < 0) { return ElfCie(message="Truncated ELF CIE return register"); }
        at = reg.end;
    }

    if (result.augmented) {
        let aug = elf_frame_uleb(bytes, at, end);
        if (aug.end < 0 || aug.value != 1UL || aug.end >= end) {
            return ElfCie(message="Invalid ELF CIE augmentation length");
        }

        result.encoding = Int(bytes[aug.end]);
        if (result.encoding != 0 && result.encoding != 27) {
            return ElfCie(message="Unsupported ELF FDE pointer encoding");
        }
    }

    return result;
}

func elf_collect_frames(objects: Vector(ElfObject), selection: ElfSelection) -> ElfFrames {
// pack .eh_frame contributions preserving local CIE offsets
    let result = ElfFrames();
    for (let o = 0; o < objects.length(); o++) {
        let object = objects[o];
        for (let s = 0; s < object.sections.length(); s++) {
            let section = object.sections[s];
            if (!selection.kept[o][s] || (section.flags & 2UL) == 0UL) { continue; }
            if (elf_name_matches(object, section.name, ".eh_frame_hdr")) {
                return ElfFrames(message="Input ELF unwind headers are not supported");
            }
            if (!elf_name_matches(object, section.name, ".eh_frame")) { continue; }
            if ((section.kind != SHT_PROGBITS && (section.kind != SHT_X86_64_UNWIND || object.machine != 62U)) ||
                (section.flags & ~514UL) != 0UL || section.alignment > 8UL ||
                section.size > UInt64(LINK_BUFFER_MAX) || section.entsize != 0UL) {
                return ElfFrames(message="Unsupported ELF unwind section storage");
            }

            let cies: Dict(Int, ElfCie) = Dict();
            let pc_fields: Dict(UInt64, Int) = Dict();
            let at = 0;
            let tail = -1;

            while (at < section.data.size) {
                if (section.data.size - at < 4) { return ElfFrames(message="Truncated ELF unwind record length"); }

                let length = elf_read_u32(object.bytes, section.data.offset + at);
                if (length == 0U) {
                    for (let padding = at; padding < section.data.size; padding++) {
                        if (object.bytes[section.data.offset + padding] != Byte(0)) {
                            return ElfFrames(message="Nonzero storage follows an ELF unwind terminator");
                        }
                    }

                    break;
                }

                if (length == 4294967295U) { return ElfFrames(message="DWARF64 ELF unwind records are not supported"); }
                if (length < 4U || (length & 3U) != 0U || UInt64(length) > UInt64(section.data.size - at - 4)) {
                    return ElfFrames(message="Invalid ELF unwind record length");
                }

                let record_end = section.data.offset + at + 4 + Int(length);
                let id = elf_read_u32(object.bytes, section.data.offset + at + 4);
                if (id == 0U) {
                    let cie = elf_frame_cie(object.bytes, section.data.offset + at + 8, record_end);
                    if (cie.message.length() != 0) { return ElfFrames(message=cie.message); }
                    cies.put(at, cie);
                } else {
                    if (UInt64(id) > UInt64(at + 4)) { return ElfFrames(message="Invalid ELF FDE CIE back-pointer"); }
                    let saved = cies.lookup(at + 4 - Int(id));
                    if (saved is null) { return ElfFrames(message="ELF FDE does not reference an earlier CIE"); }
                    let cie: ElfCie = saved;
                    let width = 8;
                    if (cie.encoding == 27) { width = 4; }
                    let field = section.data.offset + at + 8;
                    if (record_end - field < width * 2) { return ElfFrames(message="Truncated ELF FDE address fields"); }
                    let range = UInt64(elf_read_u32(object.bytes, field + width));
                    if (width == 8) { range = elf_read_u64(object.bytes, field + width); }
                    if (range == 0UL || range > UInt64(LINK_SIGNED_I32_MAX)) { return ElfFrames(message="Unsupported ELF FDE address range"); }
                    if (cie.augmented) {
                        let aug = elf_frame_uleb(object.bytes, field + width * 2, record_end);
                        if (aug.end < 0 || aug.value != 0UL) { return ElfFrames(message="Unsupported ELF FDE augmentation data"); }
                    }
                    pc_fields.put(UInt64(at + 8), result.fdes.length());
                    result.fdes.append(ElfFde(o, s, at, cie.encoding, width, range));
                }

                tail = at;
                at += 4 + Int(length);
            }

            for (let r = 0; r < section.relocs.length(); r++) {
                let reloc = section.relocs[r];
                if (reloc.kind == 0U || (object.machine == 183U && reloc.kind == 256U) ||
                    (reloc.source >= 0 && !selection.kept[o][reloc.source])) { continue; }

                let field = pc_fields.lookup(reloc.offset);
                if (field is null) { return ElfFrames(message="Unsupported ELF unwind relocation field"); }

                let fde = result.fdes[field];
                let expected = 1U;
                if (fde.encoding == 27) { expected = 2U; }
                if (object.machine == 183U) {
                    expected = 257U;
                    if (fde.encoding == 27) { expected = 261U; }
                }

                if (reloc.kind != expected) { return ElfFrames(message="ELF unwind relocation does not match its pointer encoding"); }

                let symbol = object.symbols[reloc.symbol];
                if (symbol.section <= 0 || (object.sections[symbol.section].flags & 4UL) == 0UL) {
                    return ElfFrames(message="ELF FDE requires an ordinary executable definition");
                }
                if (!selection.kept[o][symbol.section]) {
                    return ElfFrames(message="ELF FDE references discarded code, record collection is not supported yet");
                }
            }

            if (at == 0) { continue; }
            let size = (UInt64(at) + 7UL) & ~7UL;
            if (size > UInt64(2147483643 - result.size)) { return ElfFrames(message="ELF unwind storage exceeds the image size limit"); }

            result.parts.append(ElfFramePart(o, s, at, tail, result.size));
            result.size += Int(size);
        }
    }

    if (result.size != 0) { result.size += 4; }
    if (result.fdes.length() > (LINK_BUFFER_MAX - 12) / 8) {
        return ElfFrames(message="ELF unwind index exceeds the image size limit");
    }

    return result;
}

func elf_frame_bytes(objects: Vector(ElfObject), frames: ElfFrames) -> Vector(Byte) {
// strip per-object zero terminators and emit one trailing terminator at the end
    let bytes: Vector(Byte) = [];
    for (let zero = 0; zero < frames.size; zero++) {
        bytes.append(Byte(0));
    }

    for (let p = 0; p < frames.parts.length(); p++) {
        let part = frames.parts[p];
        let object = objects[part.object];
        let source = object.sections[part.section].data.offset;

        for (let b = 0; b < part.size; b++) {
            bytes[part.offset + b] = object.bytes[source + b];
        }

        let padding = (8 - (part.size & 7)) & 7;
        if (padding != 0) {
            // pad combined .eh_frame with DW_CFA_nop rather than shifting record offsets.
            let length = elf_read_u32(object.bytes, source + part.tail);
            elf_put(bytes, part.offset + part.tail, 4, UInt64(length) + UInt64(padding));
        }
    }

    return bytes;
}
