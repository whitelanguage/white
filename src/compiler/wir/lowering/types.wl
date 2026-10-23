// src/compiler/wir/lowering/types.wl
import * from "../model.wl"
import * from "../builder.wl"
import wir_layout_type, wir_invalid_type_layout from "../layout.wl"
import * from "../../context.wl"
import PARAM_VALUE, PARAM_REF from "../../../frontend/ast.wl"
import throw_type_error from "../../../frontend/diagnostics.wl"


struct WirTypeMap(
    cache: Vector(WirTypeID),
    layout_states: Vector(Int),
    layouts: Vector(WirTypeLayout),
    layout_revision: Int,
    errors: Vector(String),
    opaque_pointer: WirTypeID,
    string_type: WirTypeID,
    string_record: WirTypeID,
    string_object: WirTypeID,
    string_values: Dict(String, WirValueID),
    string_count: Int,
    error_type: WirTypeID,
    enum_values: Dict(String, WirEnumValue)
)

struct WirEnumValue(source_type: Int, value: Long)

func new_wir_type_map() -> WirTypeMap {
    return WirTypeMap(
        cache=[], layout_states=[], layouts=[], layout_revision=-1, errors=[],
        opaque_pointer=NO_WIR_TYPE, string_type=NO_WIR_TYPE,
        string_record=NO_WIR_TYPE, string_object=NO_WIR_TYPE,
        string_values=Dict(), string_count=0,
        error_type=NO_WIR_TYPE, enum_values=Dict()
    );
}

func wir_lowering_layout(ref types: WirTypeMap, program: WirModule, type_id: WirTypeID) -> WirTypeLayout {
// completing a forward declaration invalidates layouts that depend on it
    if (types.layout_revision != program.arena.type_revision) {
        let i = 0;
        while (i < types.layout_states.length()) {
            types.layout_states[i] = 0;
            i++;
        }
        types.layout_revision = program.arena.type_revision;
    }
    while (types.layouts.length() < program.arena.types.length()) {
        types.layout_states.append(0);
        types.layouts.append(wir_invalid_type_layout());
    }
    return wir_layout_type(program, type_id, types.layout_states, types.layouts);
}

func wir_prepare_type_slot(ref types: WirTypeMap, source_type: Int) -> Void {
    while (types.cache.length() <= source_type) { types.cache.append(NO_WIR_TYPE); }
}

func wir_cached_type(ref types: WirTypeMap, source_type: Int) -> WirTypeID {
    if (source_type < 0 || source_type >= types.cache.length()) { return NO_WIR_TYPE; }
    return types.cache[source_type];
}

func wir_cache_type(ref types: WirTypeMap, source_type: Int, type_id: WirTypeID) -> WirTypeID {
    wir_prepare_type_slot(ref types, source_type);
    types.cache[source_type] = type_id;
    return type_id;
}

func wir_type_failure(ref types: WirTypeMap, source_type: Int, context: String = "") -> WirTypeID {
    let suffix: String = "";
    if (context.length() != 0) { suffix = " for " + context; }
    types.errors.append("Cannot lower White type id " + source_type + " to WIR" + suffix);
    return NO_WIR_TYPE;
}

func wir_opaque_pointer(ref types: WirTypeMap, ref program: WirModule) -> WirTypeID {
    if (types.opaque_pointer == NO_WIR_TYPE) {
        types.opaque_pointer = wir_pointer_type(ref program, program.void_type);
    }
    return types.opaque_pointer;
}

func wir_callable_signature(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, source_type: Int, signature: SymbolInfo, with_context: Bool = false) -> WirTypeID {
    if (signature.type <= 0) {
        types.errors.append("Callable type " + source_type + " has no resolved return type during WIR lowering");
        return NO_WIR_TYPE;
    }
    let result: WirTypeID = wir_lower_source_type(ref types, ref source, ref program, signature.type);
    if (result == NO_WIR_TYPE) { return NO_WIR_TYPE; }

    let parameters: Vector(WirTypeID) = [];
    if with_context {
        parameters.append(wir_opaque_pointer(ref types, ref program));
    }
    let i: Int = 0;
    while (signature.func_arg_types is !null && i < signature.func_arg_types.length()) {
        let parameter: TypeListNode = signature.func_arg_types[i];
        if (parameter.type <= 0) {
            types.errors.append("Parameter " + i + " of callable type " + source_type + " has no resolved type during WIR lowering");
            return NO_WIR_TYPE;
        }
        let type_id: WirTypeID = wir_lower_source_type(ref types, ref source, ref program, parameter.type);
        if (type_id == NO_WIR_TYPE) { return NO_WIR_TYPE; }
        if (parameter.pass_mode == PARAM_REF) {
            type_id = wir_pointer_type(ref program, type_id);
        } else if (parameter.pass_mode != PARAM_VALUE) {
            types.errors.append("Unknown parameter passing mode " + parameter.pass_mode + " in callable type " + source_type);
            return NO_WIR_TYPE;
        }
        parameters.append(type_id);
        i++;
    }
    return wir_function_type(ref program, parameters, result, false, WirABI.White);
}

