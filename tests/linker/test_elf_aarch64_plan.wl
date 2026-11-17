// tests/linker/test_elf_aarch64_plan.wl
import * from "../../src/linker/elf/model.wl"
import * from "../../src/linker/elf/image_model.wl"
import * from "../../src/linker/elf/shared_model.wl"
import ElfDynamicPlan from "../../src/linker/elf/dynamic_model.wl"
import elf_plan_dynamic from "../../src/linker/elf/dynamic_plan.wl"
import elf_apply_dynamic from "../../src/linker/elf/dynamic_relocs.wl"
import elf_image_layout from "../../src/linker/elf/layout.wl"
import elf_put from "../../src/linker/elf/writer.wl"
import read_elf, elf_read_u32, elf_read_u64 from "../../src/linker/elf/reader.wl"
import * from "../../src/compiler/machine/object.wl"
import elf64_object from "../../src/compiler/machine/elf.wl"


func add_name(bytes: Vector(Byte), value: String) -> ElfSpan {
    let result = ElfSpan(bytes.length(), value.length());
    for (let i = 0; i < value.length(); i++) { bytes.append(value[i]); }

    bytes.append(Byte(0));

    return result;
}

func check() -> Bool? {
    let code: Vector(Byte) = [];
    let data: Vector(Byte) = [];
    for (let b = 0; b < 16; b++) {
        code.append(Byte(0));
        data.append(Byte(0));
    }

    elf_put(code, 0, 4, 0x94000000UL);
    elf_put(code, 4, 4, 0x90000001UL);
    elf_put(code, 8, 4, 0xF9400021UL);
    elf_put(code, 12, 4, 0xD65F03C0UL);
    let raw = elf64_object(MachineObject(183U,
        [MachineSection(".text", code, 16, true, false), MachineSection(".data", data, 8, false, true)],
        [MachineSymbol("_start", ".text", 0U, true, false), MachineSymbol("answer", "", 0U, false, false),
         MachineSymbol("payload", "", 0U, false, false)],
        [MachineRelocation(".text", 0U, 283U, "answer", 0L), MachineRelocation(".text", 4U, 311U, "answer", 0L),
         MachineRelocation(".text", 8U, 312U, "answer", 0L), MachineRelocation(".data", 0U, 257U, "answer", 0L),
         MachineRelocation(".data", 8U, 257U, "payload", 8L)]))?;
    let read = read_elf(raw);
    if (read.object is null) { return false; }

    let objects: Vector(ElfObject) = [read.object];
    let library = ElfShared(machine=183U);
    library.soname = add_name(library.bytes, "libanswer.so");
    let answer = add_name(library.bytes, "answer");
    let payload = add_name(library.bytes, "payload");

    library.symbols.append(ElfSharedSymbol(ElfSymbol(answer, 0UL, 4UL, 1, 1, 2, 0, 0, 0, 0)));
    library.symbols.append(ElfSharedSymbol(ElfSymbol(payload, 0UL, 8UL, 1, 1, 1, 0, 0, 1, 0)));
    let plan = elf_plan_dynamic(objects, [library], machine=183U);
    if (plan.message.length() != 0 || plan.machine != 183U || plan.plt.length() != 1 || plan.got.length() != 1 ||
        plan.runtime.length() != 2 || plan.fixups.length() != 5 || plan.imports.imports.length() != 2 ||
        plan.fixups[0].got != plan.fixups[1].got || plan.fixups[1].got != plan.fixups[2].got) {
        print(plan.message);
        return false;
    }

    let layout = elf_image_layout(objects, plan.selection, plan.names, 4194304UL, machine=183U);
    if (layout.message.length() != 0) { return false; }

    let got = ElfPlacement(layout.file_size, 4194304UL + UInt64(layout.file_size));
    let plt = ElfPlacement(got.file + 16, got.address + 16UL);
    let image: Vector(Byte) = [];
    for (let pad = 0; pad < plt.file + 16; pad++) { image.append(Byte(0)); }

    for (let s = 0; s < objects[0].sections.length(); s++) {
        let place = layout.placements[0][s];
        if (place.file < 0) { continue; }
        let span = objects[0].sections[s].data;
        for (let b = 0; b < span.size; b++) { image[place.file + b] = objects[0].bytes[span.offset + b]; }
    }

    let applied = elf_apply_dynamic(objects, plan, layout, got, plt, image);
    if (applied.message.length() != 0 || applied.bytes.length() != 72 ||
        elf_read_u32(applied.bytes, 8) != 1025U || elf_read_u32(applied.bytes, 32) != 257U ||
        elf_read_u32(applied.bytes, 56) != 257U || elf_read_u64(applied.bytes, 64) != 8UL ||
        elf_read_u32(image, plt.file + 8) != 0xD61F0200U || elf_read_u32(image, plt.file + 12) != 0xD503201FU) {
        print(applied.message);
        return false;
    }

    // A sixteen-byte ARM stub must fit in full, the old eight-byte x64 span is insufficient.
    let short: Vector(Byte) = [];
    for (let pad_short = 0; pad_short < plt.file + 8; pad_short++) { short.append(Byte(0)); }

    if (elf_apply_dynamic(objects, plan, layout, got, plt, short).message.length() == 0) { return false; }

    let distant = ElfPlacement(got.file, plt.address + 4294967296UL);
    if (elf_apply_dynamic(objects, plan, layout, distant, plt, image).message != "AArch64 ADRP relocation overflow") {
        return false;
    }
    if (elf_plan_dynamic(objects, [library], movable=true, machine=183U).message != "AArch64 shared ELF output is not supported yet") {
        return false;
    }

    if (elf_apply_dynamic([], ElfDynamicPlan(machine=0U), ElfLayout(), ElfPlacement(), ElfPlacement(), []).message !=
        "Unsupported ELF dynamic target machine") {
        return false;
    }

    return true;
}

func main() -> Int {
    let ok = check()?;
    catch(err) { return 1; }

    if (!ok) { print("FAIL: AArch64 dynamic relocation plan"); return 1; }

    print("PASS: AArch64 dynamic relocation plan");

    return 0;
}
