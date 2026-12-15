const std = @import("std");
const token_mod = @import("../lexer/token.zig");
const ast = @import("ast.zig");
const types = @import("types.zig");

const TokenTag = token_mod.TokenTag;
const Token = token_mod.Token;
const NodeIdx = ast.NodeIdx;
const NodeList = ast.NodeList;
const BinaryOp = ast.BinaryOp;

pub fn parseExpr(parser: anytype, min_prec: u8) ?NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    var left = parsePrefix(parser) orelse return null;

    while (true) {
        const tok = parser.peek();

        if (tok.tag == .newline or tok.tag == .semicolon or tok.tag == .rbrace or
            tok.tag == .rparen or tok.tag == .rbracket or tok.tag == .comma or
            tok.tag == .eof or tok.tag == .else_kw or tok.tag == .fat_arrow)
        {
            break;
        }

        if (tok.tag == .lbrace) {
            if (peekNextNonNewline(parser).tag == .dot) {
                _ = parser.advance();
                left = parseStructInitBody(parser, left);
                continue;
            }
            break;
        }

        // `as` is an infix cast at postfix-tight precedence. Inside a cast
        // target the chain continues outside: the target type stops at the
        // next `as` without consuming it. In an ordinary type reference a
        // trailing `as` is an error, mirroring the `?` rule.
        if (tok.tag == .as_kw and parser.in_type_ref) {
            if (parser.in_cast_target) break;
            parser.errorTok(tok, "'as' casts a value in expression position; it is not part of a type", .{});
            _ = parser.advance();
            break;
        }

        if (tok.tag == .dot and parser.peekNext().tag == .star) {
            const deref_prec = Precedence.postfix.toInt();
            if (deref_prec < min_prec) break;
            _ = parser.advance();
            _ = parser.advance();
            left = parser.appendNode(.{ .deref = left });
            continue;
        }

        if (tok.tag == .question) {
            const qprec = Precedence.postfix.toInt();
            if (qprec < min_prec) break;
            if (parser.in_type_ref) {
                parser.errorTok(tok, "'?' propagates an error in expression position; it is not part of a type", .{});
                _ = parser.advance();
                break;
            }
            // `?` binds to its primary (`docs/syntax.md` §8.6), so a second
            // `?` would have nothing left to unwrap.
            if (tagOf(parser.arena.get(left)) == .try_propagate) {
                parser.errorTok(tok, "'?' already unwrapped this value", .{});
                _ = parser.advance();
                break;
            }
            _ = parser.advance();
            left = parser.appendNode(.{ .try_propagate = left });
            continue;
        }

        const prec = infixPrec(parser, tok.tag) orelse break;
        if (prec < min_prec) break;

        if (tok.tag == .dot) {
            const next = parser.peekNext();
            if (next.tag == .dot) {
                if (prec >= min_prec) {
                    _ = parser.advance();
                    _ = parser.advance();
                    const right = parser.parseExpr(prec) orelse return null;
                    left = parser.appendNode(.{ .range_expr = .{ .start = left, .end = right } });
                    continue;
                }
                break;
            }
        }

        _ = parser.advance();
        left = parseInfix(parser, left, tok, prec);
    }

    return left;
}

