// tests/linker/test_elf_image.wl
import "file"
import * from "../../src/linker/elf/model.wl"
import * from "../../src/linker/elf/image_model.wl"
import read_elf, elf_read_u16, elf_read_u64 from "../../src/linker/elf/reader.wl"
import write_elf from "../../src/linker/elf/writer.wl"
import ElfArchive from "../../src/linker/elf/archive_model.wl"
import read_elf_archive from "../../src/linker/elf/archive.wl"
import ar_is_regular, ar_is_thin from "../../src/linker/ar.wl"
import * from "../../src/compiler/machine/object.wl"
import elf64_object from "../../src/compiler/machine/elf.wl"


func main(argc: Int, ptr argv: String) -> Int {
    let objects: Vector(ElfObject) = [];
    let archives: Vector(ElfArchive) = [];
    if (argc == 1) {
        let code: Vector(Byte) = [Byte(191), Byte(42), Byte(0), Byte(0), Byte(0), Byte(184), Byte(60), Byte(0), Byte(0), Byte(0), Byte(15), Byte(5)];
        let encoded = elf64_object(MachineObject(62U, [MachineSection(".text", code, 16, true, false)],
            [MachineSymbol("_start", ".text", 0U, true, false)], []))?;
        catch(err) { return 1; }
        let result = read_elf(encoded);
        if (result.object is null) { print(result.message); return 1; }
        objects.append(result.object);
    } else {
        for (let f = 2; f < argc; f++) {
            let input = file.open(argv[f])?;
            catch(err) { print("FAIL: ELF fixture open"); return 1; }
            let raw = input.read_all()?;
            catch(err) { input.close(); return 1; }
            input.close();
            let bytes: Vector(Byte) = [];
            for (let b = 0; b < raw.length(); b++) { bytes.append(raw[b]); }
            if (ar_is_regular(bytes) || ar_is_thin(bytes)) {
                let decoded = read_elf_archive(bytes);
                if (decoded.archive is null) { print("LinkError:", decoded.message); return 1; }
                archives.append(decoded.archive);
                continue;
            }
            let result = read_elf(bytes);
            if (result.object is null) { print("LinkError:", result.message); return 1; }
            objects.append(result.object);
        }
    }

    let machine = 62U;
    if (objects.length() != 0) { machine = objects[0].machine; }
    let result = write_elf(objects, archives=archives, machine=machine);
    if (result.image is null) { print("LinkError:", result.message); return 1; }

    let image: ElfImage = result.image;
    let again = write_elf(objects, archives=archives, machine=machine);
    if (again.image is null) { return 1; }

    let second: ElfImage = again.image;
    if (second.bytes.length() != image.bytes.length()) { return 1; }

    for (let byte = 0; byte < image.bytes.length(); byte++) {
        if (second.bytes[byte] != image.bytes[byte]) { return 1; }
    }

    if (elf_read_u16(image.bytes, 16) != 2U || elf_read_u16(image.bytes, 18) != machine ||
        elf_read_u64(image.bytes, 24) != image.entry || image.entry < 4198400UL ||
        elf_read_u64(image.bytes, 40) != 0UL) { return 1; }
    if (argc > 1) {
        let output = file.create(argv[1])?;
        catch(err) { return 1; }

        output.write_bytes(image.bytes)?;
        catch(err) { output.close(); return 1; }

        output.close_checked()?;
        catch(err) { return 1; }
    }

    print("PASS: ELF static image");
    return 0;
}
