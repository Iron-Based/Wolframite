const std = @import("std");
const ast = @import("ast.zig");
const types = @import("types.zig");

const NodeIdx = ast.NodeIdx;
const NodeList = ast.NodeList;
const StringRef = ast.StringRef;

fn parseGenericParams(parser: anytype) ?NodeList {
    if (!parser.check(.lbracket)) return NodeList{ .indices = &.{} };
    _ = parser.advance();
    var params = std.ArrayList(NodeIdx).empty;
    defer params.deinit(parser.allocator);

    while (true) {
        parser.skipNewlinesAndSemicolons();
        if (parser.check(.rbracket)) break;
        if (params.items.len != 0) {
            if (parser.expect(.comma) == null) break;
            parser.skipNewlinesAndSemicolons();
        }
        const tok = parser.expect(.identifier) orelse {
            while (!parser.check(.rbracket) and !parser.check(.eof)) _ = parser.advance();
            break;
        };
        params.append(parser.allocator, parser.appendNode(.{ .identifier = parser.makeStringRef(tok) })) catch unreachable;
        parser.skipNewlinesAndSemicolons();
    }
    _ = parser.expect(.rbracket);
    return parser.arena.allocNodeList(params.items) catch null orelse NodeList{ .indices = &.{} };
}

fn parseParamList(parser: anytype) ?NodeList {
    const Precedence = @TypeOf(parser.*).Precedence;
    if (parser.expect(.lparen) == null) return NodeList{ .indices = &.{} };
    var params = std.ArrayList(NodeIdx).empty;
    defer params.deinit(parser.allocator);

    // Parameter annotations are type references (`docs/syntax.md` §4.2).
    const saved_type_ref = parser.in_type_ref;
    parser.in_type_ref = true;
    defer parser.in_type_ref = saved_type_ref;

    while (true) {
        parser.skipNewlinesAndSemicolons();
        if (parser.check(.rparen)) break;
        if (params.items.len > 0) {
            if (parser.expect(.comma) == null) break;
            parser.skipNewlinesAndSemicolons();
            if (parser.check(.rparen)) break;
        }
        const name_tok = parser.expect(.identifier) orelse {
            parser.recoverTo(.rparen);
            break;
        };
        _ = parser.expect(.colon);
        const ty = parser.parseExpr(Precedence.none.toInt()) orelse NodeIdx.none;
        params.append(parser.allocator, parser.appendNode(.{ .param = .{ .name = parser.makeStringRef(name_tok), .ty = ty } })) catch unreachable;
        parser.skipNewlinesAndSemicolons();
    }
    _ = parser.expect(.rparen);
    return parser.arena.allocNodeList(params.items) catch null orelse NodeList{ .indices = &.{} };
}

pub fn parseDecl(parser: anytype) ?NodeIdx {
    const tok = parser.peek();
    switch (tok.tag) {
        .fn_kw => {
            _ = parser.advance();
            return parseFnDecl(parser, false);
        },
        .extern_kw => {
            _ = parser.advance();
            if (parser.expect(.fn_kw) == null) return null;
            return parseFnDecl(parser, true);
        },
        .comptime_kw => {
            return parser.parseComptime();
        },
        .struct_kw => {
            _ = parser.advance();
            return parseStructDecl(parser);
        },
        .enum_kw => {
            _ = parser.advance();
            return parseEnumDecl(parser);
        },
        .test_kw => {
            _ = parser.advance();
            return parseTestDecl(parser);
        },
        .import_kw => {
            _ = parser.advance();
            return parseImportDecl(parser);
        },
        .let_kw, .mut_kw => {
            return parser.parseLetStmt();
        },
        else => {
            parser.errorHere("expected declaration (fn, extern fn, struct, enum, import, comptime, let, mut)", .{});
            return null;
        },
    }
}

