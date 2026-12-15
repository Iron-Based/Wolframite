const std = @import("std");
const Allocator = std.mem.Allocator;
const token_mod = @import("../lexer/token.zig");
const ast = @import("ast.zig");
const diag = @import("../diagnostics.zig");

const TokenTag = token_mod.TokenTag;
const Token = token_mod.Token;
const NodeIdx = ast.NodeIdx;
const NodeList = ast.NodeList;
const Node = ast.Node;
const TypeRepr = ast.TypeRepr;
const StringRef = ast.StringRef;
const BinaryOp = ast.BinaryOp;
const UnaryOp = ast.UnaryOp;

const decl_parser = @import("decls.zig");
const stmt_parser = @import("stmts.zig");
const expr_parser = @import("exprs.zig");

pub const Parser = struct {
    pub const Precedence = enum(u8) {
        none = 0,
        pipeline,
        range,
        assignment,
        logical_or,
        logical_and,
        bitwise_or,
        bitwise_xor,
        bitwise_and,
        equality,
        comparison,
        shift,
        term,
        factor,
        prefix,
        postfix,

        pub fn toInt(p: Precedence) u8 {
            return @backingInt(p);
        }
    };
    tokens: []const Token,
    pos: usize,
    source: []const u8,
    arena: *ast.AstArena,
    diagnostics: *diag.Diagnostics,
    allocator: Allocator,
    source_id: ast.SourceId = 0,
    source_path: []const u8 = "",
    /// `?` is a postfix operator on expressions and never part of a type
    /// (`docs/syntax.md` §4.13, §4.17). Set while a type reference is parsed so
    /// `x: i32?` is reported instead of silently typing as `i32`.
    in_type_ref: bool = false,
    /// Set while the target type of an `as` cast is parsed (`docs/syntax.md`
    /// §4.8). A cast target stops before a following `as` so the chain
    /// `x as u64 as u32` stays left-associative on the outer expression.
    in_cast_target: bool = false,

    pub fn init(
        allocator: Allocator,
        tokens: []const Token,
        source: []const u8,
        arena: *ast.AstArena,
        diagnostics: *diag.Diagnostics,
    ) Parser {
        return initWithSourceId(allocator, tokens, source, arena, diagnostics, 0, "");
    }

    pub fn initWithSourceId(
        allocator: Allocator,
        tokens: []const Token,
        source: []const u8,
        arena: *ast.AstArena,
        diagnostics: *diag.Diagnostics,
        source_id: ast.SourceId,
        source_path: []const u8,
    ) Parser {
        return .{
            .tokens = tokens,
            .pos = 0,
            .source = source,
            .arena = arena,
            .diagnostics = diagnostics,
            .allocator = allocator,
            .source_id = source_id,
            .source_path = source_path,
        };
    }

    /// The token stream always ends with an `eof` sentinel, so a position past
    /// the end is an `eof` too: a routine that consumed the sentinel (or the
    /// error recovery that consumed it) must see `eof` again instead of
    /// indexing out of bounds.
    pub fn peek(self: *const Parser) Token {
        if (self.pos >= self.tokens.len) return self.tokens[self.tokens.len - 1];
        return self.tokens[self.pos];
    }

    pub fn peekNext(self: *const Parser) Token {
        if (self.pos + 1 < self.tokens.len) {
            return self.tokens[self.pos + 1];
        }
        return self.tokens[self.tokens.len - 1];
    }

    pub fn advance(self: *Parser) Token {
        const tok = self.peek();
        if (self.pos < self.tokens.len) {
            self.pos += 1;
        }
        return tok;
    }

    pub fn check(self: *const Parser, tag: TokenTag) bool {
        if (self.pos >= self.tokens.len) return tag == .eof;
        return self.tokens[self.pos].tag == tag;
    }

    pub fn expect(self: *Parser, tag: TokenTag) ?Token {
        if (self.check(tag)) {
            return self.advance();
        }
        const tok = self.peek();
        self.errorTok(tok, "expected '{s}' but found '{s}'", .{ tag.lexeme(), tok.tag.lexeme() });
        return null;
    }

    pub fn expectPeek(self: *Parser, tag: TokenTag) ?Token {
        if (self.check(tag)) {
            return self.advance();
        }
        return null;
    }

    /// Accept an identifier or the `_` wildcard as a binding name.
    pub fn expectName(self: *Parser) ?Token {
        if (self.check(.identifier) or self.check(.underscore)) {
            return self.advance();
        }
        const tok = self.peek();
        self.errorTok(tok, "expected identifier but found '{s}'", .{tok.tag.lexeme()});
        return null;
    }

    /// Accept a struct field name: an identifier, or a keyword-spelled name.
    /// Keyword-spelled fields (`.test = true`, `test: bool`) appear in
    /// smeltfile tasks; in field position a keyword token
    /// can only be a name.
    pub fn expectFieldName(self: *Parser) ?Token {
        if (self.check(.identifier)) {
            return self.advance();
        }
        const tok = self.peek();
        switch (tok.tag) {
            .fn_kw, .extern_kw, .let_kw, .mut_kw, .struct_kw, .enum_kw, .return_kw, .break_kw, .continue_kw, .unreachable_kw, .if_kw, .else_kw, .while_kw, .for_kw, .in_kw, .match_kw, .import_kw, .as_kw, .defer_kw, .true_kw, .false_kw, .null_kw, .comptime_kw, .move_kw, .region_kw, .unsafe_kw, .test_kw => {
                _ = self.advance();
                return tok;
            },
            else => return null,
        }
    }

    pub fn skipNewlinesAndSemicolons(self: *Parser) void {
        while (self.pos < self.tokens.len) {
            const tok = self.peek();
            if (tok.tag == .newline or tok.tag == .semicolon) {
                self.pos += 1;
            } else {
                break;
            }
        }
    }

    pub fn makeStringRef(self: *const Parser, tok: Token) StringRef {
        return .{ .start = tok.start, .end = tok.end, .source_id = self.source_id };
    }

    pub fn appendNode(self: *Parser, node: Node) NodeIdx {
        return self.arena.append(node) catch |err| {
            std.debug.panic("OOM in parser: {s}", .{@errorName(err)});
        };
    }

    pub fn errorTok(self: *Parser, tok: Token, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.allocator, fmt, args) catch |err| {
            std.debug.panic("OOM in parser error: {s}", .{@errorName(err)});
        };
        var loc = diag.locationFromOffset(self.source, tok.start);
        if (self.source_path.len != 0) loc.source_file = .{ .path = self.source_path, .text = self.source };
        self.diagnostics.add(.@"error", .parser, msg, loc) catch {};
    }

    pub fn errorHere(self: *Parser, comptime fmt: []const u8, args: anytype) void {
        self.errorTok(self.peek(), fmt, args);
    }

    pub fn parseModule(self: *Parser) NodeIdx {
        var decls = std.ArrayList(NodeIdx).empty;
        defer decls.deinit(self.allocator);

        while (!self.check(.eof)) {
            self.skipNewlinesAndSemicolons();
            if (self.check(.eof)) break;

            if (self.parseDecl()) |decl| {
                decls.append(self.allocator, decl) catch unreachable;
            } else {
                _ = self.advance();
            }
            self.skipNewlinesAndSemicolons();
        }

        const list = self.arena.allocNodeList(decls.items) catch NodeList{ .indices = &.{} };
        return self.appendNode(.{ .module = .{ .decls = list } });
    }

    fn parseDecl(self: *Parser) ?NodeIdx {
        return decl_parser.parseDecl(self);
    }

    pub fn parseLetStmt(self: *Parser) ?NodeIdx {
        return stmt_parser.parseLetStmt(self);
    }

    pub fn parseIfExpr(self: *Parser) ?NodeIdx {
        return stmt_parser.parseIfExpr(self);
    }

    pub fn parseMatchExpr(self: *Parser, keyword: StringRef) ?NodeIdx {
        return stmt_parser.parseMatchExpr(self, keyword);
    }

    pub fn parseBlock(self: *Parser) ?NodeIdx {
        return stmt_parser.parseBlock(self);
    }

    pub fn parseExpr(self: *Parser, min_prec: u8) ?NodeIdx {
        return expr_parser.parseExpr(self, min_prec);
    }

    pub fn parseComptime(self: *Parser) ?NodeIdx {
        return expr_parser.parseComptime(self);
    }

    pub fn recoverTo(self: *Parser, tag: TokenTag) void {
        while (self.pos < self.tokens.len) {
            const tok = self.peek();
            if (tok.tag == tag or tok.tag == .eof) return;
            self.pos += 1;
        }
    }
};

