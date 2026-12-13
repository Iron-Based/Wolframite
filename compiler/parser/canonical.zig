//! Deterministic, structural serialization of parsed syntax trees.
//!
//! Node handles are deliberately omitted: child position is the identity in
//! this format, so internal pool representations can change without moving the
//! snapshot. Source references retain their offsets and escaped source text.

const std = @import("std");
const ast = @import("ast.zig");

pub const format_version = 1;

pub fn writeModule(
    writer: *std.Io.Writer,
    arena: *const ast.AstArena,
    source: []const u8,
    module: ast.NodeIdx,
) !void {
    try writer.print("wfr-ast {d}\n", .{format_version});
    try writeNode(writer, arena, source, module, 0);
}

pub fn writeQuoted(writer: *std.Io.Writer, text: []const u8) !void {
    const hex = "0123456789abcdef";
    try writer.writeByte('"');
    for (text) |byte| {
        switch (byte) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x20...0x21, 0x23...0x5b, 0x5d...0x7e => try writer.writeByte(byte),
            else => {
                const escaped = [_]u8{ '\\', 'x', hex[byte >> 4], hex[byte & 0x0f] };
                try writer.writeAll(&escaped);
            },
        }
    }
    try writer.writeByte('"');
}

fn writeIndent(writer: *std.Io.Writer, depth: usize) !void {
    try writer.splatByteAll(' ', depth * 2);
}

fn writeNode(
    writer: *std.Io.Writer,
    arena: *const ast.AstArena,
    source: []const u8,
    idx: ast.NodeIdx,
    depth: usize,
) std.Io.Writer.Error!void {
    if (idx == .none) {
        try writeIndent(writer, depth);
        try writer.writeAll("none\n");
        return;
    }

    const node = arena.get(idx).*;
    try writeIndent(writer, depth);
    try writer.writeAll(@tagName(std.meta.activeTag(node)));
    switch (node) {
        inline else => |payload| try writeValue(writer, arena, source, payload, depth),
    }
}

fn writeValue(
    writer: *std.Io.Writer,
    arena: *const ast.AstArena,
    source: []const u8,
    value: anytype,
    depth: usize,
) std.Io.Writer.Error!void {
    const T = @TypeOf(value);
    if (T == ast.NodeIdx) {
        if (value == .none) {
            try writer.writeAll(" none\n");
        } else {
            try writer.writeByte('\n');
            try writeNode(writer, arena, source, value, depth + 1);
        }
        return;
    }
    if (T == ast.NodeList) {
        if (value.indices.len == 0) {
            try writer.writeAll(" []\n");
            return;
        }
        try writer.writeByte('\n');
        for (value.indices, 0..) |child, index| {
            try writeIndent(writer, depth + 1);
            try writer.print("[{d}]\n", .{index});
            try writeNode(writer, arena, source, child, depth + 2);
        }
        return;
    }
    if (T == ast.StringRef) {
        try writer.print(" source={d} span={d}..{d} text=", .{ value.source_id, value.start, value.end });
        try writeQuoted(writer, arena.sourceSlice(value, source));
        try writer.writeByte('\n');
        return;
    }

    switch (@typeInfo(T)) {
        .void => try writer.writeByte('\n'),
        .bool => try writer.print(" {}\n", .{value}),
        .int, .float => {
            try writer.print(" {d}\n", .{value});
        },
        .@"enum" => try writer.print(" {s}\n", .{@tagName(value)}),
        .optional => {
            if (value) |present| {
                try writeValue(writer, arena, source, present, depth);
            } else {
                try writer.writeAll(" null\n");
            }
        },
        .@"struct" => |info| {
            try writer.writeByte('\n');
            inline for (info.field_names) |field_name| {
                try writeIndent(writer, depth + 1);
                try writer.print(".{s}", .{field_name});
                try writeValue(writer, arena, source, @field(value, field_name), depth + 1);
            }
        },
        .@"union" => {
            try writer.print(" {s}\n", .{@tagName(std.meta.activeTag(value))});
            switch (value) {
                inline else => |payload| {
                    try writeIndent(writer, depth + 1);
                    try writer.writeAll("payload");
                    try writeValue(writer, arena, source, payload, depth + 1);
                },
            }
        },
        else => @compileError("unsupported canonical AST field type: " ++ @typeName(T)),
    }
}

test "canonical AST dump is deterministic and escapes source text" {
    const lexer_mod = @import("../lexer/lexer.zig");
    const parser_mod = @import("parser.zig");
    const diag_mod = @import("../diagnostics.zig");
    const source =
        \\fn main() -> i32 {
        \\    let greeting = "a\n\"b\""
        \\    return 42
        \\}
        \\
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var diagnostics = diag_mod.Diagnostics.init(allocator);
    var lex = lexer_mod.Lexer.init(allocator, source);
    defer lex.deinit();
    const tokens = try lex.tokenize();
    var tree = ast.AstArena.init(allocator);
    var parser = parser_mod.Parser.init(allocator, tokens, source, &tree, &diagnostics);
    const module = parser.parseModule();
    try std.testing.expect(!diagnostics.hasErrors());

    var first: std.ArrayList(u8) = .empty;
    var first_allocating: std.Io.Writer.Allocating = .fromArrayList(allocator, &first);
    try writeModule(&first_allocating.writer, &tree, source, module);
    var second: std.ArrayList(u8) = .empty;
    var second_allocating: std.Io.Writer.Allocating = .fromArrayList(allocator, &second);
    try writeModule(&second_allocating.writer, &tree, source, module);
    const first_text = try first_allocating.toOwnedSlice();
    const second_text = try second_allocating.toOwnedSlice();

    try std.testing.expectEqualSlices(u8, first_text, second_text);
    try std.testing.expect(std.mem.startsWith(u8, first_text, "wfr-ast 1\nmodule\n"));
    try std.testing.expect(std.mem.indexOf(u8, first_text, "string_literal") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_text, "return_stmt") != null);
}

test "canonical quoted text escapes controls, quotes, slashes, and bytes" {
    var output: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&output);
    try writeQuoted(&writer, "a\n\"b\\");
    try writeQuoted(&writer, &.{ 0x00, 0x7f });
    try std.testing.expectEqualStrings("\"a\\n\\\"b\\\\\"\"\\x00\\x7f\"", output[0..writer.end]);
}
