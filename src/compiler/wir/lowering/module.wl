// src/compiler/wir/lowering/module.wl
import * from "../model.wl"
import * from "../builder.wl"
import * from "../verify.wl"
import * from "types.wl"
import * from "declarations.wl"
import * from "globals.wl"
import * from "functions.wl"
import * from "ownership_runtime.wl"
import * from "target_runtime.wl"
import * from "../../context.wl"
import find_interface_implementation from "../../analysis.wl"
import eval_const_long from "../../constants.wl"
import select_target from "../../target.wl"
import register_extern_library from "../../validation.wl"
import * from "../../../frontend/ast.wl"
import * from "../../../frontend/arena.wl"
import GLOBAL_ERROR_COUNT, throw_overflow_error, throw_extern_error from "../../../frontend/diagnostics.wl"


struct WirLoweringResult(
    program: WirModule,
    errors: Vector(String)
)

func wir_definition_info(ref source: Compiler, node: FunctionDefNode) -> Optional(FuncInfo) {
    let key: String = node.name_tok.value;
    if (key != "main") { key = source.current_package_prefix + key; }

    return source.func_table.lookup(key);
}

func wir_extern_info(ref source: Compiler, node: ExternFuncNode) -> Optional(FuncInfo) {
    let key: String = source.current_package_prefix + node.name_tok.value;
    let info: Optional(FuncInfo) = source.func_table.lookup(key);
    if (!(info is !null)) { info = source.func_table.lookup(node.name_tok.value); }
    if ((info is !null)) { return info; }

    let return_type: Int = resolve_type(ref source, node.ret_type_tok);
    if (return_type == TYPE_AUTO || return_type == TYPE_POISON) {
        return null;
    }

    let argument_types: Vector(Struct) = [];
    let argument_names: Vector(String) = [];

    for (let i: Int = 0; node.params is !null && i < node.params.length(); i++) {
        let parameter: ParamNode = node.params[i];
        let parameter_type: Int = resolve_type(ref source, parameter.type_tok);
        if (parameter_type == TYPE_AUTO || parameter_type == TYPE_POISON || parameter.pass_mode == PARAM_REF) {
            return null;
        }

        argument_types.append(TypeListNode(type=parameter_type, pass_mode=PARAM_VALUE));
        argument_names.append(parameter.name_tok.value);
    }

    let created: FuncInfo = FuncInfo(
        name=node.name_tok.value,
        base_name=node.name_tok.value,
        ret_type=return_type,
        arg_types=argument_types,
        arg_names=argument_names,
        is_varargs=node.is_varargs,
        abi_name=node.abi_name,
        mutates_self=false,
        ann_flags=0,
        compiler_link_name="",
        variadic_param=0,
        default_args=[],
        ref_body=NodeID(0U),
        ref_context=null,
        ref_bindings=null
    );

    source.func_table.put(key, created);
    return created;
}

func wir_declare_extern(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, node: ExternFuncNode) -> Void {
    if (node.abi_name != "C" && node.abi_name != "system") {
        throw_extern_error(node.pos, "Unsupported extern ABI '" + node.abi_name + "'. Expected 'C' or 'system'.");
        return;
    }

    if (node.is_varargs && node.abi_name != "C") {
        throw_extern_error(node.pos, "Variadic extern functions require the C ABI.");
        return;
    }

    register_extern_library(ref source, node.link_name, node.pos);
    for (let param_index: Int = 0; node.params is !null && param_index < node.params.length(); param_index++) {
        let param: ParamNode = node.params[param_index];
        if (param.pass_mode == PARAM_REF) {
            throw_extern_error(param.pos, "Extern functions cannot use reference parameters; declare a pointer parameter instead.");
            return;
        }
    }

    let info: Optional(FuncInfo) = wir_extern_info(ref source, node);
    if (!(info is !null)) {
        types.errors.append("Extern function '" + node.name_tok.value + "' was not registered before WIR lowering");
        return;
    }

    let previous_errors: Int = types.errors.length();
    let function_id: WirFuncID = wir_lower_function_decl(ref types, ref source, ref program, info);
    if (function_id == NO_WIR_FUNC && types.errors.length() > previous_errors) {
        let message: String = types.errors.drop();
        throw_extern_error(node.pos, message);
    }
}

