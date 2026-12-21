//! Lowering family: fns. Split out of lower.zig; bodies are unchanged
//! and take the shared Lowerer as their first parameter (ledger row 2).

const std = @import("std");
const api = @import("Tungsten").api;
const ast = @import("../../parser/ast.zig");
const diag = @import("../../diagnostics.zig");
const types_mod = @import("../../semantic/types.zig");
const generics_mod = @import("../../semantic/generics.zig");
const scope_mod = @import("../../semantic/scope.zig");
const prelude = @import("../../prelude.zig");
const call_abi = @import("../../semantic/check/abi.zig");
const lower_mod = @import("../lower.zig");
const flow = @import("flow.zig");

const Lowerer = lower_mod.Lowerer;
const NodeIdx = ast.NodeIdx;
const Node = ast.Node;
const StringRef = ast.StringRef;
const TypeIdx = types_mod.TypeIdx;
const ComptimeValue = generics_mod.ComptimeValue;
const BinaryOp = ast.BinaryOp;

pub fn declareModule(self: *Lowerer) !void {
    const module = self.arena.get(self.checker.module_node);

    // Pass 0: materialize module-level constants and mutable globals.
    // Static initializers may intern string literals, so this also runs
    // before any function body uses the literal pool.
    for (module.module.decls.indices) |decl_idx| {
        if (self.arena.get(decl_idx).* == .let_stmt) try createGlobal(self, decl_idx);
    }

    // Pass 1: create every function.
    for (module.module.decls.indices, 0..) |decl_idx, decl_i| {
        const decl = self.arena.get(decl_idx);
        switch (decl.*) {
            .fn_decl => |f| {
                if (f.is_extern) continue;
                if (f.generic_params.indices.len > 0) {
                    // A generic fn is a template, not a function: it has
                    // no body of its own to lower. Each instance is
                    // lowered as its own function, named after its type
                    // arguments (R21 step 4, R22).
                    continue;
                }
                if (self.test_mode and isEntryMainDecl(self, decl_idx)) {
                    // In test mode the runner synthesizes `main`; a user
                    // `main` is left un-lowered to avoid a duplicate.
                    continue;
                }
                _ = try createFunction(self, decl_idx, self.nameSlice(f.name));
            },
            .test_decl => |t| {
                const test_name = if (t.name) |n| n.slice(self.source) else "";
                const name_buf = try std.fmt.allocPrint(self.gpa, "__test_{d}", .{decl_i});
                defer self.gpa.free(name_buf);
                const fidx = try createTestFunction(self, decl_idx, name_buf);
                try self.test_names.append(self.gpa, try self.gpa.dupe(u8, test_name));
                try self.test_fns.append(self.gpa, fidx);
            },
            else => {},
        }
    }

    // Pass 1b: create one function per monomorphized instance. The
    // instances are created lazily by the checker, so this is where the
    // generic templates turn into real functions (R21 step 4).
    for (self.checker.instances()) |inst| {
        if (inst.module == self.checker.module_node) {
            _ = try createInstanceFunction(self, inst);
        }
    }
}

pub fn lowerBodies(self: *Lowerer) !void {
    // Pass 2: function bodies. Closure and composition lifting append new
    // functions during this walk, so it is index-based to pick those up
    // too.
    var i: usize = 0;
    while (i < self.all_functions.items.len) : (i += 1) {
        const f = self.all_functions.items[i];
        try lowerFunctionBody(self, f.body, f.idx);
    }
}

pub fn isEntryMainDecl(self: *const Lowerer, decl_idx: NodeIdx) bool {
    const f = self.arena.get(decl_idx).fn_decl;
    if (!std.mem.eql(u8, self.nameSlice(f.name), "main")) return false;
    if (self.module_id == null) return true;
    return self.entry_source_id != null and self.entry_source_id.? == f.name.source_id;
}

pub fn moduleSymbol(self: *Lowerer, name: []const u8) ![]u8 {
    const id = self.module_id orelse return self.gpa.dupe(u8, name);
    return std.fmt.allocPrint(self.gpa, "__wfr_m{d}_{s}", .{ id, name });
}

