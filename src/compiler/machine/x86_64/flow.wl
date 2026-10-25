// src/compiler/machine/x86_64/flow.wl
import * from "model.wl"
import * from "../allocator.wl"
import * from "../../wir/model.wl"
import * from "encoder.wl"
import * from "allocator.wl"
import * from "types.wl"


struct X86ValueFlags(base: Int, values: Vector(Bool))

struct X86BlockOffset(
    block: WirBlockID,
    offset: Int
)

struct X86BranchFixup(
    offset: Int,
    target: WirBlockID
)

func x86_mark_return_registers(ref program: WirModule, order: Vector(WirBlockID), ref uses: X86UseTable) -> Void {
    for (let block_index: Int = 0; block_index < order.length(); block_index++) {
        let block: WirBlock = program.arena.blocks[wir_id_index(UInt32(order[block_index]))];
        for (let instruction_index: Int = 0; instruction_index < block.instructions.length(); instruction_index++) {
            let instruction: WirInstruction = program.arena.instructions[wir_id_index(UInt32(block.instructions[instruction_index]))];
            if (instruction.opcode == WirOpcode.Return && instruction.operands.length() == 1) {
                let value_id: WirValueID = instruction.operands[0];
                let ptr value: WirValue = ref program.arena.values[wir_id_index(UInt32(value_id))];
                if (x86_scalar_size(ref program, value.type_id) != 0) {
                    let preferred: X86Register = X86Register.RAX;
                    if (x86_scalar_float(ref program, value.type_id)) { preferred = X86Register.XMM0; }
                    x86_prefer_register(ref uses, value_id, preferred);
                }
            }
        }
    }
}

func x86_mark_edge_registers(ref program: WirModule, order: Vector(WirBlockID), ref uses: X86UseTable) -> Void {
// only forward joins get an entry contract. A back edge or reordered block
    // keeps the old homes; no loop liveness iteration is needed for this pass.
    // indices are local to this function, not sized to the whole module arena.
    let last_pred: Dict(UInt32, Int) = Dict();

    let i = 0;
    for (; i < order.length(); i++) {
        let block: WirBlock = program.arena.blocks[wir_id_index(UInt32(order[i]))];
        if (block.instructions.length() != 0) {
            let term: WirInstruction = program.arena.instructions[wir_id_index(UInt32(block.instructions[block.instructions.length() - 1]))];
            for (let j = 0; j < term.edges.length(); j++) {
                last_pred.put(UInt32(term.edges[j].target), i + 1);
            }
        }
    }

    let integers: Vector(X86Register) = x86_allocatable_registers();
    let floats: Vector(X86Register) = [X86Register.XMM0, X86Register.XMM1, X86Register.XMM2, X86Register.XMM3, X86Register.XMM4, X86Register.XMM5];
    for (i = 1; i < order.length(); i++) {
        let block: WirBlock = program.arena.blocks[wir_id_index(UInt32(order[i]))];
        let pred: Int = 0;
        pred = last_pred.get(UInt32(order[i]))?;
        catch(err) { pred = 0; }

        if (pred == 0 || pred > i || block.parameters.length() == 0 || block.parameters.length() > integers.length() + floats.length()) {
            continue;
        }

        let assigned: Vector(X86Register) = [];
        let used: UInt64 = 0UL;
        let j = 0;
        for (; j < block.parameters.length(); j++) {
            let param: WirValueID = block.parameters[j];
            let type_id: WirTypeID = program.arena.values[wir_id_index(UInt32(param))].type_id;
            if (x86_scalar_size(ref program, type_id) == 0) {
                break;
            }

            let floating: Bool = x86_scalar_float(ref program, type_id);
            let bank: Vector(X86Register) = integers;
            if floating { bank = floats; }

            let reg: X86Register = x86_preferred_register(ref uses, param);
            if (reg == X86Register.None || !x86_allocatable_register(reg) || x86_is_xmm(reg) != floating ||
                (used & x86_register_clobber(reg)) != 0UL) {
                reg = X86Register.None;
                for (let k = 0; k < bank.length(); k++) {
                    if ((used & x86_register_clobber(bank[k])) == 0UL) {
                        reg = bank[k];
                        break;
                    }
                }
            }

            if (reg == X86Register.None) {
                break;
            }

            assigned.append(reg);
            used |= x86_register_clobber(reg);
        }

        if (assigned.length() == block.parameters.length()) {
            for (j = 0; j < assigned.length(); j++) {
                let index: Int = x86_use_index(ref uses, block.parameters[j]);
                let queue: X86UseQueue = uses.queues[index];
                queue.incoming = assigned[j];
                queue.preferred = assigned[j];
                uses.queues[index] = queue;
            }
        }
    }

    // one hint per producer is enough. Conflicting edges can repair their own
    // copies, and return-value preferences stay stronger than an edge hint.
    for (i = 0; i < order.length(); i++) {
        let block: WirBlock = program.arena.blocks[wir_id_index(UInt32(order[i]))];
        if (block.instructions.length() != 0) {
            let term: WirInstruction = program.arena.instructions[wir_id_index(UInt32(block.instructions[block.instructions.length() - 1]))];
            for (let j = 0; j < term.edges.length(); j++) {
                let edge: WirEdge = term.edges[j];
                let target: WirBlock = program.arena.blocks[wir_id_index(UInt32(edge.target))];
                for (let k = 0; k < edge.arguments.length() && k < target.parameters.length(); k++) {
                    let reg: X86Register = x86_incoming_register(ref uses, target.parameters[k]);
                    let arg: WirValueID = edge.arguments[k];
                    if (reg != X86Register.None && x86_preferred_register(ref uses, arg) == X86Register.None &&
                        program.arena.values[wir_id_index(UInt32(arg))].kind == WirValueKind.Instruction) {
                        x86_prefer_register(ref uses, arg, reg);
                    }
                }
            }
        }
    }
}

