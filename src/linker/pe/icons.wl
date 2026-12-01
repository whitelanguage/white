// src/linker/pe/icons.wl
import PeResource from "model.wl"
import coff_u16, coff_u32, coff_range from "../coff/reader.wl"
import coff_put_word from "../coff/reloc.wl"
import LINK_BUFFER_MAX from "../limits.wl"


struct PeIconResources(resources: Vector(PeResource) = [], next_id: UInt32 = 1U, message: String = "")

func pe_icon_resources(bytes: Vector(Byte), group: PeResource, first_id: UInt32) -> PeIconResources {
// split an .ico file into RT_ICON frames and a synthesized RT_GROUP_ICON directory
    if (bytes.length() < 6 || coff_u16(bytes, 0) != 0U || coff_u16(bytes, 2) != 1U) {
        return PeIconResources(message="Invalid ICO header");
    }

    let count = Int(coff_u16(bytes, 4));
    if (count == 0 || !coff_range(bytes.length(), 6L, Long(count), 16) ||
        first_id == 0U || first_id > 65535U || UInt32(count) > 65536U - first_id) {
        return PeIconResources(message="Invalid ICO directory or exhausted icon IDs");
    }

    // guard against overlapping or aliased ICO frames blowing up total size.
    let expanded = 6L + Long(count) * 14L;
    for (let entry = 0; entry < count; entry++) {
        let at = 6 + entry * 16;
        let size = Long(coff_u32(bytes, at + 8));
        let offset = Long(coff_u32(bytes, at + 12));
        if (bytes[at + 3] != Byte(0) || size == 0L || offset < 6L + Long(count) * 16L ||
            !coff_range(bytes.length(), offset, size, 1)) {
            return PeIconResources(message="ICO image extends outside its file or overlaps its directory");
        }

        expanded += size;
        if (expanded > Long(LINK_BUFFER_MAX)) { return PeIconResources(message="Expanded ICO resources exceed the image range"); }
    }

    let result = PeIconResources(next_id=first_id + UInt32(count));
    let directory: Vector(Byte) = [];
    while (directory.length() < 6 + count * 14) { directory.append(Byte(0)); }

    coff_put_word(directory, 2, 2, 1UL);
    coff_put_word(directory, 4, 2, UInt64(count));

    for (let i = 0; i < count; i++) {
        let at = 6 + i * 16;
        let size = Long(coff_u32(bytes, at + 8));
        let offset = Long(coff_u32(bytes, at + 12));
        let image: Vector(Byte) = [];

        for (let j = 0; Long(j) < size; j++) {
            image.append(bytes[Int(offset) + j]);
        }

        let id = first_id + UInt32(i);

        result.resources.append(PeResource(kind=3U, id=id, language=group.language, bytes=image, source=group.source));
        for (let field = 0; field < 12; field++) {
            directory[6 + i * 14 + field] = bytes[at + field];
        }

        coff_put_word(directory, 6 + i * 14 + 12, 2, UInt64(id));
    }

    let resource = group;
    resource.kind = 14U;
    resource.bytes = directory;
    result.resources.append(resource);

    return result;
}
