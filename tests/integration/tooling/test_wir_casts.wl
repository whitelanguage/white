// Test: WIR_CASTS
// File: tests/integration/tooling/test_wir_casts.wl
// Focus: Preserving validated numeric widening in returns and binary expressions.

import * from "../../../src/compiler/context.wl"
import * from "../../../src/frontend/ast.wl"
import * from "../../../src/frontend/arena.wl"
import * from "../../../src/frontend/tokens.wl"
import Position from "../../../src/frontend/diagnostics.wl"
import * from "../../../src/compiler/wir/model.wl"
import * from "../../../src/compiler/wir/builder.wl"
import * from "../../../src/compiler/wir/verify.wl"
import * from "../../../src/compiler/wir/print.wl"
import WirLLVMResult, emit_wir_llvm from "../../../src/compiler/wir/backend/llvm.wl"
import * from "../../../src/compiler/wir/lowering/types.wl"
import * from "../../../src/compiler/wir/lowering/state.wl"
import * from "../../../src/compiler/wir/lowering/ownership.wl"
import * from "../../../src/compiler/wir/lowering/functions.wl"
import new_fixture_compiler from "../../fixtures/tooling/compiler.wl"

func cast_position() -> Position {
    return Position(idx=0, ln=1, col=1, text="", fn="memory.wl");
}

func cast_token(kind: Int, value: String) -> Token {
    return Token(type=kind, value=value, line=1, col=1);
}

func cast_access(arena: AstArena, name: String, pos: Position) -> NodeID {
    return add_var_access_node(ref arena, VarAccessNode(type=NODE_VAR_ACCESS, name_tok=cast_token(TOK_IDENTIFIER, name), pos=pos));
}

func cast_contains(text: String, needle: String) -> Bool {
    let start: Int = 0;
    while (start + needle.length() <= text.length()) {
        let offset: Int = 0;
        while (offset < needle.length() && text[start + offset] == needle[offset]) { offset++; }

        if (offset == needle.length()) { return true; }

        start++;
    }

    return needle.length() == 0;
}

func check_return_cast() -> Bool {
    let source: Compiler = new_fixture_compiler()?;
    catch(err) { return false; }

    source.arena = new_ast_arena();
    source.ptr_base_map = Dict();
    let pos: Position = cast_position();
    let result: NodeID = add_return_node(ref source.arena, ReturnNode(type=NODE_RETURN, value=cast_access(source.arena, "value", pos), pos=pos));
    let body: NodeID = add_block_node(ref source.arena, BlockNode(type=NODE_BLOCK, stmts=[result]));
    let args: Vector(Struct) = [TypeListNode(type=TYPE_INT, pass_mode=PARAM_VALUE)];
    let info: FuncInfo = FuncInfo(name="widen", base_name="widen", ret_type=TYPE_LONG, arg_types=args, arg_names=["value"], is_varargs=false, abi_name="", ann_flags=0, compiler_link_name="", mutates_self=false, variadic_param=0, default_args=[], ref_body=NodeID(0U), ref_context=null, ref_bindings=null);
    let program: WirModule = new_wir_module("x86_64-pc-windows-msvc", 64);
    let types: WirTypeMap = new_wir_type_map();

    wir_lower_function_body(ref types, ref source, ref program, info, body);
    if (types.errors.length() != 0) { return false; }

    let errors: Vector(String) = verify_wir(program);
    if (errors.length() != 0) { return false; }

    let text: String = print_wir(program)?;
    catch(err) { return false; }

    let expected: String = "internal func @widen(%value:i32) -> i64 {\n^entry:\n    %value.addr:ptr<i32> = alloca i32\n    store %value, %value.addr\n    %3:i32 = load %value.addr\n    %4:i64 = sext %3\n    ret %4\n}\n";

    return text == expected;
}

