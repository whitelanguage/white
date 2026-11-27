// src/wlc.wl
import "sys"
import "process"
import "file"

import "frontend/tokens.wl" as WhitelangTokens
import "frontend/lexer.wl" as WhitelangLexer
import "frontend/ast.wl" as WhitelangNodes
import "frontend/arena.wl" as WhitelangArena
import "frontend/parser.wl" as WhitelangParser
import "frontend/diagnostics.wl" as WhitelangExceptions
import "compiler/pipeline.wl" as WhitelangCompiler
import "compiler/context.wl" as WhitelangUtils
import "compiler/target.wl" as WhitelangTarget
import "compiler/wir/pipeline.wl" as WhitelangWIR
import "compiler/machine/pipeline.wl" as WhitelangMachine
import PeImport, PeExport from "linker/pe/model.wl"
import link_windows, windows_implib_path from "linker/driver.wl"
import link_linux from "linker/elf/driver.wl"
import is_archive_name from "linker/inputs.wl"
import is_rc_name from "linker/rc.wl"


const VERSION      : String = "devel";
const REVISION     : String = "unknown";
const COMMIT_DATE  : String = "unknown";

struct CompilerConfig(
    source_file     : String,
    output_file     : String,
    extra_ldflags   : Vector(String),
    library_paths   : Vector(String),
    extra_files     : Vector(String),
    is_compile_only : Bool,  // -c
    is_asm_only     : Bool,  // -S
    is_emit_llvm    : Bool,  // --emit-llvm
    is_emit_wir     : Bool,  // --emit-wir
    debug_info      : Bool,  // -g
    opt_level       : String,
    verbose         : Bool,
    dump_ast        : Bool,
    dump_ir         : Bool,
    keep_temps      : Bool,
    is_shared       : Bool,
    backend         : String,
    linker          : String,
    target_triple   : String,
    sysroot         : String,
    windows_gui     : Bool = false
)

func print_usage() -> Void {
    print("White Language Compiler");
    print("Usage: wlc <source.wl> [extra_files...] [options]");
    print("");
    print("Arguments:");
    print("  <source.wl>            Primary WhiteLang source file");
    print("  [extra_files...]       Additional source, object, library, or .rc inputs");
    print("");
    print("Options:");
    print("  -o <file>              Write output to <file>");
    print("  -c                     Compile and assemble, but do not link");
    print("  -S                     Compile only; do not assemble or link");
    print("  --emit-llvm            Use the LLVM representation for assembler and object files");
    print("  --emit-wir             Write optimized WIR and stop before target lowering");
    print("  -O<level>              Optimization level (0, 1, 2, 3, s, z). Default: 2");
    print("  -g                     Generate source-level debug information");
    print("  -L <dir>               Add <dir> to the linker library search path");
    print("  --library-path <dir>   Add <dir> to the linker library search path");
    print("  --ldflags <flags>      Pass extra flags to the linker (e.g., \"-lm -lpthread\")");
    print("  -v, --verbose          Enable verbose logging");
    print("  --dump-ast             Dump Abstract Syntax Tree to stdout");
    print("  --dump-ir              Dump LLVM IR to stdout");
    print("  --keep-temps           Do not delete intermediate LLVM IR files");
    print("  --shared               Build a shared library (dll, so, dylib)");
    print("                        Windows DLL builds also write the corresponding .lib");
    print("  -mwindows              Build a Windows GUI executable without an automatic console");
    print("  --backend <name>       Select the compiler backend (llvm, wir, or machine)");
    print("  --linker <name>        Select clang (default) or white (Windows x64, Linux x64/AArch64 machine)");
    print("                        Windows: COFF objects, archives, import libraries and UTF-8 .rc (ICON/manifest/VERSIONINFO)");
    print("                        Linux: ELF objects, archives, shared libraries and supported input scripts");
    print("                        Linux: bundled std imports need no target SDK, runtime requires glibc 2.34+");
    print("  --target <triple>      Build for a supported target triple");
    print("  --target-help          Display supported target triples");
    print("  --sysroot <dir>        Use <dir> as the target system root");
    print("  -V, --version          Display compiler version information");
    print("  -h, --help             Display this information");
}

func clang_program() -> String {
    let command: String = "clang";
    if (sys.OS == sys.Os.Windows) { command = "clang.exe"; }

    let wl_path: Optional(String) = sys.env.get_env("WL_PATH");
    if (wl_path is null) { return command; }

    let portable: String = wl_path + "/tools/llvm/bin/clang";
    if (sys.OS == sys.Os.Windows) { portable += ".exe"; }
    if (WhitelangUtils.file_exists(portable)) { return portable; }

    return command;
}

