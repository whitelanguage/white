// src/compiler/machine/x86_64/coff_layout.wl
import * from "model.wl"


struct CoffWritePlan(
    section_ids: Dict(String, Int) = Dict(),
    symbol_ids: Dict(String, Int) = Dict(),
    symbol_sections: Vector(Int) = [],
    names: Vector(String) = [],
    name_offsets: Dict(String, Int) = Dict(),
    string_size: Long = 4L,
    aux_count: Int = 0,
    parents: Vector(Int) = [],
    counts: Vector(Int) = [],
    heads: Vector(Int) = [],
    next: Vector(Int) = [],
    raw_offsets: Vector(UInt32) = [],
    relocation_offsets: Vector(UInt32) = [],
    symbol_offset: UInt32 = 0U,
    bigobj: Bool = false,
    symbol_size: Int = 18
)

func coff_valid_name(name: String) -> Bool {
// embedded zeros would change the name seen by another COFF reader
    if (name.length() == 0) { return false; }

    for (let i = 0; i < name.length(); i++) {
        if (name[i] == Byte(0)) { return false; }
    }

    return true;
}

func coff_add_name(ref plan: CoffWritePlan, name: String) -> Void? {
    if (plan.name_offsets.contains_key(name)) { return; }
    if (plan.string_size + Long(name.length()) + 1L > 2147483647L) { throw Error.Overflow; }

    plan.name_offsets.put(name, Int(plan.string_size));
    plan.names.append(name);
    plan.string_size += Long(name.length()) + 1L;

    return;
}

func coff_plan_parents(input: X86Object, ref plan: CoffWritePlan) -> Void? {
// associative children must end at a root; a cycle cannot be described by section auxiliaries
    let state: Vector(Byte) = [];
    for (let i = 0; i < input.sections.length(); i++) {
        let section = input.sections[i];
        let parent = -1;
        if (section.comdat == 5U) {
            let id = plan.section_ids.lookup(section.parent);
            if (id is null || id == i + 1 || input.sections[id - 1].comdat == 0U) {
                throw Error.InvalidArgument;
            }
            parent = id - 1;
            state.append(Byte(0));
        } else {
            if (section.parent.length() != 0) { throw Error.InvalidArgument; }
            state.append(Byte(2));
        }

        plan.parents.append(parent);
    }

    for (let start = 0; start < input.sections.length(); start++) {
        let current = start;
        while (state[current] == Byte(0)) {
            state[current] = Byte(1);
            current = plan.parents[current];
        }

        if (state[current] == Byte(1)) { throw Error.InvalidArgument; }

        current = start;
        while (state[current] == Byte(1)) {
            state[current] = Byte(2);
            current = plan.parents[current];
        }
    }

    return;
}

