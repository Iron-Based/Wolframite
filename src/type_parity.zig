//! Canonical structural type and literal-inference dumps over a resolved graph.

const std = @import("std");
const compiler = @import("compiler");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const ast = compiler.ast;
const diag = compiler.diagnostics;
const graph_mod = compiler.module_graph;
const resolve = compiler.resolve;
const types = compiler.types;

const NodeIdx = ast.NodeIdx;
const TypeIdx = types.TypeIdx;
const SemType = types.SemType;

pub fn produce(gpa: Allocator, io: Io, source_path: []const u8) ![]const u8 {
    const parent = std.fs.path.dirname(source_path) orelse ".";
    const entry_path = std.fs.path.basename(source_path);
    var directory = try Io.Dir.cwd().openDir(io, parent, .{});
    defer directory.close(io);

    var diagnostics = diag.Diagnostics.init(gpa);
    diagnostics.owns_messages = true;
    var graph = graph_mod.ModuleGraph.init(gpa, &diagnostics);
    try graph.load(io, directory, entry_path);

    var buffer: std.ArrayList(u8) = .empty;
    var allocating: Io.Writer.Allocating = .fromArrayList(gpa, &buffer);
    const writer = &allocating.writer;
    try writer.writeAll("wfr-types 1\nentry ");
    try writeNormalizedQuoted(gpa, writer, entry_path);
    try writer.writeByte('\n');

    var engine = try Engine.init(gpa, &graph, &diagnostics, writer);
    try engine.predeclare();
    for (graph.modules.items, 0..) |module, module_index| {
        engine.current_source = module.source;
        engine.current_source_id = module.source_id;
        try writer.print("module {d} path=", .{module_index});
        try writeNormalizedQuoted(gpa, writer, module.path);
        try writer.print(" source={d}\n", .{module.source_id});
        if (module.node == .none) {
            try writer.writeAll("  unavailable\n");
            continue;
        }
        try engine.walkModule(module.node);
    }
    try writer.writeAll("diagnostics\n");
    try writeDiagnostics(gpa, writer, &diagnostics, entry_path);
    return allocating.toOwnedSlice();
}

