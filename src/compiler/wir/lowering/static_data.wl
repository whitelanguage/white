// src/compiler/wir/lowering/static_data.wl

import * from "../model.wl"
import * from "../builder.wl"
import * from "../runtime.wl"
import * from "types.wl"
import * from "../../context.wl"
import * from "../../constants.wl"
import is_narrow_global_integer, eval_narrow_global_integer from "../../validation.wl"
import check_struct_init from "../../initialization.wl"
import * from "../../../frontend/ast.wl"
import * from "../../../frontend/arena.wl"
import throw_type_error, throw_name_error, GLOBAL_ERROR_COUNT from "../../../frontend/diagnostics.wl"


func wir_static_cast_target(ref source: Compiler, callee: NodeID) -> Int {
    let kind: Int = node_tag(callee);
    if (kind != NODE_VAR_ACCESS && kind != NODE_FIELD_ACCESS) { return 0; }
    let name: String = format_ast_path(ref source, callee);
    let target: Int = get_builtin_cast_target(name);
    if (target != 0) { return target; }
    return get_cast_target(ref source, name);
}
import Position from "../../../frontend/diagnostics.wl"


func wir_truncate_integer(value: UInt128, bits: Int) -> UInt128 {
    if (bits >= 128) { return value; }
    let limit: UInt128 = UInt128(1U) << UInt128(bits);
    return value & (limit - UInt128(1U));
}

func wir_lower_string_constant(ref types: WirTypeMap, ref program: WirModule, value: String) -> WirValueID {
    let existing: Optional(WirValueID) = types.string_values.lookup(value);
    if (existing is !null) { return existing; }

    let id: Int = types.string_count;
    types.string_count++;
    let name: String = ".str." + id;
    let bytes_name: String = name + ".bytes";
    let byte_type: WirTypeID = wir_unsigned_int_type(ref program, 8);
    let int_type: WirTypeID = wir_signed_int_type(ref program, 32);
    let bytes_type: WirTypeID = wir_array_type(ref program, byte_type, UIntSize(value.length() + 1));
    let bytes: WirValueID = wir_const_bytes(ref program, bytes_type, value + '\0');
    let bytes_global: WirGlobalID = wir_add_aligned_global(ref program, bytes_name, bytes_type, bytes, WirLinkage.Private, true, 1);
    let data: WirValueID = wir_const_address(ref program, wir_pointer_type(ref program, byte_type), wir_global_value(ref program, bytes_global), 0L);
    let length: WirValueID = wir_const_int(ref program, int_type, UInt128(UInt32(value.length())));
    let string: WirValueID = wir_const_aggregate(ref program, wir_string_record(ref types, ref program), [data, length, length]);

    let ref_count: WirValueID = wir_const_int(ref program, int_type, UInt128(WIR_STATIC_REFCOUNT));
    let type_id: WirValueID = wir_const_int(ref program, int_type, UInt128(UInt32(TYPE_STRING)));
    let object: WirValueID = wir_const_aggregate(ref program, wir_string_object_layout(ref types, ref program), [ref_count, type_id, string]);
    let object_global: WirGlobalID = wir_add_aligned_global(
        ref program,
        name,
        wir_string_object_layout(ref types, ref program),
        object,
        WirLinkage.Private,
        true,
        program.data_layout.pointer_alignment
    );
    let result: WirValueID = wir_const_address(ref program, wir_string_layout(ref types, ref program), wir_global_value(ref program, object_global), Long(WIR_STRING_HEADER_SIZE));

    types.string_values.put(value, result);
    return result;
}

func wir_static_array(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, node: NodeID, source_type: Int, pos: Position) -> WirValueID {
    let repr: Int = get_repr_type(ref source, source_type);
    let info: Optional(ArrayInfo) = source.array_info_map.lookup(repr);
    if (!(info is !null) || info.size < 0 || node_tag(node) != NODE_VECTOR_LIT) {
        return NO_WIR_VALUE;
    }

    let meta_info: ArrayInfo = info;

    let literal: VectorLitNode = get_vector_lit_node(ref source.arena, node);
    let type_id: WirTypeID = wir_lower_source_type(ref types, ref source, ref program, source_type);
    if (literal.elements.length() == 0) {
        return wir_const_zero(ref program, type_id);
    }
    if (literal.elements.length() != meta_info.size) {
        types.errors.append("Partially initialized static arrays are not supported by WIR yet");
        return NO_WIR_VALUE;
    }

    let elements: Vector(WirValueID) = [];
    for (let i: Int = 0; i < literal.elements.length(); i++) {
        let argument: ArgNode = literal.elements[i];
        if ((argument.name.length() != 0) || argument.is_spread) {
            types.errors.append("Static array initializer contains a named or spread element");
            return NO_WIR_VALUE;
        }

        let value: WirValueID = wir_lower_static_value(ref types, ref source, ref program, argument.val, meta_info.base_type, pos);
        if (value == NO_WIR_VALUE) { return NO_WIR_VALUE; }

        elements.append(value);
    }

    return wir_const_aggregate(ref program, type_id, elements);
}