func check_binary_cast() -> Bool {
    let source: Compiler = new_fixture_compiler()?;
    catch(err) { return false; }

    source.arena = new_ast_arena();
    source.ptr_base_map = Dict();
    let pos: Position = cast_position();
    let sum: NodeID = add_binop_node(ref source.arena, BinOpNode(type=NODE_BINOP, left=cast_access(source.arena, "a", pos), op_tok=cast_token(TOK_PLUS, "+"), right=cast_access(source.arena, "b", pos), pos=pos));
    let result: NodeID = add_return_node(ref source.arena, ReturnNode(type=NODE_RETURN, value=sum, pos=pos));
    let body: NodeID = add_block_node(ref source.arena, BlockNode(type=NODE_BLOCK, stmts=[result]));
    let args: Vector(Struct) = [TypeListNode(type=TYPE_INT, pass_mode=PARAM_VALUE), TypeListNode(type=TYPE_LONG, pass_mode=PARAM_VALUE)];
    let info: FuncInfo = FuncInfo(name="add_wide", base_name="add_wide", ret_type=TYPE_LONG, arg_types=args, arg_names=["a", "b"], is_varargs=false, abi_name="", ann_flags=0, compiler_link_name="", mutates_self=false, variadic_param=0, default_args=[], ref_body=NodeID(0U), ref_context=null, ref_bindings=null);
    let program: WirModule = new_wir_module("x86_64-pc-windows-msvc", 64);
    let types: WirTypeMap = new_wir_type_map();

    wir_lower_function_body(ref types, ref source, ref program, info, body);
    if (types.errors.length() != 0) { return false; }

    let errors: Vector(String) = verify_wir(program);
    if (errors.length() != 0) { return false; }

    let text: String = print_wir(program)?;
    catch(err) { return false; }

    let expected: String = "internal func @add_wide(%a:i32, %b:i64) -> i64 {\n^entry:\n    %a.addr:ptr<i32> = alloca i32\n    store %a, %a.addr\n    %b.addr:ptr<i64> = alloca i64\n    store %b, %b.addr\n    %5:i32 = load %a.addr\n    %6:i64 = load %b.addr\n    %7:i64 = sext %5\n    %8:i64 = add %7, %6\n    ret %8\n}\n";

    return text == expected;
}

func cast_result_opcode(program: WirModule, value_id: WirValueID) -> WirOpcode {
    let value: WirValue = program.arena.values[wir_id_index(UInt32(value_id))];
    return program.arena.instructions[wir_id_index(value.owner)].opcode;
}