const Engine = struct {
    allocator: Allocator,
    graph: *graph_mod.ModuleGraph,
    diagnostics: *diag.Diagnostics,
    writer: *Io.Writer,
    pool: types.TypePool,
    builtins: types.BuiltinTypes,
    inferred_ty: TypeIdx,
    node_types: std.ArrayList(TypeIdx) = .empty,
    written_types: std.ArrayList(bool) = .empty,
    written_literals: std.ArrayList(bool) = .empty,
    current_source: []const u8 = "",
    current_source_id: ast.SourceId = 0,
    return_type: TypeIdx = .none,

    fn init(
        allocator: Allocator,
        graph: *graph_mod.ModuleGraph,
        diagnostics: *diag.Diagnostics,
        writer: *Io.Writer,
    ) !Engine {
        var pool = types.TypePool.init(allocator);
        errdefer pool.deinit();
        const builtins = try types.initBuiltins(&pool);
        const inferred_ty = try pool.add(.inferred);
        var result = Engine{
            .allocator = allocator,
            .graph = graph,
            .diagnostics = diagnostics,
            .writer = writer,
            .pool = pool,
            .builtins = builtins,
            .inferred_ty = inferred_ty,
            .return_type = builtins.void_ty,
        };
        try result.node_types.appendNTimes(allocator, .none, graph.arena.nodes.items.len);
        try result.written_types.appendNTimes(allocator, false, graph.arena.nodes.items.len);
        try result.written_literals.appendNTimes(allocator, false, graph.arena.nodes.items.len);
        return result;
    }

    fn node(self: *const Engine, idx: NodeIdx) *const ast.Node {
        return self.graph.arena.get(idx);
    }

    fn storedType(self: *const Engine, idx: NodeIdx) TypeIdx {
        const raw = idx.toInt();
        if (raw >= self.node_types.items.len) return .none;
        return self.node_types.items[raw];
    }

    fn setType(self: *Engine, idx: NodeIdx, ty: TypeIdx) void {
        self.node_types.items[idx.toInt()] = ty;
    }

    fn ensureType(self: *Engine, idx: NodeIdx) TypeIdx {
        const existing = self.storedType(idx);
        if (existing != .none) return existing;
        self.setType(idx, self.inferred_ty);
        return self.inferred_ty;
    }

    fn name(self: *const Engine, reference: ast.StringRef) []const u8 {
        return self.graph.arena.sourceSlice(reference, self.current_source);
    }

    fn nodeLocation(self: *const Engine, idx: NodeIdx) diag.Location {
        if (diag.locationFromNode(&self.graph.arena, self.current_source, idx)) |location_value| return location_value;
        return .{
            .line = 0,
            .column = 0,
            .source_file = self.graph.arena.sourceFile(self.current_source_id),
        };
    }

    fn binding(self: *const Engine, idx: NodeIdx) ?resolve.Binding {
        for (self.graph.bindings.items) |bound| {
            if (bound.use_node == idx) return bound;
        }
        return null;
    }

    fn builtinType(self: *const Engine, name_bytes: []const u8) ?TypeIdx {
        const b = self.builtins;
        if (std.mem.eql(u8, name_bytes, "void")) return b.void_ty;
        if (std.mem.eql(u8, name_bytes, "bool")) return b.bool_ty;
        if (std.mem.eql(u8, name_bytes, "i8")) return b.i8_ty;
        if (std.mem.eql(u8, name_bytes, "i16")) return b.i16_ty;
        if (std.mem.eql(u8, name_bytes, "i32")) return b.i32_ty;
        if (std.mem.eql(u8, name_bytes, "i64")) return b.i64_ty;
        if (std.mem.eql(u8, name_bytes, "u8") or std.mem.eql(u8, name_bytes, "char")) return b.u8_ty;
        if (std.mem.eql(u8, name_bytes, "u16")) return b.u16_ty;
        if (std.mem.eql(u8, name_bytes, "u32")) return b.u32_ty;
        if (std.mem.eql(u8, name_bytes, "u64")) return b.u64_ty;
        if (std.mem.eql(u8, name_bytes, "usize")) return b.usize_ty;
        if (std.mem.eql(u8, name_bytes, "isize")) return b.isize_ty;
        if (std.mem.eql(u8, name_bytes, "f32")) return b.f32_ty;
        if (std.mem.eql(u8, name_bytes, "f64")) return b.f64_ty;
        if (std.mem.eql(u8, name_bytes, "String")) return b.string_ty;
        return null;
    }

    fn add(self: *Engine, sem: SemType) TypeIdx {
        return self.pool.add(sem) catch @panic("OOM");
    }

    fn predeclare(self: *Engine) !void {
        const nodes = self.graph.arena.nodes.items;
        for (nodes, 0..) |node_value, raw| {
            if (raw == 0) continue;
            const idx = NodeIdx.fromInt(@intCast(raw));
            switch (node_value) {
                .struct_decl => self.setType(idx, self.add(.{ .struct_type = idx })),
                .enum_decl => self.setType(idx, self.add(.{ .enum_type = idx })),
                else => {},
            }
            const generic_params = switch (node_value) {
                .fn_decl => |f| f.generic_params,
                .struct_decl => |s| s.generic_params,
                .enum_decl => |e| e.generic_params,
                else => continue,
            };
            for (generic_params.indices, 0..) |param, generic_index| {
                const reference = self.node(param).identifier;
                self.setType(param, self.add(.{ .generic_param = .{
                    .name = reference,
                    .index = @intCast(generic_index),
                } }));
            }
        }

        for (nodes, 0..) |node_value, raw| {
            if (raw == 0) continue;
            const idx = NodeIdx.fromInt(@intCast(raw));
            switch (node_value) {
                .fn_decl => |f| {
                    const params = try self.allocator.alloc(TypeIdx, f.params.indices.len);
                    for (f.params.indices, 0..) |param, i| {
                        const param_type = self.inferType(self.node(param).param.ty);
                        self.setType(param, param_type);
                        params[i] = param_type;
                    }
                    const return_type = if (f.return_type) |ret| self.inferType(ret) else self.builtins.void_ty;
                    self.setType(idx, self.add(.{ .function = .{
                        .param_types = params,
                        .return_type = return_type,
                    } }));
                },
                .param => |p| self.setType(idx, self.inferType(p.ty)),
                .field => |f| self.setType(idx, self.inferTypeRepr(f.ty)),
                .let_stmt => |l| if (l.ty) |annotation| self.setType(idx, self.inferType(annotation)),
                else => {},
            }
        }

        for (nodes, 0..) |node_value, raw| {
            if (raw == 0 or node_value != .enum_variant) continue;
            const idx = NodeIdx.fromInt(@intCast(raw));
            const enum_decl = self.enumForVariant(idx) orelse continue;
            const enum_ty = self.ensureType(enum_decl);
            const fields = node_value.enum_variant.fields.indices;
            if (fields.len == 0) {
                self.setType(idx, enum_ty);
                continue;
            }
            const params = try self.allocator.alloc(TypeIdx, fields.len);
            for (fields, 0..) |field, i| params[i] = self.inferType(field);
            self.setType(idx, self.add(.{ .function = .{
                .param_types = params,
                .return_type = enum_ty,
            } }));
        }
    }

    fn enumForVariant(self: *const Engine, variant: NodeIdx) ?NodeIdx {
        for (self.graph.arena.nodes.items, 0..) |node_value, raw| {
            if (raw == 0 or node_value != .enum_decl) continue;
            for (node_value.enum_decl.variants.indices) |candidate| {
                if (candidate == variant) return NodeIdx.fromInt(@intCast(raw));
            }
        }
        return null;
    }

    fn inferTypeRepr(self: *Engine, repr: ast.TypeRepr) TypeIdx {
        return switch (repr) {
            .plain => |idx| self.inferType(idx),
            .reference, .mut_reference => |idx| self.add(.{ .pointer = .{
                .elem = self.inferType(idx),
                .mutable = repr == .mut_reference,
            } }),
        };
    }

    fn inferType(self: *Engine, idx: NodeIdx) TypeIdx {
        if (idx == .none) return self.inferred_ty;
        const cached = self.storedType(idx);
        if (cached != .none) return cached;
        const node_value = self.node(idx).*;
        const result = switch (node_value) {
            .identifier => |reference| self.inferTypeName(idx, reference),
            .unary_op => |u| if (u.op == .ref or u.op == .mut_ref)
                self.add(.{ .pointer = .{
                    .elem = self.inferType(u.operand),
                    .mutable = u.op == .mut_ref,
                } })
            else
                self.inferred_ty,
            .array_type => |a| blk: {
                const elem = self.inferType(a.elem);
                if (a.size == .none) break :blk self.add(.{ .slice = elem });
                break :blk self.add(.{ .array = .{
                    .elem = elem,
                    .size = self.constArraySize(a.size),
                } });
            },
            .generic_app => |g| self.applyType(g.base, g.args.indices),
            .index_access => |a| blk: {
                const args = [_]NodeIdx{a.index};
                break :blk self.applyType(a.object, &args);
            },
            .fn_type => |f| blk: {
                const params = self.allocator.alloc(TypeIdx, f.params.indices.len) catch @panic("OOM");
                for (f.params.indices, 0..) |param, i| params[i] = self.inferType(param);
                break :blk self.add(.{ .function = .{
                    .param_types = params,
                    .return_type = self.inferType(f.return_type),
                } });
            },
            else => self.inferred_ty,
        };
        self.setType(idx, result);
        return result;
    }

    fn inferTypeName(self: *Engine, idx: NodeIdx, reference: ast.StringRef) TypeIdx {
        if (self.builtinType(self.name(reference))) |ty| return ty;
        if (self.genericTypeNamed(self.name(reference))) |ty| return ty;
        const bound = self.binding(idx) orelse return self.inferred_ty;
        if (bound.kind == .generic_param) return self.ensureType(bound.decl_node);
        if (bound.kind == .struct_type or bound.kind == .enum_type) return self.ensureType(bound.decl_node);
        if (bound.decl_node != .none) return self.ensureType(bound.decl_node);
        return self.inferred_ty;
    }

    fn genericTypeNamed(self: *const Engine, name_bytes: []const u8) ?TypeIdx {
        for (self.graph.arena.nodes.items, 0..) |node_value, raw| {
            if (raw == 0 or node_value != .identifier) continue;
            const idx = NodeIdx.fromInt(@intCast(raw));
            const ty = self.storedType(idx);
            if (ty == .none or self.pool.get(ty) != .generic_param) continue;
            if (std.mem.eql(u8, self.name(node_value.identifier), name_bytes)) return ty;
        }
        return null;
    }

    fn applyType(self: *Engine, base: NodeIdx, args_nodes: []const NodeIdx) TypeIdx {
        const base_ty = self.inferType(base);
        const args = self.allocator.alloc(TypeIdx, args_nodes.len) catch @panic("OOM");
        for (args_nodes, 0..) |arg, i| args[i] = self.inferType(arg);
        return switch (self.pool.get(base_ty)) {
            .struct_type => |decl| self.add(.{ .applied_struct = .{ .decl = decl, .args = args } }),
            .enum_type => |decl| self.add(.{ .applied_enum = .{ .decl = decl, .args = args } }),
            else => self.inferred_ty,
        };
    }

    fn constArraySize(self: *const Engine, idx: NodeIdx) ?u64 {
        return switch (self.node(idx).*) {
            .int_literal => |value| if (value >= 0) @intCast(value) else null,
            .paren_expr => |inner| self.constArraySize(inner),
            else => null,
        };
    }

    fn writeType(self: *Engine, idx: NodeIdx) !TypeIdx {
        const ty = self.inferType(idx);
        const raw = idx.toInt();
        if (self.written_types.items[raw]) return ty;
        self.written_types.items[raw] = true;
        const location = self.nodeLocation(idx);
        try self.writer.print("  type at {d}:{d} = ", .{ location.line, location.column });
        try types.writeCanonical(&self.pool, &self.graph.arena, self.writer, ty);
        try self.writer.writeByte('\n');
        return ty;
    }

    fn writeTypeRepr(self: *Engine, idx: NodeIdx, repr: ast.TypeRepr) !TypeIdx {
        const ty = self.inferTypeRepr(repr);
        if (!self.written_types.items[idx.toInt()]) {
            self.written_types.items[idx.toInt()] = true;
            const location = self.nodeLocation(idx);
            try self.writer.print("  type at {d}:{d} = ", .{ location.line, location.column });
            try types.writeCanonical(&self.pool, &self.graph.arena, self.writer, ty);
            try self.writer.writeByte('\n');
        }
        return ty;
    }

    fn writeLiteral(self: *Engine, idx: NodeIdx, ty: TypeIdx) !void {
        const raw = idx.toInt();
        if (self.written_literals.items[raw]) return;
        self.written_literals.items[raw] = true;
        const location = self.nodeLocation(idx);
        try self.writer.print("  literal at {d}:{d} = ", .{ location.line, location.column });
        try types.writeCanonical(&self.pool, &self.graph.arena, self.writer, ty);
        try self.writer.writeByte('\n');
    }

    fn mismatch(self: *Engine, idx: NodeIdx, left: TypeIdx, right: TypeIdx) !void {
        const kind = types.integerMismatch(&self.pool, left, right);
        if (kind == .none) return;
        const location = self.nodeLocation(idx);
        try self.writer.print("  mismatch {s} at {d}:{d} left=", .{
            if (kind == .width) "width" else "signedness",
            location.line,
            location.column,
        });
        try types.writeCanonical(&self.pool, &self.graph.arena, self.writer, left);
        try self.writer.writeAll(" right=");
        try types.writeCanonical(&self.pool, &self.graph.arena, self.writer, right);
        try self.writer.writeByte('\n');

        const left_name = try self.intName(left);
        const right_name = try self.intName(right);
        const message = if (kind == .width)
            try std.fmt.allocPrint(self.allocator, "integer widths differ, use `as` to convert explicitly ('{s}' and '{s}')", .{ left_name, right_name })
        else
            try std.fmt.allocPrint(self.allocator, "integer signedness differs, use `as` to convert explicitly ('{s}' and '{s}')", .{ left_name, right_name });
        try self.diagnostics.add(.@"error", .semantic, message, location);
    }

    fn intName(self: *Engine, ty: TypeIdx) ![]const u8 {
        const value = self.pool.get(ty).int;
        return std.fmt.allocPrint(self.allocator, "{s}{d}", .{ if (value.signed) "i" else "u", value.bits });
    }

    fn walkModule(self: *Engine, idx: NodeIdx) !void {
        for (self.node(idx).module.decls.indices) |decl| try self.walkDecl(decl);
    }

    fn walkDecl(self: *Engine, idx: NodeIdx) !void {
        switch (self.node(idx).*) {
            .fn_decl => |f| {
                for (f.params.indices) |param| _ = try self.writeType(self.node(param).param.ty);
                if (f.return_type) |ret| _ = try self.writeType(ret);
                if (f.body != .none) {
                    const previous = self.return_type;
                    self.return_type = if (f.return_type) |ret| self.inferType(ret) else self.builtins.void_ty;
                    _ = try self.inferExpr(f.body, self.builtins.void_ty);
                    self.return_type = previous;
                }
            },
            .struct_decl => |s| for (s.fields.indices) |field| {
                const f = self.node(field).field;
                _ = try self.writeTypeRepr(field, f.ty);
            },
            .enum_decl => |e| for (e.variants.indices) |variant| {
                for (self.node(variant).enum_variant.fields.indices) |field| {
                    _ = try self.writeType(field);
                }
            },
            .let_stmt => _ = try self.inferExpr(idx, self.builtins.void_ty),
            .test_decl => |t| {
                const previous = self.return_type;
                self.return_type = self.builtins.void_ty;
                _ = try self.inferExpr(t.body, self.builtins.void_ty);
                self.return_type = previous;
            },
            .import_decl => {},
            else => _ = try self.inferExpr(idx, self.builtins.void_ty),
        }
    }

    fn inferExpr(self: *Engine, idx: NodeIdx, expected: TypeIdx) anyerror!TypeIdx {
        if (idx == .none) return self.builtins.void_ty;
        const node_value = self.node(idx).*;
        const result: TypeIdx = switch (node_value) {
            .int_literal => blk: {
                const ty = types.inferLiteralType(&self.pool, self.builtins, .int, if (expected == .none) null else expected);
                try self.writeLiteral(idx, ty);
                break :blk ty;
            },
            .float_literal => blk: {
                const ty = types.inferLiteralType(&self.pool, self.builtins, .float, if (expected == .none) null else expected);
                try self.writeLiteral(idx, ty);
                break :blk ty;
            },
            .string_literal => blk: {
                try self.writeLiteral(idx, self.builtins.string_ty);
                break :blk self.builtins.string_ty;
            },
            .char_literal => blk: {
                try self.writeLiteral(idx, self.builtins.u8_ty);
                break :blk self.builtins.u8_ty;
            },
            .bool_literal => blk: {
                try self.writeLiteral(idx, self.builtins.bool_ty);
                break :blk self.builtins.bool_ty;
            },
            .null_literal => self.builtins.void_ty,
            .identifier => self.inferValueName(idx),
            .fn_ref => self.inferValueName(idx),
            .binary_op => |b| try self.inferBinary(idx, b, expected),
            .unary_op => |u| blk: {
                if (u.op == .ref or u.op == .mut_ref) {
                    const elem = try self.inferExpr(u.operand, .none);
                    break :blk self.add(.{ .pointer = .{ .elem = elem, .mutable = u.op == .mut_ref } });
                }
                if (u.op == .not) {
                    _ = try self.inferExpr(u.operand, self.builtins.bool_ty);
                    break :blk self.builtins.bool_ty;
                }
                const operand_expected = if ((u.op == .neg or u.op == .bit_not) and self.isNumeric(expected)) expected else TypeIdx.none;
                break :blk try self.inferExpr(u.operand, operand_expected);
            },
            .deref => |operand| blk: {
                const operand_ty = try self.inferExpr(operand, .none);
                break :blk switch (self.pool.get(operand_ty)) {
                    .pointer => |p| p.elem,
                    else => self.inferred_ty,
                };
            },
            .paren_expr, .move_expr, .comptime_expr, .unsafe_block => |inner| try self.inferExpr(inner, expected),
            .try_propagate => |inner| try self.inferExpr(inner, .none),
            .array_literal => |elements| try self.inferArray(elements, expected),
            .array_type, .generic_app, .fn_type => self.inferType(idx),
            .index_access => |a| try self.inferIndex(idx, a),
            .call => |c| try self.inferCall(c),
            .field_access => |f| try self.inferField(idx, f),
            .struct_init => |s| try self.inferStructInit(s),
            .cast_expr => |c| blk: {
                _ = try self.inferExpr(c.operand, .none);
                break :blk self.inferType(c.target);
            },
            .fn_decl, .test_decl => blk: {
                try self.walkDecl(idx);
                break :blk self.builtins.void_ty;
            },
            .let_stmt => |l| try self.inferLet(idx, l),
            .return_stmt => |r| blk: {
                if (r.value) |value| {
                    const actual = try self.inferExpr(value, self.return_type);
                    try self.mismatch(idx, self.return_type, actual);
                }
                break :blk self.builtins.void_ty;
            },
            .expr_stmt => |e| try self.inferExpr(e.expr, expected),
            .defer_stmt => |d| blk: {
                _ = try self.inferExpr(d.expr, self.builtins.void_ty);
                break :blk self.builtins.void_ty;
            },
            .block => |b| try self.inferBlock(b, expected),
            .if_expr => |i| blk: {
                _ = try self.inferExpr(i.cond, self.builtins.bool_ty);
                const then_ty = try self.inferExpr(i.then_body, expected);
                if (i.else_body) |else_body| _ = try self.inferExpr(else_body, expected);
                break :blk then_ty;
            },
            .while_expr => |w| blk: {
                _ = try self.inferExpr(w.cond, self.builtins.bool_ty);
                _ = try self.inferExpr(w.body, self.builtins.void_ty);
                break :blk self.builtins.void_ty;
            },
            .for_range => |r| blk: {
                const start = try self.inferExpr(r.start, .none);
                _ = try self.inferExpr(r.end, start);
                _ = try self.inferExpr(r.body, self.builtins.void_ty);
                break :blk self.builtins.void_ty;
            },
            .for_each => |r| blk: {
                const iterable = try self.inferExpr(r.iterable, .none);
                _ = iterable;
                _ = try self.inferExpr(r.body, self.builtins.void_ty);
                break :blk self.builtins.void_ty;
            },
            .match_expr => |m| blk: {
                const scrutinee = try self.inferExpr(m.scrutinee, .none);
                var result_ty = self.builtins.void_ty;
                for (m.arms.indices) |arm_idx| {
                    const arm = self.node(arm_idx).match_arm;
                    _ = try self.inferExpr(arm.pattern, scrutinee);
                    if (arm.guard) |guard| _ = try self.inferExpr(guard, self.builtins.bool_ty);
                    result_ty = try self.inferExpr(arm.body, expected);
                }
                break :blk result_ty;
            },
            .region_expr => |r| blk: {
                _ = try self.inferExpr(r.body, self.builtins.void_ty);
                break :blk self.builtins.void_ty;
            },
            .closure => |c| try self.inferClosure(c, expected),
            .pipeline => |p| blk: {
                _ = try self.inferExpr(p.lhs, .none);
                break :blk try self.inferExpr(p.rhs, .none);
            },
            .comptime_block => |inner| try self.inferExpr(inner, expected),
            .comptime_call => |c| blk: {
                for (c.args.indices) |arg| _ = try self.inferExpr(arg, .none);
                break :blk self.inferred_ty;
            },
            .range_expr => |r| blk: {
                if (r.start != .none) _ = try self.inferExpr(r.start, .none);
                if (r.end != .none) _ = try self.inferExpr(r.end, .none);
                break :blk self.builtins.i32_ty;
            },
            .break_stmt, .continue_stmt, .unreachable_stmt, .import_decl => self.builtins.void_ty,
            .struct_decl, .enum_decl => self.ensureType(idx),
            .module => self.builtins.void_ty,
            .param, .field, .enum_variant, .match_arm, .struct_init_field => self.ensureType(idx),
        };
        self.setType(idx, result);
        return result;
    }

    fn inferValueName(self: *Engine, idx: NodeIdx) TypeIdx {
        const reference = switch (self.node(idx).*) {
            .identifier => |r| r,
            .fn_ref => |r| r,
            else => unreachable,
        };
        if (self.builtinType(self.name(reference))) |ty| return ty;
        const bound = self.binding(idx) orelse return self.inferred_ty;
        if (bound.decl_node == .none) return self.inferred_ty;
        return self.ensureType(bound.decl_node);
    }

    fn inferBinary(self: *Engine, idx: NodeIdx, b: anytype, expected: TypeIdx) !TypeIdx {
        const assignment = b.op == .assign or b.op == .add_assign or b.op == .sub_assign or b.op == .mul_assign or b.op == .div_assign;
        if (assignment) {
            const left = try self.inferExpr(b.left, .none);
            const right = try self.inferExpr(b.right, left);
            try self.mismatch(idx, left, right);
            return left;
        }

        var left: TypeIdx = .none;
        var right: TypeIdx = .none;
        if (expected != .none and types.binaryPropagatesExpected(b.op) and self.isNumeric(expected)) {
            left = try self.inferExpr(b.left, expected);
            right = try self.inferExpr(b.right, expected);
        } else {
            const left_literal = self.isNumericLiteral(b.left);
            const right_literal = self.isNumericLiteral(b.right);
            if (left_literal != right_literal) {
                if (left_literal) {
                    right = try self.inferExpr(b.right, .none);
                    left = try self.inferExpr(b.left, if (self.isNumeric(right)) right else TypeIdx.none);
                } else {
                    left = try self.inferExpr(b.left, .none);
                    right = try self.inferExpr(b.right, if (self.isNumeric(left)) left else TypeIdx.none);
                }
            } else {
                left = try self.inferExpr(b.left, .none);
                right = try self.inferExpr(b.right, .none);
            }
        }
        try self.mismatch(idx, left, right);
        return switch (b.op) {
            .eq, .ne, .lt, .gt, .le, .ge, .and_op, .or_op => self.builtins.bool_ty,
            .range => self.builtins.i32_ty,
            else => left,
        };
    }

    fn inferArray(self: *Engine, elements: ast.NodeList, expected: TypeIdx) !TypeIdx {
        if (expected != .none) {
            if (self.pool.get(expected) == .array) {
                const elem = self.pool.get(expected).array.elem;
                for (elements.indices) |element| _ = try self.inferExpr(element, elem);
                return expected;
            }
        }
        if (elements.indices.len == 0) return self.inferred_ty;
        const elem = try self.inferExpr(elements.indices[0], .none);
        for (elements.indices[1..]) |element| _ = try self.inferExpr(element, elem);
        return self.add(.{ .array = .{ .elem = elem, .size = elements.indices.len } });
    }

    fn inferCall(self: *Engine, call: anytype) !TypeIdx {
        const callee = try self.inferExpr(call.func, .none);
        const signature = switch (self.pool.get(callee)) {
            .function => callee,
            .applied_fn => |a| a.sig,
            else => TypeIdx.none,
        };
        if (signature != .none) {
            const f = self.pool.get(signature).function;
            for (call.args.indices, 0..) |arg, i| {
                _ = try self.inferExpr(arg, if (i < f.param_types.len) f.param_types[i] else TypeIdx.none);
            }
            return f.return_type;
        }
        for (call.args.indices) |arg| _ = try self.inferExpr(arg, .none);
        return self.inferred_ty;
    }

    fn inferIndex(self: *Engine, idx: NodeIdx, access: anytype) !TypeIdx {
        if (self.binding(access.object)) |bound| {
            if (bound.kind == .struct_type or bound.kind == .enum_type) return self.inferType(idx);
        }
        const object = try self.inferExpr(access.object, .none);
        _ = try self.inferExpr(access.index, .none);
        return switch (self.pool.get(object)) {
            .array => |a| a.elem,
            .slice => |elem| elem,
            else => self.inferred_ty,
        };
    }

    fn inferField(self: *Engine, idx: NodeIdx, field: anytype) !TypeIdx {
        if (self.binding(idx)) |bound| {
            if (bound.decl_node != .none) return self.ensureType(bound.decl_node);
        }
        const object = try self.inferExpr(field.object, .none);
        return self.fieldType(object, self.name(field.field));
    }

    fn fieldType(self: *Engine, object: TypeIdx, field_name: []const u8) TypeIdx {
        const decl = switch (self.pool.get(object)) {
            .struct_type => |decl| decl,
            .applied_struct => |a| a.decl,
            .pointer => |p| return self.fieldType(p.elem, field_name),
            else => return self.inferred_ty,
        };
        for (self.node(decl).struct_decl.fields.indices) |field| {
            const f = self.node(field).field;
            if (std.mem.eql(u8, self.name(f.name), field_name)) return self.ensureType(field);
        }
        return self.inferred_ty;
    }

    fn inferStructInit(self: *Engine, init_value: anytype) !TypeIdx {
        const ty = self.inferType(init_value.ty);
        for (init_value.fields.indices) |field_idx| {
            const field = self.node(field_idx).struct_init_field;
            const expected = self.fieldType(ty, self.name(field.name));
            _ = try self.inferExpr(field.value, expected);
        }
        return ty;
    }

    fn inferLet(self: *Engine, idx: NodeIdx, let_decl: anytype) !TypeIdx {
        const declared = if (let_decl.ty) |annotation| try self.writeType(annotation) else TypeIdx.none;
        if (let_decl.init_expr) |init_expr| {
            const actual = try self.inferExpr(init_expr, declared);
            const result = if (declared != .none) declared else actual;
            self.setType(idx, result);
            if (declared != .none) try self.mismatch(idx, declared, actual);
        }
        const stored = self.storedType(idx);
        if (stored != .none) return stored;
        return self.builtins.void_ty;
    }

    fn inferBlock(self: *Engine, block: anytype, expected: TypeIdx) !TypeIdx {
        if (block.stmts.indices.len == 0) return self.builtins.void_ty;
        for (block.stmts.indices, 0..) |stmt, i| {
            const last = i + 1 == block.stmts.indices.len;
            const is_expr = self.node(stmt).* == .expr_stmt;
            _ = try self.inferExpr(stmt, if (last and is_expr) expected else TypeIdx.none);
        }
        const last = block.stmts.indices[block.stmts.indices.len - 1];
        if (self.node(last).* == .expr_stmt) return self.storedType(last);
        return self.builtins.void_ty;
    }

    fn inferClosure(self: *Engine, closure: anytype, expected: TypeIdx) !TypeIdx {
        const expected_fn = if (expected != .none and self.pool.get(expected) == .function) expected else TypeIdx.none;
        const params = try self.allocator.alloc(TypeIdx, closure.params.indices.len);
        for (closure.params.indices, 0..) |param, i| {
            const p = self.node(param).param;
            const ty = if (p.ty != .none)
                self.inferType(p.ty)
            else if (expected_fn != .none and i < self.pool.get(expected_fn).function.param_types.len)
                self.pool.get(expected_fn).function.param_types[i]
            else
                self.inferred_ty;
            self.setType(param, ty);
            params[i] = ty;
        }
        const previous = self.return_type;
        self.return_type = if (expected_fn != .none) self.pool.get(expected_fn).function.return_type else self.inferred_ty;
        const body = try self.inferExpr(closure.body, self.return_type);
        self.return_type = previous;
        if (expected_fn != .none) return expected_fn;
        return self.add(.{ .function = .{ .param_types = params, .return_type = body } });
    }

    fn isNumeric(self: *const Engine, ty: TypeIdx) bool {
        if (ty == .none) return false;
        return switch (self.pool.get(ty)) {
            .int, .float => true,
            else => false,
        };
    }

    fn isNumericLiteral(self: *const Engine, idx: NodeIdx) bool {
        return switch (self.node(idx).*) {
            .int_literal, .float_literal => true,
            .paren_expr => |inner| self.isNumericLiteral(inner),
            .unary_op => |u| (u.op == .neg or u.op == .bit_not) and self.isNumericLiteral(u.operand),
            .binary_op => |b| types.binaryPropagatesExpected(b.op) and self.isNumericLiteral(b.left) and self.isNumericLiteral(b.right),
            else => false,
        };
    }
};