func wir_string_record(ref types: WirTypeMap, ref program: WirModule) -> WirTypeID {
    if (types.string_record != NO_WIR_TYPE) { return types.string_record; }
    let record: WirTypeID = wir_declare_struct(ref program, "$String");
    let byte: WirTypeID = wir_unsigned_int_type(ref program, 8);
    let int_type: WirTypeID = wir_signed_int_type(ref program, 32);
    wir_define_struct(ref program, record, [wir_pointer_type(ref program, byte), int_type, int_type]);
    types.string_record = record;
    return record;
}

func wir_string_layout(ref types: WirTypeMap, ref program: WirModule) -> WirTypeID {
    if (types.string_type != NO_WIR_TYPE) { return types.string_type; }
    let record: WirTypeID = wir_string_record(ref types, ref program);
    types.string_type = wir_pointer_type(ref program, record);
    return types.string_type;
}

func wir_string_object_layout(ref types: WirTypeMap, ref program: WirModule) -> WirTypeID {
    if (types.string_object != NO_WIR_TYPE) { return types.string_object; }
    let int_type: WirTypeID = wir_signed_int_type(ref program, 32);
    types.string_object = wir_struct_type(ref program, [int_type, int_type, wir_string_record(ref types, ref program)]);
    return types.string_object;
}

func wir_error_layout(ref types: WirTypeMap, ref program: WirModule) -> WirTypeID {
    if (types.error_type != NO_WIR_TYPE) { return types.error_type; }
    let record: WirTypeID = wir_declare_struct(ref program, "$Error");
    wir_define_struct(ref program, record, [wir_unsigned_int_type(ref program, 64), wir_signed_int_type(ref program, 32)]);
    types.error_type = record;
    return record;
}

func wir_dispatch_table_type(ref types: WirTypeMap, ref program: WirModule, length: Int) -> WirTypeID {
    return wir_array_type(ref program, wir_opaque_pointer(ref types, ref program), UIntSize(length));
}

func wir_class_vtable_name(info: StructInfo) -> String {
    if (info.vtable_name is !null && info.vtable_name.length() > 0) {
        if (info.vtable_name[0] == '@') {
            return info.vtable_name.slice(1, info.vtable_name.length());
        }
        return info.vtable_name;
    }
    return "vtable." + info.name;
}

func wir_interface_table_name(class_info: StructInfo, interface_info: StructInfo) -> String {
    return "itable." + class_info.name + "." + interface_info.name;
}

func wir_lower_struct_type(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, source_type: Int, info: StructInfo) -> WirTypeID {
    if (info.is_enum) {
        return wir_cache_type(ref types, source_type, wir_signed_int_type(ref program, 32));
    }

    let record: WirTypeID = wir_declare_struct(ref program, info.name);
    let result: WirTypeID = record;
    if (info.is_class) { result = wir_pointer_type(ref program, record); }
    wir_cache_type(ref types, source_type, result);

    let fields: Vector(WirTypeID) = [];
    if (info.is_interface) {
        fields.append(wir_opaque_pointer(ref types, ref program));
        let method_count: Int = 0;
        if (info.vtable is !null) { method_count = info.vtable.length(); }
        fields.append(wir_pointer_type(ref program, wir_dispatch_table_type(ref types, ref program, method_count)));
    } else {
        let i: Int = 0;
        while (info.fields is !null && i < info.fields.length()) {
            let field: FieldInfo = info.fields[i];
            let field_type: WirTypeID = NO_WIR_TYPE;
            if (field.name == "_vptr" && field.type == TYPE_VOID) {
                let method_count: Int = 0;
                if (info.vtable is !null) { method_count = info.vtable.length(); }
                field_type = wir_pointer_type(ref program, wir_dispatch_table_type(ref types, ref program, method_count));
            } else {
                if (field.type <= 0) {
                    types.errors.append("Field '" + info.name + "." + field.name + "' has no resolved type during WIR lowering");
                    return result;
                }
                field_type = wir_lower_source_type(ref types, ref source, ref program, field.type);
            }
            if (field_type == NO_WIR_TYPE) { return result; }
            fields.append(field_type);
            i++;
        }
        if (fields.length() == 0) {
            fields.append(wir_unsigned_int_type(ref program, 8));
        }
    }
    wir_define_struct(ref program, record, fields);
    return result;
}