func print_version(verbose: Bool) -> Void {
    if (!verbose) {
        print("White Language Compiler " + VERSION);
        return;
    }

    print("wlc " + VERSION);
    print("release: " + VERSION);
    print("commit-hash: " + REVISION);
    print("commit-date: " + COMMIT_DATE);
    print("host: " + WhitelangTarget.native_target_triple());
    print("pointer-width: " + sys.POINTER_BITS);
    print("backend: LLVM IR");

    let clang: String = clang_program();
    print("clang-command: " + clang);
    let status: Int = process.run(clang, ["--version"])?;
    catch(err) {
        print("clang-version: unavailable");
        return;
    }
    if (status != 0) {
        print("clang-version: unavailable");
    }
}

func read_argument(argc: Int, ptr argv: String, index: Int) -> String {
// read process argv[index] (bounds already checked by driver)
    let value: Optional(String) = process.argument(argc, argv, index);
    if (value is null) {
        print("Error: Cannot read command-line argument.");
        process.exit(1);

        return "";
    }

    return value;
}

func has_argument(argc: Int, ptr argv: String, expected: String) -> Bool {
    for (let i: Int = 1; i < argc; i++) {
        if (read_argument(argc, argv, i) == expected) { return true; }
    }

    return false;
}

func print_target_help() -> Void {
    print("Supported White Language targets:");
    print("");
    print("Windows:");
    print("  i686-pc-windows-msvc");
    print("  x86_64-pc-windows-msvc");
    print("");
    print("Linux:");
    print("  i686-unknown-linux-gnu");
    print("  x86_64-unknown-linux-gnu");
    print("  armv7-unknown-linux-gnueabihf");
    print("  aarch64-unknown-linux-gnu");
    print("");
    print("macOS:");
    print("  x86_64-apple-darwin");
    print("  arm64-apple-darwin");
}

func log_stage(cfg: CompilerConfig, name: String) -> Void {
    if (cfg.verbose) {
        print("");
        print("[Stage: " + name + "] ------------------------------");
    }
}

func get_base_name(path: String) -> String {
    let len: Int = path.length();
    if (path.ends_with(".wl")) {
        return path.slice(0, len - 3);
    }
    return path;
}

func shared_output_name(base: String, suffix: String) -> String {
    for (let at = base.length() - 1; at >= 0; at--) {
        if (base[at] == '/' || base[at] == '\\') {
            return base.slice(0, at + 1) + "lib" + base.slice(at + 1, base.length()) + suffix;
        }
    }

    return "lib" + base + suffix;
}

func split_link_flags(value: String) -> Vector(String) {
    let result: Vector(String) = [];
    let current: String = "";
    let quote: Char = '\0';
    let i: Int = 0;

    while (i < value.length()) {
        let ch: Char = value[i];
        if (quote != '\0') {
            if (ch == quote) {
                quote = '\0';
            } else if (ch == '\\' && i + 1 < value.length() && value[i + 1] == quote) {
                i += 1;
                current += value.slice(i, i + 1);
            } else {
                current += value.slice(i, i + 1);
            }
        } else if (ch == '"' || ch == '\'') {
            quote = ch;
        } else if (ch == ' ' || ch == '\t') {
            if (current.length() > 0) {
                result.append(current);
                current = "";
            }
        } else {
            current += value.slice(i, i + 1);
        }
        i += 1;
    }

    if (current.length() > 0) { result.append(current); }
    return result;
}

