// Test: WIR_POSTFIX
// File: tests/integration/tooling/test_wir_postfix.wl
// Focus: Keeping the old value while updating postfix increment and decrement targets.

import * from "../../../src/compiler/context.wl"
import * from "../../../src/frontend/ast.wl"
import * from "../../../src/frontend/arena.wl"
import * from "../../../src/frontend/tokens.wl"
import Position from "../../../src/frontend/diagnostics.wl"
import * from "../../../src/compiler/wir/model.wl"
import * from "../../../src/compiler/wir/builder.wl"
import * from "../../../src/compiler/wir/verify.wl"
import * from "../../../src/compiler/wir/print.wl"
import * from "../../../src/compiler/wir/lowering/types.wl"
import * from "../../../src/compiler/wir/lowering/functions.wl"
import new_fixture_compiler from "../../fixtures/tooling/compiler.wl"

func postfix_position() -> Position {
    return Position(idx=0, ln=1, col=1, text="", fn="memory.wl");
}

func postfix_token(kind: Int, value: String) -> Token {
    return Token(type=kind, value=value, line=1, col=1);
}

func postfix_access(arena: AstArena, pos: Position) -> NodeID {
    return add_var_access_node(ref arena, VarAccessNode(type=NODE_VAR_ACCESS, name_tok=postfix_token(TOK_IDENTIFIER, "value"), pos=pos));
}

func postfix_contains(text: String, needle: String) -> Bool {
    let start: Int = 0;
    while (start + needle.length() <= text.length()) {
        let offset: Int = 0;
        while (offset < needle.length() && text[start + offset] == needle[offset]) { offset++; }

        if (offset == needle.length()) { return true; }

        start++;
    }

    return false;
}

func check_postfix_expression() -> Bool {
    let source: Compiler = new_fixture_compiler()?;
    catch(err) { return false; }

    source.arena = new_ast_arena();
    source.ptr_base_map = Dict();
    let pos: Position = postfix_position();
    let postfix: NodeID = add_postfix_node(ref source.arena, PostfixOpNode(type=NODE_POSTFIX, node=postfix_access(source.arena, pos), op_tok=postfix_token(TOK_INC, "++"), pos=pos));
    let result: NodeID = add_return_node(ref source.arena, ReturnNode(type=NODE_RETURN, value=postfix, pos=pos));
    let body: NodeID = add_block_node(ref source.arena, BlockNode(type=NODE_BLOCK, stmts=[result]));
    let args: Vector(Struct) = [TypeListNode(type=TYPE_INT, pass_mode=PARAM_VALUE)];
    let info: FuncInfo = FuncInfo(name="post_inc", base_name="post_inc", ret_type=TYPE_INT, arg_types=args, arg_names=["value"], is_varargs=false, abi_name="", ann_flags=0, compiler_link_name="", mutates_self=false, variadic_param=0, default_args=[], ref_body=NodeID(0U), ref_context=null, ref_bindings=null);
    let program: WirModule = new_wir_module("x86_64-pc-windows-msvc", 64);
    let types: WirTypeMap = new_wir_type_map();

    wir_lower_function_body(ref types, ref source, ref program, info, body);
    if (types.errors.length() != 0) { return false; }

    let errors: Vector(String) = verify_wir(program);
    if (errors.length() != 0) { return false; }

    let text: String = print_wir(program)?;
    catch(err) { return false; }

    return text == "internal func @post_inc(%value:i32) -> i32 {\n^entry:\n    %value.addr:ptr<i32> = alloca i32\n    store %value, %value.addr\n    %3:i32 = load %value.addr\n    %5:i32 = add %3, 1\n    store %5, %value.addr\n    ret %3\n}\n";
}