func wir_static_struct(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, node: NodeID, source_type: Int, pos: Position) -> WirValueID {
    if (node_tag(node) != NODE_CALL) { return NO_WIR_VALUE; }

    let info: Optional(StructInfo) = source.struct_id_map.lookup(get_repr_type(ref source, source_type));
    if (!(info is !null) || info.is_class || info.is_interface ||
        info.is_enum || has_node(info.init_body)) {
        return NO_WIR_VALUE;
    }

    let call: CallNode = get_call_node(ref source.arena, node);
    let record: StructInfo = info;
    if (!check_struct_init(ref source, record, call)) { return NO_WIR_VALUE; }

    let field_count: Int = record.fields.length();
    let argument_count: Int = call.args.length();
    let values: Vector(WirValueID) = [];
    let assigned: Vector(Bool) = [];

    let i: Int = 0;
    for (; i < field_count; i++) {
        values.append(NO_WIR_VALUE);
        assigned.append(false);
    }

    let saw_named: Bool = false;
    for (i = 0; i < argument_count; i++) {
        let argument: ArgNode = call.args[i];
        if (argument.is_spread) {
            types.errors.append("Static struct initializer contains a spread argument");
            return NO_WIR_VALUE;
        }

        let field_index: Int = i;
        if (argument.name.length() != 0) {
            saw_named = true;
            let named_field: Optional(FieldInfo) = find_field(record, argument.name);
            if (named_field is null) {
                types.errors.append("Static struct initializer has no field named '" + argument.name + "'");
                return NO_WIR_VALUE;
            }
            field_index = named_field.offset;
        } else if saw_named {
            types.errors.append("Positional argument follows a named argument in a static struct initializer");
            return NO_WIR_VALUE;
        }

        if (field_index < 0 || field_index >= field_count || assigned[field_index]) {
            types.errors.append("Static struct field is initialized more than once");
            return NO_WIR_VALUE;
        }

        let field: FieldInfo = record.fields[field_index];
        let value: WirValueID = wir_lower_static_value(ref types, ref source, ref program, argument.val, field.type, pos);
        if (value == NO_WIR_VALUE) { return NO_WIR_VALUE; }

        values[field_index] = value;
        assigned[field_index] = true;
    }

    for (i = 0; i < field_count; i++) {
        if (!assigned[i]) {
            let field: FieldInfo = record.fields[i];
            let bindings = source.generic_bindings;
            let scope = source.symbol_table;
            let scopes = source.scope_stack;
            let saved: Optional(GenericTemplate) = null;
            let context = source.struct_contexts.lookup(record.type_id);
            if (context is !null) {
                let instance_bindings: Dict(String, SymbolInfo) = Dict();
                let found = source.generic_instance_bindings.lookup("" + record.type_id);
                if (found is !null) { instance_bindings = found; }
                saved = use_generic_context(ref source, context, instance_bindings);
            }

            source.symbol_table = Scope(table=Dict(), parent=-1, gc_vars=[], depth=0);
            source.scope_stack = [];
            let value = wir_lower_static_value(ref types, ref source, ref program, field.default_val, field.type, pos);
            source.symbol_table = scope;
            source.scope_stack = scopes;
            if (saved is !null) { restore_generic_context(ref source, saved, bindings); }
            if (value == NO_WIR_VALUE) { return NO_WIR_VALUE; }

            values[i] = value;
        }
    }

    let type_id: WirTypeID = wir_lower_source_type(ref types, ref source, ref program, source_type);
    return wir_const_aggregate(ref program, type_id, values);
}