fn parsePrefix(parser: anytype) ?NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    const tok = parser.peek();

    switch (tok.tag) {
        .int_literal => {
            _ = parser.advance();
            const val = std.fmt.parseInt(i64, tok.lexeme(parser.source), 0) catch {
                parser.errorTok(tok, "invalid integer literal", .{});
                return null;
            };
            return parser.appendNode(.{ .int_literal = val });
        },
        .float_literal => {
            _ = parser.advance();
            const val = std.fmt.parseFloat(f64, tok.lexeme(parser.source)) catch {
                parser.errorTok(tok, "invalid float literal", .{});
                return null;
            };
            return parser.appendNode(.{ .float_literal = val });
        },
        .string_literal => {
            _ = parser.advance();
            return parser.appendNode(.{ .string_literal = parser.makeStringRef(tok) });
        },
        .char_literal => {
            _ = parser.advance();
            return parser.appendNode(.{ .char_literal = parser.makeStringRef(tok) });
        },
        .true_kw => {
            _ = parser.advance();
            return parser.appendNode(.{ .bool_literal = true });
        },
        .false_kw => {
            _ = parser.advance();
            return parser.appendNode(.{ .bool_literal = false });
        },
        .null_kw => {
            _ = parser.advance();
            return parser.appendNode(.{ .null_literal = {} });
        },
        .identifier => {
            _ = parser.advance();
            return parser.appendNode(.{ .identifier = parser.makeStringRef(tok) });
        },
        .lparen => {
            _ = parser.advance();
            const expr = parser.parseExpr(Precedence.none.toInt()) orelse return null;
            _ = parser.expect(.rparen);
            return parser.appendNode(.{ .paren_expr = expr });
        },
        .lbrace => {
            return parser.parseBlock();
        },
        .lbracket => return types.parseBracketPrefix(parser),
        .if_kw => {
            _ = parser.advance();
            return parser.parseIfExpr();
        },
        .match_kw => {
            _ = parser.advance();
            return parser.parseMatchExpr(parser.makeStringRef(tok));
        },
        .minus => {
            _ = parser.advance();
            const operand = parser.parseExpr(Precedence.prefix.toInt()) orelse return null;
            return parser.appendNode(.{ .unary_op = .{ .op = .neg, .operand = operand } });
        },
        .bang => {
            _ = parser.advance();
            const operand = parser.parseExpr(Precedence.prefix.toInt()) orelse return null;
            return parser.appendNode(.{ .unary_op = .{ .op = .not, .operand = operand } });
        },
        .tilde => {
            _ = parser.advance();
            const operand = parser.parseExpr(Precedence.prefix.toInt()) orelse return null;
            return parser.appendNode(.{ .unary_op = .{ .op = .bit_not, .operand = operand } });
        },
        .underscore => {
            _ = parser.advance();
            return parser.appendNode(.{ .identifier = parser.makeStringRef(tok) });
        },
        .amp => {
            _ = parser.advance();
            const operand = parser.parseExpr(Precedence.prefix.toInt()) orelse return null;
            return parser.appendNode(.{ .unary_op = .{ .op = .ref, .operand = operand } });
        },
        .amp_mut => {
            _ = parser.advance();
            const operand = parser.parseExpr(Precedence.prefix.toInt()) orelse return null;
            return parser.appendNode(.{ .unary_op = .{ .op = .mut_ref, .operand = operand } });
        },
        .plus => {
            _ = parser.advance();
            return parser.parseExpr(Precedence.prefix.toInt());
        },
        .move_kw => {
            _ = parser.advance();
            const operand = parser.parseExpr(Precedence.prefix.toInt()) orelse return null;
            return parser.appendNode(.{ .move_expr = operand });
        },
        .pipe, .pipe_pipe => return parseClosure(parser),
        .fn_kw => return types.parseFnType(parser),
        .comptime_kw => return parseComptime(parser),
        .region_kw => return parseRegion(parser),
        .unsafe_kw => return parseUnsafe(parser),
        .at => return parseComptimeCall(parser),
        else => {
            parser.errorTok(tok, "unexpected token in expression: '{s}'", .{tok.tag.lexeme()});
            return null;
        },
    }
}