const TestResult = struct { arena: ast.AstArena, node: NodeIdx, source: []const u8 };

/// Parses `source` and requires a clean result: tests built on this helper
/// only assert AST shape, so a parser that also emitted a diagnostic (for
/// example a shorthand body it silently skipped) would otherwise still pass.
fn runTest(allocator: std.mem.Allocator, source: []const u8) !TestResult {
    var arena = ast.AstArena.init(allocator);
    errdefer arena.deinit();
    var lex = @import("../lexer/lexer.zig").Lexer.init(allocator, source);
    defer lex.deinit();
    const tokens = try lex.tokenize();
    var diags = diag.Diagnostics.init(allocator);
    diags.owns_messages = true;
    defer diags.deinit();
    var parser = Parser.init(allocator, tokens, source, &arena, &diags);
    const module = parser.parseModule();
    if (diags.hasErrors()) {
        std.debug.panic("unexpected parse error: {s}", .{diags.items.items[0].message});
    }
    return TestResult{ .arena = arena, .node = module, .source = source };
}

fn expectParseErrors(allocator: std.mem.Allocator, source: []const u8) !void {
    var arena = ast.AstArena.init(allocator);
    defer arena.deinit();
    var lex = @import("../lexer/lexer.zig").Lexer.init(allocator, source);
    defer lex.deinit();
    const tokens = try lex.tokenize();
    var diags = diag.Diagnostics.init(allocator);
    diags.owns_messages = true;
    defer diags.deinit();
    var parser = Parser.init(allocator, tokens, source, &arena, &diags);
    _ = parser.parseModule();
    try std.testing.expect(diags.hasErrors());
}

/// Rejects `source` and requires one diagnostic to mention `needle`, so a test
/// pins the guidance the user sees rather than just "something went wrong".
fn expectParseErrorContaining(allocator: std.mem.Allocator, source: []const u8, needle: []const u8) !void {
    var arena = ast.AstArena.init(allocator);
    defer arena.deinit();
    var lex = @import("../lexer/lexer.zig").Lexer.init(allocator, source);
    defer lex.deinit();
    const tokens = try lex.tokenize();
    var diags = diag.Diagnostics.init(allocator);
    diags.owns_messages = true;
    defer diags.deinit();
    var parser = Parser.init(allocator, tokens, source, &arena, &diags);
    _ = parser.parseModule();
    try std.testing.expect(diags.hasErrors());
    for (diags.items.items) |d| {
        if (std.mem.indexOf(u8, d.message, needle) != null) return;
    }
    std.debug.panic("no diagnostic contained '{s}'", .{needle});
}

/// Parses `source` and drops the result, so a test can only assert "this does
/// not crash". Diagnostics are expected and ignored.
fn expectNoCrash(allocator: std.mem.Allocator, source: []const u8) !void {
    var arena = ast.AstArena.init(allocator);
    defer arena.deinit();
    var lex = @import("../lexer/lexer.zig").Lexer.init(allocator, source);
    defer lex.deinit();
    // A prefix may not lex at all (an unterminated string); this test is about
    // the parser's recovery from whatever did lex.
    const tokens = lex.tokenize() catch return;
    var diags = diag.Diagnostics.init(allocator);
    diags.owns_messages = true;
    defer diags.deinit();
    var parser = Parser.init(allocator, tokens, source, &arena, &diags);
    _ = parser.parseModule();
}

fn getMod(res: *const TestResult) *const Node {
    return res.arena.get(res.node);
}

fn tagOf(node: *const Node) std.meta.Tag(Node) {
    return std.meta.activeTag(node.*);
}

fn nameOf(res: *const TestResult, id: ast.StringRef) []const u8 {
    return id.slice(res.source);
}

fn declAt(res: *const TestResult, i: usize) *const Node {
    return res.arena.get(res.arena.get(res.node).module.decls.indices[i]);
}

fn firstInitOfBody(res: *const TestResult) !*const Node {
    const body = res.arena.get(declAt(res, 0).fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    return res.arena.get(stmt.let_stmt.init_expr orelse return error.TestUnexpectedNull);
}

/// Value of a shorthand `fn` body: `fn f() = expr` stores the expression as the
/// value of an implicit `return`, not inside a block.
fn shorthandValue(res: *const TestResult, decl_index: usize) !*const Node {
    const body = res.arena.get(declAt(res, decl_index).fn_decl.body);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .return_stmt), tagOf(body));
    return res.arena.get(body.return_stmt.value orelse return error.TestUnexpectedNull);
}

test "parser: empty module" {
    var res = try runTest(std.testing.allocator, "");
    defer res.arena.deinit();
    try std.testing.expectEqual(@as(usize, 0), getMod(&res).module.decls.indices.len);
}

test "parser: simple function" {
    var res = try runTest(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 {
        \\    return a + b
        \\}
    );
    defer res.arena.deinit();
    const mod = getMod(&res);
    try std.testing.expectEqual(@as(usize, 1), mod.module.decls.indices.len);
    const decl = res.arena.get(mod.module.decls.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .fn_decl), tagOf(decl));
    const body = res.arena.get(decl.fn_decl.body);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .block), tagOf(body));
    try std.testing.expectEqual(@as(usize, 1), body.block.stmts.indices.len);
    const ret = res.arena.get(body.block.stmts.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .return_stmt), tagOf(ret));
}

test "parser: extern function declaration has a signature and no body" {
    var res = try runTest(std.testing.allocator,
        \\extern fn wfr_std_string_len(value: String) -> i64;
        \\fn main() -> i32 { return 0 }
    );
    defer res.arena.deinit();

    try std.testing.expectEqual(@as(usize, 2), getMod(&res).module.decls.indices.len);
    const decl = declAt(&res, 0);
    try std.testing.expect(decl.fn_decl.is_extern);
    try std.testing.expectEqual(NodeIdx.none, decl.fn_decl.body);
    try std.testing.expectEqual(@as(usize, 1), decl.fn_decl.params.indices.len);
    try std.testing.expectEqualStrings("i64", nameOf(&res, res.arena.get(decl.fn_decl.return_type.?).identifier));
    try std.testing.expect(!declAt(&res, 1).fn_decl.is_extern);
}

test "parser: extern functions reject bodies generics and main" {
    try expectParseErrorContaining(std.testing.allocator,
        \\extern fn get() -> i32 { return 1 }
    , "cannot have a body");
    try expectParseErrorContaining(std.testing.allocator,
        \\extern fn get() -> i32 = 1
    , "cannot have a body");
    try expectParseErrorContaining(std.testing.allocator,
        \\extern fn identity[T](value: T) -> T
    , "cannot have generic parameters");
    try expectParseErrorContaining(std.testing.allocator,
        \\extern fn main() -> i32
    , "'main' cannot be an extern function");
}

test "parser: struct declaration" {
    var res = try runTest(std.testing.allocator,
        \\struct Vec2 {
        \\    x: f64
        \\    y: f64
        \\}
    );
    defer res.arena.deinit();
    const mod = getMod(&res);
    try std.testing.expectEqual(@as(usize, 1), mod.module.decls.indices.len);
    const decl = res.arena.get(mod.module.decls.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .struct_decl), tagOf(decl));
    try std.testing.expectEqual(@as(usize, 2), decl.struct_decl.fields.indices.len);
}

test "parser: enum declaration" {
    var res = try runTest(std.testing.allocator,
        \\enum Option[T] {
        \\    Some(T)
        \\    None
        \\}
    );
    defer res.arena.deinit();
    const mod = getMod(&res);
    const decl = res.arena.get(mod.module.decls.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .enum_decl), tagOf(decl));
    try std.testing.expectEqual(@as(usize, 2), decl.enum_decl.variants.indices.len);
}

test "parser: interface declaration is rejected" {
    try expectParseErrors(std.testing.allocator,
        \\interface Speakable {
        \\    fn speak(self: &Self) -> String
        \\}
    );
}

test "parser: if expression" {
    var res = try runTest(std.testing.allocator,
        \\fn foo(x: i32) -> i32 {
        \\    if x > 0 {
        \\        return x
        \\    } else {
        \\        return -x
        \\    }
        \\}
    );
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    const body = res.arena.get(decl.fn_decl.body);
    const if_expr = res.arena.get(body.block.stmts.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .if_expr), tagOf(if_expr));
    try std.testing.expect(if_expr.if_expr.else_body != null);
}