func coff_plan(input: X86Object) -> CoffWritePlan? {
// index once, thousands of function sections must not rescan all relocations or symbols
    if (input.sections.length() == 0 || input.symbols.length() == 0) {
        throw Error.InvalidArgument;
    }

    let plan = CoffWritePlan();
    let header_size = 20;

    if (input.sections.length() > 32767) {
        plan.bigobj = true;
        plan.symbol_size = 20;
        header_size = 56;
    }

    if (Long(header_size) + Long(input.sections.length()) * 40L > 2147483647L) { throw Error.Overflow; }

    let leaders: Vector(Bool) = [];

    for (let i = 0; i < input.sections.length(); i++) {
        let section = input.sections[i];
        if (!coff_valid_name(section.name) || plan.section_ids.contains_key(section.name) ||
            section.comdat > 6U || section.alignment < 0 || section.alignment > 8192 ||
            (section.alignment != 0 && (section.alignment & (section.alignment - 1)) != 0)) {
            throw Error.InvalidArgument;
        }

        plan.section_ids.put(section.name, i + 1);
        plan.counts.append(0);
        plan.heads.append(-1);
        leaders.append(false);
        if (section.comdat != 0U) {
            if (plan.aux_count > 2147483645) { throw Error.Overflow; }

            plan.aux_count += 2;
        }

        if (section.name.length() > 8 || section.name[0] == Byte(47)) {
            coff_add_name(ref plan, section.name)?;
            let offset = plan.name_offsets.get(section.name)?;
            // the ordinary COFF header holds '/' and at most seven decimal digits.
            if (offset > 9999999) { throw Error.Overflow; }
        }
    }

    coff_plan_parents(input, ref plan)?;

    for (let s = 0; s < input.symbols.length(); s++) {
        let symbol = input.symbols[s];
        if (!coff_valid_name(symbol.name) || plan.symbol_ids.contains_key(symbol.name)) {
            throw Error.InvalidArgument;
        }
        if (Long(plan.aux_count) + Long(s) + 1L > 2147483647L) { throw Error.Overflow; }

        // raw indices include generated section definitions and their auxiliary entries.
        plan.symbol_ids.put(symbol.name, plan.aux_count + s + 1);
        let section = -1;
        if (symbol.section.length() != 0) {
            let id = plan.section_ids.lookup(symbol.section);
            if (id is null || symbol.offset > UInt32(input.sections[id - 1].bytes.length())) {
                throw Error.InvalidArgument;
            }

            section = id - 1;
            leaders[section] = true;
        }

        plan.symbol_sections.append(section);
        if (symbol.name.length() > 8) { coff_add_name(ref plan, symbol.name)?; }
    }

    for (let root = 0; root < input.sections.length(); root++) {
        let mode = input.sections[root].comdat;
        if (mode != 0U && mode != 5U && !leaders[root]) { throw Error.InvalidArgument; }
    }

    let tails: Vector(Int) = [];
    for (let t = 0; t < input.sections.length(); t++) { tails.append(-1); }
    for (let r = 0; r < input.relocations.length(); r++) {
        let relocation = input.relocations[r];
        let id = plan.section_ids.lookup(relocation.section);
        if (id is null || !plan.symbol_ids.contains_key(relocation.symbol)) { throw Error.InvalidArgument; }

        let section: Int = id - 1;
        let width = 4UL;

        if (relocation.kind == X86RelocationKind.Abs64) {
            width = 8UL;
        } else if (relocation.kind != X86RelocationKind.Rel32 && relocation.kind != X86RelocationKind.Call32 && relocation.kind != X86RelocationKind.Addr32NB) {
            throw Error.InvalidArgument;
        }

        if (UInt64(relocation.offset) + width > UInt64(input.sections[section].bytes.length()) ||
            ((relocation.kind == X86RelocationKind.Rel32 || relocation.kind == X86RelocationKind.Call32) &&
             (relocation.addend < -2147483648L || relocation.addend > 2147483647L)) ||
            (relocation.kind == X86RelocationKind.Addr32NB && (relocation.addend < 0L || relocation.addend > 4294967295L))) {
            throw Error.InvalidArgument;
        }

        plan.next.append(-1);
        if (tails[section] < 0) {
            plan.heads[section] = r;
        } else {
            plan.next[tails[section]] = r;
        }

        tails[section] = r;
        plan.counts[section] = plan.counts[section] + 1;
    }

    let offset = Long(header_size) + Long(input.sections.length()) * 40L;
    for (let sec = 0; sec < input.sections.length(); sec++) {
        plan.raw_offsets.append(UInt32(offset));
        offset += Long(input.sections[sec].bytes.length());
        if (offset > 2147483647L) { throw Error.Overflow; }

        plan.relocation_offsets.append(UInt32(offset));
        offset += Long(plan.counts[sec]) * 10L;
        if (plan.counts[sec] > 65535) { offset += 10L; }
        if (offset > 2147483647L) { throw Error.Overflow; }
    }

    plan.symbol_offset = UInt32(offset);
    offset += (Long(input.symbols.length()) + Long(plan.aux_count)) * Long(plan.symbol_size);
    if (offset + plan.string_size > 2147483647L) { throw Error.Overflow; }

    return plan;
}