func check_postfix_statement() -> Bool {
    let source: Compiler = new_fixture_compiler()?;
    catch(err) { return false; }

    source.arena = new_ast_arena();
    source.ptr_base_map = Dict();
    let pos: Position = postfix_position();
    let postfix: NodeID = add_postfix_node(ref source.arena, PostfixOpNode(type=NODE_POSTFIX, node=postfix_access(source.arena, pos), op_tok=postfix_token(TOK_DEC, "--"), pos=pos));
    let result: NodeID = add_return_node(ref source.arena, ReturnNode(type=NODE_RETURN, value=postfix_access(source.arena, pos), pos=pos));
    let body: NodeID = add_block_node(ref source.arena, BlockNode(type=NODE_BLOCK, stmts=[postfix, result]));
    let args: Vector(Struct) = [TypeListNode(type=TYPE_FLOAT, pass_mode=PARAM_VALUE)];
    let info: FuncInfo = FuncInfo(name="post_dec", base_name="post_dec", ret_type=TYPE_FLOAT, arg_types=args, arg_names=["value"], is_varargs=false, abi_name="", ann_flags=0, compiler_link_name="", mutates_self=false, variadic_param=0, default_args=[], ref_body=NodeID(0U), ref_context=null, ref_bindings=null);
    let program: WirModule = new_wir_module("x86_64-pc-windows-msvc", 64);
    let types: WirTypeMap = new_wir_type_map();

    wir_lower_function_body(ref types, ref source, ref program, info, body);
    if (types.errors.length() != 0) { return false; }

    let errors: Vector(String) = verify_wir(program);
    if (errors.length() != 0) { return false; }

    let text: String = print_wir(program)?;
    catch(err) { return false; }

    return text == "internal func @post_dec(%value:f64) -> f64 {\n^entry:\n    %value.addr:ptr<f64> = alloca f64\n    store %value, %value.addr\n    %3:f64 = load %value.addr\n    %5:f64 = sub %3, f64(0x3FF0000000000000)\n    store %5, %value.addr\n    %6:f64 = load %value.addr\n    ret %6\n}\n";
}

func check_postfix_index() -> Bool {
    let vectors: Dict(Int, SymbolInfo) = Dict();
    vectors.put(100, SymbolInfo(type=TYPE_INT, reg="", origin_type=0, is_const=false, is_const_access=false, is_ref_param=false, is_reference=false, func_arg_types=[], arg_names=[], variadic_param=0));
    let source: Compiler = new_fixture_compiler()?;
    catch(err) { return false; }

    source.arena = new_ast_arena();
    source.ptr_base_map = Dict();
    source.vector_base_map = vectors;
    source.array_info_map = Dict();
    source.struct_id_map = Dict();
    let pos: Position = postfix_position();
    let target: NodeID = add_var_access_node(ref source.arena, VarAccessNode(type=NODE_VAR_ACCESS, name_tok=postfix_token(TOK_IDENTIFIER, "values"), pos=pos));
    let index: NodeID = add_var_access_node(ref source.arena, VarAccessNode(type=NODE_VAR_ACCESS, name_tok=postfix_token(TOK_IDENTIFIER, "index"), pos=pos));

    let access: NodeID = add_index_access_node(ref source.arena, IndexAccessNode(type=NODE_INDEX_ACCESS, target=target, index_node=index, pos=pos));
    let postfix: NodeID = add_postfix_node(ref source.arena, PostfixOpNode(type=NODE_POSTFIX, node=access, op_tok=postfix_token(TOK_INC, "++"), pos=pos));
    let result: NodeID = add_return_node(ref source.arena, ReturnNode(type=NODE_RETURN, value=postfix, pos=pos));
    let body: NodeID = add_block_node(ref source.arena, BlockNode(type=NODE_BLOCK, stmts=[result]));
    let args: Vector(Struct) = [TypeListNode(type=100, pass_mode=PARAM_VALUE), TypeListNode(type=TYPE_INT, pass_mode=PARAM_VALUE)];
    let info: FuncInfo = FuncInfo(name="post_index", base_name="post_index", ret_type=TYPE_INT, arg_types=args, arg_names=["values", "index"], is_varargs=false, abi_name="", ann_flags=0, compiler_link_name="", mutates_self=false, variadic_param=0, default_args=[], ref_body=NodeID(0U), ref_context=null, ref_bindings=null);
    let program: WirModule = new_wir_module("x86_64-pc-windows-msvc", 64);
    let types: WirTypeMap = new_wir_type_map();

    wir_lower_function_body(ref types, ref source, ref program, info, body);
    if (types.errors.length() != 0) { return false; }

    let errors: Vector(String) = verify_wir(program);
    if (errors.length() != 0) { return false; }

    let text: String = print_wir(program)?;
    catch(err) { return false; }

    return postfix_contains(text, "check.bounds") && postfix_contains(text, "index.addr") && postfix_contains(text, "add") && postfix_contains(text, "store");
}

func main() -> Int {
    if (!check_postfix_expression()) { print("FAIL: WIR postfix expression"); return 1; }
    if (!check_postfix_statement()) { print("FAIL: WIR postfix statement"); return 1; }
    if (!check_postfix_index()) { print("FAIL: WIR postfix index"); return 1; }

    print("PASS: WIR postfix expressions");
    return 0;
}