func wir_class_name(source: Compiler, node: ClassDefNode) -> String {
    return source.current_package_prefix + node.name_tok.value;
}

func wir_method_info(ref source: Compiler, class_name: String, node: MethodDefNode) -> Optional(FuncInfo) {
    return source.func_table.lookup(class_name + "_" + method_base_name(ref source, node));
}

func wir_register_enum(ref types: WirTypeMap, ref source: Compiler, node: EnumDefNode) -> Void {
    let name: String = source.current_package_prefix + node.name_tok.value;
    let info: Optional(StructInfo) = source.struct_table.lookup(name);
    if (!(info is !null) || !info.is_enum) {
        types.errors.append("Enum '" + name + "' was not registered before WIR lowering");
        return;
    }

    let meta_info: StructInfo = info;

    let record_fields: Bool = meta_info.fields is null || meta_info.fields.length() == 0;
    let value: Long = 0L;
    for (let i: Int = 0; node.fields is !null && i < node.fields.length(); i++) {
        let field: EnumFieldNode = node.fields[i];
        if (has_node(field.value)) { value = eval_const_long(ref source, field.value, field.pos); }
        if (value < -2147483648L || value > 2147483647L) {
            throw_overflow_error(field.pos, "Value for '" + field.name_tok.value + "' is outside the Int range");
            return;
        }

        types.enum_values.put(name + "." + field.name_tok.value, WirEnumValue(source_type=meta_info.type_id, value=value));
        if record_fields {
            meta_info.fields.append(FieldInfo(name=field.name_tok.value, type=meta_info.type_id, llvm_type="i32", offset=Int(value), is_const=true, default_val=NodeID(0U)));
        }

        value++;
    }
}

func wir_declare_class_methods(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, node: ClassDefNode) -> Void {
    if (node.type_params is !null && node.type_params.length() != 0) {
        return;
    }

    let class_name: String = wir_class_name(source, node);

    for (let i: Int = 0; node.methods is !null && i < node.methods.length(); i++) {
        let method_node: MethodDefNode = get_method_def_node(ref source.arena, node.methods[i]);
        if (method_node.type_params is null || method_node.type_params.length() == 0) {
            let info: Optional(FuncInfo) = wir_method_info(ref source, class_name, method_node);
            if (!(info is !null)) {
                types.errors.append("Method '" + class_name + "." + method_base_name(ref source, method_node) + "' was not registered before WIR lowering");
            } else if (info.compiler_link_name is null || info.compiler_link_name.length() == 0) {
                wir_lower_function_decl(ref types, ref source, ref program, info);
            }
        }
    }
}

func wir_lower_class_methods(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, node: ClassDefNode) -> Void {
    if (node.type_params is !null && node.type_params.length() != 0) {
        return;
    }

    let class_name: String = wir_class_name(source, node);

    for (let i: Int = 0; node.methods is !null && i < node.methods.length(); i++) {
        let method_node: MethodDefNode = get_method_def_node(ref source.arena, node.methods[i]);
        if (method_node.type_params is null || method_node.type_params.length() == 0) {
            let info: Optional(FuncInfo) = wir_method_info(ref source, class_name, method_node);
            if ((info is !null) && (info.ann_flags & FLAG_ANN_INTRINSIC) == 0 && (info.compiler_link_name is null || info.compiler_link_name.length() == 0)) {
                wir_lower_function_body(ref types, ref source, ref program, info, method_node.body);
            }
        }
    }
}

