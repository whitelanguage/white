// src/linker/elf/export_names.wl
import ElfSpan from "model.wl"
import * from "import_model.wl"
import elf_name_hash from "symbols.wl"


func elf_link_same(index: ElfLinkIndex, left: ElfLinkName, right: ElfLinkName) -> Bool {
    if (left.name.size != right.name.size || left.version.size != right.version.size) { return false; }

    let a = index.buffers[left.source];
    let b = index.buffers[right.source];
    if (left.source != right.source || left.name.offset != right.name.offset) {
        for (let i = 0; i < left.name.size; i++) {
            if (a[left.name.offset + i] != b[right.name.offset + i]) { return false; }
        }
    }

    if (left.source != right.source || left.version.offset != right.version.offset) {
        for (let v = 0; v < left.version.size; v++) {
            if (a[left.version.offset + v] != b[right.version.offset + v]) { return false; }
        }
    }

    return true;
}

func elf_link_hash(ref index: ElfLinkIndex, source: Int, span: ElfSpan) -> UInt64 {
    // cache hashes per versioned string span to avoid re-hashing repeated targets.
    let key = (UInt64(span.offset) << 32UL) | UInt64(span.size);
    let cached = index.hashes[source].lookup(key);
    if (cached is !null) { return cached; }
    if (UInt64(span.size) > index.limit - index.bytes) {
        index.message = "ELF symbol name indexing exceeds the input work limit";
        return 0UL;
    }

    index.bytes += UInt64(span.size);
    let hash = elf_name_hash(index.buffers[source], span);
    index.hashes[source].put(key, hash);

    return hash;
}

func elf_link_slot(ref index: ElfLinkIndex, name: ElfLinkName) -> Int {
// hash a (name, version) span pair without allocating a joined string
    let hash = elf_link_hash(ref index, name.source, name.name);
    let version = elf_link_hash(ref index, name.source, name.version);
    if (index.message.length() != 0) { return -1; }

    // mix separator into pair hash so foo@foo differs from foofoo.
    hash = (hash * 1099511628211UL) ^ version;
    let head = -1;
    let found = index.buckets.lookup(hash);
    if (found is !null) { head = found; }
    let current = head;
    while (current >= 0) {
        if (elf_link_same(index, index.entries[current].name, name)) { return current; }

        current = index.entries[current].next;
    }

    let slot = index.entries.length();
    index.entries.append(ElfLinkEntry(name, next=head));
    index.buckets.put(hash, slot);

    return slot;
}

func elf_object_link_name(ref index: ElfLinkIndex, source: Int, span: ElfSpan, ref default_version: Bool) -> ElfLinkName {
    default_version = false;
    let result = ElfLinkName(source, span);
    let bytes = index.buffers[source];

    for (let i = 0; i < span.size; i++) {
        if (bytes[span.offset + i] != Byte(64)) { continue; }
        let start = i + 1;
        if (start < span.size && bytes[span.offset + start] == Byte(64)) {
            default_version = true;
            start++;
        }

        if (i == 0 || start == span.size) {
            index.message = "Invalid ELF symbol version suffix";
            return result;
        }

        for (let v = start; v < span.size; v++) {
            if (bytes[span.offset + v] == Byte(64)) {
                index.message = "Invalid ELF symbol version suffix";
                return result;
            }
        }

        result.name.size = i;
        result.version = ElfSpan(span.offset + start, span.size - start);
        break;
    }

    return result;
}