func check_low_level_casts() -> Bool {
    let program: WirModule = new_wir_module("x86_64-pc-windows-msvc", 64);
    let i8: WirTypeID = wir_signed_int_type(ref program, 8);
    let u8: WirTypeID = wir_unsigned_int_type(ref program, 8);
    let i32: WirTypeID = wir_signed_int_type(ref program, 32);
    let u32: WirTypeID = wir_unsigned_int_type(ref program, 32);
    let i64: WirTypeID = wir_signed_int_type(ref program, 64);
    let u64: WirTypeID = wir_unsigned_int_type(ref program, 64);
    let f32: WirTypeID = wir_float_type(ref program, 32);
    let f64: WirTypeID = wir_float_type(ref program, 64);
    let p8: WirTypeID = wir_pointer_type(ref program, u8);
    let p32: WirTypeID = wir_pointer_type(ref program, i32);
    let function_id: WirFuncID = wir_add_function(ref program, "casts", [], program.void_type, false, WirLinkage.Internal, WirABI.White);
    let block: WirBlockID = wir_add_block(ref program, function_id, "entry", []);

    let signed_value: WirValueID = wir_const_int(ref program, i8, UInt128(1U));
    let unsigned_value: WirValueID = wir_const_int(ref program, u8, UInt128(1U));
    let signed_word: WirValueID = wir_const_int(ref program, i32, UInt128(1U));
    let unsigned_word: WirValueID = wir_const_int(ref program, u32, UInt128(1U));
    let signed_long: WirValueID = wir_const_int(ref program, i64, UInt128(1U));
    let unsigned_long: WirValueID = wir_const_int(ref program, u64, UInt128(1U));
    let narrow_float: WirValueID = wir_const_float(ref program, f32, 1.0);
    let wide_float: WirValueID = wir_const_float(ref program, f64, 1.0);
    let pointer: WirValueID = wir_null(ref program, p8);

    if (cast_result_opcode(program, wir_cast(ref program, block, signed_value, i64, "", no_wir_location())) != WirOpcode.SignExtend) { return false; }
    if (cast_result_opcode(program, wir_cast(ref program, block, unsigned_value, i64, "", no_wir_location())) != WirOpcode.ZeroExtend) { return false; }
    if (cast_result_opcode(program, wir_cast(ref program, block, signed_long, i8, "", no_wir_location())) != WirOpcode.Truncate) { return false; }
    if (cast_result_opcode(program, wir_cast(ref program, block, narrow_float, f64, "", no_wir_location())) != WirOpcode.FloatExtend) { return false; }
    if (cast_result_opcode(program, wir_cast(ref program, block, wide_float, f32, "", no_wir_location())) != WirOpcode.FloatTruncate) { return false; }
    if (cast_result_opcode(program, wir_cast(ref program, block, signed_word, f64, "", no_wir_location())) != WirOpcode.SignedIntToFloat) { return false; }
    if (cast_result_opcode(program, wir_cast(ref program, block, unsigned_word, f64, "", no_wir_location())) != WirOpcode.UnsignedIntToFloat) { return false; }
    if (cast_result_opcode(program, wir_cast(ref program, block, wide_float, i32, "", no_wir_location())) != WirOpcode.FloatToSignedInt) { return false; }
    if (cast_result_opcode(program, wir_cast(ref program, block, wide_float, u32, "", no_wir_location())) != WirOpcode.FloatToUnsignedInt) { return false; }
    if (cast_result_opcode(program, wir_cast(ref program, block, signed_word, u32, "", no_wir_location())) != WirOpcode.Bitcast) { return false; }
    if (cast_result_opcode(program, wir_cast(ref program, block, pointer, p32, "", no_wir_location())) != WirOpcode.Bitcast) { return false; }
    if (cast_result_opcode(program, wir_cast(ref program, block, pointer, u64, "", no_wir_location())) != WirOpcode.PointerToInt) { return false; }
    if (cast_result_opcode(program, wir_cast(ref program, block, unsigned_long, p8, "", no_wir_location())) != WirOpcode.IntToPointer) { return false; }

    wir_return(ref program, block, NO_WIR_VALUE, no_wir_location());
    let errors: Vector(String) = verify_wir(program);

    return errors.length() == 0;
}

func check_checked_cast() -> Bool {
    let source: Compiler = new_fixture_compiler()?;
    catch(err) { return false; }

    source.arena = new_ast_arena();
    source.ptr_base_map = Dict();
    let pos: Position = cast_position();
    let callee: NodeID = cast_access(source.arena, "Byte", pos);
    let argument: NodeID = cast_access(source.arena, "value", pos);
    let call: NodeID = add_call_node(ref source.arena, CallNode(type=NODE_CALL, callee=callee, args=[ArgNode(val=argument, name="", is_spread=false)], type_args=[], pos=pos, preserve_fallible=false));
    let result: NodeID = add_return_node(ref source.arena, ReturnNode(type=NODE_RETURN, value=call, pos=pos));
    let body: NodeID = add_block_node(ref source.arena, BlockNode(type=NODE_BLOCK, stmts=[result]));
    let args: Vector(Struct) = [TypeListNode(type=TYPE_INT, pass_mode=PARAM_VALUE)];
    let info: FuncInfo = FuncInfo(name="checked_byte", base_name="checked_byte", ret_type=TYPE_BYTE, arg_types=args, arg_names=["value"], is_varargs=false, abi_name="", ann_flags=0, compiler_link_name="", mutates_self=false, variadic_param=0, default_args=[], ref_body=NodeID(0U), ref_context=null, ref_bindings=null);

    let program: WirModule = new_wir_module("x86_64-pc-windows-msvc", 64);
    let types: WirTypeMap = new_wir_type_map();
    wir_lower_function_body(ref types, ref source, ref program, info, body);
    if (types.errors.length() != 0) { return false; }

    let errors: Vector(String) = verify_wir(program);
    if (errors.length() != 0) { return false; }

    let text: String = print_wir(program)?;
    catch(err) { return false; }

    if (!cast_contains(text, "br ") || !cast_contains(text, "trap") || !cast_contains(text, "trunc")) { return false; }

    let emitted: WirLLVMResult = emit_wir_llvm(program)?;
    catch(err) { return false; }

    if (emitted.errors.length() != 0) { return false; }
    if (!cast_contains(emitted.text, "declare void @llvm.trap()") || !cast_contains(emitted.text, "call void @llvm.trap()") || !cast_contains(emitted.text, "unreachable")) { return false; }

    return true;
}

