// tests/linker/test_pe_unwind_chains.wl
import * from "../../src/linker/pe/model.wl"
import * from "../../src/linker/pe/unwind.wl"
import coff_put_word from "../../src/linker/coff/reloc.wl"


func chain_bytes(parent: UInt32, frame: Int = 0) -> Vector(Byte) {
    let result = [Byte(33), Byte(0), Byte(0), Byte(frame)];
    for (let i = 0; i < 12; i++) { result.append(Byte(0)); }

    coff_put_word(result, 4, 4, 4096UL);
    coff_put_word(result, 8, 4, 4112UL);
    coff_put_word(result, 12, 4, UInt64(parent));

    return result;
}

func check_records(records: Vector(Byte), entry: PeRuntimeFunction) -> PeUnwindInfo {
    let code: Vector(Byte) = [];
    for (let i = 0; i < 32; i++) { code.append(Byte(144)); }

    let layout = PeLayout(sections=[PeSection(name=[], flags=0x60000020U, rva=4096U),
        PeSection(name=[], flags=0x40000040U, rva=8192U)]);
    let checked: Dict(UInt32, PeUnwindInfo) = Dict();

    return pe_check_runtime(entry, layout, [code, records], -1, ref checked);
}

func main() -> Int {
    for (let flags = 1; flags <= 3; flags++) {
        let bytes = [Byte((flags << 3) | 1), Byte(0), Byte(0), Byte(0), Byte(0), Byte(16), Byte(0), Byte(0), Byte(255)];
        let info = check_records(bytes, PeRuntimeFunction(4096U, 4112U, 8192U));
        if (info.message.length() != 0 || info.handler != 4096U) { print(info.message); return 1; }

        for (let size = 4; size < 8; size++) {
            if (pe_check_unwind(bytes, 0, size).message.length() == 0) { return 1; }
        }

        for (let address = 0U; address <= 8192U; address += 8192U) {
            coff_put_word(bytes, 4, 4, UInt64(address));
            if (check_records(bytes, PeRuntimeFunction(4096U, 4112U, 8192U)).message.length() == 0) { return 1; }
        }
    }

    let records = chain_bytes(8208U);
    for (let b = 0; b < 8; b++) { records.append(Byte(0)); }

    records[16] = Byte(1);
    if (check_records(records, PeRuntimeFunction(4112U, 4128U, 8192U)).message.length() != 0) { return 1; }

    for (let size = 4; size < 16; size++) {
        if (pe_check_unwind(records, 0, size).message.length() == 0) { return 1; }
    }

    for (let invalid_flags = 5; invalid_flags < 8; invalid_flags++) {
        records[0] = Byte((invalid_flags << 3) | 1);
        if (check_records(records, PeRuntimeFunction(4112U, 4128U, 8192U)).message.length() == 0) { return 1; }
    }

    records[0] = Byte(33);
    coff_put_word(records, 12, 4, 8192UL);
    if (check_records(records, PeRuntimeFunction(4112U, 4128U, 8192U)).message.length() == 0) { return 1; }

    coff_put_word(records, 12, 4, 8209UL);
    if (check_records(records, PeRuntimeFunction(4112U, 4128U, 8192U)).message.length() == 0) { return 1; }

    coff_put_word(records, 12, 4, 8208UL);
    records[3] = Byte(5);
    if (check_records(records, PeRuntimeFunction(4112U, 4128U, 8192U)).message.length() == 0) { return 1; }

    records[3] = Byte(0);
    coff_put_word(records, 8, 4, 4096UL);
    if (check_records(records, PeRuntimeFunction(4112U, 4128U, 8192U)).message.length() == 0) { return 1; }

    // Secondary saves inherit the primary frame without another SET_FPREG.
    let inherited = chain_bytes(8208U, 5);
    let primary = [Byte(1), Byte(4), Byte(2), Byte(5), Byte(4), Byte(3), Byte(1), Byte(0x50)];
    for (let p = 0; p < primary.length(); p++) { inherited.append(primary[p]); }

    if (check_records(inherited, PeRuntimeFunction(4112U, 4128U, 8192U)).message.length() != 0) { return 1; }

    inherited[3] = Byte(21);
    if (check_records(inherited, PeRuntimeFunction(4112U, 4128U, 8192U)).message.length() == 0) { return 1; }

    // A long shared chain must finish without growing the native call stack.
    let long_chain: Vector(Byte) = [];
    for (let n = 0; n < 4096; n++) {
        let bytes = chain_bytes(UInt32(8192 + (n + 1) * 16));
        for (let b = 0; b < bytes.length(); b++) { long_chain.append(bytes[b]); }
    }

    long_chain.append(Byte(1));
    for (let pad = 0; pad < 7; pad++) { long_chain.append(Byte(0)); }

    if (check_records(long_chain, PeRuntimeFunction(4096U, 4112U, 8192U)).message.length() != 0) { return 1; }

    coff_put_word(long_chain, 4095 * 16 + 12, 4, 8192UL);
    if (check_records(long_chain, PeRuntimeFunction(4096U, 4112U, 8192U)).message.length() == 0) { return 1; }

    let layout = PeLayout(sections=[PeSection(name=[], flags=0x60000020U, rva=4096U),
        PeSection(name=[], flags=0x40000040U, rva=8192U)]);
    let code: Vector(Byte) = [];
    for (let byte = 0; byte < 32; byte++) { code.append(Byte(144)); }

    let checked: Dict(UInt32, PeUnwindInfo) = Dict();
    let frame = [Byte(1), Byte(8), Byte(1), Byte(0), Byte(8), Byte(0x42), Byte(0), Byte(0)];
    let data = [code, frame];
    if (pe_check_runtime(PeRuntimeFunction(4096U, 4112U, 8192U), layout, data, -1, ref checked).message.length() != 0) { return 1; }
    if (pe_check_runtime(PeRuntimeFunction(4112U, 4116U, 8192U), layout, data, -1, ref checked).message.length() == 0) { return 1; }

    let shared = chain_bytes(8208U);
    for (let pad2 = 0; pad2 < 8; pad2++) { shared.append(Byte(0)); }

    shared[16] = Byte(1);
    data = [code, shared];
    checked = Dict();

    for (let use = 0; use < 4096; use++) {
        if (pe_check_runtime(PeRuntimeFunction(4112U, 4128U, 8192U), layout, data, -1, ref checked).message.length() != 0) { return 1; }
    }

    if (checked.size != 2) { return 1; }

    print("PASS: handler records, chained unwind traversal and shared range checks");

    return 0;
}
