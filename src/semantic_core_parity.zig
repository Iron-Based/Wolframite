//! Semantic-core diagnostics and call ABI classification over a resolved graph.

const std = @import("std");
const compiler = @import("compiler");
const type_parity = @import("type_parity.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const ast = compiler.ast;
const diag = compiler.diagnostics;
const graph_mod = compiler.module_graph;
const typecheck = compiler.typecheck;
const abi = compiler.check_abi;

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
    try writer.writeAll("wfr-semantic-core 1\nentry ");
    try type_parity.writeNormalizedQuoted(gpa, writer, entry_path);
    try writer.writeByte('\n');

    if (checkers.items.len == graph.modules.items.len) {
        for (graph.modules.items, 0..) |module, module_index| {
            if (module.node == .none) continue;
            const checker = checkers.items[module_index];
            for (graph.arena.get(module.node).module.decls.indices) |decl| {
                const node = graph.arena.get(decl);
                if (node.* != .fn_decl) continue;
                const function = node.fn_decl;
                if (function.generic_params.indices.len != 0) continue;
                const location = diag.locationFromNode(&graph.arena, module.source, decl) orelse continue;
                const return_ty = if (function.return_type) |ret| checker.nodeType(ret) else checker.voidTypeIndex();
                try writer.print("abi at {d}:{d}", .{ location.line, location.column });
                try writer.writeAll(switch (abi.copyClass(&graph.arena, &graph.type_pool, return_ty)) {
                    .scalar => " copy=scalar",
                    .inline_copy => " copy=inline",
                    .bulk => " copy=bulk",
                });
                try writer.writeAll(switch (abi.returnClass(&graph.arena, &graph.type_pool, return_ty)) {
                    .scalar => " return=scalar",
                    .value => " return=value",
                    .sret => " return=sret",
                });
                try writer.writeAll(" params=");
                if (function.params.indices.len == 0) try writer.writeByte('-');
                for (function.params.indices, 0..) |param, index| {
                    if (index != 0) try writer.writeByte(',');
                    const param_ty = checker.nodeType(param);
                    switch (abi.paramClass(&graph.arena, &graph.type_pool, param_ty)) {
                        .scalar => try writer.writeAll("scalar"),
                        .indirect => try writer.writeAll("indirect"),
                        .register_words => |words| try writer.print("words:{d}", .{words}),
                    }
                }
                try writer.writeByte('\n');
            }
        }
    }

    try writer.writeAll("diagnostics\n");
    try type_parity.writeDiagnostics(gpa, writer, &diagnostics, entry_path);
    return allocating.toOwnedSlice();
}