fn parseInfix(parser: anytype, left: NodeIdx, tok: Token, prec: u8) NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    switch (tok.tag) {
        .plus,
        .minus,
        .star,
        .slash,
        .percent,
        .amp,
        .pipe,
        .caret,
        .eq_eq,
        .bang_eq,
        .lt,
        .gt,
        .lt_eq,
        .gt_eq,
        .amp_amp,
        .pipe_pipe,
        .lshift,
        .rshift,
        .eq,
        .plus_eq,
        .minus_eq,
        .star_eq,
        .slash_eq,
        => {
            const op = tokenToBinaryOp(tok.tag);
            const next_min = if (isRightAssoc(tok.tag)) prec else prec + 1;
            const right = parser.parseExpr(next_min) orelse return left;
            return parser.appendNode(.{ .binary_op = .{ .op = op, .left = left, .right = right } });
        },
        .lparen => {
            var args = std.ArrayList(NodeIdx).empty;
            defer args.deinit(parser.allocator);

            while (true) {
                parser.skipNewlinesAndSemicolons();
                if (parser.check(.rparen)) break;
                if (args.items.len > 0) {
                    if (parser.expect(.comma) == null) break;
                    parser.skipNewlinesAndSemicolons();
                    if (parser.check(.rparen)) break;
                }
                const arg = parser.parseExpr(Precedence.none.toInt()) orelse break;
                args.append(parser.allocator, arg) catch unreachable;
                parser.skipNewlinesAndSemicolons();
            }
            _ = parser.expect(.rparen);

            return parser.appendNode(.{ .call = .{
                .func = left,
                .args = parser.arena.allocNodeList(args.items) catch NodeList{ .indices = &.{} },
            } });
        },
        .lbracket => {
            // `xs[..]` views an entire array as a slice. Bounded slices use
            // the ordinary range expression as their sole index: `xs[a..b]`.
            if (parser.check(.dot) and parser.peekNext().tag == .dot) {
                _ = parser.advance();
                _ = parser.advance();
                parser.skipNewlinesAndSemicolons();
                _ = parser.expect(.rbracket) orelse return left;
                const range = parser.appendNode(.{ .range_expr = .{ .start = NodeIdx.none, .end = NodeIdx.none } });
                return parser.appendNode(.{ .index_access = .{ .object = left, .index = range } });
            }

            // `T[A, B]` — a generic application — shares this syntax with
            // indexing `xs[0]`. A single argument is an `index_access`; the
            // semantic passes read a type name on the left as a generic
            // application (`Option[i32]`). Two or more arguments can only
            // be a generic application, so they get their own node.
            var args = std.ArrayList(NodeIdx).empty;
            defer args.deinit(parser.allocator);

            while (true) {
                parser.skipNewlinesAndSemicolons();
                if (parser.check(.rbracket)) break;
                if (args.items.len != 0) {
                    if (parser.expect(.comma) == null) break;
                    parser.skipNewlinesAndSemicolons();
                    if (parser.check(.rbracket)) break;
                }
                const arg = parser.parseExpr(Precedence.none.toInt()) orelse {
                    parser.recoverTo(.rbracket);
                    break;
                };
                args.append(parser.allocator, arg) catch unreachable;
                parser.skipNewlinesAndSemicolons();
            }
            _ = parser.expect(.rbracket);

            if (args.items.len == 0) {
                parser.errorHere("expected an index or type argument inside '[]'", .{});
                return left;
            }
            if (args.items.len == 1) {
                return parser.appendNode(.{ .index_access = .{ .object = left, .index = args.items[0] } });
            }
            return parser.appendNode(.{ .generic_app = .{
                .base = left,
                .args = parser.arena.allocNodeList(args.items) catch NodeList{ .indices = &.{} },
            } });
        },
        .dot => {
            const field_tok = parser.expect(.identifier) orelse return left;
            return parser.appendNode(.{ .field_access = .{ .object = left, .field = parser.makeStringRef(field_tok) } });
        },
        .pipeline => {
            // Left-associative (`docs/syntax.md` §4.8): `a |> f |> g`
            // nests as `(a |> f) |> g`, so `prec + 1` keeps the next `|>`
            // out of this right-hand side.
            const right = parser.parseExpr(prec + 1) orelse return left;
            // Propagation applies after the pipeline has been desugared:
            // `x |> f()?` is `(x |> f())?`, not `x |> (f()?)`. Keeping
            // that normalization in the AST lets typing and lowering use
            // their ordinary pipeline and propagation paths.
            if (parser.arena.get(right).* == .try_propagate) {
                const operand = parser.arena.get(right).try_propagate;
                const piped = parser.appendNode(.{ .pipeline = .{ .lhs = left, .rhs = operand } });
                return parser.appendNode(.{ .try_propagate = piped });
            }
            return parser.appendNode(.{ .pipeline = .{ .lhs = left, .rhs = right } });
        },
        .as_kw => {
            // `expr as T` (docs/syntax.md §4.8): the `as` token itself was
            // already consumed; the target is a type reference parsed so
            // that a following `as` chains the outer expression.
            const target = types.parseCastTarget(parser) orelse return left;
            return parser.appendNode(.{ .cast_expr = .{ .operand = left, .target = target } });
        },
        else => {
            return left;
        },
    }
}

