const std = @import("std");
const ast = @import("ast.zig");
const types = @import("types.zig");

const NodeIdx = ast.NodeIdx;
const NodeList = ast.NodeList;
const StringRef = ast.StringRef;

fn parseStmt(parser: anytype) ?NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    const tok = parser.peek();
    switch (tok.tag) {
        .let_kw, .mut_kw => return parseLetStmt(parser),
        .return_kw => {
            _ = parser.advance();
            if (parser.check(.newline) or parser.check(.semicolon) or parser.check(.rbrace) or parser.check(.eof)) {
                return parser.appendNode(.{ .return_stmt = .{ .value = null } });
            }
            const value = parser.parseExpr(Precedence.none.toInt()) orelse return null;
            return parser.appendNode(.{ .return_stmt = .{ .value = value } });
        },
        .break_kw => {
            _ = parser.advance();
            const label = if (parser.check(.identifier)) parser.makeStringRef(parser.advance()) else null;
            return parser.appendNode(.{ .break_stmt = .{
                .keyword = parser.makeStringRef(tok),
                .label = label,
            } });
        },
        .continue_kw => {
            _ = parser.advance();
            const label = if (parser.check(.identifier)) parser.makeStringRef(parser.advance()) else null;
            return parser.appendNode(.{ .continue_stmt = .{
                .keyword = parser.makeStringRef(tok),
                .label = label,
            } });
        },
        .unreachable_kw => {
            _ = parser.advance();
            return parser.appendNode(.{ .unreachable_stmt = parser.makeStringRef(tok) });
        },
        .if_kw => {
            _ = parser.advance();
            return parseIfExpr(parser);
        },
        .while_kw => {
            _ = parser.advance();
            return parseWhileExpr(parser, null);
        },
        .for_kw => {
            _ = parser.advance();
            return parseForStmt(parser, null);
        },
        .defer_kw => {
            _ = parser.advance();
            const expr = parser.parseExpr(Precedence.none.toInt()) orelse return null;
            return parser.appendNode(.{ .defer_stmt = .{ .expr = expr } });
        },
        .lbrace => return parseBlock(parser),
        .match_kw => {
            _ = parser.advance();
            return parseMatchExpr(parser, parser.makeStringRef(tok));
        },
        .identifier => {
            if (parser.peekNext().tag == .colon) {
                const label_tok = parser.advance();
                _ = parser.advance();
                const label = parser.makeStringRef(label_tok);
                if (parser.expectPeek(.while_kw)) |_| return parseWhileExpr(parser, label);
                if (parser.expectPeek(.for_kw)) |_| return parseForStmt(parser, label);
                parser.errorHere("expected 'while' or 'for' after loop label", .{});
                return null;
            }
            const expr = parser.parseExpr(Precedence.none.toInt()) orelse return null;
            return parser.appendNode(.{ .expr_stmt = .{ .expr = expr } });
        },
        else => {
            const expr = parser.parseExpr(Precedence.none.toInt()) orelse return null;
            return parser.appendNode(.{ .expr_stmt = .{ .expr = expr } });
        },
    }
}

pub fn parseLetStmt(parser: anytype) ?NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    const mutable = if (parser.check(.mut_kw)) blk: {
        _ = parser.advance();
        break :blk true;
    } else blk: {
        if (parser.check(.let_kw)) {
            _ = parser.advance();
        }
        break :blk false;
    };

    const name_tok = parser.expectName() orelse return null;

    var ty: ?NodeIdx = null;
    var init_expr: ?NodeIdx = null;

    parser.skipNewlinesAndSemicolons();
    if (parser.expectPeek(.colon)) |_| {
        const type_repr = types.parseTypeRepr(parser) orelse return null;
        ty = switch (type_repr) {
            .plain => |n| n,
            .reference, .mut_reference => |n| parser.appendNode(.{ .unary_op = .{
                .op = if (type_repr == .reference) .ref else .mut_ref,
                .operand = n,
            } }),
        };
        parser.skipNewlinesAndSemicolons();
    }
    if (parser.expectPeek(.eq)) |_| {
        init_expr = parser.parseExpr(Precedence.none.toInt());
    }

    return parser.appendNode(.{ .let_stmt = .{
        .mutable = mutable,
        .name = parser.makeStringRef(name_tok),
        .ty = ty,
        .init_expr = init_expr,
    } });
}

pub fn parseIfExpr(parser: anytype) ?NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    const cond = parser.parseExpr(Precedence.none.toInt()) orelse return null;

    parser.skipNewlinesAndSemicolons();
    const then_body = parseBlock(parser) orelse {
        if (parser.check(.if_kw)) {
            _ = parser.advance();
            const nested = parseIfExpr(parser) orelse return null;
            return parser.appendNode(.{ .if_expr = .{ .cond = cond, .then_body = nested, .else_body = null } });
        }
        return null;
    };

    var else_body: ?NodeIdx = null;
    parser.skipNewlinesAndSemicolons();
    if (parser.expectPeek(.else_kw)) |_| {
        parser.skipNewlinesAndSemicolons();
        if (parser.check(.if_kw)) {
            _ = parser.advance();
            else_body = parseIfExpr(parser);
        } else if (parser.check(.lbrace)) {
            else_body = parseBlock(parser);
        } else {
            parser.errorHere("expected 'if' or block after 'else'", .{});
        }
    }

    return parser.appendNode(.{ .if_expr = .{ .cond = cond, .then_body = then_body, .else_body = else_body } });
}