func wir_queue_method_body(ref source: Compiler, fallback: StructInfo, method_info: FuncInfo) -> Void {
    let owner: StructInfo = fallback;
    if (method_info.arg_types is !null && method_info.arg_types.length() != 0) {
        let receiver: TypeListNode = method_info.arg_types[0];
        let declared: Optional(StructInfo) = source.struct_id_map.lookup(get_repr_type(ref source, receiver.type));
        if ((declared is !null) && declared.is_class) { owner = declared; }
    }

    queue_generic_class_method(ref source, owner, method_info.base_name);
}

func wir_declare_concrete_class(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, info: StructInfo) -> Void {
    let i: Int = 0;
    for (; info.vtable is !null && i < info.vtable.length(); i++) {
        let method_info: FuncInfo = info.vtable[i];
        if ((method_info.compiler_link_name is null || method_info.compiler_link_name.length() == 0) && wir_find_function(program, method_info.name) == NO_WIR_FUNC) {
            wir_queue_method_body(ref source, info, method_info);
            wir_lower_function_decl(ref types, ref source, ref program, method_info);
        }
    }

    let special_names: Vector(String) = ["$init", "$deinit"];
    for (i = 0; i < special_names.length(); i++) {
        let method_info: Optional(FuncInfo) = source.func_table.lookup(info.name + "_" + special_names[i]);
        if ((method_info is !null) && (method_info.compiler_link_name is null || method_info.compiler_link_name.length() == 0) && wir_find_function(program, method_info.name) == NO_WIR_FUNC) {
            wir_lower_function_decl(ref types, ref source, ref program, method_info);
        }
    }
}

func wir_emit_class_vtable_info(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, info: StructInfo) -> Void {
    if (!has_struct(info) || !info.is_class) {
        return;
    }

    let name: String = wir_class_vtable_name(info);
    let global_id: WirGlobalID = wir_find_global(program, name);

    let raw_pointer: WirTypeID = wir_opaque_pointer(ref types, ref program);
    let entries: Vector(WirValueID) = [];
    let i: Int = 0;
    while (info.vtable is !null && i < info.vtable.length()) {
        let method_info: FuncInfo = info.vtable[i];
        let function_id: WirFuncID = wir_find_function(program, method_info.name);
        if (function_id == NO_WIR_FUNC) {
            function_id = wir_lower_function_decl(ref types, ref source, ref program, method_info);
        }
        if (function_id == NO_WIR_FUNC) {
            types.errors.append("Vtable entry '" + info.name + "." + method_info.base_name + "' has no WIR function");
            return;
        }

        entries.append(wir_const_address(ref program, raw_pointer, wir_function_value(ref program, function_id), 0L));
        i++;
    }

    let table_type: WirTypeID = wir_dispatch_table_type(ref types, ref program, entries.length());
    let initializer: WirValueID = wir_const_aggregate(ref program, table_type, entries);
    if (global_id == NO_WIR_GLOBAL) {
        wir_add_global(ref program, name, table_type, initializer, WirLinkage.Internal, true);
    } else {
        program.arena.globals[wir_id_index(UInt32(global_id))].initializer = initializer;
    }
}

func wir_emit_class_vtable(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, node: ClassDefNode) -> Void {
    if (node.type_params is !null && node.type_params.length() != 0) {
        return;
    }

    let info = source.struct_table.lookup(wir_class_name(source, node));
    if (info is !null) { wir_emit_class_vtable_info(ref types, ref source, ref program, info); }
}

