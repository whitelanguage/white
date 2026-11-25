// tests/fixtures/linker/subsystem.wl
import "file"
import "process"


extern "system" in "kernel32" {
    func GetConsoleWindow() -> AnyPtr;
}

let DROPPED: Int = 0;

class Probe {
    deinit() { DROPPED++; }
}

func check_cleanup() -> Void {
    let value = Probe();
}

func main(argc: Int, ptr argv: String) -> Int {
    if (argc != 5 || argv[3] != "" || argv[4] != "你好 quoted \"arg\"") { return 11; }

    let mode = argv[2];
    let has_console = GetConsoleWindow() is !nullptr;
    if ((mode == "console" && !has_console) || (mode == "windows" && has_console)) { return 12; }

    let value = process.argument(argc, argv, 4);
    if (value is null || value != argv[4]) { return 13; }

    check_cleanup();
    if (DROPPED != 1) { return 14; }

    let output = file.create(argv[1])?;
    catch(err) { return 15; }

    output.write("PASS: " + mode + " " + argv[4]);
    if (output.last_error() != file.Error.None) { return 16; }

    output.close_checked()?;
    catch(err) { return 17; }

    print("PASS: redirected output from " + mode);

    return 37;
}