func x86_block_order(function: WirFunction) -> Vector(WirBlockID) {
    let order: Vector(WirBlockID) = [];
    if (function.entry != NO_WIR_BLOCK) {
        order.append(function.entry);
    }

    for (let i = 0; i < function.blocks.length(); i++) {
        if (function.blocks[i] != function.entry) {
            order.append(function.blocks[i]);
        }
    }

    return order;
}

func x86_predecessor_counts(ref program: WirModule, order: Vector(WirBlockID)) -> Dict(UInt32, Int) {
// block IDs belong to the module, keep only this function's incoming edges
    let counts: Dict(UInt32, Int) = Dict();
    let i: Int = 0;
    for (let block_index: Int = 0; block_index < order.length(); block_index++) {
        let block: WirBlock = program.arena.blocks[wir_id_index(UInt32(order[block_index]))];
        for (i = 0; i < block.instructions.length(); i++) {
            let instruction: WirInstruction = program.arena.instructions[wir_id_index(UInt32(block.instructions[i]))];
            for (let edge_index: Int = 0; edge_index < instruction.edges.length(); edge_index++) {
                let target: UInt32 = UInt32(instruction.edges[edge_index].target);
                let count = 0;
                count = counts.get(target)?;
                catch(err) { count = 0; }

                counts.put(target, count + 1);
            }
        }
    }

    return counts;
}

func x86_carry_registers_to_next(ref program: WirModule, order: Vector(WirBlockID), predecessors: Dict(UInt32, Int), block_index: Int) -> Bool {
    if (block_index + 1 >= order.length()) { return false; }

    let block: WirBlock = program.arena.blocks[wir_id_index(UInt32(order[block_index]))];
    if (block.instructions.length() == 0) { return false; }

    let terminator: WirInstruction = program.arena.instructions[wir_id_index(UInt32(block.instructions[block.instructions.length() - 1]))];
    if (terminator.opcode != WirOpcode.Jump || terminator.edges.length() != 1 || terminator.edges[0].arguments.length() != 0 ||
        terminator.edges[0].target != order[block_index + 1]) {
        return false;
    }

    let target_index: Int = wir_id_index(UInt32(terminator.edges[0].target));
    if (target_index < 0 || target_index >= program.arena.blocks.length()) {
        return false;
    }

    let count = 0;

    count = predecessors.get(UInt32(terminator.edges[0].target))?;
    catch(err) { count = 0; }

    if (count != 1) { return false; }

    return program.arena.blocks[target_index].parameters.length() == 0;
}