test "parser: for range loop" {
    var res = try runTest(std.testing.allocator,
        \\fn sum() -> i32 {
        \\    mut s: i32 = 0
        \\    for i in 0..10 {
        \\        s = s + i
        \\    }
        \\    return s
        \\}
    );
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    const body = res.arena.get(decl.fn_decl.body);
    try std.testing.expectEqual(@as(usize, 3), body.block.stmts.indices.len);
    const for_stmt = res.arena.get(body.block.stmts.indices[1]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .for_range), tagOf(for_stmt));
}

test "parser: match expression" {
    var res = try runTest(std.testing.allocator,
        \\fn check(x: i32) -> i32 {
        \\    match x {
        \\        1 => 10,
        \\        2 => 20,
        \\    }
        \\}
    );
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    const body = res.arena.get(decl.fn_decl.body);
    const match = res.arena.get(body.block.stmts.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .match_expr), tagOf(match));
    try std.testing.expectEqual(@as(usize, 2), match.match_expr.arms.indices.len);
}

test "parser: import declaration" {
    var res = try runTest(std.testing.allocator, "import math");
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .import_decl), tagOf(decl));
    try std.testing.expectEqual(@as(usize, 1), decl.import_decl.path.indices.len);
}

test "parser: import with alias" {
    var res = try runTest(std.testing.allocator, "import utils as u");
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .import_decl), tagOf(decl));
    try std.testing.expect(decl.import_decl.alias != null);
}

test "parser: struct with methods is rejected" {
    try expectParseErrors(std.testing.allocator,
        \\struct Vec2 {
        \\    x: f64
        \\    y: f64
        \\
        \\    fn add(self: &Vec2, other: &Vec2) -> Vec2 {
        \\        return Vec2{ .x = self.x + other.x, .y = self.y + other.y }
        \\    }
        \\}
    );
}

test "parser: let with type annotation" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let x: i32 = 42
        \\    mut y: f64 = 3.14
        \\}
    );
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    const body = res.arena.get(decl.fn_decl.body);
    try std.testing.expectEqual(@as(usize, 2), body.block.stmts.indices.len);
    const let1 = res.arena.get(body.block.stmts.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .let_stmt), tagOf(let1));
    try std.testing.expectEqual(false, let1.let_stmt.mutable);
    try std.testing.expect(let1.let_stmt.ty != null);
    try std.testing.expect(let1.let_stmt.init_expr != null);
    const let2 = res.arena.get(body.block.stmts.indices[1]);
    try std.testing.expectEqual(true, let2.let_stmt.mutable);
}

test "parser: let with inferred type" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let z = x + 10
        \\}
    );
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    const body = res.arena.get(decl.fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .let_stmt), tagOf(stmt));
    try std.testing.expectEqual(false, stmt.let_stmt.mutable);
    try std.testing.expect(stmt.let_stmt.ty == null);
    try std.testing.expect(stmt.let_stmt.init_expr != null);
}

test "parser: module-level constants and mutable globals" {
    var res = try runTest(std.testing.allocator,
        \\let threshold = 7
        \\mut counter: i32 = 0
        \\fn main() -> i32 { return counter }
    );
    defer res.arena.deinit();
    try std.testing.expectEqual(@as(usize, 3), getMod(&res).module.decls.indices.len);
    const constant = res.arena.get(getMod(&res).module.decls.indices[0]);
    const mutable_global = res.arena.get(getMod(&res).module.decls.indices[1]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .let_stmt), tagOf(constant));
    try std.testing.expectEqual(false, constant.let_stmt.mutable);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .let_stmt), tagOf(mutable_global));
    try std.testing.expectEqual(true, mutable_global.let_stmt.mutable);
}

test "parser: call expression" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    foo("hello")
        \\}
    );
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    const body = res.arena.get(decl.fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    const call = res.arena.get(stmt.expr_stmt.expr);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .call), tagOf(call));
}

test "parser: print as field name after dot" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    io.print("hello")
        \\}
    );
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    const body = res.arena.get(decl.fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    const call = res.arena.get(stmt.expr_stmt.expr);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .call), tagOf(call));
    const callee = res.arena.get(call.call.func);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .field_access), tagOf(callee));
}

test "parser: field access in call position" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    foo.bar()
        \\}
    );
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    const body = res.arena.get(decl.fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    const call = res.arena.get(stmt.expr_stmt.expr);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .call), tagOf(call));
}

test "parser: while loop" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    while true {
        \\        print("looping")
        \\    }
        \\}
    );
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    const body = res.arena.get(decl.fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .while_expr), tagOf(stmt));
}

test "parser: break and continue statements" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    while true {
        \\        break
        \\        continue
        \\    }
        \\}
    );
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    const body = res.arena.get(decl.fn_decl.body);
    const loop = res.arena.get(body.block.stmts.indices[0]);
    const loop_body = res.arena.get(loop.while_expr.body);
    try std.testing.expectEqual(@as(usize, 2), loop_body.block.stmts.indices.len);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .break_stmt), tagOf(res.arena.get(loop_body.block.stmts.indices[0])));
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .continue_stmt), tagOf(res.arena.get(loop_body.block.stmts.indices[1])));
}

test "parser: unreachable statement" {
    var res = try runTest(std.testing.allocator,
        \\fn main() -> i32 {
        \\    unreachable
        \\}
    );
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    const body = res.arena.get(decl.fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .unreachable_stmt), tagOf(stmt));
    try std.testing.expectEqualStrings("unreachable", stmt.unreachable_stmt.slice(res.source));
}

test "parser: labeled loops and targeted loop control" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    outer: while true {
        \\        inner: for i in 0..3 {
        \\            break outer
        \\            continue inner
        \\        }
        \\    }
        \\}
    );
    defer res.arena.deinit();

    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    const body = res.arena.get(decl.fn_decl.body);
    const outer = res.arena.get(body.block.stmts.indices[0]);
    try std.testing.expectEqualStrings("outer", nameOf(&res, outer.while_expr.label orelse return error.TestUnexpectedNull));

    const outer_body = res.arena.get(outer.while_expr.body);
    const inner = res.arena.get(outer_body.block.stmts.indices[0]);
    try std.testing.expectEqualStrings("inner", nameOf(&res, inner.for_range.label orelse return error.TestUnexpectedNull));

    const inner_body = res.arena.get(inner.for_range.body);
    const break_stmt = res.arena.get(inner_body.block.stmts.indices[0]).break_stmt;
    const continue_stmt = res.arena.get(inner_body.block.stmts.indices[1]).continue_stmt;
    try std.testing.expectEqualStrings("outer", nameOf(&res, break_stmt.label orelse return error.TestUnexpectedNull));
    try std.testing.expectEqualStrings("inner", nameOf(&res, continue_stmt.label orelse return error.TestUnexpectedNull));
}

test "parser: defer statement" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    defer cleanup()
        \\}
    );
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    const body = res.arena.get(decl.fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .defer_stmt), tagOf(stmt));
}

test "parser: single-expression function" {
    var res = try runTest(std.testing.allocator,
        \\fn double(x: i32) -> i32 = x * 2
    );
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .fn_decl), tagOf(decl));
    const body = res.arena.get(decl.fn_decl.body);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .return_stmt), tagOf(body));
    const ret = body.return_stmt;
    try std.testing.expect(ret.value != null);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .binary_op), tagOf(res.arena.get(ret.value.?)));
}

test "parser: impl block is rejected" {
    try expectParseErrors(std.testing.allocator,
        \\impl Vec2 {
        \\    fn zero() -> Vec2 {
        \\        return Vec2{ .x = 0.0, .y = 0.0 }
        \\    }
        \\}
    );
}

test "parser: impl type is rejected" {
    try expectParseErrors(std.testing.allocator,
        \\fn describe(s: &impl Shape) -> i32 {
        \\    return s.speak()
        \\}
    );
}

test "parser: struct init expression" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let v = Vec2{ .x = 1.0, .y = 2.0 }
        \\}
    );
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    const body = res.arena.get(decl.fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    const init_expr = stmt.let_stmt.init_expr orelse return error.TestUnexpectedNull;
    const struct_init = res.arena.get(init_expr);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .struct_init), tagOf(struct_init));
    try std.testing.expectEqual(@as(usize, 2), struct_init.struct_init.fields.indices.len);
}

