// tests/linker/test_elf_dynamic_image.wl
import "file"
import * from "../../src/linker/elf/model.wl"
import * from "../../src/linker/elf/image_model.wl"
import ElfShared from "../../src/linker/elf/shared_model.wl"
import read_elf, elf_read_u16, elf_read_u32, elf_read_u64 from "../../src/linker/elf/reader.wl"
import read_elf_shared from "../../src/linker/elf/shared.wl"
import write_dynamic_elf from "../../src/linker/elf/dynamic_writer.wl"
import * from "../../src/compiler/machine/object.wl"
import elf64_object from "../../src/compiler/machine/elf.wl"


func raw_file(path: String) -> Vector(Byte)? {
    let input = file.open(path)?;
    let raw = input.read_all()?;
    input.close();
    let bytes: Vector(Byte) = [];
    for (let i = 0; i < raw.length(); i++) { bytes.append(raw[i]); }

    return bytes;
}

func main(argc: Int, ptr argv: String) -> Int {
    let objects: Vector(ElfObject) = [];
    let libraries: Vector(ElfShared) = [];
    let interpreter = "/lib64/ld-linux-x86-64.so.2";
    if (argc == 1) {
        let code = [Byte(191), Byte(42), Byte(0), Byte(0), Byte(0), Byte(184), Byte(60), Byte(0), Byte(0), Byte(0), Byte(15), Byte(5)];
        let encoded = elf64_object(MachineObject(62U, [MachineSection(".text", code, 16, true, false)],
            [MachineSymbol("_start", ".text", 0U, true, false)], []))?;
        catch(err) { return 1; }
        let read = read_elf(encoded);
        if (read.object is null) { return 1; }
        objects.append(read.object);
    } else {
        if (argc < 4) { return 1; }
        interpreter = argv[2];
        let shared = false;
        for (let a = 3; a < argc; a++) {
            if (argv[a] == "--shared") { shared = true; continue; }
            let bytes = raw_file(argv[a])?;
            catch(err) { return 1; }
            if shared {
                let read = read_elf_shared(bytes);
                if (read.library is null) { print("LinkError:", read.message); return 1; }
                libraries.append(read.library);
            } else {
                let read = read_elf(bytes);
                if (read.object is null) { print("LinkError:", read.message); return 1; }
                objects.append(read.object);
            }
        }
    }

    let machine = 62U;
    if (objects.length() != 0) { machine = objects[0].machine; }
    let result = write_dynamic_elf(objects, libraries, interpreter, machine=machine);
    if (result.image is null) { print("LinkError:", result.message); return 1; }

    let image: ElfImage = result.image;
    let again = write_dynamic_elf(objects, libraries, interpreter, machine=machine);
    if (again.image is null) { return 1; }

    let second: ElfImage = again.image;
    if (image.bytes.length() != second.bytes.length()) { return 1; }

    for (let b = 0; b < image.bytes.length(); b++) { if (image.bytes[b] != second.bytes[b]) { return 1; } }

    let section_table = elf_read_u64(image.bytes, 40);
    let section_count = elf_read_u16(image.bytes, 60);

    if (elf_read_u16(image.bytes, 16) != 2U || elf_read_u16(image.bytes, 18) != machine || section_table == 0UL || (section_table & 7UL) != 0UL ||
        elf_read_u16(image.bytes, 58) != 64U || section_count == 0U ||
        elf_read_u16(image.bytes, 62) >= section_count ||
        section_table + UInt64(section_count) * 64UL != UInt64(image.bytes.length()) ||
        elf_read_u32(image.bytes, 64) != 6U || elf_read_u32(image.bytes, 120) != 3U) { return 1; }

    if (argc == 1) {
        let nul_path = "/lib/" + Char(0) + "ld.so";
        if (write_dynamic_elf(objects, libraries, "relative").image is !null ||
            write_dynamic_elf(objects, libraries, interpreter, entry="missing").image is !null ||
            write_dynamic_elf(objects, libraries, nul_path).image is !null ||
            write_dynamic_elf(objects, libraries, interpreter, base=4194305UL).image is !null) { return 1; }
    } else {
        let output = file.create(argv[1])?;
        catch(err) { return 1; }
        output.write_bytes(image.bytes)?;
        catch(err) { output.close(); return 1; }
        output.close_checked()?;
        catch(err) { return 1; }
    }

    print("PASS: ELF dynamic image");
    return 0;
}
