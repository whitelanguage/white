// src/compiler/machine/aarch64/memory.wl
import * from "model.wl"
import * from "encoder.wl"
import a64_load_float, a64_store_float from "fp.wl"


func a64_is_memop(name: String) -> Bool {
    return name == "memcpy" || name == "memmove" || name == "memset";
}

func a64_memop_loop(ref output: A64CodeBuffer, fill: Bool, backward: Bool) -> Bool {
    let dst: A64Register = A64Register.X3;
    let src: A64Register = A64Register.X1;
    let count: A64Register = A64Register.X2;
    let byte_reg: A64Register = A64Register.X4;
    let loop: Int = output.bytes.length();

    // the backward loop starts at the end, so step back before accessing memory.
    if (backward && (!a64_sub_immediate(ref output, dst, dst, 1, true) ||
        !a64_sub_immediate(ref output, src, src, 1, true))) {
        return false;
    }

    if fill {
        byte_reg = src;
    } else if (!a64_load_integer(ref output, byte_reg, src, 0, 8)) {
        return false;
    }

    if (!a64_store_integer(ref output, byte_reg, dst, 0, 8)) {
        return false;
    }

    if (!backward) {
        if (!a64_add_immediate(ref output, dst, dst, 1, true) ||
            (!fill && !a64_add_immediate(ref output, src, src, 1, true))) {
            return false;
        }
    }

    return a64_sub_immediate(ref output, count, count, 1, true) &&
           a64_compare_branch(ref output, count, loop - output.bytes.length(), true, true);
}

func a64_emit_memop(ref output: A64CodeBuffer, name: String) -> Bool {
// keep the destination in x0 for the return, x3 is the moving pointer.
    if (!a64_is_memop(name)) { return false; }

    let result: A64Register = A64Register.X0;
    let src: A64Register = A64Register.X1;
    let count: A64Register = A64Register.X2;
    let dst: A64Register = A64Register.X3;
    let empty: Int = output.bytes.length();

    if (!a64_compare_branch(ref output, count, 0, false, true)) { return false; }

    if (name == "memmove") {
        if (!a64_compare_register(ref output, result, src, true)) { return false; }

        let forward: Int = output.bytes.length();

        // below the source a forward copy cannot overwrite bytes still to be read.
        if (!a64_conditional_branch(ref output, 0, A64Condition.UnsignedLowerOrSame) ||
            !a64_add_register(ref output, dst, result, count, true) ||
            !a64_add_register(ref output, src, src, count, true) ||
            !a64_memop_loop(ref output, false, true) ||
            !a64_return(ref output, A64Register.X30) ||
            !a64_patch_branch(ref output, forward, output.bytes.length(), A64Condition.UnsignedLowerOrSame, true)) {
            return false;
        }
    }

    if (!a64_mov_register(ref output, dst, result, true) ||
        !a64_memop_loop(ref output, name == "memset", false)) {
        return false;
    }

    return a64_patch_compare_branch(ref output, empty, output.bytes.length()) &&
           a64_return(ref output, A64Register.X30);
}

func a64_stack_address(ref output: A64CodeBuffer, destination: A64Register, offset: Int) -> Bool {
    return a64_offset_address(ref output, destination, A64Register.SP, offset);
}

func a64_offset_address(ref output: A64CodeBuffer, destination: A64Register, base: A64Register, offset: Int) -> Bool {
    // shifted immediates cover the page part, ordinary immediates finish the low bits.
    if (offset < 0 || destination == A64Register.None || destination == A64Register.SP ||
        base == A64Register.None || base == A64Register.ZR) {
        return false;
    }

    let remaining: Int = offset;
    let current: A64Register = base;
    if (remaining == 0) {
        return a64_add_immediate(ref output, destination, current, 0, true);
    }

    while (remaining != 0) {
        let amount: Int = remaining;
        if (amount > 4095) {
            amount = (amount / 4096) * 4096;
            if (amount > 16773120) { amount = 16773120; }
        }

        if (!a64_add_immediate(ref output, destination, current, amount, true)) {
            return false;
        }

        remaining -= amount;
        current = destination;
    }

    return true;
}

func a64_load_integer_at(ref output: A64CodeBuffer, destination: A64Register, base: A64Register, offset: Int, width: Int) -> Bool {
    if (a64_load_integer(ref output, destination, base, offset, width)) {
        return true;
    }

    return a64_offset_address(ref output, A64Register.X16, base, offset) &&
           a64_load_integer(ref output, destination, A64Register.X16, 0, width);
}

func a64_store_integer_at(ref output: A64CodeBuffer, source: A64Register, base: A64Register, offset: Int, width: Int) -> Bool {
    if (a64_store_integer(ref output, source, base, offset, width)) {
        return true;
    }

    return a64_offset_address(ref output, A64Register.X16, base, offset) &&
           a64_store_integer(ref output, source, A64Register.X16, 0, width);
}

func a64_load_float_at(ref output: A64CodeBuffer, destination: A64Register, base: A64Register, offset: Int, double: Bool) -> Bool {
    if (a64_load_float(ref output, destination, base, offset, double)) {
        return true;
    }

    return a64_offset_address(ref output, A64Register.X16, base, offset) &&
           a64_load_float(ref output, destination, A64Register.X16, 0, double);
}