func check_fallible_cast() -> Bool {
    let source: Compiler = new_fixture_compiler()?;
    catch(err) { return false; }

    source.arena = new_ast_arena();
    source.ptr_base_map = Dict();
    source.array_info_map = Dict();
    source.vector_base_map = Dict();
    source.fallible_cache = Dict();
    source.fallible_base_map = Dict();
    source.func_ret_map = Dict();
    source.method_ret_map = Dict();
    source.generic_type_names = Dict();
    source.struct_id_map = Dict();
    source.error_types = [];
    source.type_counter = 100;

    let error_type: Int = 150;
    let error_fields: Vector(Struct) = [FieldInfo(name="Overflow", type=error_type, llvm_type="i32", offset=8, is_const=false, default_val=NodeID(0U))];
    let error_info: StructInfo = StructInfo(name="Error", type_id=error_type, fields=error_fields, compiler_link_name="Error", is_enum=true, is_error=true, llvm_name="", init_body=NodeID(0U), is_class=false, vtable_name="", parent_id=0, vtable=[], ann_flags=0, is_interface=false, interfaces=[], layout_ready=false);
    source.struct_id_map.put(error_type, error_info);
    source.error_types.append(error_info);

    let pos: Position = cast_position();
    let callee: NodeID = cast_access(source.arena, "Byte", pos);
    let argument: NodeID = cast_access(source.arena, "value", pos);
    let call: NodeID = add_call_node(ref source.arena, CallNode(type=NODE_CALL, callee=callee, args=[ArgNode(val=argument, name="", is_spread=false)], type_args=[], pos=pos, preserve_fallible=true));
    let result: NodeID = add_return_node(ref source.arena, ReturnNode(type=NODE_RETURN, value=call, pos=pos));
    let body: NodeID = add_block_node(ref source.arena, BlockNode(type=NODE_BLOCK, stmts=[result]));
    let args: Vector(Struct) = [TypeListNode(type=TYPE_INT, pass_mode=PARAM_VALUE)];
    let return_type: Int = get_fallible_type_id(ref source, TYPE_BYTE);
    let info: FuncInfo = FuncInfo(name="fallible_byte", base_name="fallible_byte", ret_type=return_type, arg_types=args, arg_names=["value"], is_varargs=false, abi_name="", ann_flags=0, compiler_link_name="", mutates_self=false, variadic_param=0, default_args=[], ref_body=NodeID(0U), ref_context=null, ref_bindings=null);
    let program: WirModule = new_wir_module("x86_64-pc-windows-msvc", 64);
    let types: WirTypeMap = new_wir_type_map();

    wir_lower_function_body(ref types, ref source, ref program, info, body);
    if (types.errors.length() != 0) { return false; }

    let errors: Vector(String) = verify_wir(program);
    if (errors.length() != 0) { return false; }

    let text: String = print_wir(program)?;
    catch(err) { return false; }

    if (!cast_contains(text, "^cast.fail.") || !cast_contains(text, "^cast.end.") || cast_contains(text, "trap")) { return false; }

    let emitted: WirLLVMResult = emit_wir_llvm(program)?;
    catch(err) { return false; }

    return emitted.errors.length() == 0 && !cast_contains(emitted.text, "llvm.trap");
}

