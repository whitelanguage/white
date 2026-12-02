// tests/linker/test_pe_forwarders.wl
import * from "../../src/linker/pe/model.wl"
import write_pe from "../../src/linker/pe/writer.wl"
import pe_export_table from "../../src/linker/pe/exports.wl"
import pe_forwarder_valid from "../../src/linker/pe/forwarders.wl"
import CoffDirectives, coff_parse_export from "../../src/linker/coff/directives.wl"
import coff_u32 from "../../src/linker/coff/reader.wl"
import pe_export_object from "../fixtures/linker/pe_export_objects.wl"


func main() -> Int {
    let object = pe_export_object()?;
    catch(err) { return 1; }

    let requests = [PeExport(name="Zeta", forwarder="provider.Target", ordinal=20U),
        PeExport(name="Local", symbol="Answer", ordinal=11U),
        PeExport(name="Data", forwarder="provider.Value", ordinal=12U, data=true),
        PeExport(symbol="Hidden", forwarder="provider.#7", ordinal=13U)];
    let options = PeOptions(entry="", is_dll=true, image_name="forward.dll", exports=requests, gc_sections=true);
    let result = write_pe([object], options);
    if (result.image is null) { print("FAIL: mixed PE forwarders"); return 1; }

    let image: PeImage = result.image;
    let section = image.layout.sections[image.layout.sections.length() - 1];

    let raw = Int(section.raw_offset);
    if (coff_u32(image.bytes, raw + 16) != 11U || coff_u32(image.bytes, raw + 20) != 10U ||
        coff_u32(image.bytes, raw + 24) != 3U || coff_u32(image.bytes, raw + 40) != image.layout.sections[0].rva) {
        print("FAIL: mixed local and forwarded export addresses");
        return 1;
    }

    let ordinals = [20, 12, 13];
    let targets = ["provider.Target", "provider.Value", "provider.#7"];
    for (let i = 0; i < ordinals.length(); i++) {
        let address = coff_u32(image.bytes, raw + 40 + (ordinals[i] - 11) * 4);
        if (address < section.rva || address >= section.rva + section.size) { return 1; }

        let at = raw + Int(address - section.rva);
        let target = targets[i];
        for (let c = 0; c < target.length(); c++) {
            if (image.bytes[at + c] != target[c]) { return 1; }
        }

        if (image.bytes[at + target.length()] != Byte(0)) { return 1; }
    }

    if (!image.exports[1].is_data || image.exports[0].name != "" || image.exports[0].symbol != "Hidden") {
        print("FAIL: forwarded data or ordinal import-library metadata");
        return 1;
    }

    let first = options.exports[0];
    if (first.symbol.length() != 0 || first.forwarder != "provider.Target") { return 1; }

    let state = CoffDirectives();
    if (coff_parse_export(ref state, "Named=provider.Target,@7").length() != 0 ||
        coff_parse_export(ref state, "Named=provider.Target,@7").length() != 0 ||
        coff_parse_export(ref state, "Hidden=provider.#7,@9,NONAME").length() != 0 ||
        state.exports.length() != 2 || state.roots.length() != 0 || state.exports[1].symbol != "Hidden") {
        print("FAIL: forwarded directives created local roots");
        return 1;
    }

    if (coff_parse_export(ref state, "Named=provider.Other,@7").length() == 0 ||
        coff_parse_export(ref state, "Named=Named,@7").length() == 0) { return 1; }
    if (coff_parse_export(ref state, "Local=Answer,@11").length() != 0 || state.roots.length() != 1) { return 1; }

    let invalid = ["provider", ".Target", "provider.", "provider.#", "provider.#0", "provider.#65536",
        "provider.#42949672960", "provider.#-1", "provider.#x", "provider.dll.#0", "dir/provider.Target", "dir\\provider.Target",
        "dir:provider.Target", "provider.你", "provider.Target" + String('\0')];
    for (let bad = 0; bad < invalid.length(); bad++) {
        if (pe_forwarder_valid(invalid[bad])) { return 1; }

        let rejected = write_pe([object], PeOptions(entry="", is_dll=true,
            exports=[PeExport(name="Invalid", forwarder=invalid[bad])]));
        if (rejected.image is !null || rejected.errors.length() != 1) { return 1; }
    }

    if (!pe_forwarder_valid("provider.#65535") || !pe_forwarder_valid("provider.Export.With.Dots")) { return 1; }

    let overflow = pe_export_table([object], image.layout, requests, "forward.dll", 2147483647U);
    if (overflow.errors.length() != 1) { return 1; }

    let many: Vector(PeExport) = [];
    for (let n = 4095; n >= 0; n--) { many.append(PeExport(name="Alias" + n, forwarder="provider.Target")); }

    let large = write_pe([object], PeOptions(entry="", is_dll=true, image_name="many.dll", exports=many));
    if (large.image is null) { return 1; }

    let ready: PeImage = large.image;
    if (ready.exports.length() != 4096 || ready.exports[0].ordinal != 1U) { return 1; }

    print("PASS: PE forwarded exports and local binding separation");

    return 0;
}