func main(argc: Int, ptr argv: String) -> Int {
    if (argc < 2) {
        print("Error: No input file.");
        return 1;
    }

    if (has_argument(argc, argv, "-h") || has_argument(argc, argv, "--help")) {
        print_usage();
        return 0;
    }

    let wants_version: Bool = has_argument(argc, argv, "-V") || has_argument(argc, argv, "--version") || has_argument(argc, argv, "-vV");
    if wants_version {
        let verbose_version: Bool = has_argument(argc, argv, "-vV") || has_argument(argc, argv, "-v") || has_argument(argc, argv, "--verbose");
        print_version(verbose_version);

        return 0;
    }

    let cfg: CompilerConfig = CompilerConfig(
        source_file     = "",
        output_file     = "",
        extra_ldflags   = [],
        library_paths   = [],
        extra_files     = [],
        is_compile_only = false,
        is_asm_only     = false,
        is_emit_llvm    = false,
        is_emit_wir     = false,
        debug_info      = false,
        opt_level       = "-O2",
        verbose         = false,
        dump_ast        = false,
        dump_ir         = false,
        keep_temps      = false,
        is_shared       = false,
        backend         = "llvm",
        linker          = "clang",
        target_triple   = "native",
        sysroot         = ""
    );

    let i: Int = 1;
    while (i < argc) {
        let arg: String = read_argument(argc, argv, i);

        if (arg == "--target-help") {
            print_target_help();
            return 0;
        }
        else if (arg == "-v" || arg == "--verbose") {
            cfg.verbose = true;
        }
        else if (arg == "--dump-ast") {
            cfg.dump_ast = true;
        }
        else if (arg == "--dump-ir") {
            cfg.dump_ir = true;
        }
        else if (arg == "--keep-temps") {
            cfg.keep_temps = true;
        }
        else if (arg == "-c") {
            cfg.is_compile_only = true;
        }
        else if (arg == "-S") { cfg.is_asm_only = true; }
        else if (arg == "--shared") { cfg.is_shared = true; }
        else if (arg == "-mwindows") { cfg.windows_gui = true; }
        else if (arg == "--emit-llvm") {
            cfg.is_emit_llvm = true;
        }
        else if (arg == "--emit-wir") {
            cfg.is_emit_wir = true;
        }
        else if (arg == "--backend") {
            i++;
            if (i >= argc) {
                print("Error: --backend requires an argument");
                return 1;
            }
            cfg.backend = read_argument(argc, argv, i);
        }
        else if (arg.starts_with("--backend=")) {
            if (arg.length() == 10) {
                print("Error: --backend requires an argument");
                return 1;
            }
            cfg.backend = arg.slice(10, arg.length());
        }
        else if (arg == "--linker") {
            i++;
            if (i >= argc) {
                print("Error: --linker requires an argument");
                return 1;
            }
            cfg.linker = read_argument(argc, argv, i);
        }
        else if (arg.starts_with("--linker=")) {
            cfg.linker = arg.slice(9, arg.length());
        }
        else if (arg == "-g") {
            cfg.debug_info = true;
        }
        else if (arg == "-O0") {
            cfg.opt_level = "-O0";
        }
        else if (arg == "-O1") { cfg.opt_level = "-O1"; }
        else if (arg == "-O2") {
            cfg.opt_level = "-O2";
        }
        else if (arg == "-O3") {
            cfg.opt_level = "-O3";
        }
        else if (arg == "-Os") {
            cfg.opt_level = "-Os";
        }
        else if (arg == "-Oz") {
            cfg.opt_level = "-Oz";
        }
        else if (arg == "--target") {
            i++;
            if (i >= argc) {
                print("Error: --target requires an argument");
                return 1;
            }
            cfg.target_triple = read_argument(argc, argv, i);
        }
        else if (arg.starts_with("--target=")) {
            if (arg.length() == 9) {
                print("Error: --target requires an argument");
                return 1;
            }
            cfg.target_triple = arg.slice(9, arg.length());
        }
        else if (arg == "--sysroot") {
            i++;
            if (i >= argc) {
                print("Error: --sysroot requires an argument");
                return 1;
            }
            cfg.sysroot = read_argument(argc, argv, i);
            if (cfg.sysroot.length() == 0) {
                print("Error: --sysroot requires an argument");
                return 1;
            }
        }
        else if (arg.starts_with("--sysroot=")) {
            if (arg.length() == 10) {
                print("Error: --sysroot requires an argument");
                return 1;
            }
            cfg.sysroot = arg.slice(10, arg.length());
        }
        else if (arg == "-o") {
            i++;
            if (i >= argc) {
                print("Error: -o requires an argument");
                return 1;
            }
            cfg.output_file = read_argument(argc, argv, i);
        }
        else if (arg == "-L" || arg == "--library-path") {
            i++;
            if (i >= argc) {
                print("Error: " + arg + " requires an argument");
                return 1;
            }
            let library_path: String = read_argument(argc, argv, i);
            if (library_path.length() == 0) {
                print("Error: Library search path cannot be empty");
                return 1;
            }
            cfg.library_paths.append(library_path);
        }
        else if (arg.starts_with("-L") && arg.length() > 2) {
            cfg.library_paths.append(arg.slice(2, arg.length()));
        }
        else if (arg == "--ldflags") {
            i++;
            if (i >= argc) {
                print("Error: --ldflags requires an argument");
                return 1;
            }
            let flags: Vector(String) = split_link_flags(read_argument(argc, argv, i));
            for (let flag_idx: Int = 0; flag_idx < flags.length(); flag_idx++) {
                cfg.extra_ldflags.append(flags[flag_idx]);
            }
        }
        else {
            if (cfg.source_file.length() == 0) {
                cfg.source_file = arg;
            } else {
                cfg.extra_files.append(arg);
            }
        }

        i++;
    }

    if (cfg.source_file.length() == 0) {
        print("Error: No input file.");
        return 1;
    }

    if (cfg.backend != "llvm" && cfg.backend != "wir" && cfg.backend != "machine") {
        print("Error: Unsupported backend '" + cfg.backend + "'. Expected 'llvm', 'wir', or 'machine'.");
        return 1;
    }

    if (cfg.linker != "clang" && cfg.linker != "white") {
        print("Error: Unsupported linker '" + cfg.linker + "'. Expected 'clang' or 'white'.");
        return 1;
    }

    if (cfg.is_emit_wir && (cfg.is_emit_llvm || cfg.is_asm_only || cfg.is_compile_only || cfg.is_shared || cfg.dump_ir)) {
        print("Error: --emit-wir cannot be combined with -S, -c, --shared, --emit-llvm, or --dump-ir.");
        return 1;
    }

    if (!WhitelangTarget.select_target(cfg.target_triple)) {
        print("Error: Unsupported target '" + cfg.target_triple + "'.");
        print("Run 'wlc --target-help' to list supported targets.");

        return 1;
    }

    for (let extra = 0; extra < cfg.extra_files.length(); extra++) {
        if (is_rc_name(cfg.extra_files[extra]) && (cfg.backend != "machine" || cfg.linker != "white" ||
            WhitelangTarget.get_target_triple() != "x86_64-pc-windows-msvc" || cfg.is_compile_only || cfg.is_asm_only ||
            cfg.is_emit_llvm || cfg.is_emit_wir)) {
            print("Error: .rc inputs require a Windows x64 machine link with --linker=white.");
            return 1;
        }
    }

    if (cfg.windows_gui) {
        if (WhitelangTarget.get_target_os() != sys.Os.Windows) {
            print("Error: -mwindows requires a Windows target.");
            return 1;
        }

        if (cfg.is_shared || cfg.is_compile_only || cfg.is_asm_only || cfg.is_emit_llvm || cfg.is_emit_wir) {
            print("Error: -mwindows requires executable output, it cannot be combined with --shared, -c, -S, --emit-llvm, or --emit-wir.");
            return 1;
        }
    }

    if (cfg.backend == "machine") {
        let machine_target: String = WhitelangTarget.get_target_triple();
        if (machine_target != "x86_64-pc-windows-msvc" &&
            machine_target != "x86_64-unknown-linux-gnu" &&
            machine_target != "aarch64-unknown-linux-gnu") {
            print("Error: The machine backend currently supports x86_64 Windows, x86_64 Linux, and AArch64 Linux targets.");
            return 1;
        }

        if (cfg.is_emit_llvm || cfg.is_asm_only || cfg.dump_ir || cfg.debug_info) {
            print("Error: The machine backend does not support -S, --emit-llvm, --dump-ir, or -g yet.");
            return 1;
        }
    }

    let native_link = cfg.linker == "white";
    if native_link {
        let target = WhitelangTarget.get_target_triple();
        if (cfg.backend != "machine" || (target != "x86_64-pc-windows-msvc" &&
            target != "x86_64-unknown-linux-gnu" && target != "aarch64-unknown-linux-gnu")) {
            print("Error: --linker=white requires the Windows x64, Linux x64, or Linux AArch64 machine backend.");
            return 1;
        }

        if (cfg.extra_ldflags.length() != 0 || (target == "x86_64-pc-windows-msvc" && cfg.sysroot.length() != 0)) {
            print("Error: --linker=white does not support --ldflags, Windows linking does not support --sysroot.");
            return 1;
        }

        if (cfg.is_emit_wir) {
            print("Error: --linker=white cannot be combined with --emit-wir.");
            return 1;
        }

        for (let extra = 0; extra < cfg.extra_files.length(); extra++) {
            let path = cfg.extra_files[extra];
            if (target == "x86_64-pc-windows-msvc" && !path.ends_with(".obj") && !path.ends_with(".o") && !path.ends_with(".OBJ") && !path.ends_with(".O") &&
                !is_archive_name(path) && !is_rc_name(path)) {
                print("Error: --linker=white only accepts additional COFF objects, static archives or .rc scripts, unsupported input '" + path + "'.");
                return 1;
            }
        }
    }

    let base_name: String = get_base_name(cfg.source_file);
    let ll_file: String = "";

    if (cfg.keep_temps || cfg.is_emit_llvm) {
        ll_file = base_name + ".ll";
    } else {
        let temp_dir: String = "";

        if (sys.OS == sys.Os.Windows) {
            temp_dir = sys.env.get_or("TMP", sys.env.get_or("TEMP", "."));

            if (!temp_dir.ends_with("\\") && !temp_dir.ends_with("/")) { temp_dir += "\\"; }
        } else {
            temp_dir = sys.env.get_or("TMPDIR", "/tmp");
            if (temp_dir.length() == 0) { temp_dir = "/tmp"; }
            if (!temp_dir.ends_with("/")) { temp_dir += "/"; }
        }

        let file_only: String = base_name;
        let len: Int = base_name.length();
        for (let idx: Int = len - 1; idx >= 0; idx--) {
            let ch: Char = base_name[idx];
            if (ch == '/' || ch == '\\') {
                file_only = base_name.slice(idx + 1, len);
                break;
            }
        }

        ll_file = temp_dir + "wlc_tmp_" + file_only + "_" + process.id() + ".ll";
    }

    if (cfg.backend != "machine" && !cfg.is_emit_wir && !cfg.keep_temps && !cfg.is_emit_llvm) {
        WhitelangExceptions.CLEAN_TMP_LL = ll_file;
    }

    if (cfg.output_file.length() == 0) {
        if (cfg.is_emit_wir) { cfg.output_file = base_name + ".wir"; }
        else if (cfg.is_asm_only) {
            if (cfg.is_emit_llvm) { cfg.output_file = base_name + ".ll"; }
            else { cfg.output_file = base_name + ".s"; }
        }
        else if (cfg.is_compile_only) {
            if (cfg.is_emit_llvm) { cfg.output_file = base_name + ".bc"; }
            else {
                if (WhitelangTarget.get_target_binary_format() == sys.BinaryFormat.Coff) {
                    cfg.output_file = base_name + ".obj";
                }
                else { cfg.output_file = base_name + ".o"; }
            }
        }
        else if (cfg.is_shared) {
            if (WhitelangTarget.get_target_os() == sys.Os.Windows) {
                cfg.output_file = base_name + ".dll";
            } else if (WhitelangTarget.get_target_os() == sys.Os.MacOS) {
                cfg.output_file = shared_output_name(base_name, ".dylib");
            } else {
                cfg.output_file = shared_output_name(base_name, ".so");
            }
        }
        else { // EXE
            if (WhitelangTarget.get_target_os() == sys.Os.Windows) {
                cfg.output_file = base_name + ".exe";
            }
            else { cfg.output_file = base_name; }
        }
    }

    let machine_file: String = "";
    if (cfg.backend == "machine" && !cfg.is_emit_wir) {
        let object_suffix: String = ".obj";
        if (WhitelangTarget.get_target_binary_format() != sys.BinaryFormat.Coff) { object_suffix = ".o"; }
        if (cfg.is_compile_only) { machine_file = cfg.output_file; }
        else if (cfg.keep_temps) {
            machine_file = base_name + object_suffix;
        }
        else { machine_file = ll_file.slice(0, ll_file.length() - 3) + object_suffix; }
    }

    log_stage(cfg, "Frontend & Middle-end");
    let f_in: file.File = file.open(cfg.source_file)?;
    catch(err) {
        print("Error: Could not open " + cfg.source_file + " (error " + Int(err) + ")");
        return 1;
    }

    let source: String = f_in.read_all()?;
    catch(err) {
        print("Error: Could not read " + cfg.source_file + " (error " + Int(err) + ")");
        return 1;
    }

    f_in.close();

    let arena: WhitelangArena.AstArena = WhitelangArena.new_ast_arena();
    let lexer: WhitelangLexer.Lexer = WhitelangLexer.new_lexer(cfg.source_file, source);
    let first_token: WhitelangTokens.Token = WhitelangLexer.get_next_token(ref lexer);
    let parser: WhitelangParser.Parser = WhitelangParser.Parser(lexer=lexer, current_tok=first_token, nesting=0, arena=arena);
    let ast: WhitelangNodes.NodeID = WhitelangParser.parse(ref parser);

    WhitelangExceptions.check_errors_and_abort();
    if (cfg.verbose) { print("Parsed source: " + cfg.source_file); }

    if (cfg.dump_ast) {
        print("[Debug] AST Dumped");
    }

    let compiler_output: String = ll_file;
    if (cfg.backend == "machine" || cfg.is_emit_wir) { compiler_output = ""; }
    let compiler: WhitelangUtils.Compiler = WhitelangUtils.new_compiler(compiler_output, cfg.is_shared, cfg.debug_info, arena)?;
    catch(err) {
        if (cfg.backend == "machine" || cfg.is_emit_wir) {
            print("Error: Could not initialize the compiler (error " + Int(err) + ")");
        } else {
            print("Error: Could not create temporary IR file " + ll_file + " (error " + Int(err) + ")");
        }

        return 1;
    }

    compiler.current_dir = WhitelangUtils.get_dir_name(cfg.source_file);
    WhitelangExceptions.ACTIVE_FILE = compiler.output_file;

    let machine_bytes: Vector(Byte) = [];
    let machine_imports: Vector(PeImport) = [];
    let machine_exports: Vector(PeExport) = [];
    if (cfg.is_emit_wir) {
        WhitelangCompiler.prepare_program(ref compiler, ast, cfg.verbose);
        WhitelangExceptions.check_errors_and_abort();

        let result: WhitelangWIR.WirPipelineResult = WhitelangWIR.lower_program_to_wir_text(
            ref compiler,
            compiler.all_modules,
            WhitelangTarget.get_target_triple(),
            WhitelangTarget.get_target_pointer_bits(),
            cfg.opt_level
        )?;
        catch(err) {
            print("Build Failed: Could not produce WIR output.");
            return 1;
        }
        WhitelangExceptions.check_errors_and_abort();
        if (result.errors.length() != 0) {
            for (let error_index: Int = 0; error_index < result.errors.length(); error_index++) {
                print("InternalCompilerError: " + result.errors[error_index]);
            }
            return 1;
        }

        let wir_file: file.File = file.create(cfg.output_file)?;
        catch(err) {
            print("Build Failed: Could not create WIR file " + cfg.output_file + ".");
            return 1;
        }

        wir_file.write(result.text);

        if (wir_file.last_error() != file.Error.None) {
            wir_file.close();
            print("Build Failed: Could not write WIR file " + cfg.output_file + ".");
            return 1;
        }
        wir_file.close();
        print("Generated: " + cfg.output_file);
        return 0;
    } else if (cfg.backend == "wir") {
        WhitelangCompiler.prepare_program(ref compiler, ast, cfg.verbose);
        WhitelangExceptions.check_errors_and_abort();

        let result: WhitelangWIR.WirPipelineResult = WhitelangWIR.lower_program_to_llvm(
            ref compiler,
            compiler.all_modules,
            WhitelangTarget.get_target_triple(),
            WhitelangTarget.get_target_pointer_bits()
        )?;
        catch(err) {
            WhitelangUtils.close_ir(ref compiler);
            print("Build Failed: WIR backend ran out of memory while producing LLVM IR.");
            return 1;
        }
        WhitelangExceptions.check_errors_and_abort();
        if (result.errors.length() != 0) {
            WhitelangUtils.close_ir(ref compiler);
            for (let error_index: Int = 0; error_index < result.errors.length(); error_index++) {
                print("InternalCompilerError: " + result.errors[error_index]);
            }
            return 1;
        }

        WhitelangUtils.write_ir(ref compiler, result.text);

        WhitelangUtils.close_ir(ref compiler);
    } else if (cfg.backend == "machine") {
        WhitelangCompiler.prepare_program(ref compiler, ast, cfg.verbose);
        WhitelangExceptions.check_errors_and_abort();

        let result: WhitelangMachine.MachinePipelineResult = WhitelangMachine.lower_program_to_machine(
            ref compiler,
            compiler.all_modules,
            WhitelangTarget.get_target_triple(),
            WhitelangTarget.get_target_pointer_bits(),
            cfg.verbose,
            cfg.opt_level,
            native_link && !cfg.is_compile_only
        )?;
        catch(err) {
            print("Build Failed: Machine backend ran out of memory while producing the object file.");
            return 1;
        }
        WhitelangExceptions.check_errors_and_abort();
        if (result.errors.length() != 0) {
            for (let error_index: Int = 0; error_index < result.errors.length(); error_index++) {
                print("InternalCompilerError: " + result.errors[error_index]);
            }
            return 1;
        }
        machine_bytes = result.bytes;
        machine_imports = result.imports;
        machine_exports = result.exports;
        if (!native_link || cfg.keep_temps || cfg.is_compile_only) {
            let object_file: file.File = file.create(machine_file)?;
            catch(err) {
                print("Build Failed: Could not create machine object file " + machine_file + ".");
                return 1;
            }
            object_file.write_bytes(result.bytes)?;
            catch(err) {
                object_file.close();
                print("Build Failed: Could not write machine object file " + machine_file + ".");
                return 1;
            }
            object_file.close();
        }
    } else {
        WhitelangCompiler.compile(ref compiler, ast);
    }

    if (cfg.verbose) {
        print("Lowered source through the " + cfg.backend + " backend");
    }

    WhitelangExceptions.check_errors_and_abort();
    let generated_ir = compiler.output_file;
    if (generated_ir is !null && generated_ir.last_error() != file.Error.None) {
        print("Error: Could not write temporary IR file " + ll_file);
        return 1;
    }

    if (cfg.backend == "machine" && cfg.is_compile_only) {
        print("Build success: " + cfg.output_file);
        return 0;
    }

    if native_link {
        log_stage(cfg, "Backend/Linker");
        let linked = false;
        if (WhitelangTarget.get_target_os() == sys.Os.Linux) {
            linked = link_linux(machine_bytes, cfg.extra_files, cfg.output_file, cfg.is_shared, cfg.verbose, cfg.library_paths, compiler.extern_libraries, cfg.sysroot);
        } else {
            linked = link_windows(machine_bytes, cfg.extra_files, machine_imports, machine_exports, cfg.output_file, cfg.is_shared, cfg.verbose, cfg.library_paths, compiler.extra_libs, cfg.opt_level == "-Os" || cfg.opt_level == "-Oz", cfg.windows_gui);
        }

        if (!linked) {
            return 1;
        }

        print("Build success: " + cfg.output_file);

        return 0;
    }

    if (cfg.dump_ir) {
        let f_ir: file.File = file.open(ll_file)?;
        catch(err) {
            print("Error: Could not reopen " + ll_file + " (error " + Int(err) + ")");
            return 1;
        }

        let ir_content: String = f_ir.read_all()?;
        catch(err) {
            print("Error: Could not read " + ll_file + " (error " + Int(err) + ")");
            return 1;
        }

        f_ir.close();
        print(ir_content);
    }

    if (cfg.is_asm_only && cfg.is_emit_llvm) {
        if (cfg.output_file != ll_file) {
            print("Generated: " + ll_file);
        }

        return 0;
    }

    log_stage(cfg, "Backend/Linker");
    let clang_cmd: String = clang_program();
    let system_clang: String = "clang";
    if (sys.OS == sys.Os.Windows) { system_clang = "clang.exe"; }
    let using_portable_clang: Bool = clang_cmd != system_clang;
    let using_mingw_linker: Bool = cfg.backend == "machine" && using_portable_clang && WhitelangTarget.get_target_os() == sys.Os.Windows;

    if (cfg.verbose && using_portable_clang) {
        print("Using portable LLVM: " + clang_cmd);
    }
    else if (cfg.verbose) {
        print("Portable LLVM not found, falling back to system " + clang_cmd + ".");
    }

    let import_lib: String = "";
    if (cfg.is_shared && WhitelangTarget.get_target_os() == sys.Os.Windows) {
        import_lib = windows_implib_path(cfg.output_file);
        if (WhitelangUtils.file_exists(import_lib)) {
            file.remove(import_lib)?;
            catch(err) {
                print("Build Failed: Could not replace import library " + import_lib + ".");
                return 1;
            }
        }
    }

    let clang_args: Vector(String) = [];
    let size_opt: Bool = cfg.opt_level == "-Os" || cfg.opt_level == "-Oz";
    // ELF objects may contain target-specific helpers which are not
    // reachable from this program. Keep section collection enabled at O0 too,
    // otherwise a cross build still asks the linker to resolve those helpers.
    let collect_sections: Bool = size_opt || WhitelangTarget.get_target_os() == sys.Os.Linux;

    if (cfg.debug_info) { clang_args.append("-g"); }
    if using_mingw_linker {
        clang_args.append("--target=x86_64-w64-windows-gnu");
    }
    else if (cfg.backend == "machine" || cfg.target_triple != "native" || WhitelangTarget.get_target_arch() == sys.Arch.X86) {
        clang_args.append("--target=" + WhitelangTarget.get_target_triple());
    }

    // The Windows portable clang bundle normally discovers MinGW ld.exe.
    // That linker cannot consume an ELF target, so make the cross-link choice
    // explicit when a Windows host is producing a Linux executable.
    if (sys.OS == sys.Os.Windows &&
        WhitelangTarget.get_target_os() == sys.Os.Linux) {
        clang_args.append("-fuse-ld=lld");
    }

    if (cfg.sysroot.length() > 0) {
        clang_args.append("--sysroot=" + cfg.sysroot);
    }
    if (cfg.backend != "machine") {
        clang_args.append("-Wno-override-module");
        clang_args.append(cfg.opt_level);
        if (cfg.opt_level == "-Oz") {
            clang_args.append("-mllvm");
            clang_args.append("-inline-threshold=0");
            clang_args.append("-fno-vectorize");
            clang_args.append("-fno-slp-vectorize");
            clang_args.append("-fno-unroll-loops");
        }
    }

    if (collect_sections && cfg.backend != "machine") {
        clang_args.append("-ffunction-sections");
        clang_args.append("-fdata-sections");
    }

    if (cfg.backend == "machine") {
        clang_args.append(machine_file);
    }
    else { clang_args.append(ll_file); }

    for (let extra_idx: Int = 0; extra_idx < cfg.extra_files.length(); extra_idx++) {
        clang_args.append(cfg.extra_files[extra_idx]);
    }

    if (cfg.is_asm_only) {
        clang_args.append("-S");
        clang_args.append("-o");
        clang_args.append(cfg.output_file);
    }
    else if (cfg.is_compile_only) {
        clang_args.append("-c");
        if (cfg.is_emit_llvm) { clang_args.append("-emit-llvm"); }
        clang_args.append("-o");
        clang_args.append(cfg.output_file);
    }
    else {
        if collect_sections {
            clang_args.append("-Xlinker");
            if using_mingw_linker { clang_args.append("--gc-sections"); }
            else if (WhitelangTarget.get_target_os() == sys.Os.Windows) { clang_args.append("/opt:ref"); }
            else if (WhitelangTarget.get_target_os() == sys.Os.MacOS) {
                clang_args.append("-dead_strip");
            }
            else { clang_args.append("--gc-sections"); }

            if (size_opt && using_mingw_linker) {
                clang_args.append("-Xlinker");
                clang_args.append("--icf=all");
            } else if (size_opt && WhitelangTarget.get_target_os() == sys.Os.Windows) {
                clang_args.append("-Xlinker");
                clang_args.append("/opt:icf");
            }
        }

        if (cfg.is_shared) {
            if (WhitelangTarget.get_target_os() == sys.Os.MacOS) {
                clang_args.append("-dynamiclib");
            } else {
                clang_args.append("-shared");
            }
            if (WhitelangTarget.get_target_os() == sys.Os.Windows && using_portable_clang) {
                clang_args.append("-Xlinker");
                if using_mingw_linker {
                    clang_args.append("--out-implib=" + import_lib);
                }
                else if (WhitelangTarget.get_target_abi() == sys.Abi.Msvc) { clang_args.append("/implib:" + import_lib); }
                else { clang_args.append("--out-implib=" + import_lib); }
            }
            if (WhitelangTarget.get_target_os() != sys.Os.Windows) {
                clang_args.append("-fPIC");
            }
        }

        if (WhitelangTarget.get_target_os() == sys.Os.Windows) {
            // White's startup owns argument conversion and process exit, GUI output keeps that entry.
            clang_args.append("-nostdlib");
            clang_args.append("-Xlinker");
            if (using_mingw_linker && cfg.is_shared) {
                clang_args.append("--entry=DllMainCRTStartup");
            } else if (using_mingw_linker) {
                clang_args.append("--entry=mainCRTStartup");
                clang_args.append("-Xlinker");
                if (cfg.windows_gui) { clang_args.append("--subsystem=windows"); }
                else { clang_args.append("--subsystem=console"); }
            } else if (cfg.is_shared) {
                clang_args.append("/entry:DllMainCRTStartup");
            } else {
                clang_args.append("/entry:mainCRTStartup");
                clang_args.append("-Xlinker");
                if (cfg.windows_gui) { clang_args.append("/subsystem:windows"); }
                else { clang_args.append("/subsystem:console"); }
            }
            clang_args.append("-lkernel32");
            clang_args.append("-lshell32");
        }

        let lib_idx: Int = 0;
        for (let path_idx: Int = 0; path_idx < cfg.library_paths.length(); path_idx++) {
            clang_args.append("-L");
            clang_args.append(cfg.library_paths[path_idx]);
        }

        while (lib_idx < compiler.extra_libs.length()) {
            clang_args.append("-l" + compiler.extra_libs[lib_idx]);
            lib_idx += 1;
        }

        for (let flag_idx: Int = 0; flag_idx < cfg.extra_ldflags.length(); flag_idx++) {
            clang_args.append(cfg.extra_ldflags[flag_idx]);
        }

        clang_args.append("-o");
        clang_args.append(cfg.output_file);

        if (WhitelangTarget.get_target_os() != sys.Os.Windows) {
            clang_args.append("-lm");
            clang_args.append("-lc");
        }
    }

    if (cfg.verbose) {
        print("Program: " + clang_cmd);
        for (let arg_idx: Int = 0; arg_idx < clang_args.length(); arg_idx++) {
            print("  argv[" + arg_idx + "]: " + clang_args[arg_idx]);
        }
    }

    let ret: Int = process.run(clang_cmd, clang_args)?;
    catch(err) {
        print("Build Failed: Could not start Clang (error " + Int(err) + ")");
        return 1;
    }

    if (ret == 0 && import_lib.length() > 0 && !using_portable_clang && !WhitelangUtils.file_exists(import_lib)) {
        clang_args.append("-Xlinker");
        if (WhitelangTarget.get_target_abi() == sys.Abi.Msvc) {
            clang_args.append("/implib:" + import_lib);
        }
        else { clang_args.append("--out-implib=" + import_lib); }

        ret = process.run(clang_cmd, clang_args)?;
        catch(err) {
            print("Build Failed: Could not restart Clang to create import library (error " + Int(err) + ")");
            return 1;
        }
    }

    if (cfg.backend != "machine" && !cfg.keep_temps && cfg.output_file != ll_file) {
        if (cfg.verbose) { print("Cleaning up: " + ll_file); }

        file.remove(ll_file)?;
        catch(err) {
            if (cfg.verbose) {
                print("Warning: Could not remove temporary file " + ll_file + ".");
            }
        }

        WhitelangExceptions.CLEAN_TMP_LL = "";
    }

    if (cfg.backend == "machine" && !cfg.keep_temps && cfg.output_file != machine_file && WhitelangUtils.file_exists(machine_file)) {
        if (cfg.verbose) {
            print("Cleaning up: " + machine_file);
        }

        file.remove(machine_file)?;
        catch(err) {
            if (cfg.verbose) {
                print("Warning: Could not remove temporary file " + machine_file + ".");
            }
        }
    }

    if (ret != 0) {
        print("Build Failed (Clang exit code: " + ret + ")");
        return ret;
    }

    if (import_lib.length() > 0 && !WhitelangUtils.file_exists(import_lib)) {
        print("Build Failed: Clang did not create import library " + import_lib + ".");
        return 1;
    }

    print("Build success: " + cfg.output_file);
    return 0;
}
