// src/linker/elf/lifecycle.wl
import * from "model.wl"
import ElfSelection from "image_model.wl"
import elf_name_matches from "reader.wl"
import SHT_INIT_ARRAY, SHT_FINI_ARRAY, SHT_PREINIT_ARRAY from "format.wl"
import LINK_BUFFER_MAX from "../limits.wl"


struct ElfLifecyclePart(object: Int, section: Int, kind: Int, priority: Int, offset: Int = 0)
struct ElfLifecycle(parts: Vector(ElfLifecyclePart) = [], sizes: Vector(Int) = [0, 0, 0], message: String = "")

func elf_name_prefix(object: ElfObject, name: ElfSpan, prefix: String) -> Bool {
    if (name.size < prefix.length()) { return false; }

    for (let b = 0; b < prefix.length(); b++) {
        if (object.bytes[name.offset + b] != prefix[b]) { return false; }
    }

    return true;
}

func elf_lifecycle_priority(object: ElfObject, name: ElfSpan, kind: Int) -> Int {
    let prefix = ".init_array.";
    if (kind == 2) { prefix = ".fini_array."; }
    if (kind == 0 || !elf_name_prefix(object, name, prefix)) { return 65535; }
    if (name.size == prefix.length()) { return -1; }

    let priority = 0;
    for (let b = prefix.length(); b < name.size; b++) {
        let digit = Int(object.bytes[name.offset + b]) - 48;
        if (digit < 0 || digit > 9 || priority > (65535 - digit) / 10) { return -1; }

        priority = priority * 10 + digit;
    }

    return priority;
}

func elf_sort_lifecycle(parts: Vector(ElfLifecyclePart)) -> Void {
// sort lifecycle array contributions stably by priority
    let scratch: Vector(ElfLifecyclePart) = [];
    for (let i = 0; i < parts.length(); i++) {
        scratch.append(parts[i]);
    }

    let width = 1;
    while (width < parts.length()) {
        let first = 0;
        while (first < parts.length()) {
            let middle = parts.length();
            if (width < parts.length() - first) { middle = first + width; }

            let last = parts.length();
            if (width < parts.length() - middle) { last = middle + width; }

            let left = first;
            let right = middle;

            for (let at = first; at < last; at++) {
                let take_left = right == last;
                if (left < middle && right < last) {
                    take_left = parts[left].kind < parts[right].kind ||
                        (parts[left].kind == parts[right].kind && parts[left].priority <= parts[right].priority);
                }

                if (left < middle && take_left) {
                    scratch[at] = parts[left];
                    left++;
                } else {
                    scratch[at] = parts[right];
                    right++;
                }
            }

            first = last;
        }

        for (let copy = 0; copy < parts.length(); copy++) {
            parts[copy] = scratch[copy];
        }

        if (width > parts.length() / 2) { break; }

        width *= 2;
    }
}

func elf_lifecycle(objects: Vector(ElfObject), selection: ElfSelection) -> ElfLifecycle {
// collect and sort .preinit_array / .init_array / .fini_array contributions
    let result = ElfLifecycle();
    for (let o = 0; o < objects.length(); o++) {
        let object = objects[o];
        for (let s = 0; s < object.sections.length(); s++) {
            let section = object.sections[s];
            if (!selection.kept[o][s] || (section.flags & 2UL) == 0UL) { continue; }
            if (elf_name_matches(object, section.name, ".init") || elf_name_matches(object, section.name, ".fini") ||
                elf_name_matches(object, section.name, ".ctors") || elf_name_prefix(object, section.name, ".ctors.") ||
                elf_name_matches(object, section.name, ".dtors") || elf_name_prefix(object, section.name, ".dtors.")) {
                return ElfLifecycle(message="Legacy ELF initializer sections are not supported yet");
            }

            if (section.kind != SHT_INIT_ARRAY && section.kind != SHT_FINI_ARRAY && section.kind != SHT_PREINIT_ARRAY) { continue; }
            // treat sh_entsize == 0 as 8-byte pointers (Clang omits entsize on init/fini arrays).
            if ((section.flags & 3UL) != 3UL || (section.flags & ~515UL) != 0UL || section.alignment > 8UL ||
                (section.entsize != 0UL && section.entsize != 8UL) || section.size % 8UL != 0UL || section.size > UInt64(LINK_BUFFER_MAX)) {
                return ElfLifecycle(message="Invalid ELF initializer array storage");
            }

            let kind = 0;
            if (section.kind == SHT_INIT_ARRAY) { kind = 1; }
            if (section.kind == SHT_FINI_ARRAY) { kind = 2; }
            let priority = elf_lifecycle_priority(object, section.name, kind);
            if (priority < 0) { return ElfLifecycle(message="Invalid ELF initializer array priority"); }

            for (let r = 0; r < section.relocs.length(); r++) {
                let reloc = section.relocs[r];
                if (reloc.kind == 0U || (object.machine == 183U && reloc.kind == 256U) ||
                    (reloc.source >= 0 && !selection.kept[o][reloc.source])) { continue; }

                let absolute = 1U;
                if (object.machine == 183U) { absolute = 257U; }
                if (reloc.kind != absolute || reloc.offset % 8UL != 0UL) {
                    return ElfLifecycle(message="ELF initializer array requires aligned 64-bit pointer relocations");
                }
            }

            if (section.size != 0UL) { result.parts.append(ElfLifecyclePart(o, s, kind, priority)); }
        }
    }

    elf_sort_lifecycle(result.parts);
    for (let p = 0; p < result.parts.length(); p++) {
        let part = result.parts[p];
        let size = objects[part.object].sections[part.section].size;
        if (size > UInt64(LINK_BUFFER_MAX - result.sizes[part.kind])) {
            return ElfLifecycle(message="ELF initializer arrays exceed the image size limit");
        }

        result.parts[p].offset = result.sizes[part.kind];
        result.sizes[part.kind] = result.sizes[part.kind] + Int(size);
    }

    return result;
}