pub fn createGlobal(self: *Lowerer, decl_idx: NodeIdx) !void {
    const l = self.arena.get(decl_idx).let_stmt;
    const init_idx = l.init_expr orelse return;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(self.gpa);
    var relocations: std.ArrayList(api.GlobalDataRelocation) = .empty;
    defer relocations.deinit(self.gpa);

    if (!try appendGlobalValue(self, init_idx, self.checker.nodeType(decl_idx), &bytes, &relocations)) {
        self.codegenError(init_idx, "global initializer for '{s}' cannot be represented in static data", .{self.nameSlice(l.name)});
        return;
    }
    // Zero-length arrays still receive an addressable storage slot, just
    // like their stack-allocated counterparts.
    if (bytes.items.len == 0) try appendGlobalWord(self, &bytes, 0);
    const symbol_name = try moduleSymbol(self, self.nameSlice(l.name));
    defer self.gpa.free(symbol_name);
    const global = try self.ctx.addDataGlobal(symbol_name, bytes.items, l.mutable, relocations.items);
    try self.registry.global_by_node.put(self.gpa, decl_idx, global);
}

pub fn appendGlobalWord(self: *Lowerer, bytes: *std.ArrayList(u8), word: u64) !void {
    for (0..8) |byte_idx| {
        const shift: u6 = @intCast(byte_idx * 8);
        try bytes.append(self.gpa, @truncate(word >> shift));
    }
}

pub fn constantSyntaxNode(self: *Lowerer, node_idx: NodeIdx) *const Node {
    var current = node_idx;
    while (true) {
        const node = self.arena.get(current);
        switch (node.*) {
            .paren_expr, .comptime_expr => |inner| current = inner,
            else => return node,
        }
    }
}

/// Append one value in the compiler's static-data layout. Every scalar and
/// aggregate field occupies an eight-byte slot, matching local storage.
pub fn appendGlobalValue(
    self: *Lowerer,
    node_idx: NodeIdx,
    ty: TypeIdx,
    bytes: *std.ArrayList(u8),
    relocations: *std.ArrayList(api.GlobalDataRelocation),
) !bool {
    return appendGlobalConstant(self, self.checker.constantValue(node_idx), ty, bytes, relocations);
}

pub fn appendGlobalConstant(
    self: *Lowerer,
    value: ComptimeValue,
    ty: TypeIdx,
    bytes: *std.ArrayList(u8),
    relocations: *std.ArrayList(api.GlobalDataRelocation),
) !bool {
    const sem = self.type_pool.get(ty);
    switch (sem) {
        .int => {
            if (value != .int) return false;
            try appendGlobalWord(self, bytes, @bitCast(value.int));
            return true;
        },
        .bool_type => {
            if (value != .bool) return false;
            try appendGlobalWord(self, bytes, if (value.bool) 1 else 0);
            return true;
        },
        .float => {
            if (value != .float) return false;
            try appendGlobalWord(self, bytes, @bitCast(value.float));
            return true;
        },
        .slice => {
            if (value != .string) return false;
            const data_global = try self.strings.globalFor(value.string);
            try relocations.append(self.gpa, .{
                .offset = @intCast(bytes.items.len),
                .global = data_global,
            });
            try appendGlobalWord(self, bytes, 0);
            try appendGlobalWord(self, bytes, @intCast(value.string.len));
            return true;
        },
        .array => |array| {
            if (value != .array) return false;
            const expected_len = array.size orelse return false;
            if (value.array.len != expected_len) return false;
            for (value.array) |element| {
                const elem_sem = self.type_pool.get(array.elem);
                if (elem_sem == .int and elem_sem.int.bits == 8) {
                    if (element != .int) return false;
                    try bytes.append(self.gpa, @truncate(@as(u64, @bitCast(element.int))));
                } else if (!try appendGlobalConstant(self, element, array.elem, bytes, relocations)) {
                    return false;
                }
            }
            return true;
        },
        .struct_type, .applied_struct => {
            if (value != .struct_value) return false;
            const decl_idx = if (sem == .struct_type) sem.struct_type else sem.applied_struct.decl;
            if (value.struct_value.decl != decl_idx) return false;
            const fields = self.arena.get(decl_idx).struct_decl.fields.indices;
            if (value.struct_value.values.len != fields.len) return false;
            for (fields, 0..) |field_idx, i| {
                const field_name = self.nameSlice(self.arena.get(field_idx).field.name);
                const field_ty = self.checker.fieldTypeOf(ty, field_name) orelse return false;
                if (!try appendGlobalConstant(self, value.struct_value.values[i], field_ty, bytes, relocations)) return false;
            }
            return true;
        },
        else => return false,
    }
}

