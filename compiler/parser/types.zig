const std = @import("std");
const ast = @import("ast.zig");

const NodeIdx = ast.NodeIdx;
const NodeList = ast.NodeList;
const TypeRepr = ast.TypeRepr;

/// `fn` '(' <type_list> ')' '->' <type> — a first-class fn type
/// (`docs/syntax.md` §4.10). The same node serves type position (`x:
/// fn(i32) -> i32`) and expression position, where it denotes a comptime
/// type value rather than a runtime function (`docs/semantics.md` R4b).
pub fn parseFnType(parser: anytype) ?NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    _ = parser.expect(.fn_kw) orelse return null;
    if (parser.expect(.lparen) == null) return null;

    var params = std.ArrayList(NodeIdx).empty;
    defer params.deinit(parser.allocator);

    while (true) {
        parser.skipNewlinesAndSemicolons();
        if (parser.check(.rparen)) break;
        if (params.items.len > 0) {
            if (parser.expect(.comma) == null) break;
            parser.skipNewlinesAndSemicolons();
            if (parser.check(.rparen)) break;
        }
        const param_ty = parser.parseExpr(Precedence.prefix.toInt()) orelse {
            parser.recoverTo(.rparen);
            break;
        };
        params.append(parser.allocator, param_ty) catch unreachable;
        parser.skipNewlinesAndSemicolons();
    }
    _ = parser.expect(.rparen);

    // The return type binds tighter than the `,` that closes an enclosing
    // list, so `fn(A, B) -> R` never swallows the next argument.
    if (parser.expect(.arrow) == null) return null;
    const return_type = parser.parseExpr(Precedence.prefix.toInt()) orelse return null;

    return parser.appendNode(.{ .fn_type = .{
        .params = parser.arena.allocNodeList(params.items) catch NodeList{ .indices = &.{} },
        .return_type = return_type,
    } });
}

/// `T`, `&T`, `&mut T`, `T[A, B]`, ... A generic application stays a
/// `generic_app` node inside `plain`/`reference`, so every type position
/// carries the same node and no type representation is duplicated here.
pub fn parseTypeRepr(parser: anytype) ?TypeRepr {
    const Precedence = @TypeOf(parser.*).Precedence;
    const saved_type_ref = parser.in_type_ref;
    parser.in_type_ref = true;
    defer parser.in_type_ref = saved_type_ref;

    const expr = parser.parseExpr(Precedence.prefix.toInt()) orelse return null;
    const node = parser.arena.get(expr);
    if (node.* == .unary_op) {
        switch (node.unary_op.op) {
            .ref => return .{ .reference = node.unary_op.operand },
            .mut_ref => return .{ .mut_reference = node.unary_op.operand },
            else => {},
        }
    }
    return .{ .plain = expr };
}

/// The target type of an `as` cast (`docs/syntax.md` §4.8): the same type
/// grammar as any type reference, parsed so the chain stays on the outer
/// expression — the target ends before a following `as` token.
pub fn parseCastTarget(parser: anytype) ?NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    const saved_type_ref = parser.in_type_ref;
    const saved_cast_target = parser.in_cast_target;
    parser.in_type_ref = true;
    parser.in_cast_target = true;
    defer parser.in_type_ref = saved_type_ref;
    defer parser.in_cast_target = saved_cast_target;
    return parser.parseExpr(Precedence.prefix.toInt());
}

pub fn parseBracketPrefix(parser: anytype) ?NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    _ = parser.expect(.lbracket) orelse return null;

    if (parser.in_type_ref) {
        const size = if (parser.check(.rbracket)) NodeIdx.none else parser.parseExpr(Precedence.none.toInt()) orelse return null;
        _ = parser.expect(.rbracket) orelse return null;
        const elem = parser.parseExpr(Precedence.prefix.toInt()) orelse return null;
        return parser.appendNode(.{ .array_type = .{ .size = size, .elem = elem } });
    }

    var elements = std.ArrayList(NodeIdx).empty;
    defer elements.deinit(parser.allocator);
    while (true) {
        parser.skipNewlinesAndSemicolons();
        if (parser.check(.rbracket)) break;
        if (elements.items.len > 0) {
            if (parser.expect(.comma) == null) break;
            parser.skipNewlinesAndSemicolons();
            if (parser.check(.rbracket)) break;
        }
        const element = parser.parseExpr(Precedence.none.toInt()) orelse break;
        elements.append(parser.allocator, element) catch unreachable;
        parser.skipNewlinesAndSemicolons();
    }
    _ = parser.expect(.rbracket);
    return parser.appendNode(.{ .array_literal = parser.arena.allocNodeList(elements.items) catch NodeList{ .indices = &.{} } });
}
