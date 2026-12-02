// src/linker/pe/resources.wl
import PeResource, PE_IMAGE_MAX from "model.wl"
import coff_put_word from "../coff/reloc.wl"
import LINK_BUFFER_MAX from "../limits.wl"


struct PeResourceTable(bytes: Vector(Byte) = [], message: String = "")
struct ResourceLeaf(resource: PeResource, key: Vector(UInt16))
struct ResourceType(first: Int, count: Int = 0, offset: Int = 0)
struct ResourceName(first: Int, count: Int = 0, offset: Int = 0, text: Int = 0)

func pe_resource_key(text: String) -> Vector(UInt16) {
// parse and validate .rsrc leaf payloads upfront
    let result: Vector(UInt16) = [];
    if (!text.is_valid_utf8()) { return result; }

    let i = 0;
    while (i < text.length()) {
        let value = Int(text[i]);
        let width = 1;
        if (value >= 240) {
            width = 4;
            value &= 7;
        } else if (value >= 224) {
            width = 3;
            value &= 15;
        } else if (value >= 192) {
            width = 2;
            value &= 31;
        }

        for (let j = 1; j < width; j++) {
            value = (value << 6) | (Int(text[i + j]) & 63);
        }

        if (value == 0) { return []; }
        if (value < 65536) {
            result.append(UInt16(value));
        } else {
            value -= 65536;
            result.append(UInt16(55296 | (value >> 10)));
            result.append(UInt16(56320 | (value & 1023)));
        }

        i += width;
    }

    return result;
}

func pe_resource_compare(left: ResourceLeaf, right: ResourceLeaf) -> Int {
// order PE resource entries: UTF-16 named entries before numeric IDs, then language ID
    let a = left.resource;
    let b = right.resource;
    if (a.kind < b.kind) { return -1; }
    if (a.kind > b.kind) { return 1; }
    if ((a.name.length() != 0) != (b.name.length() != 0)) {
        if (a.name.length() != 0) { return -1; }

        return 1;
    }

    let count = left.key.length();
    if (right.key.length() < count) { count = right.key.length(); }
    for (let i = 0; i < count; i++) {
        if (left.key[i] < right.key[i]) { return -1; }
        if (left.key[i] > right.key[i]) { return 1; }
    }

    if (left.key.length() < right.key.length()) { return -1; }
    if (left.key.length() > right.key.length()) { return 1; }
    if (a.id < b.id) { return -1; }
    if (a.id > b.id) { return 1; }

    return 0;
}

func pe_resource_before(left: ResourceLeaf, right: ResourceLeaf) -> Bool {
    let key = pe_resource_compare(left, right);
    return key < 0 || (key == 0 && left.resource.language < right.resource.language);
}

func pe_resource_order(items: Vector(ResourceLeaf)) -> Vector(ResourceLeaf) {
// sort resource leaves canonically for deterministic .rsrc output
    let result: Vector(ResourceLeaf) = [];
    let scratch: Vector(ResourceLeaf) = [];
    for (let i = 0; i < items.length(); i++) {
        result.append(items[i]);
        scratch.append(items[i]);
    }

    let run = 1;
    let count = result.length();
    while (run < count) {
        let start = 0;
        while (start < count) {
            let mid = count;
            if (run <= count - start) { mid = start + run; }

            let finish = count;
            if (run <= count - mid) { finish = mid + run; }

            let a = start;
            let b = mid;

            for (let out = start; out < finish; out++) {
                if (b == finish || (a < mid && !pe_resource_before(result[b], result[a]))) {
                    scratch[out] = result[a];
                    a++;
                } else {
                    scratch[out] = result[b];
                    b++;
                }
            }

            start = finish;
        }

        let swap = result;
        result = scratch;
        scratch = swap;
        if (run > count / 2) { run = count; }
        else { run *= 2; }
    }

    return result;
}