func wir_emit_interface_tables_info(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, info: StructInfo) -> Void {
    if (!has_struct(info) || !info.is_class) { return; }

    let raw_pointer: WirTypeID = wir_opaque_pointer(ref types, ref program);
    for (let interface_index: Int = 0; info.interfaces is !null && interface_index < info.interfaces.length(); interface_index++) {
        let interface_type: TypeListNode = info.interfaces[interface_index];
        let interface_info: Optional(StructInfo) = source.struct_id_map.lookup(interface_type.type);
        if (!(interface_info is !null) || !interface_info.is_interface) {
            types.errors.append("Class '" + info.name + "' contains an invalid interface entry");
            return;
        }

        let meta_interface_info: StructInfo = interface_info;
        let name: String = wir_interface_table_name(info, meta_interface_info);
        if (wir_find_global(program, name) == NO_WIR_GLOBAL) {
            let entries: Vector(WirValueID) = [];
            for (let method_index: Int = 0; meta_interface_info.vtable is !null && method_index < meta_interface_info.vtable.length(); method_index++) {
                let required: MethodDefNode = meta_interface_info.vtable[method_index];
                let implementation: Optional(FuncInfo) = find_interface_implementation(ref source, info, meta_interface_info, required);
                if ((implementation is !null)) {
                    wir_queue_method_body(ref source, info, implementation);
                }

                let function_id: WirFuncID = NO_WIR_FUNC;

                if ((implementation is !null)) {
                    function_id = wir_find_function(program, implementation.name);
                }
                if (function_id == NO_WIR_FUNC && (implementation is !null)) {
                    function_id = wir_lower_function_decl(ref types, ref source, ref program, implementation);
                }
                if (function_id == NO_WIR_FUNC) {
                    types.errors.append("Interface method '" + meta_interface_info.name + "." + required.name_tok.value + "' has no WIR implementation");
                    return;
                }

                entries.append(wir_const_address(ref program, raw_pointer, wir_function_value(ref program, function_id), 0L));
            }

            let table_type: WirTypeID = wir_dispatch_table_type(ref types, ref program, entries.length());
            wir_add_global(ref program, name, table_type, wir_const_aggregate(ref program, table_type, entries), WirLinkage.Internal, true);
        }
    }
}

func wir_emit_interface_tables(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, node: ClassDefNode) -> Void {
    if (node.type_params is !null && node.type_params.length() != 0) {
        return;
    }

    let info = source.struct_table.lookup(wir_class_name(source, node));
    if (info is !null) { wir_emit_interface_tables_info(ref types, ref source, ref program, info); }
}

func wir_declare_generic_classes(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule) -> Void {
    for (let i: Int = 0; source.generic_class_worklist is !null && i < source.generic_class_worklist.length(); i++) {
        let instance: GenericClassInstance = source.generic_class_worklist[i];
        let info: Optional(StructInfo) = source.struct_id_map.lookup(instance.type_id);
        if (info is null) {
            types.errors.append("Missing generic class metadata");
            return;
        }

        let record: StructInfo = info;
        let previous_bindings: Dict(String, SymbolInfo) = source.generic_bindings;
        let previous: GenericTemplate = use_generic_context(ref source, instance.template, instance.bindings);
        wir_declare_concrete_class(ref types, ref source, ref program, record);
        wir_emit_class_vtable_info(ref types, ref source, ref program, record);
        wir_emit_interface_tables_info(ref types, ref source, ref program, record);
        restore_generic_context(ref source, previous, previous_bindings);
    }
}

func wir_refresh_generic_vtables(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule) -> Void {
    for (let i: Int = 0; source.generic_class_worklist is !null && i < source.generic_class_worklist.length(); i++) {
        let instance: GenericClassInstance = source.generic_class_worklist[i];
        let info: Optional(StructInfo) = source.struct_id_map.lookup(instance.type_id);
        if (info is null) {
            types.errors.append("Missing generic class metadata");
            return;
        }

        let record: StructInfo = info;
        let previous_bindings: Dict(String, SymbolInfo) = source.generic_bindings;
        let previous: GenericTemplate = use_generic_context(ref source, instance.template, instance.bindings);
        wir_emit_class_vtable_info(ref types, ref source, ref program, record);
        wir_emit_interface_tables_info(ref types, ref source, ref program, record);
        restore_generic_context(ref source, previous, previous_bindings);
    }
}

