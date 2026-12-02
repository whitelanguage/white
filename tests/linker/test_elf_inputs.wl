// tests/linker/test_elf_inputs.wl
import "sys"
import parse_elf_script from "../../src/linker/elf/script.wl"
import discover_elf_inputs, elf_input_directory, elf_path_under from "../../src/linker/elf/inputs.wl"
import ElfInputKind from "../../src/linker/elf/input_model.wl"


func input_unit() -> Bool {
    let parsed = parse_elf_script("/* libc */ OUTPUT_FORMAT(elf64-x86-64) GROUP ( one.o, AS_NEEDED(two.so) three.a ); INPUT (one.o)", 62U);
    if (parsed.message.length() != 0 || parsed.items.length() != 6 || parsed.items[0].group != 1 ||
        parsed.items[4].group != 2 || parsed.items[1].as_needed || !parsed.items[2].as_needed ||
        parsed.items[3].as_needed || parsed.items[5].name != "one.o") { return false; }

    let named = parse_elf_script("INPUT (\"INPUT\" 'two words.o' AS_NEEDED(AS_NEEDED(lib.so)) last.o)", 183U);
    if (named.message.length() != 0 || named.items.length() != 4 || named.items[0].name != "INPUT" ||
        named.items[1].name != "two words.o" || !named.items[2].as_needed || named.items[3].as_needed) { return false; }

    let formats = parse_elf_script("OUTPUT_FORMAT(default, big, elf64-littleaarch64) INPUT(a.o)", 183U);
    if (formats.message.length() != 0) { return false; }

    let failures = ["INPUT(a.o", "GROUP", "INPUT(a.o; b.o)", "INPUT(GROUP(a.o))", "AS_NEEDED(a.so)",
        "SEARCH_DIR(/usr/lib)", "INCLUDE other.ld", "INPUT(\"broken)", "INPUT(a\"b)",
        "INPUT(\"a\"b)", "/* broken", "INPUT()", "OUTPUT_FORMAT(x, y) INPUT(a.o)",
        "OUTPUT_FORMAT(elf64-littleaarch64) INPUT(a.o)"];
    for (let i = 0; i < failures.length(); i++) {
        if (parse_elf_script(failures[i], 62U).message.length() == 0) { return false; }
    }

    let nested = "a.o";
    for (let n = 0; n < 66; n++) { nested = "AS_NEEDED(" + nested + ")"; }

    if (parse_elf_script("INPUT(" + nested + ")", 62U).message.length() == 0) { return false; }

    let nul = "/* " + String(Char(0)) + " */ INPUT(a.o)";
    if (parse_elf_script(nul, 62U).message.length() == 0 || parse_elf_script("INPUT(a.o)", 40U).message.length() == 0) { return false; }

    if (!elf_path_under("/a/b", "/") || elf_path_under("/ab/file", "/a")) { return false; }
    if (sys.OS == sys.Os.Windows && (elf_input_directory("C:/file") != "C:/" ||
        !elf_path_under("C:/ROOT/lib", "c:\\root"))) { return false; }

    let empty = discover_elf_inputs([], []);
    if (empty.message.length() != 0 || empty.items.length() != 0) { return false; }

    return true;
}

func main(argc: Int, ptr argv: String) -> Int {
    if (argc == 1) {
        if (!input_unit()) { print("FAIL: ELF input unit"); return 1; }
    } else {
        let requests: Vector(String) = [];
        let paths: Vector(String) = [];
        let root = "";
        let machine = 62U;
        for (let a = 1; a < argc; a++) {
            if (argv[a] == "--aarch64") { machine = 183U; }
            else if (argv[a] == "-L" || argv[a] == "--sysroot") {
                if (a + 1 == argc) { return 2; }
                let option = argv[a];
                a++;
                if (option == "-L") { paths.append(argv[a]); }
                else { root = argv[a]; }
            } else { requests.append(argv[a]); }
        }
        let result = discover_elf_inputs(requests, paths, root, machine);
        if (result.message.length() != 0) {
            if (result.items.length() != 0) { print("FAIL: partial ELF inputs escaped"); return 2; }
            print("LinkError:", result.message);
            return 1;
        }
        for (let i = 0; i < result.items.length(); i++) {
            let input = result.items[i];
            let kind = "object";
            if (input.kind == ElfInputKind.Archive) { kind = "archive"; }
            if (input.kind == ElfInputKind.Shared) { kind = "shared"; }
            if (input.kind == ElfInputKind.GroupBegin) { kind = "begin"; }
            if (input.kind == ElfInputKind.GroupEnd) { kind = "end"; }
            print("INPUT:", kind, input.as_needed, input.path);
        }
    }

    print("PASS: ELF input discovery");
    return 0;
}