func wir_lower_array_type(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, source_type: Int, info: ArrayInfo) -> WirTypeID {
    let element: WirTypeID = wir_lower_source_type(ref types, ref source, ref program, info.base_type);
    if (element == NO_WIR_TYPE) { return NO_WIR_TYPE; }
    if (info.size >= 0) {
        return wir_cache_type(ref types, source_type, wir_array_type(ref program, element, UIntSize(info.size)));
    }

    let size_type: WirTypeID = wir_unsigned_int_type(ref program, program.pointer_bits);
    let pointer: WirTypeID = wir_pointer_type(ref program, element);
    let fields: Vector(WirTypeID) = [size_type, size_type, wir_opaque_pointer(ref types, ref program), wir_pointer_type(ref program, pointer), wir_pointer_type(ref program, size_type)];
    let record: WirTypeID = wir_struct_type(ref program, fields);
    return wir_cache_type(ref types, source_type, wir_pointer_type(ref program, record));
}

func wir_union_storage(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, source_type: Int) -> WirTypeID {
// use an aligned integer array so payload addresses work for every member
    let layout: UnionLayout = get_union_layout(ref source, source_type);
    if (!layout.valid) { return NO_WIR_TYPE; }

    let tag: WirTypeID = wir_unsigned_int_type(ref program, 32);
    let carrier: WirTypeID = wir_lower_source_type(ref types, ref source, ref program, layout.payload_type);
    if (carrier == NO_WIR_TYPE) { return NO_WIR_TYPE; }

    let payload: WirTypeID = wir_array_type(ref program, carrier, UIntSize(layout.payload_count));

    return wir_struct_type(ref program, [tag, payload]);
}

