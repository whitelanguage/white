// src/compiler/machine/x86_64/module.wl
import * from "model.wl"
import * from "../../wir/model.wl"
import * from "encoder.wl"
import * from "allocator.wl"
import * from "memory.wl"
import * from "abi.wl"
import * from "sse.wl"
import * from "abi/sysv.wl"
import x86_address_symbol, x86_emit_globals from "data.wl"
import WirReachability, wir_reachable_symbols from "../../wir/deadcode.wl"
import * from "lowering.wl"
import x86_emit_unwind from "unwind.wl"
import x86_function_section, x86_function_unwind from "coff_functions.wl"
import * from "types.wl"
import * from "values.wl"
import machine_lower_remainders from "../remainder.wl"
import wir_lower_wide_conversions from "../../wir/numeric.wl"
import machine_layout_valid from "../layout.wl"


func x86_module_error(message: String) -> X86ModuleResult {
    return X86ModuleResult(bytes=[], errors=[message], relocations=[], symbols=[], sections=[]);
}

func x86_export_directive(bytes: Vector(Byte), name: String, data: Bool) -> Void {
    let text = " -export:\"" + name + "\"";
    if data { text += ",DATA"; }
    for (let i = 0; i < text.length(); i++) { bytes.append(text[i]); }
}

func x86_patch_calls(ref program: WirModule, ref output: X86CodeBuffer, codes: Vector(X86FunctionCode)) -> Bool {
    let offsets: Vector(Int) = [];
    let i: Int = 0;
    for (; i < program.arena.functions.length(); i++) {
        offsets.append(-1);
    }

    for (i = 0; i < codes.length(); i++) {
        offsets[wir_id_index(UInt32(codes[i].function))] = codes[i].offset;
    }

    for (let code_index: Int = 0; code_index < codes.length(); code_index++) {
        let code: X86FunctionCode = codes[code_index];
        for (let call_index: Int = 0; call_index < code.calls.length(); call_index++) {
            let call: X86CallFixup = code.calls[call_index];
            let target_index: Int = wir_id_index(UInt32(call.target));
            if (target_index < 0 || target_index >= program.arena.functions.length()) { return false; }
            if (program.arena.functions[target_index].linkage == WirLinkage.External) {
                continue;
            }

            let target_offset: Int = offsets[target_index];
            if (target_offset < 0) { return false; }

            let patch_position: Long = Long(code.offset) + Long(call.offset);
            if (patch_position < 0L || patch_position > Long(output.bytes.length()) - 4L) { return false; }

            let patch_offset: Int = Int(patch_position);
            let displacement: Long = Long(target_offset) - (patch_position + 4L);
            if (displacement < -2147483648L || displacement > 2147483647L) { return false; }

            if (!x86_patch_i32(ref output, patch_offset, Int(displacement))) { return false; }
        }
    }

    return true;
}