fn parseClosure(parser: anytype) ?NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    var params = std.ArrayList(NodeIdx).empty;
    defer params.deinit(parser.allocator);

    if (parser.check(.pipe_pipe)) {
        _ = parser.advance();
    } else {
        _ = parser.expect(.pipe) orelse return null;
        parser.skipNewlinesAndSemicolons();
        if (!parser.check(.pipe)) {
            while (true) {
                parser.skipNewlinesAndSemicolons();
                const name_tok = parser.expectName() orelse break;
                var ty: NodeIdx = NodeIdx.none;
                if (parser.expectPeek(.colon)) |_| {
                    // Stop before the closing `|`, which would otherwise be
                    // consumed as the bitwise-or operator.
                    ty = parser.parseExpr(Precedence.prefix.toInt()) orelse NodeIdx.none;
                }
                params.append(parser.allocator, parser.appendNode(.{ .param = .{
                    .name = parser.makeStringRef(name_tok),
                    .ty = ty,
                } })) catch unreachable;
                parser.skipNewlinesAndSemicolons();
                if (parser.check(.comma)) {
                    _ = parser.advance();
                } else break;
            }
        }
        _ = parser.expect(.pipe);
    }

    const body = if (parser.check(.lbrace))
        parser.parseBlock() orelse return null
    else
        parser.parseExpr(Precedence.none.toInt()) orelse return null;

    return parser.appendNode(.{ .closure = .{
        .params = parser.arena.allocNodeList(params.items) catch NodeList{ .indices = &.{} },
        .body = body,
        .env = NodeList{ .indices = &.{} },
    } });
}

pub fn parseComptime(parser: anytype) ?NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    _ = parser.expect(.comptime_kw) orelse return null;
    if (parser.check(.lbrace)) {
        const body = parser.parseBlock() orelse return null;
        return parser.appendNode(.{ .comptime_block = body });
    }
    const expr = parser.parseExpr(Precedence.none.toInt()) orelse return null;
    return parser.appendNode(.{ .comptime_expr = expr });
}

fn parseUnsafe(parser: anytype) ?NodeIdx {
    _ = parser.expect(.unsafe_kw) orelse return null;
    parser.skipNewlinesAndSemicolons();
    if (!parser.check(.lbrace)) {
        parser.errorHere("expected '{{' after 'unsafe'", .{});
        return null;
    }
    const body = parser.parseBlock() orelse return null;
    return parser.appendNode(.{ .unsafe_block = body });
}

fn parseRegion(parser: anytype) ?NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    _ = parser.expect(.region_kw) orelse return null;
    const name_tok = parser.expect(.identifier) orelse return null;

    var allocator_ty: ?NodeIdx = null;
    if (parser.expectPeek(.colon)) |_| {
        allocator_ty = parser.parseExpr(Precedence.none.toInt());
    }
    parser.skipNewlinesAndSemicolons();

    const body = parser.parseBlock() orelse return null;
    return parser.appendNode(.{ .region_expr = .{
        .name = parser.makeStringRef(name_tok),
        .allocator = allocator_ty,
        .body = body,
    } });
}

fn parseComptimeCall(parser: anytype) ?NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    _ = parser.expect(.at) orelse return null;
    const name_tok = parser.expect(.identifier) orelse return null;

    var args = std.ArrayList(NodeIdx).empty;
    defer args.deinit(parser.allocator);

    if (parser.expectPeek(.lparen)) |_| {
        while (true) {
            parser.skipNewlinesAndSemicolons();
            if (parser.check(.rparen)) break;
            if (args.items.len > 0) {
                if (parser.expect(.comma) == null) break;
                parser.skipNewlinesAndSemicolons();
                if (parser.check(.rparen)) break;
            }
            const arg = parser.parseExpr(Precedence.none.toInt()) orelse break;
            args.append(parser.allocator, arg) catch unreachable;
            parser.skipNewlinesAndSemicolons();
        }
        _ = parser.expect(.rparen);
    }

    return parser.appendNode(.{ .comptime_call = .{
        .name = parser.makeStringRef(name_tok),
        .args = parser.arena.allocNodeList(args.items) catch NodeList{ .indices = &.{} },
    } });
}