func x86_flag_index(flags: X86ValueFlags, value: WirValueID) -> Int {
    return wir_id_index(UInt32(value)) - flags.base;
}

func x86_flag(flags: X86ValueFlags, value: WirValueID) -> Bool {
    let index: Int = x86_flag_index(flags, value);
    return index >= 0 && index < flags.values.length() && flags.values[index];
}

func x86_mark_cross_uses(ref program: WirModule, block: WirBlockID, values: Vector(WirValueID), base: Int, definitions: Vector(UInt32), cross: X86ValueFlags) -> Void {
    for (let i = 0; i < values.length(); i++) {
        let index: Int = wir_id_index(UInt32(values[i])) - base;
        if (index >= 0 && index < definitions.length() && definitions[index] != 0U && definitions[index] != UInt32(block) && !machine_rematerializable(ref program, values[i])) {
            cross.values[index] = true;
        }
    }
}

func x86_cross_block_values(ref program: WirModule, order: Vector(WirBlockID)) -> X86ValueFlags {
// definitions and uses are indexed once, block emission order is irrelevant
    let range: X86ValueRange = x86_function_value_range(ref program, order);
    let definitions: Vector(UInt32) = [];
    let cross: Vector(Bool) = [];

    let i = 0;
    for (; i < range.count; i++) {
        definitions.append(0U);
        cross.append(false);
    }

    let block_index = 0;
    for (; block_index < order.length(); block_index++) {
        let block: WirBlock = program.arena.blocks[wir_id_index(UInt32(order[block_index]))];
        for (i = 0; i < block.instructions.length(); i++) {
            let instruction: WirInstruction = program.arena.instructions[wir_id_index(UInt32(block.instructions[i]))];
            if (instruction.result != NO_WIR_VALUE) {
                definitions[wir_id_index(UInt32(instruction.result)) - range.base] = UInt32(order[block_index]);
            }
        }
    }

    for (block_index = 0; block_index < order.length(); block_index++) {
        let block_id: WirBlockID = order[block_index];
        let block: WirBlock = program.arena.blocks[wir_id_index(UInt32(block_id))];
        for (i = 0; i < block.instructions.length(); i++) {
            let instruction: WirInstruction = program.arena.instructions[wir_id_index(UInt32(block.instructions[i]))];
            x86_mark_cross_uses(ref program, block_id, instruction.operands, range.base, definitions, X86ValueFlags(base=range.base, values=cross));

            for (let edge_index = 0; edge_index < instruction.edges.length(); edge_index++) {
                x86_mark_cross_uses(ref program, block_id, instruction.edges[edge_index].arguments, range.base, definitions, X86ValueFlags(base=range.base, values=cross));
            }
        }
    }

    return X86ValueFlags(base=range.base, values=cross);
}

func x86_patch_branches(ref output: X86CodeBuffer, offsets: Vector(X86BlockOffset), fixups: Vector(X86BranchFixup)) -> Bool {
    let targets: Dict(UInt32, Int) = Dict();
    let i = 0;
    for (; i < offsets.length(); i++) {
        targets.put(UInt32(offsets[i].block), offsets[i].offset + 1);
    }

    for (i = 0; i < fixups.length(); i++) {
        let target: Int = 0;
        target = targets.get(UInt32(fixups[i].target))?;
        catch(err) { target = 0; }

        target--;
        if (target < 0) { return false; }

        let displacement: Long = Long(target) - (Long(fixups[i].offset) + 4L);
        if (displacement < -2147483648L || displacement > 2147483647L) { return false; }

        if (!x86_patch_i32(ref output, fixups[i].offset, Int(displacement))) { return false; }
    }

    return true;
}