test "parser: index access" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let x = list[0]
        \\}
    );
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    const body = res.arena.get(decl.fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    const expr = stmt.let_stmt.init_expr orelse return error.TestUnexpectedNull;
    const idx = res.arena.get(expr);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .index_access), tagOf(idx));
}

test "parser: array type and literal" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let values: [3]i32 = [1, 2, 3]
        \\}
    );
    defer res.arena.deinit();

    const body = res.arena.get(declAt(&res, 0).fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]).let_stmt;
    const ty = res.arena.get(stmt.ty orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .array_type), tagOf(ty));
    try std.testing.expectEqual(@as(i64, 3), res.arena.get(ty.array_type.size).int_literal);
    try std.testing.expectEqualStrings("i32", nameOf(&res, res.arena.get(ty.array_type.elem).identifier));

    const literal = res.arena.get(stmt.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .array_literal), tagOf(literal));
    try std.testing.expectEqual(@as(usize, 3), literal.array_literal.indices.len);
}

test "parser: slice type and full and bounded slice expressions" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let values = [1, 2, 3]
        \\    let all: []i32 = values[..]
        \\    let middle = values[0..2]
        \\}
    );
    defer res.arena.deinit();

    const body = res.arena.get(declAt(&res, 0).fn_decl.body);
    const all = res.arena.get(body.block.stmts.indices[1]).let_stmt;
    const ty = res.arena.get(all.ty orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .array_type), tagOf(ty));
    try std.testing.expectEqual(NodeIdx.none, ty.array_type.size);

    const full = res.arena.get(all.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .index_access), tagOf(full));
    const full_range = res.arena.get(full.index_access.index).range_expr;
    try std.testing.expectEqual(NodeIdx.none, full_range.start);
    try std.testing.expectEqual(NodeIdx.none, full_range.end);

    const bounded_stmt = res.arena.get(body.block.stmts.indices[2]).let_stmt;
    const bounded = res.arena.get(bounded_stmt.init_expr orelse return error.TestUnexpectedNull);
    const bounded_range = res.arena.get(bounded.index_access.index).range_expr;
    try std.testing.expectEqual(@as(i64, 0), res.arena.get(bounded_range.start).int_literal);
    try std.testing.expectEqual(@as(i64, 2), res.arena.get(bounded_range.end).int_literal);
}

test "parser: module with multiple declarations" {
    var res = try runTest(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 {
        \\    return a + b
        \\}
        \\
        \\fn sub(a: i32, b: i32) -> i32 {
        \\    return a - b
        \\}
    );
    defer res.arena.deinit();
    try std.testing.expectEqual(@as(usize, 2), getMod(&res).module.decls.indices.len);
}

test "parser: namespace import with alias" {
    const source = "import os::path as p";
    var res = try runTest(std.testing.allocator, source);
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .import_decl), tagOf(decl));
    try std.testing.expectEqual(@as(usize, 2), decl.import_decl.path.indices.len);
    try std.testing.expectEqualStrings("os", res.arena.get(decl.import_decl.path.indices[0]).identifier.slice(source));
    try std.testing.expectEqualStrings("path", res.arena.get(decl.import_decl.path.indices[1]).identifier.slice(source));
    try std.testing.expectEqualStrings("p", decl.import_decl.alias.?.slice(source));
}

test "parser: closure expression" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let f = |x: i32| x + 1
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(res.arena.get(getMod(&res).module.decls.indices[0]).fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    const init = res.arena.get(stmt.let_stmt.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .closure), tagOf(init));
    try std.testing.expectEqual(@as(usize, 1), init.closure.params.indices.len);
}

test "parser: zero-arg closure" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let f = || 42
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(res.arena.get(getMod(&res).module.decls.indices[0]).fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    const init = res.arena.get(stmt.let_stmt.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .closure), tagOf(init));
    try std.testing.expectEqual(@as(usize, 0), init.closure.params.indices.len);
}

test "parser: pipeline operator" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let y = x |> f
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(res.arena.get(getMod(&res).module.decls.indices[0]).fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    const init = res.arena.get(stmt.let_stmt.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .pipeline), tagOf(init));
}

test "parser: pipeline binds looser than arithmetic" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let y = a + b |> f
        \\}
    );
    defer res.arena.deinit();
    const init = try firstInitOfBody(&res);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .pipeline), tagOf(init));
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .binary_op), tagOf(res.arena.get(init.pipeline.lhs)));
    const rhs = res.arena.get(init.pipeline.rhs);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .identifier), tagOf(rhs));
    try std.testing.expectEqualStrings("f", nameOf(&res, rhs.identifier));
}

test "parser: pipeline chain is left associative" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let y = x |> f |> g
        \\}
    );
    defer res.arena.deinit();
    const init = try firstInitOfBody(&res);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .pipeline), tagOf(init));
    const inner = res.arena.get(init.pipeline.lhs);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .pipeline), tagOf(inner));
    const rhs = res.arena.get(init.pipeline.rhs);
    try std.testing.expectEqualStrings("g", nameOf(&res, rhs.identifier));
}

test "parser: pipeline with call and hole" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let v3 = v1 |> add(_, v2)
        \\}
    );
    defer res.arena.deinit();
    const init = try firstInitOfBody(&res);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .pipeline), tagOf(init));
    const call = res.arena.get(init.pipeline.rhs);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .call), tagOf(call));
    try std.testing.expectEqual(@as(usize, 2), call.call.args.indices.len);
    const hole = res.arena.get(call.call.args.indices[0]);
    try std.testing.expectEqualStrings("_", nameOf(&res, hole.identifier));
}

test "parser: piped closure call" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let y = x |> |v| v + 1
        \\}
    );
    defer res.arena.deinit();
    const init = try firstInitOfBody(&res);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .pipeline), tagOf(init));
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .closure), tagOf(res.arena.get(init.pipeline.rhs)));
}

test "parser: closure with block body" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let f = |x: i32| { let y = x + 1
        \\        return y }
        \\}
    );
    defer res.arena.deinit();
    const init = try firstInitOfBody(&res);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .closure), tagOf(init));
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .block), tagOf(res.arena.get(init.closure.body)));
}

test "parser: closure returning a closure" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let outer = |x| { let inner = |y| x + y
        \\        return inner }
        \\}
    );
    defer res.arena.deinit();
    const init = try firstInitOfBody(&res);
    const body = res.arena.get(init.closure.body);
    const inner_stmt = res.arena.get(body.block.stmts.indices[0]);
    const inner = res.arena.get(inner_stmt.let_stmt.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .closure), tagOf(inner));
}

test "parser: fn name used as a value" {
    var res = try runTest(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 {
        \\    return a + b
        \\}
        \\
        \\fn main() -> i32 {
        \\    return apply(add, 2, 3)
        \\}
    );
    defer res.arena.deinit();
    const main_decl = declAt(&res, 1);
    const body = res.arena.get(main_decl.fn_decl.body);
    const ret = res.arena.get(body.block.stmts.indices[0]);
    const call = res.arena.get(ret.return_stmt.value orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .call), tagOf(call));
    try std.testing.expectEqual(@as(usize, 3), call.call.args.indices.len);
    const fn_name = res.arena.get(call.call.args.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .identifier), tagOf(fn_name));
    try std.testing.expectEqualStrings("add", nameOf(&res, fn_name.identifier));
}

test "parser: fn type in param position" {
    var res = try runTest(std.testing.allocator,
        \\fn apply(f: fn(i32, i32) -> i32, x: i32, y: i32) -> i32 {
        \\    return f(x, y)
        \\}
    );
    defer res.arena.deinit();
    const decl = declAt(&res, 0);
    try std.testing.expectEqual(@as(usize, 3), decl.fn_decl.params.indices.len);
    const param = res.arena.get(decl.fn_decl.params.indices[0]);
    const fn_ty = res.arena.get(param.param.ty);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .fn_type), tagOf(fn_ty));
    try std.testing.expectEqual(@as(usize, 2), fn_ty.fn_type.params.indices.len);
    const ret = res.arena.get(fn_ty.fn_type.return_type);
    try std.testing.expectEqualStrings("i32", nameOf(&res, ret.identifier));
}