fn parseStructInitBody(parser: anytype, ty: NodeIdx) NodeIdx {
    const Precedence = @TypeOf(parser.*).Precedence;
    var fields = std.ArrayList(NodeIdx).empty;
    defer fields.deinit(parser.allocator);

    while (true) {
        parser.skipNewlinesAndSemicolons();
        if (parser.check(.rbrace)) break;
        if (fields.items.len > 0) {
            if (parser.expect(.comma) == null) break;
            parser.skipNewlinesAndSemicolons();
            if (parser.check(.rbrace)) break;
        }

        if (parser.expect(.dot) == null) break;
        const name_tok = parser.expectFieldName() orelse break;
        if (parser.expect(.eq) == null) break;
        const value = parser.parseExpr(Precedence.none.toInt()) orelse break;

        fields.append(parser.allocator, parser.appendNode(.{ .struct_init_field = .{
            .name = parser.makeStringRef(name_tok),
            .value = value,
        } })) catch unreachable;
        parser.skipNewlinesAndSemicolons();
    }

    _ = parser.expect(.rbrace);
    return parser.appendNode(.{ .struct_init = .{
        .ty = ty,
        .fields = parser.arena.allocNodeList(fields.items) catch NodeList{ .indices = &.{} },
    } });
}

fn infixPrec(parser: anytype, tag: TokenTag) ?u8 {
    const Precedence = @TypeOf(parser.*).Precedence;
    return switch (tag) {
        .pipeline => Precedence.pipeline.toInt(),
        .eq, .plus_eq, .minus_eq, .star_eq, .slash_eq => Precedence.assignment.toInt(),
        .pipe_pipe => Precedence.logical_or.toInt(),
        .amp_amp => Precedence.logical_and.toInt(),
        .pipe => Precedence.bitwise_or.toInt(),
        .caret => Precedence.bitwise_xor.toInt(),
        .amp => Precedence.bitwise_and.toInt(),
        .eq_eq, .bang_eq => Precedence.equality.toInt(),
        .lt, .gt, .lt_eq, .gt_eq => Precedence.comparison.toInt(),
        .lshift, .rshift => Precedence.shift.toInt(),
        .plus, .minus => Precedence.term.toInt(),
        .star, .slash, .percent => Precedence.factor.toInt(),
        .lparen => Precedence.postfix.toInt(),
        .lbracket => Precedence.postfix.toInt(),
        .dot => Precedence.postfix.toInt(),
        .as_kw => Precedence.postfix.toInt(),
        else => null,
    };
}

/// Like `peekNext`, but skips newline and semicolon tokens so a construct
/// like `LinkerArgs {\n    .field = value, ...}` is recognized even when the
/// struct body starts on a new line.
fn peekNextNonNewline(parser: anytype) Token {
    var i: usize = parser.pos + 1;
    while (i < parser.tokens.len) {
        const tok = parser.tokens[i];
        if (tok.tag == .newline or tok.tag == .semicolon) {
            i += 1;
            continue;
        }
        return tok;
    }
    return parser.tokens[parser.tokens.len - 1];
}

fn tokenToBinaryOp(tag: TokenTag) BinaryOp {
    return switch (tag) {
        .plus => .add,
        .minus => .sub,
        .star => .mul,
        .slash => .div,
        .percent => .mod,
        .amp => .bit_and,
        .pipe => .bit_or,
        .caret => .bit_xor,
        .eq_eq => .eq,
        .bang_eq => .ne,
        .lt => .lt,
        .gt => .gt,
        .lt_eq => .le,
        .gt_eq => .ge,
        .amp_amp => .and_op,
        .pipe_pipe => .or_op,
        .lshift => .shift_left,
        .rshift => .shift_right,
        .eq => .assign,
        .plus_eq => .add_assign,
        .minus_eq => .sub_assign,
        .star_eq => .mul_assign,
        .slash_eq => .div_assign,
        else => .add,
    };
}

fn isRightAssoc(tag: TokenTag) bool {
    return switch (tag) {
        .eq, .plus_eq, .minus_eq, .star_eq, .slash_eq => true,
        else => false,
    };
}

fn tagOf(node: *const ast.Node) std.meta.Tag(ast.Node) {
    return std.meta.activeTag(node.*);
}