func wir_lower_generic_methods(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule) -> Void {
    for (let i: Int = 0; GLOBAL_ERROR_COUNT == 0 && source.generic_method_worklist is !null && i < source.generic_method_worklist.length(); i++) {
        let instance: GenericMethodInstance = source.generic_method_worklist[i];
        let method_node: MethodDefNode = get_method_def_node(ref source.arena, instance.template.node);
        let previous_bindings: Dict(String, SymbolInfo) = source.generic_bindings;
        let previous: GenericTemplate = use_generic_context(ref source, instance.template, instance.bindings);
        let previous_key: String = source.generic_method_key;
        let previous_depth: Int = source.generic_depth;

        source.generic_method_key = instance.func_key;
        source.generic_depth = instance.depth;
        let method_info: Optional(FuncInfo) = source.func_table.lookup(instance.func_key);
        if ((method_info is !null) && (method_info.ann_flags & FLAG_ANN_INTRINSIC) == 0 && (method_info.compiler_link_name is null || method_info.compiler_link_name.length() == 0)) {
            let function_id: WirFuncID = wir_find_function(program, method_info.name);
            let has_body: Bool = false;
            if (function_id != NO_WIR_FUNC) {
                let function: WirFunction = program.arena.functions[wir_id_index(UInt32(function_id))];
                has_body = function.blocks.length() != 0;
            }

            if (!has_body) {
                wir_lower_function_body(ref types, ref source, ref program, method_info, method_node.body);
            }
        }

        source.generic_depth = previous_depth;
        source.generic_method_key = previous_key;
        restore_generic_context(ref source, previous, previous_bindings);
    }
}

func wir_lower_generic_functions(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule) -> Void {
    for (let i: Int = 0; GLOBAL_ERROR_COUNT == 0 && source.generic_worklist is !null && i < source.generic_worklist.length(); i++) {
        let instance: GenericFuncInstance = source.generic_worklist[i];
        let function_node: FunctionDefNode = get_func_def_node(ref source.arena, instance.template.node);
        let previous_bindings: Dict(String, SymbolInfo) = source.generic_bindings;
        let previous: GenericTemplate = use_generic_context(ref source, instance.template, instance.bindings);
        let previous_key: String = source.generic_func_key;
        let previous_depth: Int = source.generic_depth;

        source.generic_func_key = instance.func_key;
        source.generic_depth = instance.depth;
        let info: Optional(FuncInfo) = source.func_table.lookup(instance.func_key);
        if ((info is !null)) {
            let function_id: WirFuncID = wir_find_function(program, info.name);
            if (function_id == NO_WIR_FUNC) {
                function_id = wir_lower_function_decl(ref types, ref source, ref program, info);
            }

            let has_body: Bool = false;

            if (function_id != NO_WIR_FUNC) {
                let function: WirFunction = program.arena.functions[wir_id_index(UInt32(function_id))];
                has_body = function.blocks.length() != 0;
            }

            if (!has_body) {
                wir_lower_function_body(ref types, ref source, ref program, info, function_node.body);
            }
        }

        source.generic_depth = previous_depth;
        source.generic_func_key = previous_key;
        restore_generic_context(ref source, previous, previous_bindings);
    }
}

func wir_lower_generic_instances(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule) -> Void {
    while (GLOBAL_ERROR_COUNT == 0) {
        let class_count: Int = 0;
        let function_count: Int = 0;
        let method_count: Int = 0;
        if (source.generic_class_worklist is !null) {
            class_count = source.generic_class_worklist.length();
        }
        if (source.generic_worklist is !null) { function_count = source.generic_worklist.length(); }
        if (source.generic_method_worklist is !null) {
            method_count = source.generic_method_worklist.length();
        }

        wir_declare_generic_classes(ref types, ref source, ref program);
        wir_lower_generic_functions(ref types, ref source, ref program);
        wir_lower_generic_methods(ref types, ref source, ref program);
        let next_class_count: Int = 0;
        let next_function_count: Int = 0;
        let next_method_count: Int = 0;

        if (source.generic_class_worklist is !null) {
            next_class_count = source.generic_class_worklist.length();
        }
        if (source.generic_worklist is !null) { next_function_count = source.generic_worklist.length(); }
        if (source.generic_method_worklist is !null) {
            next_method_count = source.generic_method_worklist.length();
        }
        if (class_count == next_class_count && function_count == next_function_count && method_count == next_method_count) {
            break;
        }
    }
}