func check_pointer_casts() -> Bool {
    let source: Compiler = new_fixture_compiler()?;
    catch(err) { return false; }

    source.arena = new_ast_arena();
    source.ptr_base_map = Dict();
    source.struct_id_map = Dict();
    let pos: Position = cast_position();

    let to_size: NodeID = add_call_node(ref source.arena, CallNode(type=NODE_CALL, callee=cast_access(source.arena, "IntSize", pos), args=[ArgNode(val=cast_access(source.arena, "handle", pos), name="", is_spread=false)], type_args=[], pos=pos, preserve_fallible=false));
    let size_return: NodeID = add_return_node(ref source.arena, ReturnNode(type=NODE_RETURN, value=to_size, pos=pos));
    let size_body: NodeID = add_block_node(ref source.arena, BlockNode(type=NODE_BLOCK, stmts=[size_return]));
    let size_args: Vector(Struct) = [TypeListNode(type=TYPE_ANYPTR, pass_mode=PARAM_VALUE)];
    let size_info: FuncInfo = FuncInfo(name="pointer_bits", base_name="pointer_bits", ret_type=TYPE_INTSIZE, arg_types=size_args, arg_names=["handle"], is_varargs=false, abi_name="", ann_flags=0, compiler_link_name="", mutates_self=false, variadic_param=0, default_args=[], ref_body=NodeID(0U), ref_context=null, ref_bindings=null);

    let to_pointer: NodeID = add_call_node(ref source.arena, CallNode(type=NODE_CALL, callee=cast_access(source.arena, "AnyPtr", pos), args=[ArgNode(val=cast_access(source.arena, "bits", pos), name="", is_spread=false)], type_args=[], pos=pos, preserve_fallible=false));
    let pointer_return: NodeID = add_return_node(ref source.arena, ReturnNode(type=NODE_RETURN, value=to_pointer, pos=pos));
    let pointer_body: NodeID = add_block_node(ref source.arena, BlockNode(type=NODE_BLOCK, stmts=[pointer_return]));
    let pointer_args: Vector(Struct) = [TypeListNode(type=TYPE_UINTSIZE, pass_mode=PARAM_VALUE)];
    let pointer_info: FuncInfo = FuncInfo(name="from_bits", base_name="from_bits", ret_type=TYPE_ANYPTR, arg_types=pointer_args, arg_names=["bits"], is_varargs=false, abi_name="", ann_flags=0, compiler_link_name="", mutates_self=false, variadic_param=0, default_args=[], ref_body=NodeID(0U), ref_context=null, ref_bindings=null);

    let null_value: NodeID = add_nullptr_node(ref source.arena, NullPtrNode(type=NODE_NULLPTR, pos=pos));
    let null_return: NodeID = add_return_node(ref source.arena, ReturnNode(type=NODE_RETURN, value=null_value, pos=pos));
    let null_body: NodeID = add_block_node(ref source.arena, BlockNode(type=NODE_BLOCK, stmts=[null_return]));
    let null_info: FuncInfo = FuncInfo(name="empty_pointer", base_name="empty_pointer", ret_type=TYPE_ANYPTR, arg_types=[], arg_names=[], is_varargs=false, abi_name="", ann_flags=0, compiler_link_name="", mutates_self=false, variadic_param=0, default_args=[], ref_body=NodeID(0U), ref_context=null, ref_bindings=null);

    let program: WirModule = new_wir_module("x86_64-pc-windows-msvc", 64);
    let types: WirTypeMap = new_wir_type_map();
    wir_lower_function_body(ref types, ref source, ref program, size_info, size_body);
    wir_lower_function_body(ref types, ref source, ref program, pointer_info, pointer_body);
    wir_lower_function_body(ref types, ref source, ref program, null_info, null_body);
    if (types.errors.length() != 0) { return false; }

    let errors: Vector(String) = verify_wir(program);
    if (errors.length() != 0) { return false; }

    let text: String = print_wir(program)?;
    catch(err) { return false; }

    if (!cast_contains(text, "ptrtoint") || !cast_contains(text, "inttoptr")) { return false; }

    let emitted: WirLLVMResult = emit_wir_llvm(program)?;
    catch(err) { return false; }

    return emitted.errors.length() == 0 && cast_contains(emitted.text, "ptrtoint") && cast_contains(emitted.text, "inttoptr");
}