test "parser: fn type as return type" {
    var res = try runTest(std.testing.allocator,
        \\fn make_adder(base: i32) -> fn(i32) -> i32 = |x| x + base
    );
    defer res.arena.deinit();
    const decl = declAt(&res, 0);
    const return_ty = res.arena.get(decl.fn_decl.return_type orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .fn_type), tagOf(return_ty));
    try std.testing.expectEqual(@as(usize, 1), return_ty.fn_type.params.indices.len);
    const shorthand = res.arena.get(decl.fn_decl.body);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .return_stmt), tagOf(shorthand));
    const closure = res.arena.get(shorthand.return_stmt.value orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .closure), tagOf(closure));
}

test "parser: fn type in let annotation" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let f: fn(i32) -> i32 = add
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(declAt(&res, 0).fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    const fn_ty = res.arena.get(stmt.let_stmt.ty orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .fn_type), tagOf(fn_ty));
    const init = res.arena.get(stmt.let_stmt.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqualStrings("add", nameOf(&res, init.identifier));
}

test "parser: fn type in struct field" {
    var res = try runTest(std.testing.allocator,
        \\struct Handler {
        \\    cb: fn(i32) -> i32
        \\}
    );
    defer res.arena.deinit();
    const decl = declAt(&res, 0);
    const field = res.arena.get(decl.struct_decl.fields.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(TypeRepr), .plain), @as(std.meta.Tag(TypeRepr), field.field.ty));
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .fn_type), tagOf(res.arena.get(field.field.ty.plain)));
}

test "parser: zero-parameter and nested fn types" {
    var res = try runTest(std.testing.allocator,
        \\fn higher(f: fn() -> fn(i32) -> i32) -> fn(i32) -> i32 {
        \\    return f()
        \\}
    );
    defer res.arena.deinit();
    const decl = declAt(&res, 0);
    const param = res.arena.get(decl.fn_decl.params.indices[0]);
    const outer = res.arena.get(param.param.ty);
    try std.testing.expectEqual(@as(usize, 0), outer.fn_type.params.indices.len);
    const inner = res.arena.get(outer.fn_type.return_type);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .fn_type), tagOf(inner));
    const decl_return = res.arena.get(decl.fn_decl.return_type orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .fn_type), tagOf(decl_return));
}

test "parser: fn type in expression position" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let t = fn(i32) -> i32
        \\}
    );
    defer res.arena.deinit();
    const init = try firstInitOfBody(&res);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .fn_type), tagOf(init));
    try std.testing.expectEqual(@as(usize, 1), init.fn_type.params.indices.len);
}

test "parser: fn type without arrow is rejected" {
    try expectParseErrors(std.testing.allocator,
        \\fn f(x: fn(i32) i32) -> i32 {
        \\    return 0
        \\}
    );
}

test "parser: bare fn in type position is rejected" {
    try expectParseErrors(std.testing.allocator,
        \\fn main() {
        \\    let f: fn = add
        \\}
    );
}

test "parser: postfix try propagation" {
    var res = try runTest(std.testing.allocator,
        \\fn main() -> i32 {
        \\    return foo()?
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(res.arena.get(getMod(&res).module.decls.indices[0]).fn_decl.body);
    const ret = res.arena.get(body.block.stmts.indices[0]);
    const value = res.arena.get(ret.return_stmt.value orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .try_propagate), tagOf(value));
}

test "parser: comptime block and expression" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let a = comptime { 1 }
        \\    let b = comptime 1 + 2
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(res.arena.get(getMod(&res).module.decls.indices[0]).fn_decl.body);
    const stmt_a = res.arena.get(body.block.stmts.indices[0]);
    const init_a = res.arena.get(stmt_a.let_stmt.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .comptime_block), tagOf(init_a));
    const stmt_b = res.arena.get(body.block.stmts.indices[1]);
    const init_b = res.arena.get(stmt_b.let_stmt.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .comptime_expr), tagOf(init_b));
}

test "parser: unsafe block expression" {
    var res = try runTest(std.testing.allocator,
        \\fn main() -> i32 {
        \\    return unsafe {
        \\        let value = 1
        \\        value
        \\    }
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(declAt(&res, 0).fn_decl.body);
    const ret = res.arena.get(body.block.stmts.indices[0]);
    const unsafe_node = res.arena.get(ret.return_stmt.value orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .unsafe_block), tagOf(unsafe_node));
    const block = res.arena.get(unsafe_node.unsafe_block);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .block), tagOf(block));
    try std.testing.expectEqual(@as(usize, 2), block.block.stmts.indices.len);
}

test "parser: unsafe requires a block" {
    try expectParseErrorContaining(std.testing.allocator,
        \\fn main() -> i32 {
        \\    return unsafe 1
        \\}
    , "expected '{' after 'unsafe'");
}

test "parser: region expression" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    region r {
        \\        let x = 1
        \\    }
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(res.arena.get(getMod(&res).module.decls.indices[0]).fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    const region = res.arena.get(stmt.expr_stmt.expr);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .region_expr), tagOf(region));
    try std.testing.expectEqual(@as(u32, 1), region.region_expr.name.end - region.region_expr.name.start);
}

test "parser: move expression" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let y = move x
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(res.arena.get(getMod(&res).module.decls.indices[0]).fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    const init = res.arena.get(stmt.let_stmt.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .move_expr), tagOf(init));
}

test "parser: comptime builtin call" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let n = @sizeof(i32)
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(res.arena.get(getMod(&res).module.decls.indices[0]).fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    const init = res.arena.get(stmt.let_stmt.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .comptime_call), tagOf(init));
    try std.testing.expectEqual(@as(u32, 6), init.comptime_call.name.end - init.comptime_call.name.start);
    try std.testing.expectEqual(@as(usize, 1), init.comptime_call.args.indices.len);
}

test "parser: match guard" {
    var res = try runTest(std.testing.allocator,
        \\fn f(x: i32) -> i32 {
        \\    match x {
        \\        n if n > 0 => 1,
        \\        _ => 0,
        \\    }
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(res.arena.get(getMod(&res).module.decls.indices[0]).fn_decl.body);
    const match = res.arena.get(body.block.stmts.indices[0]);
    const arm0 = res.arena.get(match.match_expr.arms.indices[0]);
    try std.testing.expect(arm0.match_arm.guard != null);
    const arm1 = res.arena.get(match.match_expr.arms.indices[1]);
    try std.testing.expect(arm1.match_arm.guard == null);
}

test "parser: postfix dereference reads and assignment" {
    var res = try runTest(std.testing.allocator,
        \\fn f(p: &mut i32, q: &i32) -> i32 {
        \\    p.* = q.*
        \\    return p.*
        \\}
    );
    defer res.arena.deinit();

    const body = res.arena.get(declAt(&res, 0).fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    const assign = res.arena.get(stmt.expr_stmt.expr);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .binary_op), tagOf(assign));
    try std.testing.expectEqual(BinaryOp.assign, assign.binary_op.op);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .deref), tagOf(res.arena.get(assign.binary_op.left)));
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .deref), tagOf(res.arena.get(assign.binary_op.right)));

    const ret = res.arena.get(body.block.stmts.indices[1]);
    const value = res.arena.get(ret.return_stmt.value orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .deref), tagOf(value));
}

test "parser: reference type representations" {
    var res = try runTest(std.testing.allocator,
        \\struct S {
        \\    p: &i32
        \\    q: &mut bool
        \\}
    );
    defer res.arena.deinit();
    const decl = res.arena.get(getMod(&res).module.decls.indices[0]);
    const field0 = res.arena.get(decl.struct_decl.fields.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(TypeRepr), .reference), @as(std.meta.Tag(TypeRepr), field0.field.ty));
    const field1 = res.arena.get(decl.struct_decl.fields.indices[1]);
    try std.testing.expectEqual(@as(std.meta.Tag(TypeRepr), .mut_reference), @as(std.meta.Tag(TypeRepr), field1.field.ty));
}

test "parser: address-of lvalues and annotated reference locals" {
    var res = try runTest(std.testing.allocator,
        \\fn f(s: S, p: &mut i32) {
        \\    let q: &mut &i32 = &p
        \\    let a = &s.value
        \\    let b = &p.*
        \\    let c = &s.values[0]
        \\}
    );
    defer res.arena.deinit();

    const body = res.arena.get(declAt(&res, 0).fn_decl.body);
    const q = res.arena.get(body.block.stmts.indices[0]).let_stmt;
    const q_ty = res.arena.get(q.ty orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .unary_op), tagOf(q_ty));
    try std.testing.expectEqual(ast.UnaryOp.mut_ref, q_ty.unary_op.op);
    const q_pointee = res.arena.get(q_ty.unary_op.operand);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .unary_op), tagOf(q_pointee));
    try std.testing.expectEqual(ast.UnaryOp.ref, q_pointee.unary_op.op);

    const a = res.arena.get(body.block.stmts.indices[1]).let_stmt;
    const a_init = res.arena.get(a.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .field_access), tagOf(res.arena.get(a_init.unary_op.operand)));
    const b = res.arena.get(body.block.stmts.indices[2]).let_stmt;
    const b_init = res.arena.get(b.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .deref), tagOf(res.arena.get(b_init.unary_op.operand)));
    const c = res.arena.get(body.block.stmts.indices[3]).let_stmt;
    const c_init = res.arena.get(c.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .index_access), tagOf(res.arena.get(c_init.unary_op.operand)));
}