pub fn globalDecl(self: *Lowerer, name: []const u8) ?NodeIdx {
    if (self.checker.scopes.scopes.items.len == 0) return null;
    const symbol = self.checker.scopes.scopes.items[0].symbols.get(name) orelse return null;
    return if (symbol.kind == .global) symbol.decl_node else null;
}

pub fn globalAddress(self: *Lowerer, decl_idx: NodeIdx, use_idx: NodeIdx) !api.Value {
    const global = self.registry.global_by_node.get(decl_idx) orelse {
        self.codegenError(use_idx, "global has no static-data lowering", .{});
        return self.ctx.buildIntConst(self.i64_ty, 0);
    };
    return self.ctx.buildGlobalAddr(self.ptr_ty, global);
}

/// Create an internal function and record its visible signature. Small
/// aggregates occupy one parameter per eight-byte class; larger aggregates
/// occupy one pointer parameter. Hidden env and return slots precede them.
pub fn addInternalFunction(
    self: *Lowerer,
    name: []const u8,
    ret_ir: api.TypeIdx,
    param_types: []const TypeIdx,
    env_hole: u32,
    sret: bool,
    preserve_name: bool,
) !api.FunctionIdx {
    var param_count: u32 = env_hole + @intFromBool(sret);
    for (param_types) |param_ty| param_count += self.abiParamCount(param_ty);
    const symbol_name = if (preserve_name) try self.gpa.dupe(u8, name) else try moduleSymbol(self, name);
    defer self.gpa.free(symbol_name);
    const fidx = try self.ctx.addFunction(symbol_name, ret_ir, param_count);
    const owned_types = try self.gpa.dupe(TypeIdx, param_types);
    errdefer self.gpa.free(owned_types);
    try self.registry.param_types_by_fn.put(self.gpa, fidx, owned_types);
    return fidx;
}

pub fn createFunction(self: *Lowerer, decl_idx: NodeIdx, name: []const u8) !api.FunctionIdx {
    const f = self.arena.get(decl_idx).fn_decl;
    const ret_ty = self.checker.nodeType(decl_idx);
    const ret_ir = self.irTypeFor(ret_ty);
    // R14: every lowered function carries a leading hidden env parameter so
    // it can also be called through a fn value with no thunk; `main` is
    // exempt (R15). A large aggregate's return slot follows the env slot.
    const env_hole: u32 = if (isEntryMainDecl(self, decl_idx)) 0 else 1;
    var param_types = std.ArrayList(TypeIdx).empty;
    defer param_types.deinit(self.gpa);
    for (f.params.indices) |param_idx| {
        try param_types.append(self.gpa, try self.paramType(self.arena.get(param_idx).param.ty));
    }
    const fidx = try addInternalFunction(self, name, ret_ir, param_types.items, env_hole, self.needsSret(ret_ty), isEntryMainDecl(self, decl_idx));
    try self.registry.fn_by_node.put(self.gpa, decl_idx, fidx);
    try self.all_functions.append(self.gpa, .{ .body = .{ .decl = decl_idx }, .idx = fidx });
    return fidx;
}

pub fn createTestFunction(self: *Lowerer, decl_idx: NodeIdx, name: []const u8) !api.FunctionIdx {
    const ret_ir = self.void_ty;
    const symbol_name = try moduleSymbol(self, name);
    defer self.gpa.free(symbol_name);
    const fidx = try self.ctx.addFunction(symbol_name, ret_ir, 2); // env + failed ptr
    try self.all_functions.append(self.gpa, .{ .body = .{ .test_decl = decl_idx }, .idx = fidx });
    return fidx;
}

