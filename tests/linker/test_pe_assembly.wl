// tests/linker/test_pe_assembly.wl
import * from "../../src/linker/coff/model.wl"
import * from "../../src/linker/pe/model.wl"
import write_pe from "../../src/linker/pe/writer.wl"
import pe_leaf_object, pe_pointer_object from "../fixtures/linker/pe_objects.wl"


func add_data(ref object: CoffObject, name: String, size: Int, alignment: Int, initialized: Bool) -> Void {
    let start = object.bytes.length();
    for (let i = 0; i < name.length(); i++) { object.bytes.append(name[i]); }

    let data = CoffSpan(object.bytes.length(), 0);
    let flags = 0xC0000080U;

    if initialized {
        data.size = size;
        flags = 0xC0000040U;
        for (let fill = 0; fill < size; fill++) { object.bytes.append(Byte(7)); }
    }

    object.sections.append(CoffSection(name=CoffSpan(start, name.length()), size=UInt32(size), address=0U,
        data=data, flags=flags, alignment=alignment, relocs=[], lines=CoffSpan()));
}

func same_bytes(left: Vector(Byte), right: Vector(Byte)) -> Bool {
    if (left.length() != right.length()) { return false; }

    for (let i = 0; i < left.length(); i++) {
        if (left[i] != right[i]) { return false; }
    }

    return true;
}

func main() -> Int {
    let code = pe_leaf_object()?;
    catch(err) { return 1; }

    let source = CoffObject();
    // physical input order differs from suffix order, BSS also occurs before later data
    add_data(ref source, ".data$Z", 64, 1, false);
    add_data(ref source, ".data$C", 4, 16, true);
    add_data(ref source, ".data$0", 5, 1, false);
    add_data(ref source, ".data$B", 13, 8, false);
    add_data(ref source, ".data$A", 3, 8, true);
    let original: Vector(Byte) = [];
    for (let i = 0; i < source.bytes.length(); i++) { original.append(source.bytes[i]); }

    let result = write_pe([code, source], PeOptions(entry="entry"));
    if (result.image is null) { return 2; }

    let image: PeImage = result.image;
    let section = image.layout.sections[1];
    if (section.initialized_size != 36U || section.size != 100U || section.raw_size != 512U) { return 3; }

    let offset = Int(section.raw_offset);

    for (let byte = 0; byte < 512; byte++) {
        let expected = Byte(0);
        if ((byte >= 8 && byte < 11) || (byte >= 32 && byte < 36)) { expected = Byte(7); }
        if (image.bytes[offset + byte] != expected) { return 4; }
    }

    let repeated = write_pe([code, source], PeOptions(entry="entry"));
    if (repeated.image is null) { return 5; }

    let again: PeImage = repeated.image;
    if (!same_bytes(image.bytes, again.bytes) || !same_bytes(source.bytes, original)) { return 6; }

    image.bytes[offset + 8] = Byte(99);
    let independent = write_pe([code, source], PeOptions(entry="entry"));
    if (independent.image is null) { return 7; }

    let fresh: PeImage = independent.image;
    if (fresh.bytes[offset + 8] != Byte(7) || !same_bytes(source.bytes, original)) { return 8; }

    // the offset-zero fast path may reuse a patch, never the decoded object bytes
    let pointer = pe_pointer_object()?;
    catch(err) { return 9; }

    let saved: Vector(Byte) = [];
    for (let copy = 0; copy < pointer.bytes.length(); copy++) { saved.append(pointer.bytes[copy]); }

    let low = write_pe([pointer], PeOptions(entry="entry"));
    let high = write_pe([pointer], PeOptions(entry="entry", image_base=0x180000000UL));
    if (!same_bytes(saved, pointer.bytes)) { return 10; }
    if (low.image is null || high.image is null) { return 10; }

    let low_image: PeImage = low.image;
    let high_image: PeImage = high.image;
    if (same_bytes(low_image.bytes, high_image.bytes)) { return 11; }

    source.sections[1].relocs.append(CoffReloc(0U, 0, 99U));
    let invalid = write_pe([code, source], PeOptions(entry="entry"));
    if (invalid.image is !null || invalid.errors.length() == 0 || !same_bytes(source.bytes, original)) { return 12; }

    print("PASS: PE contribution buffers, zero gaps, BSS and input reuse");

    return 0;
}
