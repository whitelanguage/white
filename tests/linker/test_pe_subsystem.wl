// Test: PE_SUBSYSTEM
// File: tests/linker/test_pe_subsystem.wl
// Focus: Choosing GUI changes only the subsystem field, unsupported values cannot reach an image.
import * from "../../src/linker/pe/model.wl"
import write_pe from "../../src/linker/pe/writer.wl"
import CoffLinkStatus from "../../src/linker/coff/link_model.wl"
import coff_u16, coff_u32 from "../../src/linker/coff/reader.wl"
import pe_leaf_object from "../fixtures/linker/pe_objects.wl"


func main() -> Int {
    let object = pe_leaf_object()?;
    catch(err) { return 1; }

    let console = write_pe([object], PeOptions(entry="entry"));
    let gui = write_pe([object], PeOptions(entry="entry", subsystem=2U));
    if (console.image is null || gui.image is null) { return 2; }

    let ordinary: PeImage = console.image;
    let windowed: PeImage = gui.image;
    let field = Int(coff_u32(ordinary.bytes, 60)) + 24 + 68;
    if (coff_u16(ordinary.bytes, field) != 3U || coff_u16(windowed.bytes, field) != 2U ||
        ordinary.entry_rva != windowed.entry_rva || ordinary.bytes.length() != windowed.bytes.length()) {
        return 3;
    }

    for (let i = 0; i < ordinary.bytes.length(); i++) {
        if (i != field && ordinary.bytes[i] != windowed.bytes[i]) { return 4; }
    }

    let invalid: Vector(UInt32) = [0U, 1U, 4U, 10U, 65535U, 65538U];
    for (let bad = 0; bad < invalid.length(); bad++) {
        let result = write_pe([object], PeOptions(entry="entry", subsystem=invalid[bad]));
        if (result.image is !null || result.errors.length() != 1 || result.errors[0].status != CoffLinkStatus.InvalidLayout) {
            return 5;
        }
    }

    print("PASS: PE GUI/console subsystem and unchanged startup metadata");
    return 0;
}