test "parser: wildcard binding" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let _ = 1
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(res.arena.get(getMod(&res).module.decls.indices[0]).fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .let_stmt), tagOf(stmt));
    try std.testing.expectEqual(@as(u32, 1), stmt.let_stmt.name.end - stmt.let_stmt.name.start);
}

// --- shorthand `fn` bodies (`docs/syntax.md` §4.3) ---

test "parser: shorthand body is a pipeline" {
    var res = try runTest(std.testing.allocator,
        \\fn f(x: i32) -> i32 = x |> g |> h
    );
    defer res.arena.deinit();
    const value = try shorthandValue(&res, 0);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .pipeline), tagOf(value));
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .pipeline), tagOf(res.arena.get(value.pipeline.lhs)));
    try std.testing.expectEqualStrings("h", nameOf(&res, res.arena.get(value.pipeline.rhs).identifier));
}

test "parser: shorthand body accepts a struct initializer" {
    var res = try runTest(std.testing.allocator,
        \\fn zero() -> Vec2 = Vec2 { .x = 0.0, .y = 0.0 }
    );
    defer res.arena.deinit();
    const value = try shorthandValue(&res, 0);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .struct_init), tagOf(value));
    try std.testing.expectEqual(@as(usize, 2), value.struct_init.fields.indices.len);
}

test "parser: shorthand body accepts if and match" {
    var res = try runTest(std.testing.allocator,
        \\fn abs(x: i32) -> i32 = if x > 0 { x } else { -x }
        \\fn zero(x: i32) -> i32 = match x { 1 => 1, _ => 0 }
    );
    defer res.arena.deinit();
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .if_expr), tagOf(try shorthandValue(&res, 0)));
    const match_expr = try shorthandValue(&res, 1);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .match_expr), tagOf(match_expr));
    try std.testing.expectEqual(@as(usize, 2), match_expr.match_expr.arms.indices.len);
}

test "parser: shorthand body accepts a closure block and propagation" {
    var res = try runTest(std.testing.allocator,
        \\fn adder() -> Fn = |x| { x + 1 }
        \\fn f() -> i32 = g()?
    );
    defer res.arena.deinit();
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .closure), tagOf(try shorthandValue(&res, 0)));
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .try_propagate), tagOf(try shorthandValue(&res, 1)));
}

test "parser: shorthand body on a generic function" {
    var res = try runTest(std.testing.allocator,
        \\fn first[T](xs: Slice[T]) -> T = xs[0]
    );
    defer res.arena.deinit();
    const decl = declAt(&res, 0);
    try std.testing.expectEqual(@as(usize, 1), decl.fn_decl.generic_params.indices.len);
    const gp = res.arena.get(decl.fn_decl.generic_params.indices[0]);
    try std.testing.expectEqualStrings("T", nameOf(&res, gp.identifier));
    const value = try shorthandValue(&res, 0);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .index_access), tagOf(value));
}

test "parser: function without a body is rejected" {
    try expectParseErrorContaining(std.testing.allocator,
        \\fn f(x: i32) -> i32
    , "for function body");
}

// --- generic applications (`docs/syntax.md` §4.6, §6.1) ---

test "parser: multi-argument generic application" {
    var res = try runTest(std.testing.allocator,
        \\fn unwrap(r: Result[i32, String]) -> Pair[i32, f64] { return p }
    );
    defer res.arena.deinit();
    const decl = declAt(&res, 0);
    const param = res.arena.get(decl.fn_decl.params.indices[0]);
    const arg = res.arena.get(param.param.ty);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .generic_app), tagOf(arg));
    try std.testing.expectEqualStrings("Result", nameOf(&res, res.arena.get(arg.generic_app.base).identifier));
    try std.testing.expectEqual(@as(usize, 2), arg.generic_app.args.indices.len);
    try std.testing.expectEqualStrings("i32", nameOf(&res, res.arena.get(arg.generic_app.args.indices[0]).identifier));
    try std.testing.expectEqualStrings("String", nameOf(&res, res.arena.get(arg.generic_app.args.indices[1]).identifier));

    const ret = res.arena.get(decl.fn_decl.return_type orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .generic_app), tagOf(ret));
    try std.testing.expectEqualStrings("Pair", nameOf(&res, res.arena.get(ret.generic_app.base).identifier));
}

test "parser: nested and multi-argument generic applications" {
    var res = try runTest(std.testing.allocator,
        \\fn f(a: Result[Option[i32], String], b: Pair[Pair[i32, f64], Pair[i32, f64]], c: Vec[Vec[Vec[i32]]]) { }
    );
    defer res.arena.deinit();
    const params = declAt(&res, 0).fn_decl.params;

    const a = res.arena.get(res.arena.get(params.indices[0]).param.ty);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .generic_app), tagOf(a));
    const a0 = res.arena.get(a.generic_app.args.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .index_access), tagOf(a0));
    try std.testing.expectEqualStrings("Option", nameOf(&res, res.arena.get(a0.index_access.object).identifier));

    const b = res.arena.get(res.arena.get(params.indices[1]).param.ty);
    try std.testing.expectEqual(@as(usize, 2), b.generic_app.args.indices.len);
    const b0 = res.arena.get(b.generic_app.args.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .generic_app), tagOf(b0));
    try std.testing.expectEqual(@as(usize, 2), b0.generic_app.args.indices.len);
    try std.testing.expectEqualStrings("f64", nameOf(&res, res.arena.get(b0.generic_app.args.indices[1]).identifier));

    const c = res.arena.get(res.arena.get(params.indices[2]).param.ty);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .index_access), tagOf(c));
    const c0 = res.arena.get(c.index_access.index);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .index_access), tagOf(c0));
    const c00 = res.arena.get(c0.index_access.index);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .index_access), tagOf(c00));
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .identifier), tagOf(res.arena.get(c00.index_access.index)));
}

test "parser: generic arguments span newlines and allow a trailing comma" {
    var res = try runTest(std.testing.allocator,
        \\fn f(r: Result[
        \\    i32,
        \\    String,
        \\]) { }
    );
    defer res.arena.deinit();
    const arg = res.arena.get(res.arena.get(declAt(&res, 0).fn_decl.params.indices[0]).param.ty);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .generic_app), tagOf(arg));
    try std.testing.expectEqual(@as(usize, 2), arg.generic_app.args.indices.len);
    try std.testing.expectEqualStrings("String", nameOf(&res, res.arena.get(arg.generic_app.args.indices[1]).identifier));
}

test "parser: generic application in let annotation and struct field" {
    var res = try runTest(std.testing.allocator,
        \\struct Holder {
        \\    value: Result[i32, String]
        \\}
        \\fn f() {
        \\    let pair: Pair[i32, f64] = g()
        \\}
    );
    defer res.arena.deinit();
    const field = res.arena.get(declAt(&res, 0).struct_decl.fields.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(TypeRepr), .plain), @as(std.meta.Tag(TypeRepr), field.field.ty));
    const field_ty = res.arena.get(field.field.ty.plain);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .generic_app), tagOf(field_ty));
    try std.testing.expectEqual(@as(usize, 2), field_ty.generic_app.args.indices.len);

    const body = res.arena.get(declAt(&res, 1).fn_decl.body);
    const let_stmt = res.arena.get(body.block.stmts.indices[0]);
    const annotation = res.arena.get(let_stmt.let_stmt.ty orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .generic_app), tagOf(annotation));
    try std.testing.expectEqualStrings("Pair", nameOf(&res, res.arena.get(annotation.generic_app.base).identifier));
}