pub fn writeNormalizedQuoted(gpa: Allocator, writer: *Io.Writer, path: []const u8) !void {
    const normalized = try gpa.dupe(u8, path);
    for (normalized) |*byte| {
        if (byte.* == '\\') byte.* = '/';
    }
    try compiler.canonical_ast.writeQuoted(writer, normalized);
}

pub fn writeDiagnostics(gpa: Allocator, writer: *Io.Writer, diagnostics: *const diag.Diagnostics, entry_path: []const u8) !void {
    try writer.print("{s} errors={d} warnings={d} notes={d} infos={d}\n", .{
        if (diagnostics.hasErrors()) "rejected" else "accepted",
        diagnostics.count(.@"error"),
        diagnostics.count(.warning),
        diagnostics.count(.note),
        diagnostics.count(.info),
    });
    for (diagnostics.items.items) |item| {
        try writer.print("{s} {s} ", .{ @tagName(item.severity), @tagName(item.phase) });
        if (item.location) |location| {
            if (location.source_file) |source_file| {
                try writeNormalizedPath(writer, source_file.path);
            } else {
                try writeNormalizedPath(writer, entry_path);
            }
            try writer.print(":{d}:{d}\n", .{ location.line, location.column });
        } else {
            try writeNormalizedPath(writer, entry_path);
            try writer.writeAll(":0:0\n");
        }
    }
    _ = gpa;
}

fn writeNormalizedPath(writer: *Io.Writer, path: []const u8) !void {
    for (path) |byte| try writer.writeByte(if (byte == '\\') '/' else byte);
}
