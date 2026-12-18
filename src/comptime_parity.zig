//! Comptime values, selected branches, and semantic diagnostics over a typed graph.

const std = @import("std");
const compiler = @import("compiler");
const type_parity = @import("type_parity.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const ast = compiler.ast;
const diag = compiler.diagnostics;
const generics = compiler.generics;
const graph_mod = compiler.module_graph;
const typecheck = compiler.typecheck;
const types = compiler.types;

fn writeValue(
    writer: *Io.Writer,
    pool: *const types.TypePool,
    value: generics.ComptimeValue,
) !void {
    switch (value) {
        .none => try writer.writeAll("none"),
        .bool => |item| try writer.print("bool {}", .{item}),
        .int => |item| try writer.print("int {d}", .{item}),
        .float => |item| try writer.print("float {d}", .{item}),
        .string => |item| {
            try writer.writeAll("string ");
            try compiler.canonical_ast.writeQuoted(writer, item);
        },
        .array => |items| {
            try writer.writeAll("array [");
            for (items, 0..) |item, index| {
                if (index != 0) try writer.writeAll(", ");
                try writeValue(writer, pool, item);
            }
            try writer.writeByte(']');
        },
        .struct_value => |item| {
            try writer.print("struct {d} [", .{item.decl.toInt()});
            for (item.values, 0..) |field, index| {
                if (index != 0) try writer.writeAll(", ");
                try writeValue(writer, pool, field);
            }
            try writer.writeByte(']');
        },
        .type_value => |item| try writer.print("type {d}", .{generics.typeHash(pool, item)}),
    }
}

const ValueRecord = struct {
    idx: ast.NodeIdx,
    ty: types.TypeIdx,
    value: generics.ComptimeValue,
    source_id: u32,
    rank: u8,
    line: u32,
    column: u32,
};

fn sourceId(graph: *const graph_mod.ModuleGraph, idx: ast.NodeIdx) u32 {
    const location = diag.locationFromNode(&graph.arena, "", idx) orelse return 0;
    const file = location.source_file orelse return 0;
    for (graph.modules.items) |module| {
        if (std.mem.eql(u8, module.source, file.text)) return module.source_id;
    }
    return 0;
}

fn recordLine(graph: *const graph_mod.ModuleGraph, idx: ast.NodeIdx) u32 {
    const location = diag.locationFromNode(&graph.arena, "", idx) orelse return 0;
    return location.line;
}

fn recordColumn(graph: *const graph_mod.ModuleGraph, idx: ast.NodeIdx) u32 {
    const location = diag.locationFromNode(&graph.arena, "", idx) orelse return 0;
    return location.column;
}

fn valueRank(node: ast.Node) u8 {
    return switch (node) {
        .comptime_call => 0,
        .comptime_expr => 1,
        .comptime_block => 2,
        else => 3,
    };
}

fn valueLessThan(_: void, left: ValueRecord, right: ValueRecord) bool {
    if (left.source_id != right.source_id) return left.source_id < right.source_id;
    if (left.rank != right.rank) return left.rank < right.rank;
    if (left.line != right.line) return left.line < right.line;
    if (left.column != right.column) return left.column > right.column;
    return left.idx.toInt() < right.idx.toInt();
}

pub fn produce(gpa: Allocator, io: Io, source_path: []const u8) ![]const u8 {
    const parent = std.fs.path.dirname(source_path) orelse ".";
    const entry_path = std.fs.path.basename(source_path);
    var directory = try Io.Dir.cwd().openDir(io, parent, .{});
    defer directory.close(io);

    var diagnostics = diag.Diagnostics.init(gpa);
    diagnostics.owns_messages = true;
    var graph = graph_mod.ModuleGraph.init(gpa, &diagnostics);
    try graph.load(io, directory, entry_path);

    var checkers: std.ArrayList(*typecheck.TypeChecker) = .empty;
    if (!diagnostics.hasErrors()) {
        for (graph.modules.items) |module| {
            const checker = try gpa.create(typecheck.TypeChecker);
            checker.* = typecheck.TypeChecker.initInGraphShared(
                gpa,
                &graph.arena,
                module.source,
                &graph.type_pool,
                &diagnostics,
                &graph.scopes,
                module.scope,
                module.node,
                module.source_id,
                &graph.semantic_state,
            );
            try checkers.append(gpa, checker);
            checker.check() catch |err| {
                const message = try std.fmt.allocPrint(gpa, "type checking failed: {s}", .{@errorName(err)});
                try diagnostics.add(.@"error", .semantic, message, null);
            };
        }
    }

    var buffer: std.ArrayList(u8) = .empty;
    var allocating: Io.Writer.Allocating = .fromArrayList(gpa, &buffer);
    const writer = &allocating.writer;
    try writer.writeAll("wfr-comptime 1\nentry ");
    try type_parity.writeNormalizedQuoted(gpa, writer, entry_path);
    try writer.writeAll("\nvalues\n");
    var value_records: std.ArrayList(ValueRecord) = .empty;
    for (graph.arena.nodes.items, 0..) |node, raw| {
        if (raw == 0) continue;
        const idx = ast.NodeIdx.fromInt(@intCast(raw));
        const binding = graph.semantic_state.comptime_values.get(idx) orelse continue;
        try value_records.append(gpa, .{
            .idx = idx,
            .ty = binding.ty,
            .value = binding.value,
            .source_id = sourceId(&graph, idx),
            .rank = valueRank(node),
            .line = recordLine(&graph, idx),
            .column = recordColumn(&graph, idx),
        });
    }
    std.sort.heap(ValueRecord, value_records.items, {}, valueLessThan);
    for (value_records.items) |record| {
        try writer.print("value type={d} ", .{generics.typeHash(&graph.type_pool, record.ty)});
        try writeValue(writer, &graph.type_pool, record.value);
        try writer.writeByte('\n');
    }
    try writer.writeAll("branches\n");
    var branch_records: std.ArrayList(ValueRecord) = .empty;
    for (graph.arena.nodes.items, 0..) |node, raw| {
        if (raw == 0) continue;
        const idx = ast.NodeIdx.fromInt(@intCast(raw));
        const taken = graph.semantic_state.comptime_branches.get(idx) orelse continue;
        try branch_records.append(gpa, .{
            .idx = idx,
            .ty = .none,
            .value = .{ .bool = taken },
            .source_id = sourceId(&graph, idx),
            .rank = valueRank(node),
            .line = recordLine(&graph, idx),
            .column = recordColumn(&graph, idx),
        });
    }
    std.sort.heap(ValueRecord, branch_records.items, {}, valueLessThan);
    for (branch_records.items) |record| {
        try writer.print("branch {s}\n", .{if (record.value.bool) "then" else "else"});
    }
    try writer.writeAll("diagnostics\n");
    try type_parity.writeDiagnostics(gpa, writer, &diagnostics, entry_path);
    return allocating.toOwnedSlice();
}
