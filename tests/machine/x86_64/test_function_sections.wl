// tests/machine/x86_64/test_function_sections.wl
import "file"
import * from "../../../src/compiler/wir/model.wl"
import * from "../../../src/compiler/wir/builder.wl"
import verify_wir from "../../../src/compiler/wir/verify.wl"
import * from "../../../src/compiler/machine/x86_64/model.wl"
import x86_lower_module from "../../../src/compiler/machine/x86_64/module.wl"
import coff_object from "../../../src/compiler/machine/x86_64/coff.wl"
import read_coff, coff_name_matches, coff_u32 from "../../../src/linker/coff/reader.wl"
import CoffObject from "../../../src/linker/coff/model.wl"
import write_pe from "../../../src/linker/pe/writer.wl"
import * from "../../../src/linker/pe/model.wl"


func fixture() -> WirModule {
    let program = new_wir_module("x86_64-pc-windows-msvc", 64);
    let i32 = wir_signed_int_type(ref program, 32);
    let first = wir_add_function(ref program, "local_leaf", [], i32, false, WirLinkage.Internal, WirABI.White);
    let entry = wir_add_block(ref program, first, "entry", []);

    wir_return(ref program, entry, wir_const_int(ref program, i32, UInt128(40U)), no_wir_location());

    let second = wir_add_function(ref program, "address_leaf", [], i32, false, WirLinkage.Internal, WirABI.White);
    entry = wir_add_block(ref program, second, "entry", []);
    wir_return(ref program, entry, wir_const_int(ref program, i32, UInt128(2U)), no_wir_location());
    let signature = program.arena.functions[wir_id_index(UInt32(second))].type_id;
    let pointer = wir_const_address(ref program, signature, wir_function_value(ref program, second), 0L);
    let callback = wir_add_global(ref program, "callback", signature, pointer, WirLinkage.Internal, true);

    // exported WIR functions are emitted even without a call, PE exports remain an explicit root list.
    let unused = wir_add_function(ref program, "unused", [wir_param("value", i32)], i32, false, WirLinkage.Exported, WirABI.White);
    entry = wir_add_block(ref program, unused, "entry", []);
    let byte = wir_unsigned_int_type(ref program, 8);
    let array = wir_array_type(ref program, byte, UIntSize(8192));

    wir_stack_alloc(ref program, entry, array, "storage", no_wir_location());
    let value = program.arena.functions[wir_id_index(UInt32(unused))].parameters[0];
    let one = wir_const_int(ref program, i32, UInt128(1U));

    for (let i = 0; i < 3000; i++) {
        value = wir_binary(ref program, entry, WirOpcode.Add, i32, value, one, "", no_wir_location());
    }

    wir_return(ref program, entry, value, no_wir_location());

    let relay = wir_add_function(ref program, "relay", [], i32, false, WirLinkage.Exported, WirABI.White);
    entry = wir_add_block(ref program, relay, "entry", []);
    let a = wir_call(ref program, entry, wir_function_value(ref program, first), [], "a", no_wir_location());
    let address = wir_load(ref program, entry, wir_global_value(ref program, callback), "callback", no_wir_location());
    let b = wir_call_typed(ref program, entry, address, signature, [], "b", no_wir_location());
    let sum = wir_binary(ref program, entry, WirOpcode.Add, i32, a, b, "sum", no_wir_location());

    wir_return(ref program, entry, sum, no_wir_location());

    let main_id = wir_add_function(ref program, "main", [], i32, false, WirLinkage.Exported, WirABI.White);
    entry = wir_add_block(ref program, main_id, "entry", []);
    let result = wir_call(ref program, entry, wir_function_value(ref program, relay), [], "result", no_wir_location());
    wir_return(ref program, entry, result, no_wir_location());

    return program;
}