fn parseFnDecl(parser: anytype, is_extern: bool) ?NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    const name_tok = parser.expect(.identifier) orelse return null;

    const generic_params = parseGenericParams(parser) orelse NodeList{ .indices = &.{} };
    if (is_extern and generic_params.indices.len > 0) {
        parser.errorTok(name_tok, "extern function '{s}' cannot have generic parameters", .{parser.makeStringRef(name_tok).slice(parser.source)});
    }
    if (is_extern and std.mem.eql(u8, parser.makeStringRef(name_tok).slice(parser.source), "main")) {
        parser.errorTok(name_tok, "'main' cannot be an extern function", .{});
    }
    const params = parseParamList(parser) orelse return null;

    var return_type: ?NodeIdx = null;
    parser.skipNewlinesAndSemicolons();
    if (parser.expectPeek(.arrow)) |_| {
        parser.skipNewlinesAndSemicolons();
        const saved_type_ref = parser.in_type_ref;
        parser.in_type_ref = true;
        defer parser.in_type_ref = saved_type_ref;
        return_type = parser.parseExpr(Precedence.prefix.toInt());
        parser.skipNewlinesAndSemicolons();
    }

    parser.skipNewlinesAndSemicolons();

    const body: NodeIdx = if (is_extern) blk: {
        if (parser.check(.lbrace)) {
            parser.errorHere("extern function '{s}' cannot have a body", .{parser.makeStringRef(name_tok).slice(parser.source)});
            _ = parser.parseBlock();
            return null;
        }
        if (parser.check(.eq)) {
            parser.errorHere("extern function '{s}' cannot have a body", .{parser.makeStringRef(name_tok).slice(parser.source)});
            _ = parser.advance();
            _ = parser.parseExpr(Precedence.none.toInt());
            return null;
        }
        break :blk NodeIdx.none;
    } else if (parser.check(.lbrace))
        parser.parseBlock() orelse return null
    else if (parser.check(.eq)) blk: {
        _ = parser.advance();
        const expr = parser.parseExpr(Precedence.none.toInt()) orelse NodeIdx.none;
        // Wrap the shorthand expression in an implicit `return` so the
        // semantic and lowering passes treat it as a statement.
        break :blk parser.appendNode(.{ .return_stmt = .{ .value = expr } });
    } else {
        parser.errorHere("expected '{{' or '=' for function body", .{});
        return null;
    };

    return parser.appendNode(.{ .fn_decl = .{
        .name = parser.makeStringRef(name_tok),
        .generic_params = generic_params,
        .params = params,
        .return_type = return_type,
        .is_extern = is_extern,
        .body = body,
    } });
}

fn parseTestDecl(parser: anytype) ?NodeIdx {
    var name: ?StringRef = null;
    parser.skipNewlinesAndSemicolons();
    if (parser.check(.string_literal)) {
        const tok = parser.advance();
        name = parser.makeStringRef(tok);
        parser.skipNewlinesAndSemicolons();
    }

    const body: NodeIdx = if (parser.check(.lbrace))
        parser.parseBlock() orelse return null
    else {
        parser.errorHere("expected '{{' for test body", .{});
        return null;
    };

    return parser.appendNode(.{ .test_decl = .{
        .name = name,
        .body = body,
    } });
}

fn parseStructDecl(parser: anytype) ?NodeIdx {
    const name_tok = parser.expect(.identifier) orelse return null;
    const generic_params = parseGenericParams(parser) orelse NodeList{ .indices = &.{} };

    if (parser.expect(.lbrace) == null) return null;

    var fields = std.ArrayList(NodeIdx).empty;
    defer fields.deinit(parser.allocator);

    while (true) {
        parser.skipNewlinesAndSemicolons();
        if (parser.check(.rbrace)) break;

        if (parser.check(.fn_kw)) {
            parser.errorHere("structs hold data only; declare a free function over the type instead", .{});
            parser.recoverTo(.rbrace);
            break;
        }

        const field = parseField(parser) orelse {
            parser.recoverTo(.rbrace);
            break;
        };
        fields.append(parser.allocator, field) catch unreachable;

        // Fields may be separated by commas; the separator is optional.
        parser.skipNewlinesAndSemicolons();
        if (parser.check(.comma)) _ = parser.advance();
    }

    _ = parser.expect(.rbrace);
    return parser.appendNode(.{ .struct_decl = .{
        .name = parser.makeStringRef(name_tok),
        .generic_params = generic_params,
        .fields = parser.arena.allocNodeList(fields.items) catch NodeList{ .indices = &.{} },
    } });
}

