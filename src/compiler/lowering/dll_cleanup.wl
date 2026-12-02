// src/compiler/lowering/dll_cleanup.wl
import * from "../context.wl"
import emit_drop_slot from "ownership.wl"


func record_dll_global(ref c: Compiler, slot: String, type_id: Int, storage: String, initial: String, is_const: Bool, alignment: Int = 0) -> Void {
// snapshot initial global bytes before DLL reset (all-zero isn't always a null Optional)
    if (!needs_dll_drop(ref c, type_id, is_const)) { return; }

    let snapshot = "@$dll.initial." + c.dll_globals.length();
    let definition = snapshot + " = private constant " + storage + " " + initial;
    if (alignment != 0) { definition += ", align " + alignment; }
    write_ir(ref c, definition + "\n");

    let source_type = get_llvm_type_str(ref c, type_id);
    let address = snapshot;
    if (storage != source_type) {
        address = "bitcast (" + storage + "* " + snapshot + " to " + source_type + "*)";
    }
    c.dll_globals.append(DllGlobal(slot, address, type_id));
}

func emit_dll_cleanup(ref c: Compiler) -> Void {
// Windows serializes DLL_PROCESS_DETACH, but guard anyway against re-entrant destructors
    if (c.dll_globals.length() == 0) { return; }

    let saved_indent = c.indent;
    c.indent = "  ";
    write_ir(ref c, "@$dll.closed = private global i1 false\n\n");
    write_ir(ref c, "define internal void @$dll.cleanup() {\nentry:\n");
    write_ir(ref c, "  %closed = load i1, i1* @$dll.closed\n");
    write_ir(ref c, "  br i1 %closed, label %done, label %cleanup\n\ncleanup:\n");
    write_ir(ref c, "  store i1 true, i1* @$dll.closed\n");

    for (let i = c.dll_globals.length() - 1; i >= 0; i--) {
        let global = c.dll_globals[i];
        let type_name = get_llvm_type_str(ref c, global.type);
        let old = next_reg(ref c);
        let reset = next_reg(ref c);
        let saved = next_reg(ref c);

        write_ir(ref c, c.indent + saved + " = alloca " + type_name + "\n");
        write_ir(ref c, c.indent + old + " = load " + type_name + ", " + type_name + "* " + global.slot + "\n");
        write_ir(ref c, c.indent + reset + " = load " + type_name + ", " + type_name + "* " + global.initial + "\n");
        write_ir(ref c, c.indent + "store " + type_name + " " + reset + ", " + type_name + "* " + global.slot + "\n");
        write_ir(ref c, c.indent + "store " + type_name + " " + old + ", " + type_name + "* " + saved + "\n");

        emit_drop_slot(ref c, saved, global.type);
    }

    write_ir(ref c, "  br label %done\n\ndone:\n  ret void\n}\n\n");
    c.indent = saved_indent;
}