func save(path: String, bytes: Vector(Byte)) -> Bool {
    let output = file.create(path)?;
    catch(err) { return false; }

    output.write_bytes(bytes)?;
    catch(err) { output.close(); return false; }

    output.close();

    return true;
}

func main(argc: Int, ptr argv: String) -> Int {
    let program = fixture();
    let errors = verify_wir(program);
    if (errors.length() != 0) { print(errors[0]); return 1; }

    let lowered = x86_lower_module(ref program, false, true, true);
    if (lowered.errors.length() != 0) { print(lowered.errors[0]); return 1; }

    let encoded = coff_object(X86Object(sections=lowered.sections, symbols=lowered.symbols, relocations=lowered.relocations))?;
    catch(err) { print("FAIL: function COFF output"); return 1; }

    let parsed = read_coff(encoded);
    if (parsed.object is null) { print(parsed.message); return 1; }

    let object: CoffObject = parsed.object;
    let roots = 0;

    let children = 0;
    let dead = -1;
    let direct = 0;
    let global_address = 0;

    for (let s = 0; s < object.sections.length(); s++) {
        let section = object.sections[s];
        if (section.selection == 1U) {
            roots++;
            if (section.leader < 0 || object.symbols[section.leader].value != 0U) { return 1; }
            if (coff_name_matches(object, object.symbols[section.leader].name, "unused")) { dead = s; }
        } else if (section.selection == 5U) {
            children++;
            if (section.parent < 0 || object.sections[section.parent].selection != 1U) { return 1; }
        }

        for (let r = 0; r < section.relocs.length(); r++) {
            let relocation = section.relocs[r];
            let name = object.symbols[relocation.symbol].name;
            if (relocation.kind == 4U && (coff_name_matches(object, name, "local_leaf") || coff_name_matches(object, name, "relay"))) { direct++; }
            if (relocation.kind == 1U && coff_name_matches(object, name, "address_leaf")) { global_address++; }
        }
    }

    if (roots != 5 || children != 6 || dead < 0 || direct != 2 || global_address != 1) {
        print("FAIL: function sections, direct calls or address-taken dependency");
        return 1;
    }

    let kept = write_pe([object], PeOptions(entry="main"));
    let collected = write_pe([object], PeOptions(entry="main", gc_sections=true));
    let library = write_pe([object], PeOptions(entry="", is_dll=true, image_name="functions.dll", exports=[PeExport(name="Answer", symbol="relay")], gc_sections=true));
    if (kept.image is null || collected.image is null || library.image is null) {
        print("FAIL: function contribution linking");
        for (let a = 0; a < kept.errors.length(); a++) { print(kept.errors[a].message); }
        for (let b = 0; b < collected.errors.length(); b++) { print(collected.errors[b].message); }
        for (let c = 0; c < library.errors.length(); c++) { print(library.errors[c].message); }

        return 1;
    }

    let full: PeImage = kept.image;
    let small: PeImage = collected.image;
    let dll: PeImage = library.image;
    if (full.bytes.length() - small.bytes.length() < 4096 || full.layout.placements[0][dead].section <= 0 ||
        small.layout.placements[0][dead].section != 0 || dll.layout.placements[0][dead].section != 0 ||
        coff_u32(full.bytes, 228) != 36U || coff_u32(small.bytes, 228) != 24U || coff_u32(dll.bytes, 228) != 12U) {
        print("FAIL: dead function or its unwind records survived collection");
        return 1;
    }

    for (let child = 0; child < object.sections.length(); child++) {
        if (object.sections[child].parent == dead && small.layout.placements[0][child].section != 0) { return 1; }
        if (object.sections[child].discarded || object.sections[child].collected) { return 1; }
    }

    if (argc == 5) {
        if (!save(argv[1], encoded) || !save(argv[2], small.bytes) || !save(argv[3], full.bytes) || !save(argv[4], dll.bytes)) { return 1; }
    }

    print("PASS: machine function contributions and associative unwind");

    return 0;
}