func wir_declare_root_items(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, root: BlockNode) -> Void {
    for (let i: Int = 0; i < root.stmts.length(); i++) {
        let node: NodeID = root.stmts[i];
        let kind: Int = node_tag(node);
        if (kind == NODE_ENUM_DEF) {
            wir_register_enum(ref types, ref source, get_enum_def_node(ref source.arena, node));
        } else if (kind == NODE_FUNC_DEF) {
            let definition: FunctionDefNode = get_func_def_node(ref source.arena, node);
            if (definition.type_params is null || definition.type_params.length() == 0) {
                let info: Optional(FuncInfo) = wir_definition_info(ref source, definition);
                if (!(info is !null)) {
                    types.errors.append("Function '" + definition.name_tok.value + "' was not registered before WIR lowering");
                } else {
                    wir_lower_function_decl(ref types, ref source, ref program, info);
                }
            }
        } else if (kind == NODE_EXTERN_FUNC) {
            wir_declare_extern(ref types, ref source, ref program, get_extern_func_node(ref source.arena, node));
        } else if (kind == NODE_EXTERN_BLOCK) {
            let block: ExternBlockNode = get_extern_block_node(ref source.arena, node);
            let function_index: Int = 0;
            while (function_index < block.funcs.length()) {
                wir_declare_extern(ref types, ref source, ref program, get_extern_func_node(ref source.arena, block.funcs[function_index]));
                function_index++;
            }
        } else if (kind == NODE_CLASS_DEF) {
            let class_node: ClassDefNode = get_class_def_node(ref source.arena, node);
            wir_declare_class_methods(ref types, ref source, ref program, class_node);
            wir_emit_class_vtable(ref types, ref source, ref program, class_node);
            wir_emit_interface_tables(ref types, ref source, ref program, class_node);
        }
    }
}

func wir_lower_root_items(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule, root: BlockNode) -> Void {
    for (let i: Int = 0; i < root.stmts.length(); i++) {
        let node: NodeID = root.stmts[i];
        let kind: Int = node_tag(node);
        if (kind == NODE_VAR_DECL) {
            wir_lower_global_decl(ref types, ref source, ref program, get_var_decl_node(ref source.arena, node));
        } else if (kind == NODE_FUNC_DEF) {
            let definition: FunctionDefNode = get_func_def_node(ref source.arena, node);
            if (definition.type_params is null || definition.type_params.length() == 0) {
                let info: Optional(FuncInfo) = wir_definition_info(ref source, definition);
                if ((info is !null) && (info.ann_flags & FLAG_ANN_INTRINSIC) == 0) {
                    wir_lower_function_body(ref types, ref source, ref program, info, definition.body);
                }
            }
        } else if (kind == NODE_CLASS_DEF) {
            wir_lower_class_methods(ref types, ref source, ref program, get_class_def_node(ref source.arena, node));
        }
    }
}

func wir_verify_lowering(ref types: WirTypeMap, program: WirModule, verbose: Bool = false) -> Void {
    if (types.errors.length() != 0) {
        return;
    }

    let verify_errors: Vector(String) = verify_wir(program, verbose);
    let i: Int = 0;
    while (i < verify_errors.length()) {
        types.errors.append(verify_errors[i]);
        i++;
    }
}

func wir_emit_required_runtime(ref types: WirTypeMap, ref source: Compiler, ref program: WirModule) -> Void {
    if (!wir_module_uses_opcode(ref program, WirOpcode.Retain) && !wir_module_uses_opcode(ref program, WirOpcode.Release)) {
        return;
    }

    let deallocator: Optional(FuncInfo) = wir_compiler_link_function(ref source, "memory_free");
    if (!(deallocator is !null)) { return; }

    let deallocator_id: WirFuncID = wir_find_function(program, deallocator.name);
    if (deallocator_id == NO_WIR_FUNC) {
        deallocator_id = wir_lower_function_decl(ref types, ref source, ref program, deallocator);
    }
    if (deallocator_id == NO_WIR_FUNC) {
        types.errors.append("ARC could not lower the memory_free compiler link");
        return;
    }

    wir_emit_ownership_runtime(ref program, deallocator_id, TYPE_STRING);
}

