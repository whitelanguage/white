// tests/linker/test_elf_got.wl
import * from "../../src/linker/elf/model.wl"
import * from "../../src/linker/elf/image_model.wl"
import read_elf, elf_read_u32, elf_read_u64 from "../../src/linker/elf/reader.wl"
import elf_select_groups from "../../src/linker/elf/groups.wl"
import elf_define_symbols from "../../src/linker/elf/symbols.wl"
import elf_collect_got from "../../src/linker/elf/got.wl"
import elf_image_layout from "../../src/linker/elf/layout.wl"
import write_elf from "../../src/linker/elf/writer.wl"
import * from "../../src/compiler/machine/object.wl"
import elf64_object from "../../src/compiler/machine/elf.wl"


func check(kind: UInt32) -> Bool {
    let code = [Byte(72), Byte(139), Byte(5), Byte(0), Byte(0), Byte(0), Byte(0),
        Byte(72), Byte(139), Byte(13), Byte(0), Byte(0), Byte(0), Byte(0), Byte(195)];
    let encoded = elf64_object(MachineObject(62U,
        [MachineSection(".text", code, 16, true, false),
         MachineSection(".data", [Byte(42), Byte(0), Byte(0), Byte(0)], 8, false, true)],
        [MachineSymbol("_start", ".text", 0U, true, false), MachineSymbol("value", ".data", 0U, true, false)],
        [MachineRelocation(".text", 3U, kind, "value", -4L), MachineRelocation(".text", 10U, kind, "value", -4L)]))?;
    catch(err) { return false; }

    let decoded = read_elf(encoded);
    if (decoded.object is null) { return false; }

    let objects: Vector(ElfObject) = [decoded.object];
    let selection = elf_select_groups(objects);
    let names = ElfNameIndex();
    if (elf_define_symbols(objects, selection, ref names).length() != 0) { return false; }

    let got = elf_collect_got(objects, selection, ref names);
    if (got.message.length() != 0 || got.slots.length() != 1) { return false; }

    let layout = elf_image_layout(objects, selection, names, 4194304UL, got.slots.length());
    if (layout.message.length() != 0 || layout.got.file < 0 || (layout.got.address & 7UL) != 0UL ||
        layout.segments.length() != 3 || layout.segments[1].flags != 4U || layout.segments[1].filesz != 8) { return false; }

    let linked = write_elf(objects);
    if (linked.image is null) { return false; }

    let image: ElfImage = linked.image;
    if (elf_read_u64(image.bytes, layout.got.file) != layout.placements[0][2].address ||
        elf_read_u32(image.bytes, 4099) != UInt32(layout.got.address - 4198407UL) ||
        elf_read_u32(image.bytes, 4106) != UInt32(layout.got.address - 4198414UL)) { return false; }

    let again = write_elf(objects);
    if (again.image is null) { return false; }

    let second: ElfImage = again.image;
    if (second.bytes.length() != image.bytes.length()) { return false; }

    for (let i = 0; i < image.bytes.length(); i++) {
        if (image.bytes[i] != second.bytes[i]) { return false; }
    }

    return objects[0].bytes[objects[0].sections[1].data.offset + 3] == Byte(0);
}

func main() -> Int {
    if (!check(9U) || !check(41U) || !check(42U)) { return 1; }

    for (let count = 0; count < 2; count++) {
        let size = -1;
        if (count == 1) { size = 268435455; }
        let bad = elf_image_layout([], ElfSelection(), ElfNameIndex(), 4194304UL, size);
        if (bad.message.length() == 0) { return 1; }
    }

    print("PASS: ELF static GOT");
    return 0;
}