func wir_lower_source_type(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, source_type: Int) -> WirTypeID {
    if (source_type <= 0) {
        return wir_type_failure(ref types, source_type, "module '" + source.current_package_prefix + "'");
    }

    let cached: WirTypeID = wir_cached_type(ref types, source_type);
    if (cached != NO_WIR_TYPE) { return cached; }

    let union: Bool = is_union_type(ref source, source_type);
    if (union) {
        return wir_cache_type(ref types, source_type, wir_union_storage(ref types, ref source, ref program, source_type));
    }

    let result: WirTypeID = NO_WIR_TYPE;
    if (source_type == TYPE_VOID) { result = program.void_type; }
    else if (source_type == TYPE_BOOL) { result = program.bool_type; }
    else if (source_type == TYPE_BYTE) {
        result = wir_unsigned_int_type(ref program, 8);
    }
    else if (source_type == TYPE_INT8) {
        result = wir_signed_int_type(ref program, 8);
    }
    else if (source_type == TYPE_INT16) {
        result = wir_signed_int_type(ref program, 16);
    }
    else if (source_type == TYPE_INT) {
        result = wir_signed_int_type(ref program, 32);
    }
    else if (source_type == TYPE_LONG) {
        result = wir_signed_int_type(ref program, 64);
    }
    else if (source_type == TYPE_INT128) {
        result = wir_signed_int_type(ref program, 128);
    }
    else if (source_type == TYPE_UINT16) {
        result = wir_unsigned_int_type(ref program, 16);
    }
    else if (source_type == TYPE_UINT32 || source_type == TYPE_CHAR) {
        result = wir_unsigned_int_type(ref program, 32);
    }
    else if (source_type == TYPE_UINT64) {
        result = wir_unsigned_int_type(ref program, 64);
    }
    else if (source_type == TYPE_UINT128) {
        result = wir_unsigned_int_type(ref program, 128);
    }
    else if (source_type == TYPE_INTSIZE) {
        result = wir_signed_int_type(ref program, program.pointer_bits);
    }
    else if (source_type == TYPE_UINTSIZE) {
        result = wir_unsigned_int_type(ref program, program.pointer_bits);
    }
    else if (source_type == TYPE_FLOAT32) {
        result = wir_float_type(ref program, 32);
    }
    else if (source_type == TYPE_FLOAT) {
        result = wir_float_type(ref program, 64);
    }
    else if (source_type == TYPE_STRING) {
        result = wir_string_layout(ref types, ref program);
    }
    else if (source_type == TYPE_ANY_ERROR) {
        result = wir_error_layout(ref types, ref program);
    }
    else if (source_type == TYPE_ANYPTR || source_type == TYPE_NULLPTR || source_type == TYPE_NULL) {
        result = wir_opaque_pointer(ref types, ref program);
    }
    else if (source_type == TYPE_GENERIC_ENUM) {
        result = wir_signed_int_type(ref program, 32);
    }
    else if (source_type == TYPE_GENERIC_STRUCT || source_type == TYPE_GENERIC_CLASS || source_type == TYPE_GENERIC_FUNCTION || source_type == TYPE_GENERIC_METHOD) {
        result = wir_opaque_pointer(ref types, ref program);
    }

    if (result != NO_WIR_TYPE) {
        return wir_cache_type(ref types, source_type, result);
    }

    if (source.named_type_ids is !null) {
        let named: Optional(NamedTypeInfo) = source.named_type_ids.lookup(source_type);
        if ((named is !null)) {
            result = wir_lower_source_type(ref types, ref source, ref program, named.underlying_type);
            if (result != NO_WIR_TYPE) {
                return wir_cache_type(ref types, source_type, result);
            }

            return NO_WIR_TYPE;
        }
    }

    if (source.ptr_base_map is !null) {
        let pointer: Optional(SymbolInfo) = source.ptr_base_map.lookup(source_type);
        if ((pointer is !null)) {
            let element: WirTypeID = wir_lower_source_type(ref types, ref source, ref program, pointer.type);
            if (element == NO_WIR_TYPE) { return NO_WIR_TYPE; }

            return wir_cache_type(ref types, source_type, wir_pointer_type(ref program, element));
        }
    }

    if (source.array_info_map is !null) {
        let array: Optional(ArrayInfo) = source.array_info_map.lookup(source_type);
        if ((array is !null)) {
            return wir_lower_array_type(ref types, ref source, ref program, source_type, array);
        }
    }

    if (source.vector_base_map is !null) {
        let vector: Optional(SymbolInfo) = source.vector_base_map.lookup(source_type);
        if ((vector is !null)) {
            let element: WirTypeID = wir_lower_source_type(ref types, ref source, ref program, vector.type);
            if (element == NO_WIR_TYPE) { return NO_WIR_TYPE; }

            let size_type: WirTypeID = wir_unsigned_int_type(ref program, program.pointer_bits);
            let record: WirTypeID = wir_struct_type(ref program, [size_type, size_type, wir_pointer_type(ref program, element)]);

            return wir_cache_type(ref types, source_type, wir_pointer_type(ref program, record));
        }
    }

    if (source.fallible_base_map is !null) {
        let fallible: Optional(SymbolInfo) = source.fallible_base_map.lookup(source_type);
        if ((fallible is !null)) {
            let fields: Vector(WirTypeID) = [program.bool_type, wir_error_layout(ref types, ref program)];
            if (fallible.type != TYPE_VOID) {
                let value: WirTypeID = wir_lower_source_type(ref types, ref source, ref program, fallible.type);
                if (value == NO_WIR_TYPE) { return NO_WIR_TYPE; }

                fields.append(value);
            }

            return wir_cache_type(ref types, source_type, wir_struct_type(ref program, fields));
        }
    }

    if (source.func_ret_map is !null) {
        let function: Optional(SymbolInfo) = source.func_ret_map.lookup(source_type);
        if ((function is !null)) {
            return wir_cache_type(ref types, source_type, wir_opaque_pointer(ref types, ref program));
        }
    }

    if (source.method_ret_map is !null && (source.method_ret_map.lookup(source_type) is !null)) {
        return wir_cache_type(ref types, source_type, wir_opaque_pointer(ref types, ref program));
    }
    if (source.struct_id_map is !null) {
        let info: Optional(StructInfo) = source.struct_id_map.lookup(source_type);
        if ((info is !null)) {
            return wir_lower_struct_type(ref types, ref source, ref program, source_type, info);
        }
    }

    if (source_type == TYPE_AUTO || source_type == TYPE_POISON) {
        return wir_type_failure(ref types, source_type);
    }

    return wir_type_failure(ref types, source_type);
}
