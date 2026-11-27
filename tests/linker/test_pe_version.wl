// tests/linker/test_pe_version.wl
import * from "../../src/linker/pe/version.wl"
import parse_rc from "../../src/linker/rc.wl"
import coff_u16, coff_u32 from "../../src/linker/coff/reader.wl"


func main() -> Int {
    let empty = pe_version_data(PeVersionInfo());
    if (empty.message.length() != 0 || empty.bytes.length() != 92 || coff_u16(empty.bytes, 0) != 92U ||
        coff_u16(empty.bytes, 2) != 52U || coff_u16(empty.bytes, 4) != 0U ||
        coff_u32(empty.bytes, 40) != 0xFEEF04BDU || coff_u32(empty.bytes, 44) != 0x10000U) { return 1; }

    let script = "1 VERSIONINFO FILEVERSION 1,2,3,4 PRODUCTVERSION 65535 FILEFLAGS 1L | 2 FILEOS 0x40004 BEGIN " +
        "BLOCK \"StringFileInfo\" BEGIN BLOCK \"040904b0\" BEGIN VALUE \"Name\", L\"名😀\" \"abc\" END END " +
        "BLOCK \"VarFileInfo\" BEGIN VALUE \"Translation\", 0x409, 1200 END END";
    let parsed = parse_rc(script);
    if (parsed.message.length() != 0 || parsed.inputs.length() != 1 || !parsed.inputs[0].embedded) { print(parsed.message); return 2; }

    let resource = parsed.inputs[0].resource;
    if (resource.kind != 16U || resource.id != 1U || coff_u32(resource.bytes, 48) != 0x10002U ||
        coff_u32(resource.bytes, 52) != 0x30004U || coff_u32(resource.bytes, 56) != 0xFFFF0000U ||
        coff_u32(resource.bytes, 68) != 3U || coff_u32(resource.bytes, 72) != 0x40004U) { return 3; }

    // every proper prefix is incomplete, END must belong to the block that opened it
    for (let cut = 0; cut < script.length(); cut++) {
        let prefix = script.slice(0, cut);
        if (prefix.length() > 0 && prefix != "1" && parse_rc(prefix).message.length() == 0) { print("prefix ", cut); return 4; }
    }

    let bad = ["1 VERSIONINFO FILEVERSION 65536 BEGIN END", "1 VERSIONINFO FILEFLAGS 4294967296 BEGIN END",
        "1 VERSIONINFO FILEFLAGS 1 FILEFLAGS 2 BEGIN END", "2 VERSIONINFO BEGIN END",
        "1 VERSIONINFO FILEVERSION 1,2,3,4,5 BEGIN END", "1 VERSIONINFO BEGIN BLOCK \"Other\" BEGIN END END",
        "1 VERSIONINFO BEGIN BLOCK \"VarFileInfo\" BEGIN VALUE \"Translation\", 1 END END",
        "1 VERSIONINFO BEGIN BLOCK \"StringFileInfo\" BEGIN BLOCK \"invalid\" BEGIN END END END",
        "1 VERSIONINFO BEGIN BLOCK \"VarFileInfo\" BEGIN VALUE \"Translation\", 1,2,1,2 END END"];
    for (let test = 0; test < bad.length(); test++) {
        if (parse_rc(bad[test]).message.length() == 0) { print("accepted ", test); return 5; }
    }

    let huge = "x";
    for (let size = 0; size < 15; size++) { huge += huge; }

    let oversized = PeVersionInfo(has_strings=true, tables=[PeVersionTable("040904b0", [PeVersionString("Name", [huge])])]);
    if (pe_version_data(oversized).message.length() == 0) { return 6; }

    let duplicate = PeVersionInfo(has_strings=true, tables=[PeVersionTable("040904b0"), PeVersionTable("040904B0")]);
    if (pe_version_data(duplicate).message.length() == 0) { return 7; }
    if (pe_version_locale("04090gb0") is !null || pe_version_locale("040904b00") is !null) { return 8; }

    let nul = String(Char(0));
    if (pe_version_cut("ab" + nul + "cd") != "ab") { return 9; }
    if (parse_rc("1 24 \"x\\0y\"").message.length() == 0 || parse_rc("1 24 \"x\\ny\"").message.length() == 0) { return 10; }

    print("PASS: bounded VERSIONINFO encoding and RC grammar");
    return 0;
}
