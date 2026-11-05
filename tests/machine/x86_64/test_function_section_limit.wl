// tests/machine/x86_64/test_function_section_limit.wl
import * from "../../../src/compiler/wir/model.wl"
import * from "../../../src/compiler/wir/builder.wl"
import x86_lower_module from "../../../src/compiler/machine/x86_64/module.wl"
import X86Object from "../../../src/compiler/machine/x86_64/model.wl"
import coff_object from "../../../src/compiler/machine/x86_64/coff.wl"
import read_coff from "../../../src/linker/coff/reader.wl"


func main() -> Int {
    let program = new_wir_module("x86_64-pc-windows-msvc", 64);
    let i32 = wir_signed_int_type(ref program, 32);
    let zero = wir_const_int(ref program, i32, UInt128(0U));

    // The budget reserves code and both unwind contributions, even for leaf functions.
    // Exceeding it must keep a valid packed object, rather than fail during COFF encoding.
    for (let i = 0; i < 10922; i++) {
        let function = wir_add_function(ref program, "leaf" + i, [], i32, false, WirLinkage.Exported, WirABI.White);
        let entry = wir_add_block(ref program, function, "entry", []);
        wir_return(ref program, entry, zero, no_wir_location());
    }

    let lowered = x86_lower_module(ref program, false, true, true);
    if (lowered.errors.length() != 0) { print(lowered.errors[0]); return 1; }
    if (lowered.sections.length() != 1 || lowered.sections[0].name != ".text" ||
        lowered.sections[0].comdat != 0U || lowered.symbols.length() != 10922) {
        print("FAIL: function section budget did not preserve packed text");
        return 1;
    }

    let encoded = coff_object(X86Object(sections=lowered.sections, symbols=lowered.symbols, relocations=lowered.relocations))?;
    catch(err) { print("FAIL: packed function budget COFF output"); return 1; }

    let parsed = read_coff(encoded);
    if (parsed.object is null) { print(parsed.message); return 1; }
    if (parsed.object.sections.length() != 1) { return 1; }

    print("PASS: function section budget preserves ordinary COFF");
    return 0;
}