test "parser: reference to a multi-argument generic" {
    var res = try runTest(std.testing.allocator,
        \\fn f(shared: &Result[i32, String], owned: &mut Result[i32, String]) { }
    );
    defer res.arena.deinit();
    const params = declAt(&res, 0).fn_decl.params;
    for (params.indices) |idx| {
        const unary = res.arena.get(res.arena.get(idx).param.ty);
        try std.testing.expectEqual(@as(std.meta.Tag(Node), .unary_op), tagOf(unary));
        const app = res.arena.get(unary.unary_op.operand);
        try std.testing.expectEqual(@as(std.meta.Tag(Node), .generic_app), tagOf(app));
        try std.testing.expectEqual(@as(usize, 2), app.generic_app.args.indices.len);
    }
}

test "parser: single-argument brackets stay an index access" {
    var res = try runTest(std.testing.allocator,
        \\fn first(xs: Slice[i32]) -> i32 { return xs[0] }
    );
    defer res.arena.deinit();
    const decl = declAt(&res, 0);
    const param_ty = res.arena.get(res.arena.get(decl.fn_decl.params.indices[0]).param.ty);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .index_access), tagOf(param_ty));
    try std.testing.expectEqualStrings("Slice", nameOf(&res, res.arena.get(param_ty.index_access.object).identifier));
    const body = res.arena.get(decl.fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    const value = res.arena.get(stmt.return_stmt.value orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .index_access), tagOf(value));
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .int_literal), tagOf(res.arena.get(value.index_access.index)));
}

test "parser: multi-argument generic application nests behind a call and a shift" {
    var res = try runTest(std.testing.allocator,
        \\fn f() {
        \\    let a = make()[0]
        \\    let b = x << 1
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(declAt(&res, 0).fn_decl.body);
    const a = res.arena.get(res.arena.get(body.block.stmts.indices[0]).let_stmt.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .index_access), tagOf(a));
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .call), tagOf(res.arena.get(a.index_access.object)));
    const b = res.arena.get(res.arena.get(body.block.stmts.indices[1]).let_stmt.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .binary_op), tagOf(b));
}

test "parser: empty bracket list is rejected" {
    try expectParseErrorContaining(std.testing.allocator,
        \\fn f(xs: Slice[]) { }
    , "inside '[]'");
}

test "parser: unterminated generic argument list is rejected" {
    // Regression: recovering from the missing `]` must not walk past the end of
    // the token stream.
    try expectParseErrors(std.testing.allocator,
        \\fn f(r: Pair[i32, f64) { }
    );
    try expectParseErrors(std.testing.allocator,
        \\fn f(r: Pair[i32,
    );
}

test "parser: no prefix of a dense program crashes" {
    // Every recovery path in the parser has to survive input that stops in the
    // middle of a token, a list, or a block.
    const source =
        \\struct Pair[A, B] { first: A
        \\    second: B }
        \\fn unwrap(r: Result[Pair[i32, f64], String]) -> i32 = match r? { Ok(p) => p.first, Err(_) => 0 }
        \\fn main() {
        \\    let xs: Vec[i32] = Vec[i32]{ 1, 2 }
        \\    for v in xs |> iter { g(v)? }
        \\    while next()? { |v| v? }
        \\}
    ;
    var i: usize = 0;
    while (i <= source.len) : (i += 1) {
        try expectNoCrash(std.testing.allocator, source[0..i]);
    }
}

// --- pipe chains (`docs/syntax.md` §5.2) ---

test "parser: pipe binds looser than comparison" {
    var res = try runTest(std.testing.allocator,
        \\fn f() {
        \\    let y = x |> f == 0
        \\}
    );
    defer res.arena.deinit();
    const pipe = try firstInitOfBody(&res);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .pipeline), tagOf(pipe));
    const rhs = res.arena.get(pipe.pipeline.rhs);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .binary_op), tagOf(rhs));
    try std.testing.expectEqual(@as(BinaryOp, .eq), rhs.binary_op.op);
}

test "parser: pipe inside call arguments, match arms and return" {
    var res = try runTest(std.testing.allocator,
        \\fn f() -> i32 {
        \\    let a = g(x |> f, 2)
        \\    let b = match x |> f { 1 => 1, _ => 0 }
        \\    return x |> h
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(declAt(&res, 0).fn_decl.body);
    const call_init = res.arena.get(res.arena.get(body.block.stmts.indices[0]).let_stmt.init_expr orelse return error.TestUnexpectedNull);
    const call = res.arena.get(call_init.call.args.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .pipeline), tagOf(call));
    const match_init = res.arena.get(res.arena.get(body.block.stmts.indices[1]).let_stmt.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .pipeline), tagOf(res.arena.get(match_init.match_expr.scrutinee)));
    const ret = res.arena.get(body.block.stmts.indices[2]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .pipeline), tagOf(res.arena.get(ret.return_stmt.value orelse return error.TestUnexpectedNull)));
}

test "parser: pipe with propagation and a following stage" {
    var res = try runTest(std.testing.allocator,
        \\fn f() {
        \\    let y = x |> g()?
        \\    let z = x |> g()? |> h
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(declAt(&res, 0).fn_decl.body);
    const first = res.arena.get(res.arena.get(body.block.stmts.indices[0]).let_stmt.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .try_propagate), tagOf(first));
    const first_pipe = res.arena.get(first.try_propagate);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .pipeline), tagOf(first_pipe));
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .call), tagOf(res.arena.get(first_pipe.pipeline.rhs)));
    const second = res.arena.get(res.arena.get(body.block.stmts.indices[1]).let_stmt.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .pipeline), tagOf(second));
    const propagated = res.arena.get(second.pipeline.lhs);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .try_propagate), tagOf(propagated));
    const inner = res.arena.get(propagated.try_propagate);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .pipeline), tagOf(inner));
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .call), tagOf(res.arena.get(inner.pipeline.rhs)));
}

test "parser: pipe in a struct initializer field" {
    var res = try runTest(std.testing.allocator,
        \\fn f() {
        \\    let p = Point { .x = xs |> len, .y = 0 }
        \\}
    );
    defer res.arena.deinit();
    const init = try firstInitOfBody(&res);
    const field0 = res.arena.get(init.struct_init.fields.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .pipeline), tagOf(res.arena.get(field0.struct_init_field.value)));
}

// --- postfix `?` propagation (`docs/syntax.md` §8.6) ---

test "parser: propagation chains through call, field and index" {
    var res = try runTest(std.testing.allocator,
        \\fn f() -> i32 { return g()?.h()[0]? }
    );
    defer res.arena.deinit();
    const body = res.arena.get(declAt(&res, 0).fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    const outer = res.arena.get(stmt.return_stmt.value orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .try_propagate), tagOf(outer));
    const index = res.arena.get(outer.try_propagate);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .index_access), tagOf(index));
    const call = res.arena.get(index.index_access.object);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .call), tagOf(call));
    const field = res.arena.get(call.call.func);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .field_access), tagOf(field));
    const inner = res.arena.get(field.field_access.object);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .try_propagate), tagOf(inner));
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .call), tagOf(res.arena.get(inner.try_propagate)));
}

test "parser: propagation in argument lists, closures and match arms" {
    var res = try runTest(std.testing.allocator,
        \\fn f() -> i32 {
        \\    let a = g(h()?, 2)
        \\    let b = |v| v?
        \\    let c = match r? { Some(v) => v?, _ => 0 }
        \\    return r.value?
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(declAt(&res, 0).fn_decl.body);
    const a = res.arena.get(res.arena.get(body.block.stmts.indices[0]).let_stmt.init_expr orelse return error.TestUnexpectedNull);
    const a0 = res.arena.get(a.call.args.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .try_propagate), tagOf(a0));
    const b = res.arena.get(res.arena.get(body.block.stmts.indices[1]).let_stmt.init_expr orelse return error.TestUnexpectedNull);
    const b_body = res.arena.get(b.closure.body);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .try_propagate), tagOf(b_body));
    const c = res.arena.get(res.arena.get(body.block.stmts.indices[2]).let_stmt.init_expr orelse return error.TestUnexpectedNull);
    const arm = res.arena.get(c.match_expr.arms.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .try_propagate), tagOf(res.arena.get(arm.match_arm.body)));
    const ret = res.arena.get(body.block.stmts.indices[3]);
    const value = res.arena.get(ret.return_stmt.value orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .try_propagate), tagOf(value));
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .field_access), tagOf(res.arena.get(value.try_propagate)));
}