func wir_static_reference(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, info: SymbolInfo, constant: StaticConstant, target: Int, pos: Position) -> WirValueID {
// rebuild in the declaring scope, cached values belong to this WIR module only
    let origin = get_repr_type(ref source, constant.source_type);
    let repr = get_repr_type(ref source, target);
    if (constant.source_type != target && !union_accepts_type(ref source, repr, constant.source_type)) {
        throw_type_error(pos, "Type mismatch. Expected " + get_type_name(ref source, target) + ", got " + get_type_name(ref source, constant.source_type) + ".");
        return NO_WIR_VALUE;
    }

    let value = NO_WIR_VALUE;
    let cached = types.static_values.lookup(info.reg);
    if (cached is !null) {
        value = cached;
    } else {
        let bindings = source.generic_bindings;
        let previous = use_generic_context(ref source, constant.context, Dict());
        value = wir_lower_static_value(ref types, ref source, ref program, constant.node, constant.source_type, pos);
        restore_generic_context(ref source, previous, bindings);
        if (value != NO_WIR_VALUE) { types.static_values.put(info.reg, value); }
    }

    if (value == NO_WIR_VALUE || origin == repr) { return value; }

    let member = constant.source_type;
    let payload = value;
    if (is_union_type(ref source, origin)) {
        // a static union has one active member, its ordinal changes when the target gains arms.
        let stored = program.arena.values[wir_id_index(UInt32(value))];
        let storage = program.arena.constants[wir_id_index(stored.owner)];
        let tag = Int(program.arena.values[wir_id_index(UInt32(storage.elements[0]))].integer);
        let union = get_union_type(ref source, origin);
        if (union is null || tag < 0 || tag >= union.members.length()) { return NO_WIR_VALUE; }

        member = union.members[tag];
        if (member != TYPE_NULL) { payload = storage.elements[1]; }
    }

    let member_target = union_member_target(ref source, repr, member);
    let tag = wir_const_int(ref program, wir_unsigned_int_type(ref program, 32), UInt128(UInt32(union_member_index(ref source, repr, member_target))));
    let elements: Vector(WirValueID) = [tag];
    let offsets: Vector(UInt64) = [0UL];

    if (member != TYPE_NULL) {
        elements.append(payload);
        offsets.append(UInt64(get_union_layout(ref source, repr).payload_offset));
    }

    return wir_const_storage(ref program, wir_lower_source_type(ref types, ref source, ref program, target), elements, offsets);
}

func wir_static_symbol(ref source: Compiler, node: NodeID, pos: Position) -> Optional(SymbolInfo) {
// module prefixes can differ from the import name, and the global table also contains private declarations
    let name = format_ast_path(ref source, node);
    if (node_tag(node) == NODE_VAR_ACCESS) { return find_symbol(ref source, name); }

    let field = get_field_access_node(ref source.arena, node);
    let parts: Vector(String) = [];
    let root = field.obj;
    while (node_tag(root) == NODE_FIELD_ACCESS) {
        let access = get_field_access_node(ref source.arena, root);
        parts.append(access.field_name);
        root = access.obj;
    }

    if (node_tag(root) != NODE_VAR_ACCESS) { return null; }

    let owner = get_var_access_node(ref source.arena, root).name_tok.value;
    if (find_symbol(ref source, owner) is !null || !is_visible_namespace(ref source, owner)) { return null; }

    let full_name = name;
    let prefix = source.current_file_visible_prefixes.lookup(owner);
    if (prefix is !null) { full_name = module_member_name(prefix, parts, field.field_name); }

    let private_name = field.field_name.starts_with("__");

    for (let i = 0; i < parts.length(); i++) {
        if (parts[i].starts_with("__")) { private_name = true; }
    }

    if private_name {
        throw_name_error(pos, "Undefined module variable '" + full_name + "'.");
        return null;
    }

    let info = find_symbol(ref source, full_name);
    if (info is null) { throw_name_error(pos, "Undefined module variable '" + full_name + "'."); }

    return info;
}