/// Create the function of one monomorphized instance (R21 step 4).
///
/// The instance's symbol is the mangled name `<base>__<args>` (R22) and
/// its body is the clone the checker type-checked with the type
/// arguments bound (R21 step 2). An instance is never `main`, so it
/// always carries the hidden env parameter.
pub fn createInstanceFunction(self: *Lowerer, inst: *lower_mod.GenericInstance) !api.FunctionIdx {
    const ret_ir = self.irTypeFor(inst.return_type);
    const signature = self.type_pool.get(inst.sig);
    std.debug.assert(signature == .function);
    const fidx = try addInternalFunction(self, 
        inst.mangled,
        ret_ir,
        signature.function.param_types,
        1,
        self.needsSret(inst.return_type),
        false,
    );
    try self.registry.fn_by_node.put(self.gpa, inst.clone, fidx);
    try self.all_functions.append(self.gpa, .{ .body = .{ .decl = inst.clone }, .idx = fidx });
    return fidx;
}

pub fn lowerFunctionBody(self: *Lowerer, body: lower_mod.FunctionBody, fidx: api.FunctionIdx) !void {
    self.ctx.setCurrentFunction(fidx);
    self.current_fn = fidx;
    self.params.clearRetainingCapacity();
    self.locals.clearRetainingCapacity();
    self.shadows.clearRetainingCapacity();
    self.pending_defers.clearRetainingCapacity();
    self.active_regions.clearRetainingCapacity();
    self.loop_targets.clearRetainingCapacity();
    self.pending_materialized = null;
    self.block_terminated = false;
    self.sret_slot = null;
    self.sret_ty = null;
    self.current_ret_ty = self.checker.void_ty;

    const entry = try self.ctx.appendBlock();
    self.setBlock(entry);

    switch (body) {
        .test_decl => |decl_idx| {
            const t = self.arena.get(decl_idx).test_decl;
            self.current_test_failed_ptr = @fromBackingInt(@intCast(1));
            if (t.body != NodeIdx.none) {
                try flow.lowerStmt(self, t.body);
            }
            self.current_test_failed_ptr = null;
            if (!self.block_terminated) {
                _ = try self.ctx.buildRetVoid();
                self.block_terminated = true;
            }
            return;
        },
        .decl => |decl_idx| {
            const f = self.arena.get(decl_idx).fn_decl;
            const ret_ty = self.checker.nodeType(decl_idx);
            self.current_ret_ty = ret_ty;
            const sret: bool = self.needsSret(ret_ty);
            // Visible parameters follow the hidden env parameter (`main`
            // is exempt). A large aggregate's hidden return slot comes
            // next, keeping direct and fn-value calls on the same layout.
            const env_hole: u32 = if (isEntryMainDecl(self, decl_idx)) 0 else 1;
            var visible_start: u32 = env_hole;
            if (sret) {
                self.sret_slot = self.ctx.getParam(env_hole);
                self.sret_ty = ret_ty;
                visible_start += 1;
            }
            var param_cursor = visible_start;
            for (f.params.indices) |param_idx| {
                const param = self.arena.get(param_idx);
                const param_ty = try self.paramType(param.param.ty);
                const param_value = try self.materializeParam(param_ty, &param_cursor);
                try self.params.put(self.gpa, self.nameSlice(param.param.name), .{
                    .value = param_value,
                    .ty = param_ty,
                });
            }

            if (f.body != NodeIdx.none) {
                try flow.lowerStmt(self, f.body);
            }

            if (!self.block_terminated) {
                try flow.defaultRet(self, self.checker.nodeType(decl_idx));
            }
        },
        // A lifted closure body reads its visible parameters from hidden
        // argument slots 1..n and its captures from the env record in
        // parameter 0; it is not built from an fn_decl.
        .closure => |closure_node| try self.lowerLiftedBody(closure_node),
        .composition => |comp| try self.lowerCompositionBody(comp),
    }
}

