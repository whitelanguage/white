// tests/linker/test_elf_frames.wl
import * from "../../src/linker/elf/model.wl"
import * from "../../src/linker/elf/image_model.wl"
import elf_collect_frames, elf_frame_bytes from "../../src/linker/elf/frames.wl"
import elf_frame_header from "../../src/linker/elf/frame_header.wl"
import elf_read_u32 from "../../src/linker/elf/reader.wl"
import elf_put from "../../src/linker/elf/writer.wl"


func fixture() -> ElfObject {
    let raw = [20, 0, 0, 0, 0, 0, 0, 0, 1, 122, 82, 0, 1, 120, 16, 1,
               27, 12, 7, 8, 144, 1, 0, 0, 20, 0, 0, 0, 28, 0, 0, 0,
               0, 0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    let object = ElfObject(machine=62U);
    for (let b = 0; b < raw.length(); b++) { object.bytes.append(Byte(raw[b])); }

    let frame_name = ElfSpan(object.bytes.length(), 9);
    for (let name = 0; name < 9; name++) { object.bytes.append(".eh_frame"[name]); }

    object.bytes.append(Byte(0));
    object.sections.append(ElfSection(ElfSpan(), 0U, 0UL, 0UL, 0UL, ElfSpan(), 0U, 0U, 0UL, 0));
    object.sections.append(ElfSection(ElfSpan(), 1U, 6UL, 4UL, 16UL, ElfSpan(), 0U, 0U, 0UL, 0));
    object.sections.append(ElfSection(frame_name, 1U, 2UL, 48UL, 8UL, ElfSpan(0, 48), 0U, 0U, 0UL, 0));
    object.sections[2].relocs.append(ElfReloc(32UL, 0, 2U, 0L, 0));
    object.symbols.append(ElfSymbol(ElfSpan(), 0UL, 4UL, 1, 0, 3, 0, 0, 1, 0));

    return object;
}

func main() -> Int {
    let object = fixture();
    let selection = ElfSelection(kept=[[true, true, true]]);
    let frames = elf_collect_frames([object], selection);
    if (frames.message.length() != 0 || frames.fdes.length() != 1 || frames.parts.length() != 1 || frames.size != 52) { return 1; }

    let bytes = elf_frame_bytes([object], frames);
    if (bytes.length() != 52 || elf_read_u32(bytes, 48) != 0U || elf_read_u32(bytes, 28) != 28U) { return 2; }

    elf_put(bytes, 32, 4, 4294963168UL); // 0x401000 - (0x402000 + 32)
    let layout = ElfLayout(placements=[[ElfPlacement(), ElfPlacement(), ElfPlacement(0, 4202496UL)]],
        segments=[ElfSegment(0, 4198400UL, 4, 4UL, 5U)]);
    let header = elf_frame_header(frames, layout, ElfPlacement(0, 4202496UL), ElfPlacement(0, 4206592UL), bytes);
    if (header.message.length() != 0 || header.bytes.length() != 20 || elf_read_u32(header.bytes, 8) != 1U ||
        elf_read_u32(header.bytes, 12) != 4294959104U || elf_read_u32(header.bytes, 16) != 4294963224U) { return 3; }

    elf_put(bytes, 32, 4, 0UL);
    if (elf_frame_header(frames, layout, ElfPlacement(0, 4202496UL), ElfPlacement(0, 4206592UL), bytes).message.length() == 0) { return 4; }

    object.bytes[8] = Byte(4);
    if (elf_collect_frames([object], selection).message != "Unsupported ELF CIE version") { return 5; }

    object.bytes[8] = Byte(1);
    object.bytes[10] = Byte('P');
    if (elf_collect_frames([object], selection).message != "Unsupported ELF CIE augmentation") { return 6; }

    object.bytes[10] = Byte('R');
    object.bytes[16] = Byte(59);
    if (elf_collect_frames([object], selection).message != "Unsupported ELF FDE pointer encoding") { return 7; }

    object.bytes[16] = Byte(27);
    object.bytes[15] = Byte(2);
    if (elf_collect_frames([object], selection).message != "Invalid ELF CIE augmentation length") { return 8; }

    object.bytes[15] = Byte(1);
    object.bytes[28] = Byte(27);
    if (elf_collect_frames([object], selection).message != "ELF FDE does not reference an earlier CIE") { return 9; }

    object.bytes[28] = Byte(28);
    object.bytes[0] = Byte(255);

    if (elf_collect_frames([object], selection).message.length() == 0) { return 10; }

    object.bytes[0] = Byte(20);
    object.sections[2].relocs[0].offset = 28UL;
    if (elf_collect_frames([object], selection).message != "Unsupported ELF unwind relocation field") { return 11; }

    object.sections[2].relocs[0].offset = 32UL;
    object.sections[2].relocs[0].kind = 1U;
    if (elf_collect_frames([object], selection).message != "ELF unwind relocation does not match its pointer encoding") { return 12; }

    object.sections[2].relocs[0].kind = 2U;
    selection.kept[0][1] = false;
    if (elf_collect_frames([object], selection).message != "ELF FDE references discarded code, record collection is not supported yet") { return 13; }

    selection.kept[0][1] = true;

    // A four-byte aligned tail is padded with CFI nops, it must not become a stream terminator.
    let padded = fixture();
    elf_put(padded.bytes, 24, 4, 24UL);
    for (let tail = 48; tail < 52; tail++) { padded.bytes[tail] = Byte(0); }

    let name = ElfSpan(padded.bytes.length(), 9);

    for (let b = 0; b < 9; b++) { padded.bytes.append(".eh_frame"[b]); }

    padded.sections[2].name = name;
    padded.sections[2].size = 52UL;
    padded.sections[2].data.size = 52;
    let joined = elf_collect_frames([padded, fixture()], ElfSelection(kept=[[true, true, true], [true, true, true]]));
    if (joined.message.length() != 0 || joined.size != 108 || joined.parts[1].offset != 56) { return 14; }

    let packed = elf_frame_bytes([padded, fixture()], joined);
    if (elf_read_u32(packed, 24) != 28U || elf_read_u32(packed, 56) != 20U || elf_read_u32(packed, 104) != 0U) { return 15; }

    object = fixture();
    for (let leb = 12; leb < 24; leb++) { object.bytes[leb] = Byte(128); }

    if (elf_collect_frames([object], selection).message != "Invalid ELF CIE code alignment") { return 16; }

    object = fixture();
    object.sections[2].kind = 1879048193U;

    if (elf_collect_frames([object], selection).message.length() != 0) { return 17; }

    elf_put(bytes, 32, 4, 4294963168UL);
    frames.fdes.append(frames.fdes[0]);
    if (elf_frame_header(frames, layout, ElfPlacement(0, 4202496UL), ElfPlacement(0, 4206592UL), bytes).message !=
        "Overlapping ELF FDE address ranges are not supported") { return 18; }

    print("PASS: ELF CIE/FDE framing, packing and search header");

    return 0;
}
