// src/linker/elf/frame_header.wl
import * from "frame_model.wl"
import ElfLayout, ElfPlacement from "image_model.wl"
import elf_read_u32, elf_read_u64, elf_range from "reader.wl"
import elf_relocation_bits from "dynamic_relocs.wl"
import elf_put from "writer.wl"
import LINK_SIGNED_I32_MAX from "../limits.wl"


func elf_sort_frames(entries: Vector(ElfFrameEntry)) -> Void {
// build .eh_frame_hdr binary-search table for unwinder PC lookup
    let scratch: Vector(ElfFrameEntry) = [];
    for (let i = 0; i < entries.length(); i++) {
        scratch.append(entries[i]);
    }

    let width = 1;
    while (width < entries.length()) {
        let first = 0;
        while (first < entries.length()) {
            let middle = entries.length();
            if (width < entries.length() - first) { middle = first + width; }

            let last = entries.length();
            if (width < entries.length() - middle) { last = middle + width; }

            let left = first;
            let right = middle;

            for (let at = first; at < last; at++) {
                let take_left = right == last;
                if (left < middle && right < last) { take_left = entries[left].pc <= entries[right].pc; }
                if (left < middle && take_left) {
                    scratch[at] = entries[left];
                    left++;
                } else {
                    scratch[at] = entries[right];
                    right++;
                }
            }

            first = last;
        }

        for (let copy = 0; copy < entries.length(); copy++) {
            entries[copy] = scratch[copy];
        }

        if (width > entries.length() / 2) { break; }

        width *= 2;
    }
}

func elf_frame_header(frames: ElfFrames, layout: ElfLayout, storage: ElfPlacement, header: ElfPlacement, bytes: Vector(Byte)) -> ElfFrameHeader {
// encode .eh_frame_hdr using final relocated FDE code ranges
    let entries: Vector(ElfFrameEntry) = [];
    for (let f = 0; f < frames.fdes.length(); f++) {
        let fde = frames.fdes[f];
        let place = layout.placements[fde.object][fde.section];
        if (place.file < 0 || fde.offset < 0 ||
            !elf_range(bytes.length(), UInt64(place.file) + UInt64(fde.offset) + 8UL, 2UL, fde.width)) {
            return ElfFrameHeader(message="ELF FDE address fields are outside image storage");
        }

        let field = place.file + fde.offset + 8;
        let pc = Int128(elf_read_u64(bytes, field));
        if (fde.encoding == 27) {
            let bits = UInt64(elf_read_u32(bytes, field));
            pc = Int128(bits);
            if (bits > UInt64(LINK_SIGNED_I32_MAX)) { pc -= Int128(4294967296UL); }
            pc += Int128(place.address) + Int128(fde.offset + 8);
        }

        if (pc < Int128(0) || pc > Int128(18446744073709551615UL) - Int128(fde.range)) {
            return ElfFrameHeader(message="ELF FDE address range overflow");
        }

        let start = UInt64(pc);
        let end = start + fde.range;
        let executable = false;

        for (let segment = 0; segment < layout.segments.length(); segment++) {
            let load = layout.segments[segment];
            if ((load.flags & 1U) != 0U && start >= load.address && end <= load.address + UInt64(load.filesz)) {
                executable = true;
                break;
            }
        }

        if (!executable) { return ElfFrameHeader(message="ELF FDE range is outside executable storage"); }

        entries.append(ElfFrameEntry(start, end, place.address + UInt64(fde.offset)));
    }

    elf_sort_frames(entries);
    for (let check = 1; check < entries.length(); check++) {
        if (entries[check - 1].end > entries[check].pc) { return ElfFrameHeader(message="Overlapping ELF FDE address ranges are not supported"); }
    }

    let result = ElfFrameHeader();
    for (let zero = 0; zero < 12 + entries.length() * 8; zero++) {
        result.bytes.append(Byte(0));
    }

    result.bytes[0] = Byte(1);
    result.bytes[1] = Byte(27);    // pcrel sdata4, relative to the pointer field
    result.bytes[2] = Byte(3);     // udata4 count
    result.bytes[3] = Byte(59);    // datarel sdata4 pairs, relative to this header
    let pointer = elf_relocation_bits(Int128(storage.address) - Int128(header.address + 4UL), 2U);
    if (pointer.message.length() != 0) { return ElfFrameHeader(message=pointer.message); }

    elf_put(result.bytes, 4, 4, pointer.value);
    elf_put(result.bytes, 8, 4, UInt64(entries.length()));

    for (let row = 0; row < entries.length(); row++) {
        let pc = elf_relocation_bits(Int128(entries[row].pc) - Int128(header.address), 2U);
        let fde = elf_relocation_bits(Int128(entries[row].address) - Int128(header.address), 2U);
        if (pc.message.length() != 0) { return ElfFrameHeader(message=pc.message); }
        if (fde.message.length() != 0) { return ElfFrameHeader(message=fde.message); }

        elf_put(result.bytes, 12 + row * 8, 4, pc.value);
        elf_put(result.bytes, 16 + row * 8, 4, fde.value);
    }

    return result;
}