fn parseEnumDecl(parser: anytype) ?NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    const name_tok = parser.expect(.identifier) orelse return null;
    const generic_params = parseGenericParams(parser) orelse NodeList{ .indices = &.{} };

    if (parser.expect(.lbrace) == null) return null;

    var variants = std.ArrayList(NodeIdx).empty;
    defer variants.deinit(parser.allocator);

    while (true) {
        parser.skipNewlinesAndSemicolons();
        if (parser.check(.rbrace)) break;

        // Variants may be separated by commas; the separator is optional.
        if (parser.check(.comma)) {
            _ = parser.advance();
            parser.skipNewlinesAndSemicolons();
            if (parser.check(.rbrace)) break;
        }

        const var_name = parser.expect(.identifier) orelse {
            parser.recoverTo(.rbrace);
            break;
        };

        var variant_fields = std.ArrayList(NodeIdx).empty;
        defer variant_fields.deinit(parser.allocator);

        if (parser.check(.lparen)) {
            _ = parser.advance();
            while (true) {
                parser.skipNewlinesAndSemicolons();
                if (parser.check(.rparen)) break;
                if (variant_fields.items.len > 0) {
                    if (parser.expect(.comma) == null) break;
                    parser.skipNewlinesAndSemicolons();
                    if (parser.check(.rparen)) break;
                }
                const fld = parser.parseExpr(Precedence.none.toInt()) orelse break;
                variant_fields.append(parser.allocator, fld) catch unreachable;
                parser.skipNewlinesAndSemicolons();
            }
            _ = parser.expect(.rparen);
        }

        const field_list = parser.arena.allocNodeList(variant_fields.items) catch NodeList{ .indices = &.{} };
        variants.append(parser.allocator, parser.appendNode(.{ .enum_variant = .{
            .name = parser.makeStringRef(var_name),
            .fields = field_list,
        } })) catch unreachable;

        parser.skipNewlinesAndSemicolons();
        if (parser.check(.comma)) _ = parser.advance();
    }

    _ = parser.expect(.rbrace);
    return parser.appendNode(.{ .enum_decl = .{
        .name = parser.makeStringRef(name_tok),
        .generic_params = generic_params,
        .variants = parser.arena.allocNodeList(variants.items) catch NodeList{ .indices = &.{} },
    } });
}

fn parseImportDecl(parser: anytype) ?NodeIdx {
    var path_parts = std.ArrayList(NodeIdx).empty;
    defer path_parts.deinit(parser.allocator);

    const first = parser.expect(.identifier) orelse return null;
    path_parts.append(parser.allocator, parser.appendNode(.{ .identifier = parser.makeStringRef(first) })) catch unreachable;

    while (parser.check(.colon) and parser.peekNext().tag == .colon) {
        _ = parser.advance();
        _ = parser.advance();
        const part = parser.expect(.identifier) orelse break;
        path_parts.append(parser.allocator, parser.appendNode(.{ .identifier = parser.makeStringRef(part) })) catch unreachable;
    }

    var alias: ?StringRef = null;
    parser.skipNewlinesAndSemicolons();
    if (parser.expectPeek(.as_kw)) |_| {
        if (parser.expect(.identifier)) |tok| {
            alias = parser.makeStringRef(tok);
        }
    }

    return parser.appendNode(.{ .import_decl = .{
        .path = parser.arena.allocNodeList(path_parts.items) catch NodeList{ .indices = &.{} },
        .alias = alias,
    } });
}

fn parseField(parser: anytype) ?NodeIdx {
    const name_tok = parser.expectFieldName() orelse return null;
    if (parser.expect(.colon) == null) return null;
    const ty = types.parseTypeRepr(parser) orelse return null;
    return parser.appendNode(.{ .field = .{ .name = parser.makeStringRef(name_tok), .ty = ty } });
}
