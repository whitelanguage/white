// tests/linker/test_pe_resources.wl
import * from "../../src/linker/pe/model.wl"
import * from "../../src/linker/pe/resources.wl"
import pe_icon_resources from "../../src/linker/pe/icons.wl"
import parse_rc from "../../src/linker/rc.wl"
import rc_number, rc_scan, RcToken, RcKind from "../../src/linker/rc_tokens.wl"
import write_pe from "../../src/linker/pe/writer.wl"
import coff_u16, coff_u32 from "../../src/linker/coff/reader.wl"
import pe_leaf_object from "../fixtures/linker/pe_objects.wl"


func main() -> Int {
    let key = pe_resource_key("名😀");
    if (key.length() != 3 || key[0] != UInt16(21517) || key[1] != UInt16(55357) || key[2] != UInt16(56832)) { return 1; }

    let nul = String(Char(0));
    if (pe_resource_key("x" + nul + "y").length() != 0) { return 2; }

    let input = [PeResource(kind=24U, id=1U, language=1033U, bytes=[Byte(42)]),
        PeResource(kind=24U, name="名😀", bytes=[Byte(7)]),
        PeResource(kind=24U, id=1U, language=0U, bytes=[Byte(9)])];
    let table = pe_resource_table(input, 0x3000U);
    if (table.message.length() != 0 || table.bytes.length() < 100 || input[0].language != 1033U) { return 3; }

    let bytes = table.bytes;
    let type_dir = Int(coff_u32(bytes, 20) & 0x7FFFFFFFU);

    if (coff_u16(bytes, 14) != 1U || coff_u32(bytes, 16) != 24U ||
        coff_u16(bytes, type_dir + 12) != 1U || coff_u16(bytes, type_dir + 14) != 1U ||
        (coff_u32(bytes, type_dir + 16) & 0x80000000U) == 0U || coff_u32(bytes, type_dir + 24) != 1U) { return 4; }

    let langs = Int(coff_u32(bytes, type_dir + 28) & 0x7FFFFFFFU);
    if (coff_u16(bytes, langs + 14) != 2U || coff_u32(bytes, langs + 16) != 0U || coff_u32(bytes, langs + 24) != 1033U) { return 5; }

    let data = Int(coff_u32(bytes, langs + 20));
    let payload = Int(coff_u32(bytes, data) - 0x3000U);
    if ((payload & 3) != 0 || bytes[payload] != Byte(9) || coff_u32(bytes, data + 4) != 1U) { return 6; }

    let duplicate = pe_resource_table([input[0], input[0]], 0U);
    if (duplicate.message.length() == 0) { return 7; }

    let bad = [PeResource(kind=0U), PeResource(kind=24U, id=65536U), PeResource(kind=24U, language=65536U),
        PeResource(kind=24U, name="a", id=1U), PeResource(kind=24U, name="x" + nul + "y")];
    for (let item = 0; item < bad.length(); item++) {
        if (pe_resource_table([bad[item]], 0U).message.length() == 0) { return 8; }
    }

    if (pe_resource_table(input, 0x7FFFFFFFU).message.length() == 0) { return 9; }

    let object = pe_leaf_object()?;
    catch(err) { return 10; }

    let encoded = write_pe([object], PeOptions(entry="entry", resources=input));
    if (encoded.image is null) { return 11; }

    let image: PeImage = encoded.image;
    if (coff_u32(image.bytes, 216) == 0U || coff_u32(image.bytes, 220) != UInt32(bytes.length())) { return 12; }

    let rejected = write_pe([object], PeOptions(entry="entry", resources=[input[0], input[0]]));
    if (rejected.image is !null || rejected.errors.length() != 1) { return 13; }

    let parsed = parse_rc("/* test */ LANGUAGE 9, 1\n1 ICON \"a.ico\"\nMixed 24 \"名😀.manifest\"\nLANGUAGE 0,0\nAPP 24 \"a.manifest\"//end");
    if (parsed.message.length() != 0 || parsed.inputs.length() != 3 || !parsed.inputs[0].icon ||
        parsed.inputs[0].resource.language != 1033U || parsed.inputs[1].resource.name != "MIXED" || parsed.inputs[1].path != "名😀.manifest" ||
        parsed.inputs[2].resource.name != "APP" || parsed.inputs[2].resource.language != 0U) { return 14; }

    let invalid = ["LANGUAGE", "LANGUAGE 1024,0", "LANGUAGE 0,64", "LANGUAGE 9 1", "1", "1 ICON", "1 ICON x",
        "1 VERSIONINFO", "#include <windows.h>", "1 24 \"x\" garbage", "1 ICON \"x", "/*", "1 24 \"a\\q\"", "1 24 \"a" + nul + "b\"",
        "65536 24 \"x\"", "0x 24 \"x\"", "09 24 \"x\"", "\"\" 24 \"x\"", "1 24 \"\"", "1 24 \"a\nb\""];
    for (let case_id = 0; case_id < invalid.length(); case_id++) {
        if (parse_rc(invalid[case_id]).message.length() == 0) { print("FAIL: accepted RC ", case_id); return 15; }
    }

    let numbers = ["0", "65535", "0xffff", "0177777"];
    for (let number = 0; number < numbers.length(); number++) {
        let got = rc_number(RcToken(RcKind.Word, numbers[number]));
        if (got is null || (number > 0 && got != 65535U)) { return 16; }
    }

    let ico = [Byte(0), Byte(0), Byte(1), Byte(0), Byte(1), Byte(0),
        Byte(1), Byte(1), Byte(0), Byte(0), Byte(1), Byte(0), Byte(32), Byte(0),
        Byte(1), Byte(0), Byte(0), Byte(0), Byte(22), Byte(0), Byte(0), Byte(0), Byte(42)];
    let icons = pe_icon_resources(ico, PeResource(kind=14U, id=9U), 65535U);
    if (icons.message.length() != 0 || icons.resources.length() != 2 || icons.next_id != 65536U ||
        icons.resources[0].id != 65535U || coff_u16(icons.resources[1].bytes, 18) != 65535U) { return 17; }
    if (pe_icon_resources(ico, PeResource(kind=14U), 65536U).message.length() == 0) { return 18; }

    let short: Vector(Byte) = [];

    for (let prefix = 0; prefix < ico.length(); prefix++) {
        if (pe_icon_resources(short, PeResource(kind=14U), 1U).message.length() == 0) { return 19; }

        short.append(ico[prefix]);
    }

    let many: Vector(PeResource) = [];
    for (let ordinal = 4095; ordinal >= 0; ordinal--) {
        many.append(PeResource(kind=24U, id=UInt32(ordinal)));
    }

    let ordered = pe_resource_table(many, 0U);
    if (ordered.message.length() != 0 || many[0].id != 4095U) { return 20; }

    let group_dir = Int(coff_u32(ordered.bytes, 20) & 0x7FFFFFFFU);
    if (coff_u16(ordered.bytes, group_dir + 14) != 4096U) { return 21; }

    for (let sorted = 0; sorted < 4096; sorted++) {
        if (coff_u32(ordered.bytes, group_dir + 16 + sorted * 8) != UInt32(sorted)) { return 22; }
    }

    while (many.length() <= 65535) { many.append(PeResource(kind=24U)); }

    if (pe_resource_table(many, 0U).message.length() == 0) { return 23; }

    print("PASS: PE resource directories, RC subset and ICO bounds");
    return 0;
}