func pe_resource_table(requests: Vector(PeResource), rva: UInt32) -> PeResourceTable {
// serialize the 3-level PE resource tree (.rsrc); directory offsets are section-relative, leaf data uses image RVAs
    if (requests.length() == 0) { return PeResourceTable(); }
    if (requests.length() > 65535) { return PeResourceTable(message="PE resource count exceeds 65535"); }

    let leaves: Vector(ResourceLeaf) = [];
    for (let i = 0; i < requests.length(); i++) {
        let item = requests[i];
        if (item.kind == 0U || item.kind > 65535U || item.id > 65535U || item.language > 65535U ||
            (item.name.length() != 0 && item.id != 0U)) {
            return PeResourceTable(message="Invalid PE resource type, identifier or language");
        }

        let key = pe_resource_key(item.name);
        if ((item.name.length() != 0 && key.length() == 0) || key.length() > 65535) {
            return PeResourceTable(message="Invalid PE resource name");
        }

        leaves.append(ResourceLeaf(item, key));
    }

    leaves = pe_resource_order(leaves);

    let types: Vector(ResourceType) = [];
    let names: Vector(ResourceName) = [];
    for (let leaf = 0; leaf < leaves.length(); leaf++) {
        let new_type = leaf == 0 || leaves[leaf].resource.kind != leaves[leaf - 1].resource.kind;
        if new_type { types.append(ResourceType(first=names.length())); }
        if (new_type || pe_resource_compare(leaves[leaf], leaves[leaf - 1]) != 0) {
            names.append(ResourceName(first=leaf));
            types[types.length() - 1].count++;
        } else if (leaves[leaf].resource.language == leaves[leaf - 1].resource.language) {
            return PeResourceTable(message="Duplicate PE resource identifier and language in '" + leaves[leaf].resource.source + "'");
        }

        names[names.length() - 1].count++;
    }

    let cursor = 16 + types.length() * 8;
    for (let type = 0; type < types.length(); type++) {
        types[type].offset = cursor;
        cursor += 16 + types[type].count * 8;
    }

    for (let name = 0; name < names.length(); name++) {
        names[name].offset = cursor;
        cursor += 16 + names[name].count * 8;
    }

    let entries = cursor;
    cursor += leaves.length() * 16;
    let size = Long(cursor);

    for (let key_index = 0; key_index < names.length(); key_index++) {
        let key = leaves[names[key_index].first].key;
        if (key.length() != 0) {
            if (size + 2L + Long(key.length()) * 2L > Long(LINK_BUFFER_MAX)) {
                return PeResourceTable(message="PE resource names exceed the section range");
            }

            names[key_index].text = Int(size);
            size += 2L + Long(key.length()) * 2L;
        }
    }

    size = (size + 3L) & ~3L;
    let payload = size;
    for (let data_index = 0; data_index < leaves.length(); data_index++) {
        size = (size + Long(leaves[data_index].resource.bytes.length()) + 3L) & ~3L;
    }

    if (size > Long(LINK_BUFFER_MAX) || Long(rva) + size > PE_IMAGE_MAX) {
        return PeResourceTable(message="PE resource section exceeds the image range");
    }

    let bytes: Vector(Byte) = [];
    while (Long(bytes.length()) < size) { bytes.append(Byte(0)); }

    coff_put_word(bytes, 14, 2, UInt64(types.length()));

    for (let group_index = 0; group_index < types.length(); group_index++) {
        let group = types[group_index];
        let first = leaves[names[group.first].first].resource;
        coff_put_word(bytes, 16 + group_index * 8, 4, UInt64(first.kind));
        coff_put_word(bytes, 20 + group_index * 8, 4, UInt64(group.offset) | 0x80000000UL);
        let named = 0;

        for (let item = 0; item < group.count; item++) {
            let name = names[group.first + item];
            let leaf = leaves[name.first];
            let id = UInt64(leaf.resource.id);
            if (leaf.key.length() != 0) {
                named++;
                id = UInt64(name.text) | 0x80000000UL;
                coff_put_word(bytes, name.text, 2, UInt64(leaf.key.length()));

                for (let ch = 0; ch < leaf.key.length(); ch++) {
                    coff_put_word(bytes, name.text + 2 + ch * 2, 2, UInt64(leaf.key[ch]));
                }
            }

            coff_put_word(bytes, group.offset + 16 + item * 8, 4, id);
            coff_put_word(bytes, group.offset + 20 + item * 8, 4, UInt64(name.offset) | 0x80000000UL);
            coff_put_word(bytes, name.offset + 14, 2, UInt64(name.count));

            for (let lang = 0; lang < name.count; lang++) {
                let index = name.first + lang;
                coff_put_word(bytes, name.offset + 16 + lang * 8, 4, UInt64(leaves[index].resource.language));
                coff_put_word(bytes, name.offset + 20 + lang * 8, 4, UInt64(entries + index * 16));
            }
        }

        coff_put_word(bytes, group.offset + 12, 2, UInt64(named));
        coff_put_word(bytes, group.offset + 14, 2, UInt64(group.count - named));
    }

    cursor = Int(payload);
    for (let payload_index = 0; payload_index < leaves.length(); payload_index++) {
        let data = leaves[payload_index].resource.bytes;
        coff_put_word(bytes, entries + payload_index * 16, 4, UInt64(rva) + UInt64(cursor));
        coff_put_word(bytes, entries + payload_index * 16 + 4, 4, UInt64(data.length()));

        for (let j = 0; j < data.length(); j++) {
            bytes[cursor + j] = data[j];
        }

        cursor += data.length();
        cursor = (cursor + 3) & ~3;
    }

    return PeResourceTable(bytes=bytes);
}
