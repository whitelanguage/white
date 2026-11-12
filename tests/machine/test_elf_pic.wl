// tests/machine/test_elf_pic.wl
import "file"
import * from "../../src/compiler/wir/model.wl"
import * from "../../src/compiler/wir/builder.wl"
import verify_wir from "../../src/compiler/wir/verify.wl"
import optimize_wir from "../../src/compiler/wir/optimize.wl"
import machine_value_uses_got from "../../src/compiler/machine/data.wl"
import * from "../../src/compiler/machine/x86_64/model.wl"
import * from "../../src/compiler/machine/x86_64/encoder.wl"
import x86_lower_module from "../../src/compiler/machine/x86_64/module.wl"
import elf_object, x86_elf_relocations from "../../src/compiler/machine/x86_64/elf.wl"
import A64Object, A64RelocationKind from "../../src/compiler/machine/aarch64/model.wl"
import a64_lower_module from "../../src/compiler/machine/aarch64/module.wl"
import a64_elf_object from "../../src/compiler/machine/aarch64/elf.wl"


func pic_return(ref program: WirModule, name: String, value: WirValueID) -> Void {
    let function = wir_add_function(ref program, name, [], wir_value_type(ref program, value), false, WirLinkage.Exported, WirABI.C);
    let entry = wir_add_block(ref program, function, "entry", []);
    wir_return(ref program, entry, value, no_wir_location());
}

func pic_fixture(target: String) -> WirModule {
    let program = new_wir_module(target, 64);
    program.is_shared = true;
    let int = wir_signed_int_type(ref program, 32);
    let public = wir_add_global(ref program, "pic_state", int, wir_const_int(ref program, int, UInt128(1U)), WirLinkage.Exported, false);
    let private = wir_add_global(ref program, "pic_private", int, wir_const_int(ref program, int, UInt128(42U)), WirLinkage.Internal, false);
    let imported = wir_add_global(ref program, "pic_import", int, NO_WIR_VALUE, WirLinkage.External, false);
    let public_addr = wir_global_value(ref program, public);
    let private_addr = wir_global_value(ref program, private);
    let import_addr = wir_global_value(ref program, imported);

    let function = wir_add_function(ref program, "pic_function", [], int, false, WirLinkage.Exported, WirABI.C);
    let entry = wir_add_block(ref program, function, "entry", []);
    wir_return(ref program, entry, wir_const_int(ref program, int, UInt128(1U)), no_wir_location());
    let fn = wir_function_value(ref program, function);
    let imported_fn = wir_add_function(ref program, "pic_external", [], int, false, WirLinkage.External, WirABI.C);
    let import_fn = wir_function_value(ref program, imported_fn);

    pic_return(ref program, "public_address", public_addr);
    pic_return(ref program, "private_address", private_addr);
    pic_return(ref program, "import_address", import_addr);
    pic_return(ref program, "function_address", fn);
    pic_return(ref program, "external_address", import_fn);
    pic_return(ref program, "positive_offset", wir_const_address(ref program, wir_value_type(ref program, public_addr), public_addr, 4L));
    pic_return(ref program, "negative_offset", wir_const_address(ref program, wir_value_type(ref program, public_addr), public_addr, -4L));
    wir_add_global(ref program, "saved_function", wir_value_type(ref program, fn), wir_const_address(ref program, wir_value_type(ref program, fn), fn, 0L), WirLinkage.Exported, true);

    let caller = wir_add_function(ref program, "call_function", [], int, false, WirLinkage.Exported, WirABI.C);
    let call_entry = wir_add_block(ref program, caller, "entry", []);
    wir_return(ref program, call_entry, wir_call(ref program, call_entry, fn, [], "result", no_wir_location()), no_wir_location());

    return program;
}

func main(argc: Int, ptr argv: String) -> Int {
    let target = "x86_64-unknown-linux-gnu";
    if (argc >= 3) { target = argv[2]; }
    if (target != "x86_64-unknown-linux-gnu" && target != "aarch64-unknown-linux-gnu") { return 1; }

    let program = pic_fixture(target);
    if (verify_wir(program).length() != 0) { return 2; }
    if (!machine_value_uses_got(ref program, program.arena.values[wir_id_index(UInt32(wir_global_value(ref program, WirGlobalID(1U))))]) ||
        machine_value_uses_got(ref program, program.arena.values[wir_id_index(UInt32(wir_global_value(ref program, WirGlobalID(2U))))])) { return 3; }
    if (argc == 4) { optimize_wir(ref program, argv[3]); }

    let bytes: Vector(Byte) = [];

    if (target == "x86_64-unknown-linux-gnu") {
        let code = x86_new_code_buffer();
        if (!x86_got_symbol(ref code, X86Register.R10, "pic_state", -4L) ||
            code.bytes[0] != Byte(76) || code.bytes[1] != Byte(139) ||
            code.relocations[0].kind != X86RelocationKind.Got32 || code.relocations[0].addend != 0L) { return 4; }
        let mapped = x86_elf_relocations(code.relocations, [X86Symbol("pic_state", ".data", 0U, true)])?;
        catch(err) { return 5; }
        if (mapped[0].kind != 9U || mapped[0].addend != -4L) { return 6; }
        let before = code.bytes.length();
        if (x86_got_symbol(ref code, X86Register.XMM0, "pic_state", 0L) ||
            x86_got_symbol(ref code, X86Register.RAX, "", 0L) ||
            x86_got_symbol(ref code, X86Register.RAX, "pic_state", 2147483648L) || code.bytes.length() != before) { return 7; }
        let lowered = x86_lower_module(ref program);
        if (lowered.errors.length() != 0) { print(lowered.errors[0]); return 8; }
        let got = 0;
        let direct = 0;
        for (let r = 0; r < lowered.relocations.length(); r++) {
            let relocation = lowered.relocations[r];
            if (relocation.kind == X86RelocationKind.Got32) { got++; }
            if (relocation.symbol == "pic_private" && relocation.kind == X86RelocationKind.Rel32) { direct++; }
            if (relocation.symbol == "pic_state" && relocation.kind != X86RelocationKind.Got32) { return 9; }
        }
        if (got != 6 || direct != 1) { return 10; }
        bytes = elf_object(X86Object(lowered.sections, lowered.symbols, lowered.relocations))?;
        catch(err) { return 11; }
    } else {
        let lowered = a64_lower_module(ref program);
        if (lowered.errors.length() != 0) { print(lowered.errors[0]); return 12; }
        let got = 0;
        let direct = 0;
        for (let r = 0; r < lowered.relocations.length(); r++) {
            let relocation = lowered.relocations[r];
            if (relocation.kind == A64RelocationKind.GotPage21) { got++; }
            if (relocation.symbol == "pic_private" && relocation.kind == A64RelocationKind.Page21) { direct++; }
        }
        if (got != 6 || direct != 1) { return 13; }
        bytes = a64_elf_object(A64Object(lowered.sections, lowered.symbols, lowered.relocations))?;
        catch(err) { return 14; }
    }

    if (argc >= 2) {
        let output = file.create(argv[1])?;
        catch(err) { return 15; }

        output.write_bytes(bytes)?;
        catch(err) { return 16; }

        output.close_checked()?;
        catch(err) { return 17; }
    }

    print("PASS: ELF visible symbol addresses");
    return 0;
}