func a64_store_float_at(ref output: A64CodeBuffer, source: A64Register, base: A64Register, offset: Int, double: Bool) -> Bool {
    if (a64_store_float(ref output, source, base, offset, double)) {
        return true;
    }

    return a64_offset_address(ref output, A64Register.X16, base, offset) &&
           a64_store_float(ref output, source, A64Register.X16, 0, double);
}

func a64_copy_chunk(source_offset: Int, destination_offset: Int, remaining: Int) -> Int {
    // both addresses need the same alignment before using a wider transfer.
    if (remaining >= 8 && source_offset % 8 == 0 && destination_offset % 8 == 0) { return 64; }
    if (remaining >= 4 && source_offset % 4 == 0 && destination_offset % 4 == 0) { return 32; }
    if (remaining >= 2 && source_offset % 2 == 0 && destination_offset % 2 == 0) { return 16; }

    return 8;
}

func a64_zero_memory(ref output: A64CodeBuffer, base: A64Register, offset: Int, size: Int) -> Bool {
    if (size < 0 || offset < 0 || offset > 2147483647 - size) { return false; }

    let written: Int = 0;
    if (size > 64) {
        if (base == A64Register.X16 || base == A64Register.X17) { return false; }

        let width = a64_copy_chunk(offset, offset, size);
        let bytes = width / 8;
        let bulk = (size / bytes) * bytes;

        if (!a64_mov_immediate(ref output, A64Register.X17, 0UL, true)) { return false; }

        let loop = output.bytes.length();
        if (!a64_offset_address(ref output, A64Register.X16, base, offset) ||
            !a64_add_register(ref output, A64Register.X16, A64Register.X16, A64Register.X17, true) ||
            !a64_store_integer(ref output, A64Register.ZR, A64Register.X16, 0, width) ||
            !a64_add_immediate(ref output, A64Register.X17, A64Register.X17, bytes, true) ||
            !a64_mov_immediate(ref output, A64Register.X16, UInt64(bulk), true) ||
            !a64_compare_register(ref output, A64Register.X17, A64Register.X16, true) ||
            !a64_conditional_branch(ref output, loop - output.bytes.length(), A64Condition.CarryClear)) {
            return false;
        }

        written = bulk;
    }

    while (written < size) {
        let width: Int = a64_copy_chunk(offset + written, offset + written, size - written);
        if (!a64_store_integer_at(ref output, A64Register.ZR, base, offset + written, width)) {
            return false;
        }

        written += width / 8;
    }

    return true;
}

func a64_copy_memory(
    ref output: A64CodeBuffer,
    destination_base: A64Register,
    destination_offset: Int,
    source_base: A64Register,
    source_offset: Int,
    size: Int,
    temporary: A64Register
) -> Bool {
    if (size < 0 || source_offset < 0 || destination_offset < 0 ||
        source_offset > 2147483647 - size || destination_offset > 2147483647 - size ||
        temporary == destination_base || temporary == source_base ||
        temporary == A64Register.X16 || temporary == A64Register.X17 ||
        temporary == A64Register.SP || temporary == A64Register.ZR) {
        return false;
    }
    let copied: Int = 0;
    if (size > 64) {
        if (source_base == A64Register.X16 || source_base == A64Register.X17 ||
            destination_base == A64Register.X16 || destination_base == A64Register.X17) {
            return false;
        }
        // X16 forms addresses and X17 counts bytes, neither holds an allocator value.
        // keep X8 untouched, a pending call may already have its result pointer there.
        let width = a64_copy_chunk(source_offset, destination_offset, size);
        let bytes = width / 8;
        let bulk = (size / bytes) * bytes;
        if (!a64_mov_immediate(ref output, A64Register.X17, 0UL, true)) { return false; }
        let loop = output.bytes.length();
        if (!a64_offset_address(ref output, A64Register.X16, source_base, source_offset) ||
            !a64_add_register(ref output, A64Register.X16, A64Register.X16, A64Register.X17, true) ||
            !a64_load_integer(ref output, temporary, A64Register.X16, 0, width) ||
            !a64_offset_address(ref output, A64Register.X16, destination_base, destination_offset) ||
            !a64_add_register(ref output, A64Register.X16, A64Register.X16, A64Register.X17, true) ||
            !a64_store_integer(ref output, temporary, A64Register.X16, 0, width) ||
            !a64_add_immediate(ref output, A64Register.X17, A64Register.X17, bytes, true) ||
            !a64_mov_immediate(ref output, temporary, UInt64(bulk), true) ||
            !a64_compare_register(ref output, A64Register.X17, temporary, true) ||
            !a64_conditional_branch(ref output, loop - output.bytes.length(), A64Condition.CarryClear)) {
            return false;
        }
        copied = bulk;
    }
    while (copied < size) {
        let width: Int = a64_copy_chunk(source_offset + copied, destination_offset + copied, size - copied);
        let loaded: Bool = a64_load_integer(ref output, temporary, source_base, source_offset + copied, width);
        if (!loaded) {
            loaded = a64_offset_address(ref output, A64Register.X16, source_base, source_offset + copied) &&
                     a64_load_integer(ref output, temporary, A64Register.X16, 0, width);
        }

        let stored: Bool = a64_store_integer(ref output, temporary, destination_base, destination_offset + copied, width);
        if (!stored) {
            stored = a64_offset_address(ref output, A64Register.X17, destination_base, destination_offset + copied) &&
                     a64_store_integer(ref output, temporary, A64Register.X17, 0, width);
        }
        if (!loaded || !stored) {
            return false;
        }
        copied += width / 8;
    }

    return true;
}
