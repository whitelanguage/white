// src/linker/elf/dynamic_plan.wl
import * from "model.wl"
import * from "image_model.wl"
import * from "import_model.wl"
import * from "shared_model.wl"
import ElfDynamicPlan, ElfDynamicFixup, elf_plt_entry_size from "dynamic_model.wl"
import elf_select_groups from "groups.wl"
import elf_define_symbols, elf_common_key from "symbols.wl"
import elf_bind_imports from "imports.wl"
import elf_image_layout from "layout.wl"
import elf_got_reloc from "got.wl"
import elf_lifecycle from "lifecycle.wl"
import elf_collect_frames from "frames.wl"
import elf_dynamic_exports from "dynamic_exports.wl"
import elf_name_matches from "reader.wl"
import elf_a64_reloc_width from "aarch64_relocs.wl"
import SHT_NOBITS from "format.wl"
import LINK_BUFFER_MAX from "../limits.wl"


func elf_plan_dynamic(objects: Vector(ElfObject), libraries: Vector(ElfShared), movable: Bool = false, machine: UInt32 = 62U) -> ElfDynamicPlan {
// collect dynamic imports, GOT/PLT slots, init/fini arrays, and .eh_frame before layout
    if (machine != 62U && machine != 183U) {
        return ElfDynamicPlan(message="Unsupported ELF dynamic target machine");
    }

    let plan = ElfDynamicPlan(movable=movable, machine=machine);

    plan.selection = elf_select_groups(objects);
    if (plan.selection.message.length() != 0) { return ElfDynamicPlan(message=plan.selection.message); }

    let message = elf_define_symbols(objects, plan.selection, ref plan.names);
    if (message.length() != 0) { return ElfDynamicPlan(message=message); }

    plan.arrays = elf_lifecycle(objects, plan.selection);
    if (plan.arrays.message.length() != 0) { return ElfDynamicPlan(message=plan.arrays.message); }

    plan.frames = elf_collect_frames(objects, plan.selection);
    if (plan.frames.message.length() != 0) { return ElfDynamicPlan(message=plan.frames.message); }
    if (movable && plan.arrays.sizes[0] != 0) {
        return ElfDynamicPlan(message="ELF shared output does not support preinit arrays");
    }

    // verify section permissions and bounds before scheduling runtime relocations.
    let layout = elf_image_layout(objects, plan.selection, plan.names, 4194304UL, allow_arrays=true, allow_frames=true, machine=machine);
    if (layout.message.length() != 0) { return ElfDynamicPlan(message=layout.message); }

    plan.imports = elf_bind_imports(objects, libraries, plan.selection, plan.names, machine);
    if (plan.imports.message.length() != 0) { return ElfDynamicPlan(message=plan.imports.message); }

    let exported: Dict(UInt64, Int) = Dict();
    if movable {
        plan.exports = elf_dynamic_exports(objects, plan.selection, plan.names, true);
        if (plan.exports.message.length() != 0) { return ElfDynamicPlan(message=plan.exports.message); }

        for (let e = 0; e < plan.exports.items.length(); e++) {
            if (plan.exports.access[e] == 0) {
                exported.put(elf_common_key(plan.exports.items[e]), plan.imports.imports.length() + 1 + e);
            }
        }
    }

    // .dynsym IDs are dense, so track GOT reuse in a flat index array.
    let dynamic_plt: Vector(Int) = [];
    let dynamic_got: Vector(Int) = [];

    for (let id = 0; id < plan.imports.imports.length() + plan.exports.items.length(); id++) {
        dynamic_plt.append(-1);
        dynamic_got.append(-1);
    }

    for (let i = 0; i < plan.imports.imports.length(); i++) {
        plan.import_got.append(-1);
    }

    let defined_got: Dict(UInt64, Int) = Dict();
    let zero_got = -1;

    for (let o = 0; o < objects.length(); o++) {
        for (let s = 0; s < objects[o].sections.length(); s++) {
            let section = objects[o].sections[s];
            if (!plan.selection.kept[o][s] || (section.flags & 2UL) == 0UL) { continue; }
            let frame = elf_name_matches(objects[o], section.name, ".eh_frame");

            for (let r = 0; r < section.relocs.length(); r++) {
                let reloc = section.relocs[r];
                if (reloc.kind == 0U || (machine == 183U && reloc.kind == 256U) ||
                    (reloc.source >= 0 && !plan.selection.kept[o][reloc.source])) { continue; }

                let symbol = objects[o].symbols[reloc.symbol];
                if (!plan.selection.kept[o][symbol.table]) {
                    return ElfDynamicPlan(message="ELF relocation references a discarded symbol table");
                }

                let width = 4;
                if (machine == 183U) {
                    width = elf_a64_reloc_width(reloc.kind);
                    if (width == 0) { return ElfDynamicPlan(message="Unsupported AArch64 ELF relocation"); }
                } else if (reloc.kind == 1U) { width = 8; }
                else if (reloc.kind != 2U && reloc.kind != 4U && reloc.kind != 10U && reloc.kind != 11U && !elf_got_reloc(reloc.kind)) {
                    return ElfDynamicPlan(message="Unsupported x86-64 ELF relocation");
                }

                if (section.kind == SHT_NOBITS || reloc.offset > section.size || UInt64(width) > section.size - reloc.offset) {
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
                if (target.import_id >= 0) { fixup.symbol = target.import_id + 1; }

                let needs_got = elf_got_reloc(reloc.kind, machine);
                let call = reloc.kind == 4U;
                let absolute = reloc.kind == 1U;
                let pc_relative = reloc.kind == 2U || call;

                if (machine == 183U) {
                    if (!movable && reloc.kind == 283U && symbol.binding == 2 &&
                        target.definition.object < 0 && target.import_id < 0) {
                        return ElfDynamicPlan(message="AArch64 R_AARCH64_CALL26 targets an undefined weak symbol");
                    }

                    call = reloc.kind == 282U || reloc.kind == 283U;
                    absolute = reloc.kind == 257U;
                    pc_relative = reloc.kind == 261U || reloc.kind == 275U || call;
                    if (needs_got && reloc.addend != 0L) {
                        return ElfDynamicPlan(message="AArch64 GOT relocation requires a zero addend");
                    }
                }

                if (movable && target.definition.object >= 0) {
                    let definition = objects[target.definition.object].symbols[target.definition.symbol];
                    if (definition.binding != 0 && !frame) {
                        let symbol_id = exported.lookup(elf_common_key(target.definition));
                        if (symbol_id is !null) { fixup.symbol = symbol_id; }
                    }
                    // .eh_frame always describes our own code addresses even for interposed globals.
                    if (fixup.symbol == 0 && definition.section != -1 && !needs_got) {
                        if (reloc.kind == 10U || reloc.kind == 11U) {
                            return ElfDynamicPlan(message="ELF shared output requires position-independent references");
                        }
                        if absolute {
                            if ((section.flags & 1UL) == 0UL) {
                                return ElfDynamicPlan(message="ELF relative relocation requires writable storage, text relocations are not supported");
                            }
                            fixup.relative = true;
                            plan.runtime.append(plan.fixups.length());
                        }
                    } else if (fixup.symbol == 0 && definition.section == -1 && pc_relative) {
                        return ElfDynamicPlan(message="ELF shared output cannot bind an absolute PC-relative target");
                    }
                } else if (movable && target.import_id < 0 && !needs_got && pc_relative) {
                    return ElfDynamicPlan(message="ELF shared output cannot bind an absolute PC-relative target");
                }

                if (fixup.symbol > 0) {
                    let kind = 0;
                    if (target.import_id >= 0) {
                        let provider = plan.imports.imports[target.import_id];
                        kind = libraries[provider.library].symbols[provider.symbol].symbol.kind;
                    } else {
                        kind = objects[target.definition.object].symbols[target.definition.symbol].kind;
                    }

                    if call {
                        if (kind != 0 && kind != 2) { return ElfDynamicPlan(message="ELF PLT relocation requires a function import"); }
                        if (machine == 183U && reloc.addend != 0L) {
                            return ElfDynamicPlan(message="AArch64 imported branch requires a zero addend");
                        }
                        let cached = dynamic_plt[fixup.symbol - 1];
                        if (cached >= 0) { fixup.plt = cached; }
                        else {
                            fixup.plt = plan.plt.length();
                            dynamic_plt[fixup.symbol - 1] = fixup.plt;
                            plan.plt.append(fixup.symbol - 1);
                        }
                        needs_got = true;
                    } else if absolute {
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
                    if (fixup.symbol > 0) {
                        slot = dynamic_got[fixup.symbol - 1];
                    } else if (target.definition.object >= 0) {
                        let found = defined_got.lookup(elf_common_key(target.definition));
                        if (found is !null) { slot = found; }
                    } else {
                        slot = zero_got;
                    }

                    if (slot < 0) {
                        slot = plan.got.length();
                        plan.got.append(target);
                        plan.got_symbols.append(fixup.symbol);
                        if (fixup.symbol > 0) { dynamic_got[fixup.symbol - 1] = slot; }
                        if (target.import_id >= 0) { plan.import_got[target.import_id] = slot; }
                        else if (fixup.symbol == 0 && target.definition.object >= 0) { defined_got.put(elf_common_key(target.definition), slot); }
                        else if (fixup.symbol == 0) { zero_got = slot; }
                    }

                    fixup.got = slot;
                    if (fixup.plt >= 0 && fixup.plt == plan.plt_got.length()) { plan.plt_got.append(slot); }
                }

                plan.fixups.append(fixup);
            }
        }
    }

    let runtime_got = 0;
    for (let g = 0; g < plan.got.length(); g++) {
        let target = plan.got[g];
        if (plan.got_symbols[g] > 0 || (movable && target.definition.object >= 0 &&
            objects[target.definition.object].symbols[target.definition.symbol].section != -1)) { runtime_got++; }
    }

    if (UInt64(plan.got.length()) * 8UL > UInt64(LINK_BUFFER_MAX) || UInt64(plan.plt.length()) * UInt64(elf_plt_entry_size(machine)) > UInt64(LINK_BUFFER_MAX) ||
        (UInt64(runtime_got) + UInt64(plan.runtime.length())) * 24UL > UInt64(LINK_BUFFER_MAX)) {
        return ElfDynamicPlan(message="ELF dynamic relocation tables exceed the current image size limit");
    }

    return plan;
}
