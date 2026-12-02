// src/compiler/machine/aarch64/module.wl
import * from "model.wl"
import * from "../../wir/model.wl"
import * from "encoder.wl"
import * from "allocator.wl"
import * from "memory.wl"
import * from "abi.wl"
import * from "fp.wl"
import WirReachability, wir_reachable_symbols from "../../wir/deadcode.wl"
import wir_type_layouts from "../../wir/layout.wl"
import MachineSection, MachineSymbol from "../object.wl"
import MachineDataResult, MachineDataRelocation, machine_emit_globals from "../data.wl"
import * from "lowering.wl"
import machine_lower_remainders from "../remainder.wl"
import wir_lower_wide_conversions from "../../wir/numeric.wl"
import machine_layout_valid from "../layout.wl"


func a64_module_error(message: String) -> A64ModuleResult {
    return A64ModuleResult(errors=[message], sections=[], symbols=[], relocations=[]);
}

func a64_lower_module(ref program: WirModule) -> A64ModuleResult {
// legalization finishes the type table before functions share its layouts
    if (program.target != "aarch64-unknown-linux-gnu" || !machine_layout_valid(program)) {
        return a64_module_error("the AArch64 machine backend does not support this target");
    }

    let rem_error = machine_lower_remainders(ref program);
    if (rem_error.length() != 0) { return a64_module_error(rem_error); }

    let numeric_error = wir_lower_wide_conversions(ref program);
    if (numeric_error.length() != 0) { return a64_module_error(numeric_error); }

    let layouts: Vector(WirTypeLayout) = wir_type_layouts(program);

    let text: Vector(Byte) = [];
    let symbols: Vector(A64Symbol) = [];
    let relocations: Vector(A64Relocation) = [];
    let memops: Vector(String) = [];
    let reachable: WirReachability = wir_reachable_symbols(program);
    let i: Int = 0;
    while (i < program.arena.functions.length()) {
        let function: WirFunction = program.arena.functions[i];
        if (reachable.functions[i] && function.blocks.length() != 0) {
            let offset: Int = text.length();
            let lowered: A64LoweringResult = a64_lower_function_with_layouts(ref program, WirFuncID(UInt32(i + 1)), layouts);
            if (lowered.errors.length() != 0) {
                return a64_module_error("in function '" + function.name + "': " + lowered.errors[0]);
            }

            for (let byte_index: Int = 0; byte_index < lowered.bytes.length(); byte_index++) {
                text.append(lowered.bytes[byte_index]);
            }
            for (let relocation_index: Int = 0; relocation_index < lowered.relocations.length(); relocation_index++) {
                let relocation: A64Relocation = lowered.relocations[relocation_index];
                relocation.offset += UInt32(offset);
                relocations.append(relocation);
            }
            symbols.append(A64Symbol(name=function.name, section=".text", offset=UInt32(offset), external=function.linkage == WirLinkage.Exported, hidden=function.linkage != WirLinkage.Exported));
        } else if (reachable.functions[i] && function.linkage == WirLinkage.External) {
            if (a64_is_memop(function.name)) {
                memops.append(function.name);
            } else {
                symbols.append(A64Symbol(name=function.name, section="", offset=0U, external=true, hidden=false));
            }
        }

        i++;
    }

    if (memops.length() != 0) {
        // ordinary definitions take precedence even if their declarations appear first.
        let output: A64CodeBuffer = A64CodeBuffer(bytes=text, relocations=[]);
        for (let m = 0; m < memops.length(); m++) {
            let name: String = memops[m];
            let exists: Bool = false;
            for (let s = 0; s < symbols.length(); s++) {
                if (symbols[s].name == name) {
                    exists = true;
                    break;
                }
            }

            if exists { continue; }

            let offset: Int = output.bytes.length();
            if (!a64_emit_memop(ref output, name)) {
                return a64_module_error("cannot emit machine memory support");
            }

            symbols.append(A64Symbol(name=name, section=".text", offset=UInt32(offset), external=true, hidden=false));
        }
    }

    let data: MachineDataResult = machine_emit_globals(ref program, layouts, ".data.rel.ro", true, reachable.globals);
    if (data.message.length() != 0) { return a64_module_error(data.message); }

    for (i = 0; i < data.symbols.length(); i++) {
        let symbol: MachineSymbol = data.symbols[i];
        symbols.append(A64Symbol(name=symbol.name, section=symbol.section, offset=symbol.offset, external=symbol.external, hidden=symbol.hidden));
    }

    for (i = 0; i < data.relocations.length(); i++) {
        let relocation: MachineDataRelocation = data.relocations[i];
        relocations.append(A64Relocation(section=relocation.section, offset=relocation.offset, kind=A64RelocationKind.Abs64, symbol=relocation.symbol, addend=relocation.addend));
    }

    let sections: Vector(A64Section) = [A64Section(name=".text", bytes=text, alignment=4, executable=true, writable=false)];
    for (i = 0; i < data.sections.length(); i++) {
        let section: MachineSection = data.sections[i];
        sections.append(A64Section(name=section.name, bytes=section.bytes, alignment=section.alignment, executable=section.executable, writable=section.writable));
    }

    return A64ModuleResult(
        errors=[],
        sections=sections,
        symbols=symbols,
        relocations=relocations
    );
}
