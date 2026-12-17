//! Generic instance identities, R22 mangle sets, and semantic diagnostics.

const std = @import("std");
const compiler = @import("compiler");
const type_parity = @import("type_parity.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const diag = compiler.diagnostics;
const graph_mod = compiler.module_graph;
const typecheck = compiler.typecheck;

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

    var names: std.ArrayList([]const u8) = .empty;
    for (graph.semantic_state.instance_list.items) |instance| {
        const declaration = graph.arena.get(instance.decl);
        const source_id = switch (declaration.*) {
            .fn_decl => |function| function.name.source_id,
            else => continue,
        };
        try names.append(gpa, try std.fmt.allocPrint(gpa, "m{d}:{s}\n", .{ source_id, instance.mangled }));
    }
    std.sort.heap([]const u8, names.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);

    var buffer: std.ArrayList(u8) = .empty;
    var allocating: std.Io.Writer.Allocating = .fromArrayList(gpa, &buffer);
    const writer = &allocating.writer;
    try writer.writeAll("wfr-generics 1\nentry ");
    try type_parity.writeNormalizedQuoted(gpa, writer, entry_path);
    try writer.writeAll("\ninstances\n");
    var previous: ?[]const u8 = null;
    for (names.items) |name| {
        if (previous != null and std.mem.eql(u8, previous.?, name)) continue;
        try writer.writeAll(name);
        previous = name;
    }
    try writer.writeAll("diagnostics\n");
    try type_parity.writeDiagnostics(gpa, writer, &diagnostics, entry_path);
    return allocating.toOwnedSlice();
}
