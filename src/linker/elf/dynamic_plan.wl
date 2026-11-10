// src/linker/elf/dynamic_plan.wl
import * from "model.wl"
import * from "image_model.wl"
import * from "import_model.wl"
import * from "shared_model.wl"
import ElfDynamicPlan, ElfDynamicFixup from "dynamic_model.wl"
import elf_select_groups from "groups.wl"
import elf_define_symbols, elf_common_key from "symbols.wl"
import elf_bind_imports from "imports.wl"
import elf_image_layout from "layout.wl"
import elf_got_reloc from "got.wl"
import elf_lifecycle from "lifecycle.wl"
import elf_collect_frames from "frames.wl"


func elf_plan_dynamic(objects: Vector(ElfObject), libraries: Vector(ElfShared)) -> ElfDynamicPlan {
// collect dynamic imports, GOT/PLT slots, init/fini arrays, and .eh_frame before layout
    let plan = ElfDynamicPlan();
    plan.selection = elf_select_groups(objects);
    if (plan.selection.message.length() != 0) { return ElfDynamicPlan(message=plan.selection.message); }
    let message = elf_define_symbols(objects, plan.selection, ref plan.names);
    if (message.length() != 0) { return ElfDynamicPlan(message=message); }

    plan.arrays = elf_lifecycle(objects, plan.selection);
    if (plan.arrays.message.length() != 0) { return ElfDynamicPlan(message=plan.arrays.message); }

    plan.frames = elf_collect_frames(objects, plan.selection);
    if (plan.frames.message.length() != 0) { return ElfDynamicPlan(message=plan.frames.message); }

    // verify section permissions and bounds before scheduling runtime relocations.
    let layout = elf_image_layout(objects, plan.selection, plan.names, 4194304UL, allow_arrays=true, allow_frames=true);
    if (layout.message.length() != 0) { return ElfDynamicPlan(message=layout.message); }

    plan.imports = elf_bind_imports(objects, libraries, plan.selection, plan.names, 62U);
    if (plan.imports.message.length() != 0) { return ElfDynamicPlan(message=plan.imports.message); }

    let import_plt: Vector(Int) = [];
    for (let i = 0; i < plan.imports.imports.length(); i++) {
        plan.import_got.append(-1);
        import_plt.append(-1);
    }

    let defined_got: Dict(UInt64, Int) = Dict();
    let zero_got = -1;

    for (let o = 0; o < objects.length(); o++) {
        for (let s = 0; s < objects[o].sections.length(); s++) {
            let section = objects[o].sections[s];
            if (!plan.selection.kept[o][s] || (section.flags & 2UL) == 0UL) { continue; }
            for (let r = 0; r < section.relocs.length(); r++) {
                let reloc = section.relocs[r];
                if (reloc.kind == 0U || (reloc.source >= 0 && !plan.selection.kept[o][reloc.source])) { continue; }
                let symbol = objects[o].symbols[reloc.symbol];
                if (!plan.selection.kept[o][symbol.table]) {
                    return ElfDynamicPlan(message="ELF relocation references a discarded symbol table");
                }

                let width = 4;
                if (reloc.kind == 1U) { width = 8; }
                else if (reloc.kind != 2U && reloc.kind != 4U && reloc.kind != 10U && reloc.kind != 11U && !elf_got_reloc(reloc.kind)) {
                    return ElfDynamicPlan(message="Unsupported x86-64 ELF relocation");
                }

                if (section.kind == 8U || reloc.offset > section.size || UInt64(width) > section.size - reloc.offset) {
                    return ElfDynamicPlan(message="ELF relocation field is outside initialized section storage");
                }

                let target = ElfResolved();
                if (symbol.binding != 0) {
                    let bound = plan.imports.bindings.lookup(elf_common_key(ElfSymbolRef(o, reloc.symbol)));
                    if (bound is null) { return ElfDynamicPlan(message="ELF dynamic relocation has no resolved target"); }
                    target = bound;
                } else if (symbol.index != 0) {
                    target.definition = ElfSymbolRef(o, reloc.symbol);
                }

                let fixup = ElfDynamicFixup(o, s, r, target);
                let needs_got = elf_got_reloc(reloc.kind);
                if (target.import_id >= 0) {
                    let provider = plan.imports.imports[target.import_id];
                    let kind = libraries[provider.library].symbols[provider.symbol].symbol.kind;
                    if (reloc.kind == 4U) {
                        if (kind != 0 && kind != 2) { return ElfDynamicPlan(message="ELF PLT relocation requires a function import"); }
                        if (import_plt[target.import_id] < 0) {
                            import_plt[target.import_id] = plan.plt.length();
                            plan.plt.append(target.import_id);
                        }
                        fixup.plt = import_plt[target.import_id];
                        needs_got = true;
                    } else if (reloc.kind == 1U) {
                        if ((section.flags & 1UL) == 0UL) {
                            return ElfDynamicPlan(message="ELF dynamic relocation requires writable storage, text relocations are not supported");
                        }
                        plan.runtime.append(plan.fixups.length());
                    } else if (!needs_got) {
                        // PC32 relocations against DSO data would need copy relocations (not supported).
                        return ElfDynamicPlan(message="ELF import requires a GOT, PLT or writable 64-bit relocation");
                    }
                }

                if needs_got {
                    let slot = -1;
                    if (target.import_id >= 0) {
                        slot = plan.import_got[target.import_id];
                    } else if (target.definition.object >= 0) {
                        let found = defined_got.lookup(elf_common_key(target.definition));
                        if (found is !null) { slot = found; }
                    } else {
                        slot = zero_got;
                    }

                    if (slot < 0) {
                        slot = plan.got.length();
                        plan.got.append(target);
                        if (target.import_id >= 0) { plan.import_got[target.import_id] = slot; }
                        else if (target.definition.object >= 0) { defined_got.put(elf_common_key(target.definition), slot); }
                        else { zero_got = slot; }
                    }

                    fixup.got = slot;
                }

                plan.fixups.append(fixup);
            }
        }
    }

    let imported_got = 0;
    for (let g = 0; g < plan.import_got.length(); g++) {
        if (plan.import_got[g] >= 0) { imported_got++; }
    }

    if (UInt64(plan.got.length()) * 8UL > 2147483647UL || UInt64(plan.plt.length()) * 8UL > 2147483647UL ||
        (UInt64(imported_got) + UInt64(plan.runtime.length())) * 24UL > 2147483647UL) {
        return ElfDynamicPlan(message="ELF dynamic relocation tables exceed the current image size limit");
    }

    return plan;
}