pub fn generateTestMain(self: *Lowerer) !void {
    const fidx = try self.ctx.addFunction("main", self.void_ty, 0);
    self.ctx.setCurrentFunction(fidx);

    const entry = try self.ctx.appendBlock();
    self.setBlock(entry);

    // Track overall failure in a stack slot.
    const failed_slot = try self.ctx.buildAllocaBytes(self.ptr_ty, 8);
    _ = try self.ctx.buildStore(self.i64_ty, failed_slot, try self.ctx.buildIntConst(self.i64_ty, 0));

    const any_failed_slot = try self.ctx.buildAllocaBytes(self.ptr_ty, 8);
    _ = try self.ctx.buildStore(self.i64_ty, any_failed_slot, try self.ctx.buildIntConst(self.i64_ty, 0));

    for (self.test_fns.items, 0..) |test_fn, i| {
        const name = self.test_names.items[i];
        // Print "test: <name>".
        const prefix = try std.fmt.allocPrint(self.gpa, "test: {s}\n", .{name});
        defer self.gpa.free(prefix);
        const prefix_val = try self.buildStringLiteral(prefix);
        _ = try self.ctx.buildExternCall("wfr_std_write_string", self.void_ty, &.{prefix_val});

        // Reset per-test failure flag.
        _ = try self.ctx.buildStore(self.i64_ty, failed_slot, try self.ctx.buildIntConst(self.i64_ty, 0));

        // Call test function (hidden env param).
        const env_val = try self.ctx.buildIntConst(self.i64_ty, 0);
        _ = try self.ctx.buildCall(test_fn, self.void_ty, &.{ env_val, failed_slot });

        // Check per-test failure flag.
        const failed = try self.ctx.buildLoad(self.i64_ty, failed_slot);
        const zero = try self.ctx.buildIntConst(self.i64_ty, 0);
        const is_failed = try self.ctx.buildIcmp(.icmp_ne, self.i64_ty, failed, zero);

        const ok_block = try self.ctx.appendBlock();
        const fail_block = try self.ctx.appendBlock();
        const merge_block = try self.ctx.appendBlock();

        _ = try self.ctx.buildCondBr(is_failed, fail_block, ok_block);

        // ok branch
        self.setBlock(ok_block);
        const ok_msg = try self.buildStringLiteral("  ok\n");
        _ = try self.ctx.buildExternCall("wfr_std_write_string", self.void_ty, &.{ok_msg});
        _ = try self.ctx.buildBr(merge_block);
        self.terminated();

        // fail branch
        self.setBlock(fail_block);
        const fail_msg = try self.buildStringLiteral("  FAILED\n");
        _ = try self.ctx.buildExternCall("wfr_std_write_string", self.void_ty, &.{fail_msg});
        _ = try self.ctx.buildStore(self.i64_ty, any_failed_slot, try self.ctx.buildIntConst(self.i64_ty, 1));
        _ = try self.ctx.buildBr(merge_block);
        self.terminated();

        self.setBlock(merge_block);
    }

    // Final summary.
    const any_failed = try self.ctx.buildLoad(self.i64_ty, any_failed_slot);
    const zero = try self.ctx.buildIntConst(self.i64_ty, 0);
    const failed_overall = try self.ctx.buildIcmp(.icmp_ne, self.i64_ty, any_failed, zero);

    const fail_exit_block = try self.ctx.appendBlock();
    const ok_exit_block = try self.ctx.appendBlock();
    _ = try self.ctx.buildCondBr(failed_overall, fail_exit_block, ok_exit_block);

    self.setBlock(fail_exit_block);
    const summary_fail = try self.buildStringLiteral("test result: FAILED\n");
    _ = try self.ctx.buildExternCall("wfr_std_write_string", self.void_ty, &.{summary_fail});
    // exit(1) via wfr_std_exit
    const one = try self.ctx.buildIntConst(self.i32_ty, 1);
    _ = try self.ctx.buildExternCall("wfr_std_exit", self.void_ty, &.{one});
    self.terminated();

    self.setBlock(ok_exit_block);
    const summary_ok = try self.buildStringLiteral("test result: ok\n");
    _ = try self.ctx.buildExternCall("wfr_std_write_string", self.void_ty, &.{summary_ok});
    const exit_zero = try self.ctx.buildIntConst(self.i32_ty, 0);
    _ = try self.ctx.buildExternCall("wfr_std_exit", self.void_ty, &.{exit_zero});
    self.terminated();
}