func wir_lower_static_value(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, node: NodeID, source_type: Int, pos: Position, global_const: Bool = false) -> WirValueID {
    if (!has_node(node)) { return NO_WIR_VALUE; }

    let type_id: WirTypeID = wir_lower_source_type(ref types, ref source, ref program, source_type);
    if (type_id == NO_WIR_TYPE) { return NO_WIR_VALUE; }

    let repr: Int = get_repr_type(ref source, source_type);
    let kind: Int = node_tag(node);
    if (kind == NODE_VAR_ACCESS || kind == NODE_FIELD_ACCESS) {
        let name = format_ast_path(ref source, node);
        let errors = GLOBAL_ERROR_COUNT;
        let info = wir_static_symbol(ref source, node, pos);
        if (GLOBAL_ERROR_COUNT != errors) { return NO_WIR_VALUE; }
        if (info is !null) {
            if (!info.is_const) {
                throw_type_error(pos, "Global initializer cannot use non-constant variable '" + name + "'.");
                return NO_WIR_VALUE;
            }

            let constant = source.static_constants.lookup(info.reg);
            if (constant is !null) {
                let origin = get_repr_type(ref source, constant.source_type);
                let numeric = (is_integer_type(origin) || origin == TYPE_FLOAT || origin == TYPE_FLOAT32) &&
                    (is_integer_type(repr) || repr == TYPE_FLOAT || repr == TYPE_FLOAT32);
                // numeric evaluation already handles the permitted width conversions.
                if (origin == repr || !numeric) {
                    return wir_static_reference(ref types, ref source, ref program, info, constant, source_type, pos);
                }
            }
        }
    }

    let union: Bool = is_union_type(ref source, repr);
    if (union) {
        let member = get_expr_type(ref source, node);
        if (kind == NODE_NULL) { member = TYPE_NULL; }
        if (kind == NODE_VECTOR_LIT) { member = union_vector_target(ref source, repr, node, pos); }
        if (!union_accepts_type(ref source, repr, member) || is_union_type(ref source, member)) {
            throw_type_error(pos, "Global union initializer must have a concrete member type of " + get_type_name(ref source, source_type) + ".");
            return NO_WIR_VALUE;
        }

        let tag = wir_const_int(ref program, wir_unsigned_int_type(ref program, 32), UInt128(UInt32(union_member_index(ref source, repr, member))));
        let elements: Vector(WirValueID) = [tag];
        let offsets: Vector(UInt64) = [0UL];
        if (member != TYPE_NULL) {
            let errors = GLOBAL_ERROR_COUNT;
            let payload = wir_lower_static_value(ref types, ref source, ref program, node, member, pos);
            if (payload == NO_WIR_VALUE) {
                if (GLOBAL_ERROR_COUNT == errors) {
                    throw_type_error(pos, "Global variable initialisation must be a compile-time constant expression.");
                }

                return NO_WIR_VALUE;
            }

            elements.append(payload);
            offsets.append(UInt64(get_union_layout(ref source, repr).payload_offset));
        }

        return wir_const_storage(ref program, type_id, elements, offsets);
    }

    if (kind == NODE_CALL) {
        let call: CallNode = get_call_node(ref source.arena, node);
        let target: Int = wir_static_cast_target(ref source, call.callee);
        if (target != 0 && call.args.length() == 1) {
            let argument: ArgNode = call.args[0];
            if ((argument.name.length() == 0) && !argument.is_spread &&
                get_repr_type(ref source, target) == repr) {
                return wir_lower_static_value(ref types, ref source, ref program, argument.val, source_type, pos, global_const);
            }
        }
    }

    if (kind == NODE_NULLPTR &&
        (is_pointer_type(ref source, source_type) || source_type == TYPE_ANYPTR)) {
        return wir_null(ref program, type_id);
    }

    if (kind == NODE_NULL) {
        if (is_pointer_type(ref source, source_type)) {
            throw_type_error(pos, "Keyword 'null' cannot be assigned to explicit pointer types. Use 'nullptr'.");
            return NO_WIR_VALUE;
        }

        if (!is_nullable_reference_type(ref source, source_type)) {
            throw_type_error(pos, "Type " + get_type_name(ref source, source_type) + " cannot be null.");
            return NO_WIR_VALUE;
        }

        if (program.arena.types[wir_id_index(UInt32(type_id))].kind == WirTypeKind.Pointer) {
            return wir_null(ref program, type_id);
        }

        return wir_const_zero(ref program, type_id);
    }

    if (repr == TYPE_STRING && kind == NODE_STRING) {
        return wir_lower_string_constant(ref types, ref program, get_string_node(ref source.arena, node).tok.value);
    }
    if (repr == TYPE_BOOL) {
        return wir_const_bool(ref program, eval_const_bool(ref source, node, pos) != 0);
    }
    if (repr == TYPE_CHAR) {
        return wir_const_int(ref program, type_id, UInt128(eval_const_long(ref source, node, pos)));
    }
    if (is_integer_type(repr)) {
        if (global_const && is_narrow_global_integer(repr)) {
            let value = eval_narrow_global_integer(ref source, node, source_type, pos);
            if (value is null) { return NO_WIR_VALUE; }

            let mask = (1L << Long(get_type_bitwidth(repr))) - 1L;

            return wir_const_int(ref program, type_id, UInt128(value & mask));
        }

        let value: UInt128 = eval_const_wide(ref source, node, pos, is_unsigned_integer(repr));
        return wir_const_int(ref program, type_id, wir_truncate_integer(value, get_type_bitwidth(repr)));
    }

    if (repr == TYPE_FLOAT || repr == TYPE_FLOAT32) {
        let value: Float = eval_const_float(ref source, node, pos);
        if (repr == TYPE_FLOAT32) { value = Float(Float32(value)); }

        return wir_const_float(ref program, type_id, value);
    }

    if ((source.array_info_map.lookup(repr) is !null)) {
        return wir_static_array(ref types, ref source, ref program, node, source_type, pos);
    }
    if ((source.struct_id_map.lookup(repr) is !null)) {
        return wir_static_struct(ref types, ref source, ref program, node, source_type, pos);
    }

    return NO_WIR_VALUE;
}