func wir_lower_program(ref source: Compiler, modules: Vector(ParsedModule), target: String, pointer_bits: Int, verbose: Bool = false) -> WirLoweringResult {
    let program: WirModule = new_wir_module(target, pointer_bits);
    program.is_shared = source.is_shared;
    let types: WirTypeMap = new_wir_type_map();
    if (!select_target(target)) {
        types.errors.append("Unsupported WIR target '" + target + "'");
        return WirLoweringResult(program=program, errors=types.errors);
    }

    if verbose {
        print("Declaring WIR symbols");
    }

    let i: Int = 0;
    while (i < modules.length()) {
        let module: ParsedModule = modules[i];
        set_module_context(ref source, module);
        if (!has_node(module.ast) || node_tag(module.ast) != NODE_BLOCK) {
            types.errors.append("Module '" + module.path + "' has no root block");
        } else {
            wir_declare_root_items(ref types, ref source, ref program, get_block_node(ref source.arena, module.ast));
        }

        i++;
    }

    wir_declare_generic_classes(ref types, ref source, ref program);
    wir_emit_failure_runtime(ref types, ref source, ref program);

    if verbose { print("Lowering WIR bodies"); }

    i = 0;
    while (i < modules.length()) {
        let module: ParsedModule = modules[i];
        set_module_context(ref source, module);
        if (has_node(module.ast) && node_tag(module.ast) == NODE_BLOCK) {
            wir_lower_root_items(ref types, ref source, ref program, get_block_node(ref source.arena, module.ast));
        }

        i++;
    }

    if verbose {
        print("Lowering generic WIR instances");
    }

    wir_lower_generic_instances(ref types, ref source, ref program);
    // a failed instantiation already has a source diagnostic. Do not verify the
    // half-built function and replace it with a list of backend errors.
    if (GLOBAL_ERROR_COUNT > 0) {
        return WirLoweringResult(program=program, errors=[]);
    }
    wir_refresh_generic_vtables(ref types, ref source, ref program);

    if verbose {
        print("Emitting WIR runtime");
    }

    wir_emit_required_runtime(ref types, ref source, ref program);
    wir_emit_target_runtime(ref source, ref program, types.errors);
    if verbose {
        print("Verifying WIR");
    }

    wir_verify_lowering(ref types, program, verbose);
    return WirLoweringResult(program=program, errors=types.errors);
}

func wir_lower_module(ref source: Compiler, root_node: NodeID, target: String, pointer_bits: Int) -> WirLoweringResult {
    let program: WirModule = new_wir_module(target, pointer_bits);
    let types: WirTypeMap = new_wir_type_map();
    if (!select_target(target)) {
        types.errors.append("Unsupported WIR target '" + target + "'");
        return WirLoweringResult(program=program, errors=types.errors);
    }

    if (!has_node(root_node) || node_tag(root_node) != NODE_BLOCK) {
        types.errors.append("WIR module root is not a block");
        return WirLoweringResult(program=program, errors=types.errors);
    }

    let root: BlockNode = get_block_node(ref source.arena, root_node);
    wir_declare_root_items(ref types, ref source, ref program, root);
    wir_emit_failure_runtime(ref types, ref source, ref program);
    wir_lower_root_items(ref types, ref source, ref program, root);
    if (GLOBAL_ERROR_COUNT > 0) {
        return WirLoweringResult(program=program, errors=[]);
    }
    wir_emit_required_runtime(ref types, ref source, ref program);
    wir_emit_target_runtime(ref source, ref program, types.errors);
    wir_verify_lowering(ref types, program);

    return WirLoweringResult(program=program, errors=types.errors);
}
