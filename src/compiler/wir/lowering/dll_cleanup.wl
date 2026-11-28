// src/compiler/wir/lowering/dll_cleanup.wl
import * from "../model.wl"
import * from "../builder.wl"
import * from "types.wl"
import * from "state.wl"
import wir_emit_ownership_value from "ownership.wl"
import * from "../../context.wl"


func wir_emit_dll_cleanup(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule) -> Void {
// emit the WIR DLL unload cleanup function
    if (types.dll_globals.length() == 0) { return; }

    let flag = wir_add_global(ref program, "$dll.closed", program.bool_type, wir_const_bool(ref program, false), WirLinkage.Private, false);
    let function_id = wir_add_function(ref program, "$dll.cleanup", [], program.void_type, false, WirLinkage.Private, WirABI.White);
    let entry = wir_add_block(ref program, function_id, "entry", []);
    let cleanup = wir_add_block(ref program, function_id, "cleanup", []);
    let done = wir_add_block(ref program, function_id, "done", []);
    let closed = wir_load(ref program, entry, wir_global_value(ref program, flag), "closed", no_wir_location());

    wir_append(ref program, entry, WirOpcode.Branch, program.void_type, [closed], [wir_edge(done, []), wir_edge(cleanup, [])], no_wir_location());
    wir_store(ref program, cleanup, wir_const_bool(ref program, true), wir_global_value(ref program, flag), no_wir_location());
    let state = WirFunctionLowering(function=function_id, return_type=TYPE_VOID, entry=entry, block=cleanup,
        bindings=[], binding_indices=null, indexed_bindings=0, loops=[], error_targets=[], owned_values=[],
        errors=types.errors, terminated=false, next_block=0, reference_checked=true);

    for (let i = types.dll_globals.length() - 1; i >= 0; i--) {
        let global = types.dll_globals[i];
        let slot = wir_global_value(ref program, global.global);
        let value = wir_load(ref program, state.block, slot, "", no_wir_location());
        let initial = wir_load(ref program, state.block, wir_global_value(ref program, global.initial), "", no_wir_location());

        // reset the global before dropping its old value in case a destructor reads it.
        wir_store(ref program, state.block, initial, slot, no_wir_location());
        wir_emit_ownership_value(ref state, ref types, ref source, ref program, value, global.source_type, false);
    }

    wir_append(ref program, state.block, WirOpcode.Jump, program.void_type, [], [wir_edge(done, [])], no_wir_location());
    wir_return(ref program, done, NO_WIR_VALUE, no_wir_location());
}