test "parser: propagation in statement, if, while, for, defer and comptime positions" {
    var res = try runTest(std.testing.allocator,
        \\fn f() -> i32 {
        \\    g()?
        \\    if r? { return 1 }
        \\    while r? { }
        \\    for v in r? { }
        \\    defer r?
        \\    comptime { r? }
        \\    return 0
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(declAt(&res, 0).fn_decl.body);
    const stmt = res.arena.get(body.block.stmts.indices[0]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .expr_stmt), tagOf(stmt));
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .try_propagate), tagOf(res.arena.get(stmt.expr_stmt.expr)));
    const if_stmt = res.arena.get(body.block.stmts.indices[1]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .try_propagate), tagOf(res.arena.get(if_stmt.if_expr.cond)));
    const while_stmt = res.arena.get(body.block.stmts.indices[2]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .try_propagate), tagOf(res.arena.get(while_stmt.while_expr.cond)));
    const for_stmt = res.arena.get(body.block.stmts.indices[3]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .try_propagate), tagOf(res.arena.get(for_stmt.for_each.iterable)));
    const defer_stmt = res.arena.get(body.block.stmts.indices[4]);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .try_propagate), tagOf(res.arena.get(defer_stmt.defer_stmt.expr)));
    const comptime_stmt = res.arena.get(body.block.stmts.indices[5]);
    const comptime_block = res.arena.get(comptime_stmt.expr_stmt.expr);
    const inner = res.arena.get(comptime_block.comptime_block);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .try_propagate), tagOf(res.arena.get(res.arena.get(inner.block.stmts.indices[0]).expr_stmt.expr)));
}

test "parser: doubled propagation is rejected" {
    try expectParseErrorContaining(std.testing.allocator,
        \\fn f() -> i32 { return g()?? }
    , "already unwrapped");
}

test "parser: propagation is rejected in type positions" {
    try expectParseErrorContaining(std.testing.allocator,
        \\fn f() { let x: i32? = 1 }
    , "not part of a type");
    try expectParseErrorContaining(std.testing.allocator,
        \\fn f(x: i32?) { }
    , "not part of a type");
    try expectParseErrorContaining(std.testing.allocator,
        \\fn f() -> Result[i32, String]? { return r }
    , "not part of a type");
    try expectParseErrorContaining(std.testing.allocator,
        \\struct S { value: i32? }
    , "not part of a type");
    try expectParseErrorContaining(std.testing.allocator,
        \\fn f() { let g: fn(i32) -> i32? = h }
    , "not part of a type");
}

test "parser: as cast expression" {
    var res = try runTest(std.testing.allocator,
        \\fn main() -> u64 {
        \\    return 42 as u64
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(declAt(&res, 0).fn_decl.body);
    const ret = res.arena.get(body.block.stmts.indices[0]);
    const cast = res.arena.get(ret.return_stmt.value orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .cast_expr), tagOf(cast));
    const operand = res.arena.get(cast.cast_expr.operand);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .int_literal), tagOf(operand));
    const target = res.arena.get(cast.cast_expr.target);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .identifier), tagOf(target));
    try std.testing.expectEqualStrings("u64", target.identifier.slice(res.source));
}

test "parser: as casts chain left-associatively" {
    var res = try runTest(std.testing.allocator,
        \\fn main() -> u32 {
        \\    return x as u64 as u32
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(declAt(&res, 0).fn_decl.body);
    const ret = res.arena.get(body.block.stmts.indices[0]);
    const outer = res.arena.get(ret.return_stmt.value orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .cast_expr), tagOf(outer));
    const outer_target = res.arena.get(outer.cast_expr.target);
    try std.testing.expectEqualStrings("u32", outer_target.identifier.slice(res.source));
    const inner = res.arena.get(outer.cast_expr.operand);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .cast_expr), tagOf(inner));
    const inner_target = res.arena.get(inner.cast_expr.target);
    try std.testing.expectEqualStrings("u64", inner_target.identifier.slice(res.source));
}

test "parser: as binds tighter than arithmetic and looser than field access" {
    var res = try runTest(std.testing.allocator,
        \\fn main() -> i32 {
        \\    return a + b as i64
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(declAt(&res, 0).fn_decl.body);
    const ret = res.arena.get(body.block.stmts.indices[0]);
    const add = res.arena.get(ret.return_stmt.value orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .binary_op), tagOf(add));
    const right = res.arena.get(add.binary_op.right);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .cast_expr), tagOf(right));
    const left = res.arena.get(add.binary_op.left);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .identifier), tagOf(left));

    var postfix = try runTest(std.testing.allocator,
        \\fn main() -> i32 {
        \\    return pair.field as i64
        \\}
    );
    defer postfix.arena.deinit();
    const pbody = postfix.arena.get(declAt(&postfix, 0).fn_decl.body);
    const pret = postfix.arena.get(pbody.block.stmts.indices[0]);
    const pcast = postfix.arena.get(pret.return_stmt.value orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .cast_expr), tagOf(pcast));
    const poperand = postfix.arena.get(pcast.cast_expr.operand);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .field_access), tagOf(poperand));
}

test "parser: as cast target accepts type constructors" {
    var res = try runTest(std.testing.allocator,
        \\fn main() {
        \\    let a = x as [4]i32
        \\    let b = y as Option[i32]
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(declAt(&res, 0).fn_decl.body);
    const stmt_a = res.arena.get(body.block.stmts.indices[0]);
    const cast_a = res.arena.get(stmt_a.let_stmt.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .cast_expr), tagOf(cast_a));
    const target_a = res.arena.get(cast_a.cast_expr.target);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .array_type), tagOf(target_a));

    const stmt_b = res.arena.get(body.block.stmts.indices[1]);
    const cast_b = res.arena.get(stmt_b.let_stmt.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .cast_expr), tagOf(cast_b));
    // A one-argument application shares the index-access shape; the type
    // position passes read it as the generic application `Option[i32]`.
    const target_b = res.arena.get(cast_b.cast_expr.target);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .index_access), tagOf(target_b));
}

test "parser: as is rejected in type positions" {
    try expectParseErrorContaining(std.testing.allocator,
        \\fn f() { let x: i32 as u64 = 1 }
    , "not part of a type");
    try expectParseErrorContaining(std.testing.allocator,
        \\fn f(x: i32 as u8) { }
    , "not part of a type");
}

// --- removed OOP syntax ---

test "parser: class declaration is rejected" {
    try expectParseErrors(std.testing.allocator,
        \\class Animal {
        \\    name: String
        \\}
    );
}

test "parser: property block is rejected" {
    try expectParseErrors(std.testing.allocator,
        \\class Counter {
        \\    prop count: i32 {
        \\        get => this.count
        \\        set(v) { this.count = v }
        \\    }
        \\}
    );
}

test "parser: struct inheritance is rejected" {
    try expectParseErrors(std.testing.allocator,
        \\struct Dog(Animal) {
        \\    name: String
        \\}
    );
}

test "parser: fat pointer to an impl is rejected" {
    try expectParseErrors(std.testing.allocator,
        \\fn speak(s: *impl Speakable) -> String { return s.speak() }
    );
}

test "parser: impl and interface are ordinary identifiers" {
    var res = try runTest(std.testing.allocator,
        \\fn f() {
        \\    let impl = 1
        \\    let interface = impl + 1
        \\}
    );
    defer res.arena.deinit();
    const body = res.arena.get(declAt(&res, 0).fn_decl.body);
    const second = res.arena.get(body.block.stmts.indices[1]);
    const init = res.arena.get(second.let_stmt.init_expr orelse return error.TestUnexpectedNull);
    try std.testing.expectEqual(@as(std.meta.Tag(Node), .binary_op), tagOf(init));
    try std.testing.expectEqualStrings("impl", nameOf(&res, res.arena.get(init.binary_op.left).identifier));
}

fn exprToBinaryOp(op: BinaryOp) []const u8 {
    return switch (op) {
        .add => "+",
        .sub => "-",
        .mul => "*",
        .div => "/",
        .mod => "%",
        .bit_and => "&",
        .bit_or => "|",
        .bit_xor => "^",
        .shift_left => "<<",
        .shift_right => ">>",
        .eq => "==",
        .ne => "!=",
        .lt => "<",
        .gt => ">",
        .le => "<=",
        .ge => ">=",
        .and_op => "&&",
        .or_op => "||",
        .assign => "=",
        .add_assign => "+=",
        .sub_assign => "-=",
        .mul_assign => "*=",
        .div_assign => "/=",
        .range => "..",
    };
}