func check_erased_struct_casts() -> Bool {
    let source: Compiler = new_fixture_compiler()?;
    catch(err) { return false; }

    source.ptr_base_map = Dict();
    source.array_info_map = Dict();
    source.vector_base_map = Dict();
    source.fallible_base_map = Dict();
    source.func_ret_map = Dict();
    source.method_ret_map = Dict();
    source.struct_id_map = Dict();
    source.named_type_ids = Dict();
    source.func_table = Dict();
    source.compiler_link = Dict();
    let record_type: Int = 180;

    let fields: Vector(Struct) = [FieldInfo(name="name", type=TYPE_STRING, llvm_type="", offset=0, is_const=false, default_val=NodeID(0U))];
    source.struct_id_map.put(record_type, StructInfo(name="Record", type_id=record_type, fields=fields, is_class=false, is_enum=false, is_interface=false, llvm_name="", init_body=NodeID(0U), vtable_name="", parent_id=0, vtable=[], ann_flags=0, is_error=false, interfaces=[], compiler_link_name="", layout_ready=false));
    let allocator: FuncInfo = FuncInfo(name="memory_alloc", base_name="memory_alloc", ret_type=TYPE_ANYPTR, arg_types=[TypeListNode(type=TYPE_UINTSIZE, pass_mode=PARAM_VALUE)], arg_names=["size"], is_varargs=false, abi_name="C", ann_flags=0, compiler_link_name="", mutates_self=false, variadic_param=0, default_args=[], ref_body=NodeID(0U), ref_context=null, ref_bindings=null);
    source.func_table.put("memory_alloc", allocator);
    source.compiler_link.put("memory_alloc", "memory_alloc");

    let program: WirModule = new_wir_module("x86_64-pc-windows-msvc", 64);
    let types: WirTypeMap = new_wir_type_map();
    let function_id: WirFuncID = wir_add_function(ref program, "erase_record", [], program.void_type, false, WirLinkage.Internal, WirABI.White);
    let entry: WirBlockID = wir_add_block(ref program, function_id, "entry", []);
    let state: WirFunctionLowering = WirFunctionLowering(function=function_id, return_type=TYPE_VOID, entry=entry, block=entry, bindings=[], loops=[], error_targets=[], owned_values=[], errors=[], terminated=false, next_block=0, binding_indices=null, indexed_bindings=0, reference_checked=false);
    let record_wir: WirTypeID = wir_lower_source_type(ref types, ref source, ref program, record_type);
    let record: WirExpr = WirExpr(value=wir_const_zero(ref program, record_wir), source_type=record_type);
    let erased: WirExpr = wir_cast_expr(ref state, ref types, ref source, ref program, record, TYPE_GENERIC_STRUCT, true, cast_position());
    let restored: WirExpr = wir_cast_expr(ref state, ref types, ref source, ref program, erased, record_type, false, cast_position());
    if (restored.value == NO_WIR_VALUE) { return false; }

    wir_cleanup_temporaries(ref state, ref types, ref source, ref program, 0);
    wir_return(ref program, state.block, NO_WIR_VALUE, no_wir_location());

    if (types.errors.length() != 0 || state.errors.length() != 0) { return false; }

    let errors: Vector(String) = verify_wir(program);
    if (errors.length() != 0) { return false; }

    let text: String = print_wir(program)?;
    catch(err) { return false; }

    if (!cast_contains(text, "internal func @__wl_drop.erased.180") || !cast_contains(text, "trap")) { return false; }

    let emitted: WirLLVMResult = emit_wir_llvm(program)?;
    catch(err) { return false; }

    return emitted.errors.length() == 0 && cast_contains(emitted.text, "@__wl_drop.erased.180") && cast_contains(emitted.text, "icmp eq i32");
}

func main() -> Int {
    if (!check_return_cast()) {
        print("FAIL: WIR return widening");
        return 1;
    }
    if (!check_binary_cast()) {
        print("FAIL: WIR binary widening");
        return 1;
    }
    if (!check_low_level_casts()) {
        print("FAIL: WIR low-level cast selection");
        return 1;
    }
    if (!check_checked_cast()) {
        print("FAIL: WIR checked cast lowering");
        return 1;
    }
    if (!check_fallible_cast()) {
        print("FAIL: WIR fallible cast lowering");
        return 1;
    }
    if (!check_pointer_casts()) {
        print("FAIL: WIR pointer cast lowering");
        return 1;
    }
    if (!check_erased_struct_casts()) {
        print("FAIL: WIR erased Struct lowering");
        return 1;
    }

    print("PASS: WIR casts");
    return 0;
}