func x86_lower_module(ref program: WirModule, verbose: Bool = false, native_link: Bool = false, split_functions: Bool = false) -> X86ModuleResult {
// required legalization runs here before functions share the final type layouts
    let is_windows: Bool = program.target == "x86_64-pc-windows-msvc";
    let is_linux: Bool = program.target == "x86_64-unknown-linux-gnu";
    let sectioned = is_windows && native_link && split_functions;
    if ((!is_windows && !is_linux) || !machine_layout_valid(program)) {
        return x86_module_error("the x86_64 machine backend does not support this target");
    }

    x86_set_sysv_abi(is_linux);
    let rem_error = machine_lower_remainders(ref program);
    if (rem_error.length() != 0) { return x86_module_error(rem_error); }

    let numeric_error = wir_lower_wide_conversions(ref program);
    if (numeric_error.length() != 0) { return x86_module_error(numeric_error); }

    let codes: Vector(X86FunctionCode) = [];
    let unwind: Vector(X86UnwindRecord) = [];
    let layouts: Vector(WirTypeLayout) = x86_type_layouts(ref program);
    let relocations: Vector(X86Relocation) = [];
    let symbols: Vector(X86Symbol) = [];
    let symbol_names: Dict(String, Bool) = Dict();
    let object = X86Object(sections=[], symbols=symbols, relocations=relocations);
    let output: X86CodeBuffer = x86_new_code_buffer();
    let reachable: WirReachability = wir_reachable_symbols(program);

    if sectioned {
        let count = 0;
        for (let n = 0; n < program.arena.functions.length(); n++) {
            let function = program.arena.functions[n];
            if (reachable.functions[n] && (function.linkage != WirLinkage.External || x86_is_memop(function.name))) { count++; }
        }

        // one code and up to two unwind sections per function, leave room for readonly and writable data.
        // a size optimization must not make a large program exceed ordinary COFF's section limit.
        if (count > 10921) {
            sectioned = false;
            if verbose { print("Keeping packed text within the ordinary COFF section limit"); }
        }
    }

    let retain_function: WirFuncID = x86_find_function(ref program, "__wl_retain");
    let release_function: WirFuncID = x86_find_function(ref program, "__wl_release");
    // checks share two runtime targets, resolve them once rather than searching
    // every function name again for each checked load and index operation.
    let null_function: WirFuncID = x86_find_function(ref program, "__wl_fail_null");
    let bounds_function: WirFuncID = x86_find_function(ref program, "__wl_fail_bounds");

    if verbose {
        print("Emitting x86-64 functions");
    }

    let function_index: Int = 0;
    for (; function_index < program.arena.functions.length(); function_index++) {
        let function: WirFunction = program.arena.functions[function_index];
        if (reachable.functions[function_index] && function.linkage != WirLinkage.External) {
            let function_id: WirFuncID = WirFuncID(UInt32(function_index + 1));
            let lowered: X86LoweringResult = x86_lower_function_with_layouts(ref program, function_id, layouts, retain_function, release_function, null_function, bounds_function);
            if (lowered.errors.length() != 0) {
                return x86_module_error(lowered.errors[0]);
            }

            let offset: Int = output.bytes.length();

            let i: Int = 0;
            for (; i < lowered.bytes.length(); i++) {
                output.bytes.append(lowered.bytes[i]);
            }

            codes.append(X86FunctionCode(function=function_id, offset=offset, bytes=lowered.bytes, calls=lowered.calls));
            let section = ".text";
            let symbol_offset = UInt32(offset);
            if sectioned {
                section = x86_function_section(function_index);
                symbol_offset = 0U;
                // packed text had no padding between functions, size builds keep that density.
                object.sections.append(X86CodeSection(name=section, bytes=lowered.bytes, alignment=1, executable=true, writable=false, comdat=1U));
            }

            if (is_windows && !sectioned && lowered.unwind.length() != 0) {
                unwind.append(X86UnwindRecord(begin=offset, end=output.bytes.length(), bytes=lowered.unwind));
            }

            symbols.append(X86Symbol(name=function.name, section=section, offset=symbol_offset, external=function.linkage == WirLinkage.Exported));
            symbol_names.put(function.name, true);
            if (sectioned && !x86_function_unwind(ref object, function_index, function.name, lowered.bytes.length(), lowered.unwind)) {
                return x86_module_error("cannot emit function unwind tables");
            }

            for (i = 0; i < lowered.relocations.length(); i++) {
                let relocation: X86Relocation = lowered.relocations[i];
                if sectioned {
                    relocation.section = section;
                } else {
                    relocation.offset += UInt32(offset);
                }

                relocations.append(relocation);
            }
        }
    }

    for (let code_index = 0; code_index < codes.length(); code_index++) {
        let code: X86FunctionCode = codes[code_index];
        for (let call_index = 0; call_index < code.calls.length(); call_index++) {
            let call: X86CallFixup = code.calls[call_index];
            let target_index: Int = wir_id_index(UInt32(call.target));
            if (target_index < 0 || target_index >= program.arena.functions.length()) {
                return x86_module_error("the x86_64 lowering could not resolve a call target");
            }

            let target: WirFunction = program.arena.functions[target_index];
            if (is_linux || sectioned || target.linkage == WirLinkage.External) {
                let kind = X86RelocationKind.Rel32;
                if is_linux { kind = X86RelocationKind.Call32; }

                let section = ".text";
                let at = code.offset + call.offset;

                if sectioned {
                    section = x86_function_section(wir_id_index(UInt32(code.function)));
                    at = call.offset;
                }

                relocations.append(X86Relocation(section=section, offset=UInt32(at), kind=kind, symbol=target.name, addend=0L));
            }
        }
    }

    for (function_index = 0; function_index < program.arena.functions.length(); function_index++) {
        let function: WirFunction = program.arena.functions[function_index];
        if (reachable.functions[function_index] && function.linkage == WirLinkage.External) {
            if (!symbol_names.contains_key(function.name)) {
                if (x86_is_memop(function.name)) {
                    let offset: Int = output.bytes.length();
                    if (!x86_emit_memop(ref output, function.name)) {
                        return x86_module_error("cannot emit machine memory support");
                    }
                    let section = ".text";
                    let at = UInt32(offset);
                    if sectioned {
                        section = x86_function_section(function_index);
                        at = 0U;
                        let bytes: Vector(Byte) = [];
                        for (let b = offset; b < output.bytes.length(); b++) { bytes.append(output.bytes[b]); }
                        object.sections.append(X86CodeSection(name=section, bytes=bytes, alignment=1, executable=true, writable=false, comdat=1U));
                    }
                    symbols.append(X86Symbol(name=function.name, section=section, offset=at, external=true));
                } else {
                    symbols.append(X86Symbol(name=function.name, section="", offset=0U, external=true));
                }

                symbol_names.put(function.name, true);
            }
        }
    }

    if (!is_linux && !x86_patch_calls(ref program, ref output, codes)) {
        return x86_module_error("the x86_64 lowering could not resolve a direct call target");
    }
    if (!sectioned) {
        object.sections.append(X86CodeSection(name=".text", bytes=output.bytes, alignment=16, executable=true, writable=false));
    }
    if (is_windows && !sectioned && !x86_emit_unwind(ref object, unwind)) {
        return x86_module_error("cannot emit Windows unwind tables");
    }
    if verbose {
        print("Emitting global data");
    }

    let data_error: String = x86_emit_globals(ref program, layouts, reachable.globals, ref object);
    if (data_error.length() != 0) {
        return x86_module_error(data_error);
    }

    if (!x86_is_sysv_abi() && !native_link) {
        // MSVC needs explicit exports, relying on MinGW auto-export loses the DLL API
        let directives: Vector(Byte) = [];
        for (let i = 0; i < program.arena.functions.length(); i++) {
            let function = program.arena.functions[i];
            if (reachable.functions[i] && function.export_symbol && function.blocks.length() != 0) {
                x86_export_directive(directives, function.name, false);
            }
        }

        for (let j = 0; j < program.arena.globals.length(); j++) {
            let global = program.arena.globals[j];
            if (reachable.globals[j] && global.export_symbol && global.linkage != WirLinkage.External) {
                x86_export_directive(directives, global.name, true);
            }
        }

        if (directives.length() != 0) {
            object.sections.append(X86CodeSection(name=".drectve", bytes=directives, alignment=1, executable=false, writable=false));
        }
    }

    return X86ModuleResult(bytes=output.bytes, errors=[], relocations=object.relocations, symbols=object.symbols, sections=object.sections);
}