fn parseWhileExpr(parser: anytype, label: ?StringRef) ?NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    const cond = parser.parseExpr(Precedence.none.toInt()) orelse return null;
    parser.skipNewlinesAndSemicolons();
    const body = parseBlock(parser) orelse return null;
    return parser.appendNode(.{ .while_expr = .{ .label = label, .cond = cond, .body = body } });
}

fn parseForStmt(parser: anytype, label: ?StringRef) ?NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    const name_tok = parser.expect(.identifier) orelse return null;
    if (parser.expect(.in_kw) == null) return null;

    const start = parser.parseExpr(Precedence.none.toInt()) orelse return null;

    const range_start: NodeIdx = blk: {
        const start_node = parser.arena.get(start);
        if (tagOf(start_node) == .range_expr) {
            break :blk start_node.range_expr.start;
        }
        break :blk NodeIdx.none;
    };

    if (range_start != NodeIdx.none) {
        const end = parser.arena.get(start).range_expr.end;
        parser.skipNewlinesAndSemicolons();
        const body = parseBlock(parser) orelse return null;
        return parser.appendNode(.{ .for_range = .{
            .label = label,
            .var_name = parser.makeStringRef(name_tok),
            .start = range_start,
            .end = end,
            .body = body,
        } });
    }

    if (parser.check(.dot) and parser.peekNext().tag == .dot) {
        _ = parser.advance();
        _ = parser.advance();
        const end = parser.parseExpr(Precedence.none.toInt()) orelse return null;
        parser.skipNewlinesAndSemicolons();
        const body = parseBlock(parser) orelse return null;
        return parser.appendNode(.{ .for_range = .{
            .label = label,
            .var_name = parser.makeStringRef(name_tok),
            .start = start,
            .end = end,
            .body = body,
        } });
    }

    parser.skipNewlinesAndSemicolons();
    const body = parseBlock(parser) orelse return null;
    return parser.appendNode(.{ .for_each = .{
        .label = label,
        .var_name = parser.makeStringRef(name_tok),
        .iterable = start,
        .body = body,
    } });
}

pub fn parseMatchExpr(parser: anytype, keyword: StringRef) ?NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    const scrutinee = parser.parseExpr(Precedence.none.toInt()) orelse return null;
    if (parser.expect(.lbrace) == null) return null;

    var arms = std.ArrayList(NodeIdx).empty;
    defer arms.deinit(parser.allocator);

    while (true) {
        parser.skipNewlinesAndSemicolons();
        if (parser.check(.rbrace)) break;

        if (parser.check(.comma)) {
            _ = parser.advance();
            continue;
        }

        const pattern = parser.parseExpr(Precedence.none.toInt()) orelse {
            parser.recoverTo(.rbrace);
            break;
        };
        parser.skipNewlinesAndSemicolons();
        var guard: ?NodeIdx = null;
        if (parser.expectPeek(.if_kw)) |_| {
            guard = parser.parseExpr(Precedence.none.toInt());
            parser.skipNewlinesAndSemicolons();
        }
        _ = parser.expect(.fat_arrow);
        parser.skipNewlinesAndSemicolons();
        const body = parser.parseExpr(Precedence.none.toInt()) orelse {
            parser.recoverTo(.rbrace);
            break;
        };

        arms.append(parser.allocator, parser.appendNode(.{ .match_arm = .{ .pattern = pattern, .guard = guard, .body = body } })) catch unreachable;
        parser.skipNewlinesAndSemicolons();
        if (parser.check(.comma)) {
            _ = parser.advance();
        }
    }

    _ = parser.expect(.rbrace);
    return parser.appendNode(.{ .match_expr = .{
        .keyword = keyword,
        .scrutinee = scrutinee,
        .arms = parser.arena.allocNodeList(arms.items) catch NodeList{ .indices = &.{} },
    } });
}

pub fn parseBlock(parser: anytype) ?NodeIdx {
    if (parser.expect(.lbrace) == null) return null;

    var stmts = std.ArrayList(NodeIdx).empty;
    defer stmts.deinit(parser.allocator);

    while (true) {
        parser.skipNewlinesAndSemicolons();
        if (parser.check(.rbrace) or parser.check(.eof)) break;

        if (parseStmt(parser)) |stmt| {
            stmts.append(parser.allocator, stmt) catch unreachable;
        } else {
            recoverToNewlineOrBrace(parser);
            continue;
        }
    }

    _ = parser.expect(.rbrace);
    return parser.appendNode(.{ .block = .{
        .stmts = parser.arena.allocNodeList(stmts.items) catch NodeList{ .indices = &.{} },
    } });
}

fn recoverToNewlineOrBrace(parser: anytype) void {
    while (parser.pos < parser.tokens.len) {
        const tok = parser.peek();
        if (tok.tag == .newline or tok.tag == .rbrace or tok.tag == .semicolon or tok.tag == .eof) return;
        parser.pos += 1;
    }
}

fn tagOf(node: *const ast.Node) std.meta.Tag(ast.Node) {
    return std.meta.activeTag(node.*);
}
