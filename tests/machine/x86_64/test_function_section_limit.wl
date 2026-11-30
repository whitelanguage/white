// tests/machine/x86_64/test_function_section_limit.wl
import * from "../../../src/compiler/wir/model.wl"
import * from "../../../src/compiler/wir/builder.wl"
import x86_lower_module from "../../../src/compiler/machine/x86_64/module.wl"
import X86Object from "../../../src/compiler/machine/x86_64/model.wl"
import coff_object from "../../../src/compiler/machine/x86_64/coff.wl"
import CoffObject from "../../../src/linker/coff/model.wl"
import read_coff, coff_u16, coff_name_matches from "../../../src/linker/coff/reader.wl"


func main() -> Int {
    let program = new_wir_module("x86_64-pc-windows-msvc", 64);
    let i32 = wir_signed_int_type(ref program, 32);
    let zero = wir_const_int(ref program, i32, UInt128(0U));

    // Leaf functions contribute no unwind sections, so the old three-section
    // estimate must neither pack them together nor force a bigobj header.
    let count = 10922;
    for (let i = 0; i < count; i++) {
        let function = wir_add_function(ref program, "leaf" + i, [], i32, false, WirLinkage.Exported, WirABI.White);
        let entry = wir_add_block(ref program, function, "entry", []);
        wir_return(ref program, entry, zero, no_wir_location());
    }

    let lowered = x86_lower_module(ref program, false, true, true);
    if (lowered.errors.length() != 0) { print(lowered.errors[0]); return 1; }
    if (lowered.sections.length() != count || lowered.symbols.length() != count) {
        print("FAIL: large function set did not preserve split text");
        return 1;
    }

    let encoded = coff_object(X86Object(sections=lowered.sections, symbols=lowered.symbols, relocations=lowered.relocations))?;
    catch(err) { print("FAIL: split function COFF output"); return 1; }

    if (coff_u16(encoded, 0) != 34404U || coff_u16(encoded, 2) != UInt32(count)) {
        print("FAIL: split leaf functions should fit ordinary COFF");
        return 1;
    }

    let parsed = read_coff(encoded);
    if (parsed.object is null) { print(parsed.message); return 1; }

    let object: CoffObject = parsed.object;
    if (object.sections.length() != count || object.symbol_size != 18) { return 1; }

    let tail = object.sections[count - 1];
    if (tail.selection != 1U || tail.leader < 0 || tail.data.size == 0) { return 1; }

    let leader = object.symbols[tail.leader];
    if (leader.section != count || !coff_name_matches(object, leader.name, "leaf" + (count - 1))) { return 1; }

    print("PASS: large split function set preserves ordinary COFF");
    return 0;
}
