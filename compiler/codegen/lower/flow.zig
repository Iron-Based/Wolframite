//! Lowering family: flow. Split out of lower.zig; bodies are unchanged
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

const Lowerer = lower_mod.Lowerer;
const NodeIdx = ast.NodeIdx;
const Node = ast.Node;
const StringRef = ast.StringRef;
const TypeIdx = types_mod.TypeIdx;
const ComptimeValue = generics_mod.ComptimeValue;
const BinaryOp = ast.BinaryOp;

pub const LoopControl = enum { break_loop, continue_loop };

pub const table_switch_min_arms = 8;
pub const DenseIntArm = struct {
    value: i64,
    arm_idx: NodeIdx,
};

/// Branch targets, optional source label, and defer depth for an active loop.
pub const LoopTarget = struct {
    label: ?StringRef,
    break_block: api.BasicBlockIdx,
    continue_block: api.BasicBlockIdx,
    defer_marker: usize,
    region_marker: usize,
};

pub fn lowerStmt(self: *Lowerer, node_idx: NodeIdx) anyerror!void {
    const node = self.arena.get(node_idx);
    switch (node.*) {
        .block => |b| try lowerBlock(self, b.stmts),
        .let_stmt => try lowerLet(self, node_idx),
        .return_stmt => |r| try lowerReturn(self, r),
        .break_stmt => |control| try lowerLoopControl(self, node_idx, .break_loop, control.label),
        .continue_stmt => |control| try lowerLoopControl(self, node_idx, .continue_loop, control.label),
        .unreachable_stmt => {
            _ = try self.ctx.buildTrap();
            self.terminated();
        },
        .expr_stmt => |e| {
            if (self.arena.get(e.expr).* == .comptime_expr) {
                try lowerStmt(self, e.expr);
            } else {
                _ = try lowerExpr(self, e.expr);
            }
        },
        .defer_stmt => |d| try self.pending_defers.append(self.gpa, d.expr),
        .if_expr => try lowerIf(self, node_idx),
        .while_expr => try lowerWhile(self, node_idx),
        .for_range => try lowerForRange(self, node_idx),
        .for_each => |fe| try lowerForEach(self, node_idx, fe),
        .match_expr => try lowerMatch(self, node_idx),
        .fn_decl => {},
        // Comptime blocks execute in the semantic pass and emit no runtime
        // statements of their own.
        .comptime_block => {},
        .comptime_expr => |inner| {
            const inner_node = self.arena.get(inner);
            if (inner_node.* == .if_expr) {
                if (self.checker.comptimeBranch(inner)) |taken| {
                    const branch = if (taken) inner_node.if_expr.then_body else (inner_node.if_expr.else_body orelse return);
                    const bn = self.arena.get(branch);
                    if (bn.* == .block) {
                        try lowerBlock(self, bn.block.stmts);
                    } else {
                        _ = try lowerExpr(self, branch);
                    }
                    return;
                }
            }
            _ = try lowerExpr(self, node_idx);
        },
        .comptime_call => {
            _ = try lowerComptimeCall(self, node_idx, node.comptime_call);
        },
        else => _ = try lowerExpr(self, node_idx),
    }
}

pub fn lowerLoopControl(self: *Lowerer, node_idx: NodeIdx, control: LoopControl, label: ?StringRef) !void {
    const keyword = if (control == .break_loop) "break" else "continue";
    var target: ?LoopTarget = null;
    if (label) |label_ref| {
        const name = self.nameSlice(label_ref);
        var i = self.loop_targets.items.len;
        while (i > 0) {
            i -= 1;
            const candidate = self.loop_targets.items[i];
            const candidate_label = candidate.label orelse continue;
            if (std.mem.eql(u8, name, self.nameSlice(candidate_label))) {
                target = candidate;
                break;
            }
        }
        if (target == null) {
            self.codegenError(node_idx, "'{s}' label '{s}' does not refer to an enclosing loop", .{ keyword, name });
            return;
        }
    } else {
        if (self.loop_targets.items.len == 0) {
            self.codegenError(node_idx, "'{s}' used outside a loop", .{keyword});
            return;
        }
        target = self.loop_targets.items[self.loop_targets.items.len - 1];
    }

    const resolved = target.?;
    try emitDefersFrom(self, resolved.defer_marker);
    try emitRegionResetsFrom(self, resolved.region_marker);
    const destination = switch (control) {
        .break_loop => resolved.break_block,
        .continue_loop => resolved.continue_block,
    };
    _ = try self.ctx.buildBr(destination);
    self.terminated();
}

pub fn lowerBlock(self: *Lowerer, stmts: lower_mod.NodeList) anyerror!void {
    const defer_marker = self.pending_defers.items.len;
    const local_marker = self.shadows.items.len;

    for (stmts.indices) |stmt_idx| {
        try lowerStmt(self, stmt_idx);
        if (self.block_terminated) break;
    }

    if (!self.block_terminated) {
        try flushDefersFrom(self, defer_marker);
    }
    try popLocalScope(self, local_marker);
}

/// Emit pending defers from index `marker` onward, last first.
pub fn flushDefersFrom(self: *Lowerer, marker: usize) !void {
    while (self.pending_defers.items.len > marker) {
        const expr = self.pending_defers.items[self.pending_defers.items.len - 1];
        self.pending_defers.items.len -= 1;
        _ = try lowerExpr(self, expr);
    }
}

/// Emit pending defers from index `marker` onward, last first, without
/// consuming them. An early-return path (the error branch of `?`) must run
/// the defers it unwinds, but the enclosing block keeps them for its own
/// exit, so the list is left intact.
pub fn emitDefersFrom(self: *Lowerer, marker: usize) !void {
    var i = self.pending_defers.items.len;
    while (i > marker) {
        i -= 1;
        _ = try lowerExpr(self, self.pending_defers.items[i]);
    }
}

/// Reset every region unwound by an early exit, innermost first. Normal
/// region exits emit their own reset after the body's pending defers.
pub fn emitRegionResetsFrom(self: *Lowerer, marker: usize) !void {
    var i = self.active_regions.items.len;
    while (i > marker) {
        i -= 1;
        _ = try self.ctx.buildExternCall("wfr_std_region_reset", self.void_ty, &.{self.active_regions.items[i]});
    }
}

pub fn popLocalScope(self: *Lowerer, marker: usize) !void {
    while (self.shadows.items.len > marker) {
        const entry = self.shadows.items[self.shadows.items.len - 1];
        self.shadows.items.len -= 1;
        if (entry.prev) |prev| {
            try self.locals.put(self.gpa, entry.name, prev);
        } else {
            _ = self.locals.remove(entry.name);
        }
    }
}

pub fn bindLocal(self: *Lowerer, name: []const u8, slot: api.Value, ty: TypeIdx) !void {
    try bindLocalMaterialized(self, name, slot, ty, null);
}

/// Bind a local, recording the materialized composition it holds, if any
/// (R31b).
pub fn bindLocalMaterialized(
    self: *Lowerer,
    name: []const u8,
    slot: api.Value,
    ty: TypeIdx,
    materialized: ?lower_mod.Materialized,
) !void {
    try self.shadows.append(self.gpa, .{ .name = name, .prev = self.locals.get(name) });
    try self.locals.put(self.gpa, name, .{ .value = slot, .ty = ty, .materialized = materialized });
}

pub fn lowerLet(self: *Lowerer, node_idx: NodeIdx) !void {
    const l = self.arena.get(node_idx).let_stmt;
    const slot = try self.allocVarSlot(self.checker.nodeType(node_idx));
    var materialized: ?lower_mod.Materialized = null;
    if (l.init_expr) |init_idx| {
        self.pending_materialized = null;
        const val = try lowerExpr(self, init_idx);
        materialized = self.pending_materialized;
        self.pending_materialized = null;
        // Aggregate initializers produce the address of temporary storage;
        // the binding receives an independent by-value copy (R8c).
        const ty = self.checker.nodeType(node_idx);
        if (self.isAggregateValue(ty)) {
            try self.copyAggregate(slot, val, ty);
        } else {
            _ = try self.ctx.buildStore(self.i64_ty, slot, val);
        }
    } else {
        _ = try self.ctx.buildStore(self.i64_ty, slot, try self.ctx.buildIntConst(self.i64_ty, 0));
    }
    try bindLocalMaterialized(self, self.nameSlice(l.name), slot, self.checker.nodeType(node_idx), materialized);
}

pub fn lowerIf(self: *Lowerer, node_idx: NodeIdx) !void {
    const i = self.arena.get(node_idx).if_expr;
    const cond = try lowerExpr(self, i.cond);

    const then_b = try self.ctx.appendBlock();
    const else_b = try self.ctx.appendBlock();
    const merge = try self.ctx.appendBlock();
    _ = try self.ctx.buildCondBr(cond, then_b, else_b);

    self.setBlock(then_b);
    try lowerStmt(self, i.then_body);
    if (!self.block_terminated) _ = try self.ctx.buildBr(merge);

    self.setBlock(else_b);
    if (i.else_body) |else_idx| {
        try lowerStmt(self, else_idx);
    }
    if (!self.block_terminated) _ = try self.ctx.buildBr(merge);

    self.setBlock(merge);
}

/// Lower an `if` in expression position: branches contribute values to a
/// phi at the merge block. Branches that terminate (return) do not
/// contribute an incoming edge. Void-typed ifs fall back to statement
/// lowering.
pub fn lowerIfExpr(self: *Lowerer, node_idx: NodeIdx, i: anytype) !api.Value {
    if (self.type_pool.get(self.exprType(node_idx)) == .void) {
        try lowerIf(self, node_idx);
        return self.ctx.buildIntConst(self.i64_ty, 0);
    }

    const cond = try lowerExpr(self, i.cond);
    const then_b = try self.ctx.appendBlock();
    const else_b = try self.ctx.appendBlock();
    const merge = try self.ctx.appendBlock();
    _ = try self.ctx.buildCondBr(cond, then_b, else_b);

    self.setBlock(then_b);
    const then_val = try lowerBranchValue(self, i.then_body);
    const then_has = !self.block_terminated;
    var then_pred: api.BasicBlockIdx = then_b;
    if (then_has) then_pred = self.current_block;
    if (then_has) _ = try self.ctx.buildBr(merge);

    self.setBlock(else_b);
    const else_val = if (i.else_body) |else_idx|
        try lowerBranchValue(self, else_idx)
    else
        try self.ctx.buildIntConst(self.i64_ty, 0);
    const else_has = !self.block_terminated;
    var else_pred: api.BasicBlockIdx = else_b;
    if (else_has) else_pred = self.current_block;
    if (else_has) _ = try self.ctx.buildBr(merge);

    self.setBlock(merge);
    var incoming = std.ArrayList(api.PhiIncoming).empty;
    defer incoming.deinit(self.gpa);
    if (then_has) try incoming.append(self.gpa, .{ .value = then_val, .block = then_pred });
    if (else_has) try incoming.append(self.gpa, .{ .value = else_val, .block = else_pred });
    if (incoming.items.len == 0) return self.ctx.buildIntConst(self.i64_ty, 0);
    return self.ctx.buildPhi(self.irTypeFor(self.exprType(node_idx)), incoming.items);
}

/// Evaluate a branch body in expression position: blocks yield their last
/// expression, other nodes lower as expressions.
pub fn lowerBranchValue(self: *Lowerer, node_idx: NodeIdx) !api.Value {
    const node = self.arena.get(node_idx);
    if (node.* == .block) return lowerBlockValue(self, node.block);
    return lowerExpr(self, node_idx);
}

pub fn lowerWhile(self: *Lowerer, node_idx: NodeIdx) !void {
    const w = self.arena.get(node_idx).while_expr;
    const header = try self.ctx.appendBlock();
    const body = try self.ctx.appendBlock();
    const end = try self.ctx.appendBlock();
    _ = try self.ctx.buildBr(header);

    self.setBlock(header);
    const cond = try lowerExpr(self, w.cond);
    _ = try self.ctx.buildCondBr(cond, body, end);

    self.setBlock(body);
    const defer_marker = self.pending_defers.items.len;
    try self.loop_targets.append(self.gpa, .{
        .label = w.label,
        .break_block = end,
        .continue_block = header,
        .defer_marker = defer_marker,
        .region_marker = self.active_regions.items.len,
    });
    try lowerStmt(self, w.body);
    self.loop_targets.items.len -= 1;
    if (self.pending_defers.items.len > defer_marker) self.pending_defers.items.len = defer_marker;
    if (!self.block_terminated) _ = try self.ctx.buildBr(header);

    self.setBlock(end);
}

pub fn lowerForRange(self: *Lowerer, node_idx: NodeIdx) !void {
    const fr = self.arena.get(node_idx).for_range;

    // Loop variable lives in a mutable slot; the bound is evaluated once.
    const slot = try self.ctx.buildAllocaBytes(self.ptr_ty, 8);
    _ = try self.ctx.buildStore(self.i64_ty, slot, try lowerExpr(self, fr.start));
    const end = try lowerExpr(self, fr.end);

    const header = try self.ctx.appendBlock();
    const body = try self.ctx.appendBlock();
    const incr = try self.ctx.appendBlock();
    const exit = try self.ctx.appendBlock();
    _ = try self.ctx.buildBr(header);

    self.setBlock(header);
    const cur = try self.ctx.buildLoad(self.i64_ty, slot);
    const cond = try self.ctx.buildIcmp(.icmp_slt, self.bool_ty, cur, end);
    _ = try self.ctx.buildCondBr(cond, body, exit);

    self.setBlock(body);
    try bindLocal(self, self.nameSlice(fr.var_name), slot, self.checker.nodeType(fr.start));
    const defer_marker = self.pending_defers.items.len;
    try self.loop_targets.append(self.gpa, .{
        .label = fr.label,
        .break_block = exit,
        .continue_block = incr,
        .defer_marker = defer_marker,
        .region_marker = self.active_regions.items.len,
    });
    try lowerStmt(self, fr.body);
    self.loop_targets.items.len -= 1;
    if (self.pending_defers.items.len > defer_marker) self.pending_defers.items.len = defer_marker;
    if (!self.block_terminated) _ = try self.ctx.buildBr(incr);

    self.setBlock(incr);
    const next = try self.ctx.buildAdd(self.i64_ty, try self.ctx.buildLoad(self.i64_ty, slot), try self.ctx.buildIntConst(self.i64_ty, 1));
    _ = try self.ctx.buildStore(self.i64_ty, slot, next);
    _ = try self.ctx.buildBr(header);

    self.setBlock(exit);
    try popLocalScope(self, self.shadows.items.len - if (self.locals.get(self.nameSlice(fr.var_name)) != null) @as(usize, 1) else 0);
}

/// `for x in iterable` walks Strings by byte and arrays/slices by their
/// element stride. The loop bound and data pointer are evaluated once.
pub fn lowerForEach(self: *Lowerer, node_idx: NodeIdx, fe: anytype) !void {
    const iterable = try lowerExpr(self, fe.iterable);
    var sem = self.type_pool.get(self.exprType(fe.iterable));
    if (sem == .pointer) sem = self.type_pool.get(sem.pointer.elem);
    switch (sem) {
        .array => |a| {
            const len = try self.ctx.buildIntConst(self.i64_ty, @intCast(a.size orelse 0));
            try lowerForEachSequence(self, fe, iterable, len, a.elem, self.aggregateByteSize(a.elem));
        },
        .slice => |elem_ty| {
            const data = try loadSliceData(self, iterable);
            const len = try loadSliceLen(self, iterable);
            try lowerForEachSequence(self, fe, data, len, elem_ty, self.aggregateByteSize(elem_ty));
        },
        else => self.codegenError(node_idx, "'for ... in' requires a String, array or slice", .{}),
    }
}

pub fn loadSliceData(self: *Lowerer, slice: api.Value) !api.Value {
    const addr = try self.ctx.buildPtrAdd(self.ptr_ty, slice, try self.ctx.buildIntConst(self.i64_ty, @intCast(lower_mod.slice_data_offset)));
    return self.ctx.buildLoad(self.ptr_ty, addr);
}

pub fn loadSliceLen(self: *Lowerer, slice: api.Value) !api.Value {
    const addr = try self.ctx.buildPtrAdd(self.ptr_ty, slice, try self.ctx.buildIntConst(self.i64_ty, @intCast(lower_mod.slice_len_offset)));
    return self.ctx.buildLoad(self.i64_ty, addr);
}

pub fn lowerForEachSequence(self: *Lowerer, fe: anytype, data: api.Value, len: api.Value, elem_ty: TypeIdx, elem_size: u64) !void {
    const var_slot = try self.allocVarSlot(elem_ty);
    const i_slot = try self.ctx.buildAllocaBytes(self.ptr_ty, 8);
    _ = try self.ctx.buildStore(self.i64_ty, i_slot, try self.ctx.buildIntConst(self.i64_ty, 0));

    const header = try self.ctx.appendBlock();
    const body = try self.ctx.appendBlock();
    const incr = try self.ctx.appendBlock();
    const exit = try self.ctx.appendBlock();
    _ = try self.ctx.buildBr(header);

    self.setBlock(header);
    const i = try self.ctx.buildLoad(self.i64_ty, i_slot);
    const cond = try self.ctx.buildIcmp(.icmp_ult, self.bool_ty, i, len);
    _ = try self.ctx.buildCondBr(cond, body, exit);

    self.setBlock(body);
    const cur_i = try self.ctx.buildLoad(self.i64_ty, i_slot);
    const stride = try self.ctx.buildIntConst(self.i64_ty, @intCast(elem_size));
    const offset = try self.ctx.buildMul(self.i64_ty, cur_i, stride);
    const elem_ptr = try self.ctx.buildPtrAdd(self.ptr_ty, data, offset);
    if (self.isAggregateValue(elem_ty)) {
        try self.copyAggregate(var_slot, elem_ptr, elem_ty);
    } else {
        const elem = try self.ctx.buildLoad(self.irTypeFor(elem_ty), elem_ptr);
        _ = try self.ctx.buildStore(self.i64_ty, var_slot, elem);
    }
    try bindLocal(self, self.nameSlice(fe.var_name), var_slot, elem_ty);
    const defer_marker = self.pending_defers.items.len;
    try self.loop_targets.append(self.gpa, .{
        .label = fe.label,
        .break_block = exit,
        .continue_block = incr,
        .defer_marker = defer_marker,
        .region_marker = self.active_regions.items.len,
    });
    try lowerStmt(self, fe.body);
    self.loop_targets.items.len -= 1;
    if (self.pending_defers.items.len > defer_marker) self.pending_defers.items.len = defer_marker;
    if (!self.block_terminated) _ = try self.ctx.buildBr(incr);

    self.setBlock(incr);
    const next = try self.ctx.buildAdd(self.i64_ty, try self.ctx.buildLoad(self.i64_ty, i_slot), try self.ctx.buildIntConst(self.i64_ty, 1));
    _ = try self.ctx.buildStore(self.i64_ty, i_slot, next);
    _ = try self.ctx.buildBr(header);

    self.setBlock(exit);
    try popLocalScope(self, self.shadows.items.len - if (self.locals.get(self.nameSlice(fe.var_name)) != null) @as(usize, 1) else 0);
}

/// `obj[index]` reads one element; `obj[a..b]` creates a slice view.
pub fn lowerIndexAccess(self: *Lowerer, node_idx: NodeIdx, ia: anytype) !api.Value {
    if (self.arena.get(ia.index).* == .range_expr) return lowerSlice(self, node_idx, ia);
    const elem_ptr = try lowerIndexAddr(self, node_idx, ia) orelse
        return self.ctx.buildIntConst(self.i64_ty, 0);
    if (self.isAggregateValue(self.exprType(node_idx))) return elem_ptr;
    return self.ctx.buildLoad(self.irTypeFor(self.exprType(node_idx)), elem_ptr);
}

pub fn emitTrapUnless(self: *Lowerer, condition: api.Value) !void {
    const valid_block = try self.ctx.appendBlock();
    const trap_block = try self.ctx.appendBlock();
    _ = try self.ctx.buildCondBr(condition, valid_block, trap_block);

    self.setBlock(trap_block);
    _ = try self.ctx.buildTrap();
    self.terminated();
    self.setBlock(valid_block);
}

pub fn lowerIndexAddr(self: *Lowerer, node_idx: NodeIdx, ia: anytype) !?api.Value {
    const obj = try lowerExpr(self, ia.object);
    const index = try lowerExpr(self, ia.index);
    var sem = self.type_pool.get(self.exprType(ia.object));
    if (sem == .pointer) sem = self.type_pool.get(sem.pointer.elem);
    switch (sem) {
        .array => |a| {
            const len = a.size orelse {
                self.codegenError(node_idx, "cannot index an array with unknown length", .{});
                return null;
            };
            const len_value = try self.ctx.buildIntConst(self.i64_ty, @intCast(len));
            const in_bounds = try self.ctx.buildIcmp(.icmp_ult, self.bool_ty, index, len_value);
            try emitTrapUnless(self, in_bounds);
            const elem_size = self.aggregateByteSize(a.elem);
            const stride = try self.ctx.buildIntConst(self.i64_ty, @intCast(elem_size));
            const offset = try self.ctx.buildMul(self.i64_ty, index, stride);
            return try self.ctx.buildPtrAdd(self.ptr_ty, obj, offset);
        },
        .slice => |elem_ty| {
            const len = try loadSliceLen(self, obj);
            const in_bounds = try self.ctx.buildIcmp(.icmp_ult, self.bool_ty, index, len);
            try emitTrapUnless(self, in_bounds);
            const data = try loadSliceData(self, obj);
            const stride = try self.ctx.buildIntConst(self.i64_ty, @intCast(self.aggregateByteSize(elem_ty)));
            const offset = try self.ctx.buildMul(self.i64_ty, index, stride);
            return try self.ctx.buildPtrAdd(self.ptr_ty, data, offset);
        },
        else => {
            self.codegenError(node_idx, "index access is only lowered for String, array and slice values", .{});
            return null;
        },
    }
}

pub fn lowerSlice(self: *Lowerer, node_idx: NodeIdx, ia: anytype) !api.Value {
    const range = self.arena.get(ia.index).range_expr;
    const obj = try lowerExpr(self, ia.object);
    const start = if (range.start == .none)
        try self.ctx.buildIntConst(self.i64_ty, 0)
    else
        try lowerExpr(self, range.start);

    var sem = self.type_pool.get(self.exprType(ia.object));
    if (sem == .pointer) sem = self.type_pool.get(sem.pointer.elem);
    var data: api.Value = undefined;
    var len: api.Value = undefined;
    var elem_ty: TypeIdx = undefined;
    switch (sem) {
        .array => |a| {
            data = obj;
            len = try self.ctx.buildIntConst(self.i64_ty, @intCast(a.size orelse 0));
            elem_ty = a.elem;
        },
        .slice => |elem| {
            data = try loadSliceData(self, obj);
            len = try loadSliceLen(self, obj);
            elem_ty = elem;
        },
        else => {
            self.codegenError(node_idx, "slicing requires an array or slice", .{});
            return self.ctx.buildIntConst(self.i64_ty, 0);
        },
    }
    const end = if (range.end == .none) len else try lowerExpr(self, range.end);

    // Unsigned checks reject negative bounds as well as start > end and
    // end > len, before either the data pointer or new length is computed.
    const ordered = try self.ctx.buildIcmp(.icmp_ule, self.bool_ty, start, end);
    const in_bounds = try self.ctx.buildIcmp(.icmp_ule, self.bool_ty, end, len);
    const valid = try self.ctx.buildAnd(self.bool_ty, ordered, in_bounds);
    try emitTrapUnless(self, valid);

    const stride = try self.ctx.buildIntConst(self.i64_ty, @intCast(self.aggregateByteSize(elem_ty)));
    const offset = try self.ctx.buildMul(self.i64_ty, start, stride);
    const sliced_data = try self.ctx.buildPtrAdd(self.ptr_ty, data, offset);
    const sliced_len = try self.ctx.buildSub(self.i64_ty, end, start);
    const repr = try self.ctx.buildAllocaBytes(self.ptr_ty, lower_mod.slice_size);
    const data_addr = try self.ctx.buildPtrAdd(self.ptr_ty, repr, try self.ctx.buildIntConst(self.i64_ty, @intCast(lower_mod.slice_data_offset)));
    _ = try self.ctx.buildStore(self.ptr_ty, data_addr, sliced_data);
    const len_addr = try self.ctx.buildPtrAdd(self.ptr_ty, repr, try self.ctx.buildIntConst(self.i64_ty, @intCast(lower_mod.slice_len_offset)));
    _ = try self.ctx.buildStore(self.i64_ty, len_addr, sliced_len);
    return repr;
}

pub fn lowerMatch(self: *Lowerer, node_idx: NodeIdx) !void {
    const m = self.arena.get(node_idx).match_expr;
    const scrutinee = try lowerExpr(self, m.scrutinee);
    if (isEnumType(self, self.exprType(m.scrutinee))) {
        _ = try lowerMatchEnum(self, node_idx, m, scrutinee, false);
    } else {
        _ = try lowerMatchInt(self, node_idx, m, scrutinee, false);
    }
}

/// Lower a match in expression position (value-producing arms).
pub fn lowerMatchExpr(self: *Lowerer, node_idx: NodeIdx) !api.Value {
    if (self.type_pool.get(self.exprType(node_idx)) == .void) {
        try lowerMatch(self, node_idx);
        return self.ctx.buildIntConst(self.i64_ty, 0);
    }
    const m = self.arena.get(node_idx).match_expr;
    const scrutinee = try lowerExpr(self, m.scrutinee);
    if (isEnumType(self, self.exprType(m.scrutinee))) {
        return lowerMatchEnum(self, node_idx, m, scrutinee, true);
    }
    return lowerMatchInt(self, node_idx, m, scrutinee, true);
}

/// Whether a type is an enum, generic or not. An applied enum has the
/// layout of the declaration it was instantiated from (R2a), so both lower
/// the same way.
pub fn isEnumType(self: *const Lowerer, ty: TypeIdx) bool {
    return switch (self.type_pool.get(ty)) {
        .enum_type, .applied_enum => true,
        else => false,
    };
}

pub fn matchIntValue(self: *Lowerer, pattern_idx: NodeIdx) ?i64 {
    const value = self.checker.constantValue(pattern_idx);
    return if (value == .int) value.int else null;
}

/// Return source arms sorted into contiguous value order when a table is
/// both profitable and semantics-preserving. Guards and wildcards retain
/// the ordinary compare ladder.
pub fn denseIntMatchArms(self: *Lowerer, m: anytype) !?[]DenseIntArm {
    if (m.arms.indices.len < table_switch_min_arms) return null;

    var dense = std.ArrayList(DenseIntArm).empty;
    errdefer dense.deinit(self.gpa);
    for (m.arms.indices) |arm_idx| {
        const arm = self.arena.get(arm_idx);
        if (arm.match_arm.guard != null) {
            dense.deinit(self.gpa);
            return null;
        }
        const value = matchIntValue(self, arm.match_arm.pattern) orelse {
            dense.deinit(self.gpa);
            return null;
        };
        try dense.append(self.gpa, .{ .value = value, .arm_idx = arm_idx });
    }

    std.mem.sort(DenseIntArm, dense.items, {}, struct {
        fn lessThan(_: void, a: DenseIntArm, b: DenseIntArm) bool {
            return a.value < b.value;
        }
    }.lessThan);

    const first = dense.items[0].value;
    for (dense.items, 0..) |arm, i| {
        if (@as(i128, arm.value) != @as(i128, first) + @as(i128, @intCast(i))) {
            dense.deinit(self.gpa);
            return null;
        }
    }
    return try dense.toOwnedSlice(self.gpa);
}

pub fn lowerDenseMatchInt(self: *Lowerer, node_idx: NodeIdx, scrutinee: api.Value, want_value: bool, dense: []const DenseIntArm) !api.Value {
    var bodies = std.ArrayList(api.BasicBlockIdx).empty;
    defer bodies.deinit(self.gpa);
    var body_blocks = std.ArrayList(api.BasicBlockIdx).empty;
    defer body_blocks.deinit(self.gpa);
    var body_vals = std.ArrayList(api.Value).empty;
    defer body_vals.deinit(self.gpa);
    var terminated_flags = std.ArrayList(bool).empty;
    defer terminated_flags.deinit(self.gpa);

    const panic_block = try self.ctx.appendBlock();
    const dispatch = try self.ctx.appendBlock();
    for (dense) |_| {
        try bodies.append(self.gpa, try self.ctx.appendBlock());
        try body_blocks.append(self.gpa, undefined);
        try terminated_flags.append(self.gpa, false);
    }
    const merge = try self.ctx.appendBlock();

    // Keep table dispatch for valid values, but route the source-level
    // missing-arm case through the ordinary match panic contract rather
    // than the opcode's own raw-trap safeguard.
    const first = try self.ctx.buildIntConst(self.i64_ty, dense[0].value);
    const offset = try self.ctx.buildSub(self.i64_ty, scrutinee, first);
    const len = try self.ctx.buildIntConst(self.i64_ty, @intCast(dense.len));
    const in_range = try self.ctx.buildIcmp(.icmp_ult, self.bool_ty, offset, len);
    _ = try self.ctx.buildCondBr(in_range, dispatch, panic_block);

    self.setBlock(panic_block);
    try emitMatchPanic(self, node_idx);
    self.setBlock(dispatch);
    _ = try self.ctx.buildTableSwitch(scrutinee, dense[0].value, bodies.items);

    for (dense, 0..) |dense_arm, i| {
        const arm = self.arena.get(dense_arm.arm_idx);
        self.setBlock(bodies.items[i]);
        if (want_value) {
            try body_vals.append(self.gpa, try lowerExpr(self, arm.match_arm.body));
        } else {
            try lowerStmt(self, arm.match_arm.body);
        }
        terminated_flags.items[i] = self.block_terminated;
        body_blocks.items[i] = self.current_block;
        if (!self.block_terminated) _ = try self.ctx.buildBr(merge);
    }

    self.setBlock(merge);
    if (!want_value) return self.ctx.buildIntConst(self.i64_ty, 0);
    var incoming = std.ArrayList(api.PhiIncoming).empty;
    defer incoming.deinit(self.gpa);
    for (dense, 0..) |_, i| {
        if (!terminated_flags.items[i]) {
            try incoming.append(self.gpa, .{ .value = body_vals.items[i], .block = body_blocks.items[i] });
        }
    }
    if (incoming.items.len == 0) return self.ctx.buildIntConst(self.i64_ty, 0);
    return self.ctx.buildPhi(self.irTypeFor(self.exprType(node_idx)), incoming.items);
}

/// Integer-literal match: a dense unguarded run uses a table; other matches
/// use an icmp chain. A `_` pattern matches every value, and a guard decides
/// whether a matched arm runs.
pub fn lowerMatchInt(self: *Lowerer, node_idx: NodeIdx, m: anytype, scrutinee: api.Value, want_value: bool) !api.Value {
    if (try denseIntMatchArms(self, m)) |dense| {
        defer self.gpa.free(dense);
        return lowerDenseMatchInt(self, node_idx, scrutinee, want_value, dense);
    }

    var arm_consts = std.ArrayList(api.Value).empty;
    defer arm_consts.deinit(self.gpa);
    var wildcards = std.ArrayList(bool).empty;
    defer wildcards.deinit(self.gpa);
    for (m.arms.indices) |arm_idx| {
        const arm = self.arena.get(arm_idx);
        const pattern = self.arena.get(arm.match_arm.pattern);
        if (matchIntValue(self, arm.match_arm.pattern)) |value| {
            try arm_consts.append(self.gpa, try self.ctx.buildIntConst(self.i64_ty, value));
            try wildcards.append(self.gpa, false);
            continue;
        }
        switch (pattern.*) {
            .identifier => |id| {
                if (std.mem.eql(u8, self.nameSlice(id), "_")) {
                    try arm_consts.append(self.gpa, try self.ctx.buildIntConst(self.i64_ty, 0));
                    try wildcards.append(self.gpa, true);
                } else {
                    self.codegenError(arm_idx, "only integer match patterns are supported for non-enum scrutinees", .{});
                    try arm_consts.append(self.gpa, try self.ctx.buildIntConst(self.i64_ty, 0));
                    try wildcards.append(self.gpa, false);
                }
            },
            else => {
                self.codegenError(arm_idx, "only integer match patterns are supported for non-enum scrutinees", .{});
                try arm_consts.append(self.gpa, try self.ctx.buildIntConst(self.i64_ty, 0));
                try wildcards.append(self.gpa, false);
            },
        }
    }

    var checks = std.ArrayList(api.BasicBlockIdx).empty;
    defer checks.deinit(self.gpa);
    var bodies = std.ArrayList(api.BasicBlockIdx).empty;
    defer bodies.deinit(self.gpa);
    var body_blocks = std.ArrayList(api.BasicBlockIdx).empty;
    defer body_blocks.deinit(self.gpa);
    var body_vals = std.ArrayList(api.Value).empty;
    defer body_vals.deinit(self.gpa);
    var terminated_flags = std.ArrayList(bool).empty;
    defer terminated_flags.deinit(self.gpa);
    for (m.arms.indices) |_| {
        try checks.append(self.gpa, try self.ctx.appendBlock());
        try bodies.append(self.gpa, try self.ctx.appendBlock());
        try body_blocks.append(self.gpa, undefined);
        try terminated_flags.append(self.gpa, false);
    }
    const merge = try self.ctx.appendBlock();
    const panic_block = try self.ctx.appendBlock();
    _ = try self.ctx.buildBr(checks.items[0]);

    for (m.arms.indices, 0..) |arm_idx, i| {
        const arm = self.arena.get(arm_idx);
        self.setBlock(checks.items[i]);
        const next_check = if (i + 1 < checks.items.len) checks.items[i + 1] else panic_block;
        if (wildcards.items[i]) {
            _ = try self.ctx.buildBr(bodies.items[i]);
        } else {
            const match_cond = try self.ctx.buildIcmp(.icmp_eq, self.bool_ty, scrutinee, arm_consts.items[i]);
            _ = try self.ctx.buildCondBr(match_cond, bodies.items[i], next_check);
        }

        self.setBlock(bodies.items[i]);
        // A guard runs after the pattern matched; a failed guard falls
        // through to the next arm.
        if (arm.match_arm.guard) |guard| {
            const guard_block = try self.ctx.appendBlock();
            body_blocks.items[i] = guard_block;
            const guard_val = try lowerExpr(self, guard);
            _ = try self.ctx.buildCondBr(guard_val, guard_block, next_check);
            self.setBlock(guard_block);
        } else {
            body_blocks.items[i] = bodies.items[i];
        }
        if (want_value) {
            try body_vals.append(self.gpa, try lowerExpr(self, arm.match_arm.body));
        } else {
            try lowerStmt(self, arm.match_arm.body);
        }
        terminated_flags.items[i] = self.block_terminated;
        // The arm value may be produced after nested control flow (for
        // example the success edge of `?`). Its phi predecessor is the
        // block that actually branches to the merge, not the arm entry.
        body_blocks.items[i] = self.current_block;
        if (!self.block_terminated) _ = try self.ctx.buildBr(merge);
    }

    self.setBlock(panic_block);
    try emitMatchPanic(self, node_idx);
    self.setBlock(merge);
    if (!want_value) return self.ctx.buildIntConst(self.i64_ty, 0);
    var incoming = std.ArrayList(api.PhiIncoming).empty;
    defer incoming.deinit(self.gpa);
    for (m.arms.indices, 0..) |_, i| {
        if (!terminated_flags.items[i]) {
            try incoming.append(self.gpa, .{ .value = body_vals.items[i], .block = body_blocks.items[i] });
        }
    }
    if (incoming.items.len == 0) return self.ctx.buildIntConst(self.i64_ty, 0);
    return self.ctx.buildPhi(self.irTypeFor(self.exprType(node_idx)), incoming.items);
}

/// Enum match: compare the tag byte, then bind the matched variant's
/// payload identifiers for the arm body. A `_` pattern matches every
/// variant, and a guard decides whether a matched arm runs. Returns an
/// expression value when the match is in expression position.
pub fn lowerMatchEnum(self: *Lowerer, node_idx: NodeIdx, m: anytype, scrutinee: api.Value, want_value: bool) !api.Value {
    const tag = try self.ctx.buildLoad(self.i64_ty, scrutinee);

    var checks = std.ArrayList(api.BasicBlockIdx).empty;
    defer checks.deinit(self.gpa);
    var bodies = std.ArrayList(api.BasicBlockIdx).empty;
    defer bodies.deinit(self.gpa);
    var body_blocks = std.ArrayList(api.BasicBlockIdx).empty;
    defer body_blocks.deinit(self.gpa);
    var body_vals = std.ArrayList(api.Value).empty;
    defer body_vals.deinit(self.gpa);
    var terminated_flags = std.ArrayList(bool).empty;
    defer terminated_flags.deinit(self.gpa);
    for (m.arms.indices) |_| {
        try checks.append(self.gpa, try self.ctx.appendBlock());
        try bodies.append(self.gpa, try self.ctx.appendBlock());
        try body_blocks.append(self.gpa, undefined);
        try terminated_flags.append(self.gpa, false);
    }
    const merge = try self.ctx.appendBlock();
    const panic_block = try self.ctx.appendBlock();
    _ = try self.ctx.buildBr(checks.items[0]);

    for (m.arms.indices, 0..) |arm_idx, i| {
        const arm = self.arena.get(arm_idx);
        const pattern = self.arena.get(arm.match_arm.pattern);
        const next_check = if (i + 1 < checks.items.len) checks.items[i + 1] else panic_block;
        const wildcard = isWildcardPattern(self, pattern);
        const variant: ?ast.EnumVariantInfo = if (wildcard) null else matchVariantFor(self, arm_idx, pattern);

        if (wildcard) {
            self.setBlock(checks.items[i]);
            _ = try self.ctx.buildBr(bodies.items[i]);
        } else if (variant == null) {
            self.setBlock(checks.items[i]);
            _ = try self.ctx.buildCondBr(tag, bodies.items[i], next_check);
            self.setBlock(bodies.items[i]);
            _ = try self.ctx.buildBr(merge);
            terminated_flags.items[i] = false;
            body_blocks.items[i] = bodies.items[i];
            if (want_value) try body_vals.append(self.gpa, try self.ctx.buildIntConst(self.i64_ty, 0));
            continue;
        } else {
            self.setBlock(checks.items[i]);
            const tag_const = try self.ctx.buildIntConst(self.i64_ty, @intCast(variant.?.index));
            const match_cond = try self.ctx.buildIcmp(.icmp_eq, self.bool_ty, tag, tag_const);
            _ = try self.ctx.buildCondBr(match_cond, bodies.items[i], next_check);
        }

        self.setBlock(bodies.items[i]);
        const local_marker = self.shadows.items.len;
        if (pattern.* == .call) {
            const variant_node = self.arena.get(variant.?.variant_node);
            for (pattern.call.args.indices, 0..) |arg_idx, j| {
                const arg = self.arena.get(arg_idx);
                if (arg.* != .identifier) continue;
                const payload_addr = try self.ctx.buildPtrAdd(self.ptr_ty, scrutinee, try self.ctx.buildIntConst(self.i64_ty, @intCast(lower_mod.enumPayloadOffset(j))));
                const payload = try self.ctx.buildLoad(self.i64_ty, payload_addr);
                const slot = try self.ctx.buildAllocaBytes(self.ptr_ty, 8);
                _ = try self.ctx.buildStore(self.i64_ty, slot, payload);
                const payload_ty = if (j < variant_node.enum_variant.fields.indices.len)
                    self.checker.nodeType(variant_node.enum_variant.fields.indices[j])
                else
                    self.checker.void_ty;
                try bindLocal(self, self.nameSlice(arg.identifier), slot, payload_ty);
            }
        }
        // A guard runs after the pattern matched and its payload is bound;
        // a failed guard falls through to the next arm.
        if (arm.match_arm.guard) |guard| {
            const guard_block = try self.ctx.appendBlock();
            body_blocks.items[i] = guard_block;
            const guard_val = try lowerExpr(self, guard);
            _ = try self.ctx.buildCondBr(guard_val, guard_block, next_check);
            self.setBlock(guard_block);
        } else {
            body_blocks.items[i] = bodies.items[i];
        }
        if (want_value) {
            try body_vals.append(self.gpa, try lowerExpr(self, arm.match_arm.body));
        } else {
            try lowerStmt(self, arm.match_arm.body);
        }
        terminated_flags.items[i] = self.block_terminated;
        // The arm value may be produced after nested control flow (for
        // example the success edge of `?`). Its phi predecessor is the
        // block that actually branches to the merge, not the arm entry.
        body_blocks.items[i] = self.current_block;
        if (!self.block_terminated) _ = try self.ctx.buildBr(merge);
        try popLocalScope(self, local_marker);
    }

    self.setBlock(panic_block);
    try emitMatchPanic(self, node_idx);
    self.setBlock(merge);
    if (!want_value) return self.ctx.buildIntConst(self.i64_ty, 0);
    var incoming = std.ArrayList(api.PhiIncoming).empty;
    defer incoming.deinit(self.gpa);
    for (m.arms.indices, 0..) |_, i| {
        if (!terminated_flags.items[i]) {
            try incoming.append(self.gpa, .{ .value = body_vals.items[i], .block = body_blocks.items[i] });
        }
    }
    if (incoming.items.len == 0) return self.ctx.buildIntConst(self.i64_ty, 0);
    return self.ctx.buildPhi(self.irTypeFor(self.exprType(node_idx)), incoming.items);
}

/// Whether a match pattern is the `_` wildcard.
pub fn isWildcardPattern(self: *Lowerer, pattern: *const Node) bool {
    return pattern.* == .identifier and std.mem.eql(u8, self.nameSlice(pattern.identifier), "_");
}

/// Resolve a match arm pattern to an enum variant (either a bare variant
/// name or a `Variant(...)` call), reporting an error when neither fits.
pub fn matchVariantFor(self: *Lowerer, arm_idx: NodeIdx, pattern: *const Node) ?ast.EnumVariantInfo {
    const name: []const u8 = switch (pattern.*) {
        .identifier => |id| self.nameSlice(id),
        .call => |c| blk: {
            const callee = self.arena.get(c.func);
            if (callee.* != .identifier) {
                self.codegenError(arm_idx, "unsupported match pattern", .{});
                return null;
            }
            break :blk self.nameSlice(callee.identifier);
        },
        else => {
            self.codegenError(arm_idx, "match arm pattern must be an enum variant", .{});
            return null;
        },
    };
    const vi = ast.findEnumVariant(self.arena, self.source, self.checker.module_node, name) orelse {
        self.codegenError(arm_idx, "'{s}' is not an enum variant", .{name});
        return null;
    };
    return vi;
}

pub fn lowerExpr(self: *Lowerer, node_idx: NodeIdx) !api.Value {
    const node = self.arena.get(node_idx);
    switch (node.*) {
        .int_literal => |v| return self.ctx.buildIntConst(self.irTypeFor(self.checker.nodeType(node_idx)), v),
        .float_literal => |v| return self.ctx.buildFloatConst(self.irTypeFor(self.checker.nodeType(node_idx)), v),
        .bool_literal => |v| return self.ctx.buildIntConst(self.bool_ty, if (v) 1 else 0),
        .null_literal => return self.ctx.buildIntConst(self.i64_ty, 0),
        .char_literal => |ref| return lowerChar(self, ref),
        .string_literal => |ref| return lowerString(self, ref),
        .fn_ref => |id| return self.lowerFnRef(node_idx, id),
        .identifier => |id| {
            const name = self.nameSlice(id);
            if (ast.findEnumVariant(self.arena, self.source, self.checker.module_node, name)) |vi| {
                return self.lowerVariantInit(vi, .{ .args = lower_mod.NodeList{ .indices = &.{} } });
            }
            return lowerIdentifier(self, node_idx, id);
        },
        .binary_op => |b| return lowerBinary(self, node_idx, b),
        .unary_op => |u| return lowerUnary(self, node_idx, u),
        .deref => |operand| return lowerDeref(self, node_idx, operand),
        .call => |c| return self.lowerCall(node_idx, c),
        .field_access => |fa| {
            if (try self.lowerFieldAddr(node_idx, fa)) |addr| {
                // Struct fields occupy one slot. Aggregates (including fn
                // values) are stored as pointers in that slot, so reading
                // the field loads the pointer rather than returning the
                // address of the slot itself. Lvalue and address-of paths
                // still use `addr` directly.
                if (self.isAggregateValue(self.exprType(node_idx))) return self.ctx.buildLoad(self.i64_ty, addr);
                return self.ctx.buildLoad(self.irTypeFor(self.exprType(node_idx)), addr);
            }
            return self.ctx.buildIntConst(self.i64_ty, 0);
        },
        .index_access => |ia| return lowerIndexAccess(self, node_idx, ia),
        .array_literal => |elements| return self.lowerArrayLiteral(node_idx, elements),
        .array_type => {
            self.codegenError(node_idx, "an array type is not a runtime value", .{});
            return self.ctx.buildIntConst(self.i64_ty, 0);
        },
        .generic_app => {
            self.codegenError(node_idx, "a type application is not a value", .{});
            return self.ctx.buildIntConst(self.i64_ty, 0);
        },
        .fn_type => {
            self.codegenError(node_idx, "a function type is not a runtime value", .{});
            return self.ctx.buildIntConst(self.i64_ty, 0);
        },
        .paren_expr => |p| return lowerExpr(self, p),
        .closure => |cl| return self.lowerClosure(node_idx, cl),
        .pipeline => |p| return self.lowerPipeline(node_idx, p),
        .struct_init => |si| return self.lowerStructInit(node_idx, si),
        .range_expr => {
            self.codegenError(node_idx, "range expression outside of a for loop", .{});
            return self.ctx.buildIntConst(self.i64_ty, 0);
        },
        .if_expr => |i| return lowerIfExpr(self, node_idx, i),
        .match_expr => return lowerMatchExpr(self, node_idx),
        .cast_expr => |c| return lowerCast(self, node_idx, c),
        .try_propagate => |inner| return lowerPropagate(self, node_idx, inner),
        // Move checking is entirely semantic; the value and its existing
        // copy/ABI behavior are identical to lowering the operand directly.
        .move_expr => |inner| return lowerExpr(self, inner),
        .comptime_block => {
            return lowerComptimeValue(self, node_idx, self.checker.comptimeValue(node_idx));
        },
        .comptime_expr => |inner| {
            const inner_node = self.arena.get(inner);
            if (inner_node.* == .if_expr) {
                if (self.checker.comptimeBranch(inner)) |taken| {
                    const branch = if (taken) inner_node.if_expr.then_body else (inner_node.if_expr.else_body orelse return self.ctx.buildIntConst(self.i64_ty, 0));
                    return lowerExpr(self, branch);
                }
            }
            const cv = self.checker.comptimeValue(node_idx);
            if (cv != .none) return try lowerComptimeValue(self, node_idx, cv);
            return lowerExpr(self, inner);
        },
        .comptime_call => |cc| return lowerComptimeCall(self, node_idx, cc),
        // An `unsafe` block has no runtime representation (R50): its inner
        // block lowers as an ordinary value-producing block.
        .unsafe_block => |inner| return lowerExpr(self, inner),
        .region_expr => |r| return lowerRegion(self, r),
        .while_expr, .for_range, .for_each => {
            self.codegenError(node_idx, "loops in expression position are not supported", .{});
            return self.ctx.buildIntConst(self.i64_ty, 0);
        },
        .block => |b| return lowerBlockValue(self, b),
        .let_stmt,
        .return_stmt,
        .break_stmt,
        .continue_stmt,
        .unreachable_stmt,
        .expr_stmt,
        .defer_stmt,
        .fn_decl,
        .test_decl,
        .struct_decl,
        .enum_decl,
        .import_decl,
        .module,
        .param,
        .field,
        .enum_variant,
        .match_arm,
        .struct_init_field,
        => {
            self.codegenError(node_idx, "syntax node '{s}' cannot be lowered as an expression", .{@tagName(node.*)});
            return self.ctx.buildIntConst(self.i64_ty, 0);
        },
    }
}

pub fn lowerBlockValue(self: *Lowerer, b: anytype) !api.Value {
    const defer_marker = self.pending_defers.items.len;
    const local_marker = self.shadows.items.len;
    var last_val: api.Value = undefined;
    var has_value = false;

    for (b.stmts.indices, 0..) |stmt_idx, i| {
        if (self.block_terminated) break;
        const node = self.arena.get(stmt_idx);
        if (i + 1 == b.stmts.indices.len and node.* == .expr_stmt) {
            last_val = try lowerExpr(self, node.expr_stmt.expr);
            has_value = true;
        } else {
            try lowerStmt(self, stmt_idx);
        }
    }

    if (!self.block_terminated) {
        try flushDefersFrom(self, defer_marker);
    }
    try popLocalScope(self, local_marker);

    if (has_value) return last_val;
    // A statement-only block that returned has no value and must not grow
    // a dummy instruction after its terminator. Callers observe
    // `block_terminated` and do not consume this sentinel.
    if (self.block_terminated) return .none;
    return self.ctx.buildIntConst(self.i64_ty, 0);
}

/// Activate a runtime arena for the dynamic extent of `body`. All runtime
/// allocations, including those in callees, join this arena until its
/// reset. The body's defers run while the arena is still active.
pub fn lowerRegion(self: *Lowerer, r: anytype) !api.Value {
    // Materialize the void stand-in before the body: an early exit must not
    // leave a non-terminator instruction after its cleanup and return.
    const result = try self.ctx.buildIntConst(self.i64_ty, 0);
    const handle = try self.ctx.buildExternCall("wfr_std_region_new", self.u64_ty, &.{});
    try self.active_regions.append(self.gpa, handle);
    const defer_marker = self.pending_defers.items.len;

    try lowerStmt(self, r.body);
    if (self.pending_defers.items.len > defer_marker) {
        self.pending_defers.items.len = defer_marker;
    }
    if (!self.block_terminated) {
        _ = try self.ctx.buildExternCall("wfr_std_region_reset", self.void_ty, &.{handle});
    }
    self.active_regions.items.len -= 1;
    return result;
}

/// Lower `operand as T` (docs/semantics.md R52/R52a) to the conversion
/// opcodes. Numeric conversions preserve values, while pointer conversions
/// and equal-width scalar bitcasts preserve their raw slot bits.
pub fn lowerCast(self: *Lowerer, node_idx: NodeIdx, c: anytype) !api.Value {
    const target_ty = self.exprType(node_idx);
    const target_sem = self.type_pool.get(target_ty);
    const src_ty = self.exprType(c.operand);
    const src_sem = self.type_pool.get(src_ty);

    var value = try lowerExpr(self, c.operand);
    var effective_src = src_sem;
    const target_ir = self.irTypeForSem(target_sem);

    const cast_kind = self.checker.castKind(src_ty, target_ty);
    if (cast_kind == .identity) return value;
    // A local read lowers to a 64-bit slot load whose IR type is the slot's
    // integer type, not the float or pointer it holds: reinterpret the bits
    // to the source's IR type before a conversion that inspects the source
    // class.
    if (isLocalPlace(self, c.operand)) {
        switch (effective_src) {
            .float, .pointer => value = try self.ctx.buildBitcast(self.irTypeForSem(effective_src), value),
            else => {},
        }
    }

    switch (cast_kind) {
        .identity => unreachable,
        .ptr_to_int => return self.ctx.buildPtrToInt(target_ir, value),
        .int_to_ptr => return self.ctx.buildIntToPtr(target_ir, value),
        .bitcast => return self.ctx.buildBitcast(target_ir, value),
        .enum_tag => {
            // The aggregate's value representation is its block address;
            // the tag word at offset 0 is the i64 being converted.
            value = try self.ctx.buildLoad(self.i64_ty, value);
            effective_src = .{ .int = .{ .signed = true, .bits = 64 } };
        },
        .numeric => {},
        .invalid => {
            self.codegenError(node_idx, "invalid cast cannot be lowered", .{});
            return value;
        },
    }

    switch (target_sem) {
        .int => |dst| switch (effective_src) {
            .int => |src_int| {
                if (src_int.bits == dst.bits) {
                    // Equal widths reinterpret the signedness; the
                    // destination's signedness defines the slot's
                    // canonical form, so a re-signed value is re-extended
                    // for it (a register-level no-op when they match).
                    if (src_int.signed == dst.signed) return value;
                    value = try self.ctx.buildTrunc(self.irTypeForSem(effective_src), value);
                    return if (dst.signed)
                        self.ctx.buildSext(target_ir, value)
                    else
                        self.ctx.buildZext(target_ir, value);
                }
                // Widening reads the source's bits in its own signedness.
                if (dst.bits > src_int.bits) {
                    // Scalar loads use 64-bit storage slots. Materialize
                    // the declared source width first so the extension's
                    // IR source type matches the semantic conversion.
                    value = try self.ctx.buildTrunc(self.irTypeForSem(effective_src), value);
                    return if (src_int.signed)
                        self.ctx.buildSext(target_ir, value)
                    else
                        self.ctx.buildZext(target_ir, value);
                }
                return self.ctx.buildTrunc(target_ir, value);
            },
            .float => return self.ctx.buildFptosi(target_ir, value),
            else => unreachable,
        },
        .float => |dst_f| switch (effective_src) {
            .int => return self.ctx.buildSitofp(target_ir, value),
            .float => |src_f| {
                if (irFloatBits(self, src_f) == irFloatBits(self, dst_f)) return value;
                if (irFloatBits(self, dst_f) > irFloatBits(self, src_f)) {
                    return self.ctx.buildFpext(target_ir, value);
                }
                return self.ctx.buildFptrunc(target_ir, value);
            },
            else => unreachable,
        },
        else => unreachable,
    }
}

/// Whether the expression is an identifier bound to a local: local reads are
/// 64-bit slot loads, unlike parameters and fields, which load at their own
/// IR type.
fn isLocalPlace(self: *Lowerer, node_idx: NodeIdx) bool {
    const node = self.arena.get(node_idx);
    const id = switch (node.*) {
        .identifier => |id| id,
        else => return false,
    };
    const name = self.nameSlice(id);
    if (self.params.get(name) != null) return false;
    return self.locals.get(name) != null;
}

/// IR float width behind a semantic float kind: `f16` shares the `f64`
/// representation, so both are 64 bits wide in the IR.
pub fn irFloatBits(_: *Lowerer, kind: types_mod.FloatKind) u16 {
    return switch (kind) {
        .f32 => 32,
        .f16, .f64 => 64,
    };
}

/// Lower `x?` (R28): load the operand's tag, branch to a propagate block on
/// the error variant and to an ok block otherwise. In an enum-returning
/// function the propagate block rebuilds and returns that enum; in a void
/// function it discards the error and returns unit. Both paths run the
/// cleanup they unwind. The ok block loads the success payload, which is
/// the value of the expression. The propagate path terminates, so no phi
/// is needed.
pub fn lowerPropagate(self: *Lowerer, node_idx: NodeIdx, inner: NodeIdx) !api.Value {
    const operand = try lowerExpr(self, inner);
    const operand_ty = self.exprType(inner);
    const sem = self.type_pool.get(operand_ty);
    // An applied enum has the layout of the declaration it was
    // instantiated from (R2a), so the shape comes from that declaration.
    const enum_node = switch (sem) {
        .enum_type => |n| n,
        .applied_enum => |a| a.decl,
        else => {
            self.codegenError(node_idx, "cannot propagate a non-enum value", .{});
            return self.ctx.buildIntConst(self.i64_ty, 0);
        },
    };
    const args: []const TypeIdx = switch (sem) {
        .enum_type => &.{},
        .applied_enum => |a| a.args,
        else => &.{},
    };
    const shape = self.checker.propagateShapeFor(enum_node, args) orelse {
        self.codegenError(node_idx, "cannot propagate this enum: no one-payload success variant and error variant", .{});
        return self.ctx.buildIntConst(self.i64_ty, 0);
    };

    const tag = try self.ctx.buildLoad(self.i64_ty, operand);
    const err_tag = try self.ctx.buildIntConst(self.i64_ty, @intCast(shape.error_index));
    const is_err = try self.ctx.buildIcmp(.icmp_eq, self.bool_ty, tag, err_tag);

    const propagate_b = try self.ctx.appendBlock();
    const ok_b = try self.ctx.appendBlock();
    _ = try self.ctx.buildCondBr(is_err, propagate_b, ok_b);

    self.setBlock(propagate_b);
    if (self.type_pool.get(self.current_ret_ty) == .void) {
        // A void function has no error value to return: propagation simply
        // leaves early after unwinding everything the early exit crosses.
        try emitDefersFrom(self, 0);
        try emitRegionResetsFrom(self, 0);
        _ = try self.ctx.buildRetVoid();
    } else {
        // The operand and the enclosing function share the enum declaration
        // (R27a), so the variant's index and payload layout match.
        const err_value = try self.ctx.buildAllocaBytes(self.ptr_ty, lower_mod.enumSizeFor(shape.error_field_count));
        _ = try self.ctx.buildStore(self.i64_ty, err_value, try self.ctx.buildIntConst(self.i64_ty, @intCast(shape.error_index)));
        if (shape.error_field_count == 1) {
            const src_addr = try self.ctx.buildPtrAdd(self.ptr_ty, operand, try self.ctx.buildIntConst(self.i64_ty, @intCast(lower_mod.enumPayloadOffset(0))));
            const payload = try self.ctx.buildLoad(self.i64_ty, src_addr);
            const dst_addr = try self.ctx.buildPtrAdd(self.ptr_ty, err_value, try self.ctx.buildIntConst(self.i64_ty, @intCast(lower_mod.enumPayloadOffset(0))));
            _ = try self.ctx.buildStore(self.i64_ty, dst_addr, payload);
        }
        try emitDefersFrom(self, 0);
        try emitRegionResetsFrom(self, 0);
        _ = try self.ctx.buildRet(err_value);
    }
    self.terminated();

    // Success path: the payload is the value of `x?`.
    self.setBlock(ok_b);
    const payload_addr = try self.ctx.buildPtrAdd(self.ptr_ty, operand, try self.ctx.buildIntConst(self.i64_ty, @intCast(lower_mod.enumPayloadOffset(0))));
    return self.ctx.buildLoad(self.i64_ty, payload_addr);
}

pub fn lowerChar(self: *Lowerer, ref: StringRef) !api.Value {
    const raw = ref.slice(self.source);
    const body = raw[1 .. raw.len - 1];
    const bytes = try lower_mod.string_mod.unescape(self.gpa, body);
    defer self.gpa.free(bytes);
    const value: i64 = if (bytes.len > 0) bytes[0] else 0;
    return self.ctx.buildIntConst(self.u8_ty, value);
}

pub fn lowerString(self: *Lowerer, ref: StringRef) !api.Value {
    const raw = ref.slice(self.source);
    const bytes = try lower_mod.string_mod.unescape(self.gpa, raw[1 .. raw.len - 1]);
    defer self.gpa.free(bytes);
    return self.buildStringLiteral(bytes);
}

pub fn lowerIdentifier(self: *Lowerer, node_idx: NodeIdx, id: StringRef) !api.Value {
    const name = self.nameSlice(id);
    if (self.params.get(name)) |param| return param.value;
    if (self.locals.get(name)) |binding| {
        // For aggregates larger than one slot (structs, strings, fn
        // values), the binding is a pointer to the data; return it
        // directly without loading. For scalars and unit enums (8 bytes),
        // load the value.
        if (self.isAggregateValue(self.checker.nodeType(node_idx))) return binding.value;
        return self.ctx.buildLoad(self.i64_ty, binding.value);
    }
    if (self.globalDecl(name)) |decl_idx| {
        const address = try self.globalAddress(decl_idx, node_idx);
        const ty = self.checker.nodeType(decl_idx);
        if (self.isAggregateValue(ty)) return address;
        return self.ctx.buildLoad(self.irTypeFor(ty), address);
    }
    self.codegenError(node_idx, "unknown identifier '{s}'", .{name});
    return self.ctx.buildIntConst(self.i64_ty, 0);
}

pub fn lowerBinary(self: *Lowerer, node_idx: NodeIdx, b: anytype) !api.Value {
    if (b.op == .assign or b.op == .add_assign or b.op == .sub_assign or
        b.op == .mul_assign or b.op == .div_assign)
    {
        return lowerAssign(self, node_idx, b);
    }
    // Short-circuit operators own their operand lowering. Lowering both
    // operands here would evaluate the right side eagerly (and twice), and
    // any bounds-check blocks in it would break the control-flow shape.
    if (b.op == .and_op) return lowerLogicalAnd(self, b);
    if (b.op == .or_op) return lowerLogicalOr(self, b);

    const lhs = try lowerExpr(self, b.left);
    const rhs = try lowerExpr(self, b.right);
    const left_ty = self.exprType(b.left);
    const sem = self.type_pool.get(left_ty);
    const is_float = sem == .float;
    const ir_ty = self.irTypeFor(left_ty);

    if (sem == .pointer and (b.op == .add or b.op == .sub)) {
        return lowerPointerArithmetic(self, b.op, sem.pointer.elem, lhs, rhs);
    }
    if (self.checker.isStringType(left_ty)) {
        return lowerStringBinary(self, node_idx, b.op, lhs, rhs);
    }

    return switch (b.op) {
        .add => if (is_float) self.ctx.buildFAdd(ir_ty, lhs, rhs) else self.ctx.buildAdd(ir_ty, lhs, rhs),
        .sub => if (is_float) self.ctx.buildFSub(ir_ty, lhs, rhs) else self.ctx.buildSub(ir_ty, lhs, rhs),
        .mul => if (is_float) self.ctx.buildFMul(ir_ty, lhs, rhs) else self.ctx.buildMul(ir_ty, lhs, rhs),
        .div => if (is_float) self.ctx.buildFDiv(ir_ty, lhs, rhs) else if (sem.int.signed) self.ctx.buildSDiv(ir_ty, lhs, rhs) else self.ctx.buildUDiv(ir_ty, lhs, rhs),
        .mod => if (is_float) blk: {
            self.codegenError(node_idx, "modulo on float operands", .{});
            break :blk try self.ctx.buildIntConst(self.i64_ty, 0);
        } else if (sem.int.signed) self.ctx.buildSRem(ir_ty, lhs, rhs) else self.ctx.buildURem(ir_ty, lhs, rhs),
        .bit_and => self.ctx.buildAnd(ir_ty, lhs, rhs),
        .bit_or => self.ctx.buildOr(ir_ty, lhs, rhs),
        .bit_xor => self.ctx.buildXor(ir_ty, lhs, rhs),
        .shift_left => self.ctx.buildShl(ir_ty, lhs, rhs),
        .shift_right => self.ctx.buildShr(ir_ty, lhs, rhs),
        .eq, .ne, .lt, .gt, .le, .ge => lowerCompare(self, sem, ir_ty, b.op, lhs, rhs),
        .and_op => lowerLogicalAnd(self, b),
        .or_op => lowerLogicalOr(self, b),
        .range => blk: {
            self.codegenError(node_idx, "range expression outside of a for loop", .{});
            break :blk try self.ctx.buildIntConst(self.i64_ty, 0);
        },
        .assign, .add_assign, .sub_assign, .mul_assign, .div_assign => unreachable,
    };
}

/// Byte-slice concatenation produces a runtime-owned descriptor and data
/// allocation. Ordering and equality compare contents lexicographically,
/// never the addresses of the two descriptors.
pub fn lowerStringBinary(self: *Lowerer, node_idx: NodeIdx, op: BinaryOp, lhs: api.Value, rhs: api.Value) !api.Value {
    if (op == .add) {
        return self.ctx.buildExternCall("wfr_std_string_concat", self.ptr_ty, &.{ lhs, rhs });
    }
    const condition: api.Opcode = switch (op) {
        .eq => .icmp_eq,
        .ne => .icmp_ne,
        .lt => .icmp_slt,
        .gt => .icmp_sgt,
        .le => .icmp_sle,
        .ge => .icmp_sge,
        else => {
            self.codegenError(node_idx, "operator is not defined for String operands", .{});
            return self.ctx.buildIntConst(self.i64_ty, 0);
        },
    };
    const order = try self.ctx.buildExternCall("wfr_std_string_compare", self.i32_ty, &.{ lhs, rhs });
    const zero = try self.ctx.buildIntConst(self.i32_ty, 0);
    return self.ctx.buildIcmp(condition, self.bool_ty, order, zero);
}

/// Pointer offsets are measured in elements, while Tungsten `ptr_add`
/// consumes a byte offset. Use the same storage stride as checked indexing.
pub fn lowerPointerArithmetic(self: *Lowerer, op: BinaryOp, elem_ty: TypeIdx, ptr: api.Value, index: api.Value) !api.Value {
    const stride = try self.ctx.buildIntConst(self.i64_ty, @intCast(self.aggregateByteSize(elem_ty)));
    const scaled = try self.ctx.buildMul(self.i64_ty, index, stride);
    const offset = if (op == .sub)
        try self.ctx.buildSub(self.i64_ty, try self.ctx.buildIntConst(self.i64_ty, 0), scaled)
    else
        scaled;
    return self.ctx.buildPtrAdd(self.ptr_ty, ptr, offset);
}

pub fn lowerCompare(self: *Lowerer, sem: types_mod.SemType, ir_ty: api.TypeIdx, op: BinaryOp, lhs: api.Value, rhs: api.Value) !api.Value {
    if (sem == .float) {
        const cond: api.Opcode = switch (op) {
            .eq => .fcmp_oeq,
            .ne => .fcmp_one,
            .lt => .fcmp_olt,
            .le => .fcmp_ole,
            .gt => .fcmp_ogt,
            .ge => .fcmp_oge,
            else => unreachable,
        };
        return self.ctx.buildFCmp(cond, ir_ty, lhs, rhs);
    }
    const signed = sem == .int and sem.int.signed;
    const cond: api.Opcode = switch (op) {
        .eq => .icmp_eq,
        .ne => .icmp_ne,
        .lt => if (signed) .icmp_slt else .icmp_ult,
        .le => if (signed) .icmp_sle else .icmp_ule,
        .gt => if (signed) .icmp_sgt else .icmp_ugt,
        .ge => if (signed) .icmp_sge else .icmp_uge,
        else => unreachable,
    };
    return self.ctx.buildIcmp(cond, self.bool_ty, lhs, rhs);
}

pub fn lowerLogicalAnd(self: *Lowerer, b: anytype) !api.Value {
    const lhs = try lowerExpr(self, b.left);
    const rhs_block = try self.ctx.appendBlock();
    const false_block = try self.ctx.appendBlock();
    const merge = try self.ctx.appendBlock();
    _ = try self.ctx.buildCondBr(lhs, rhs_block, false_block);

    self.setBlock(rhs_block);
    const rhs = try lowerExpr(self, b.right);
    const has_rhs = !self.block_terminated;
    const rhs_pred = self.current_block;
    if (has_rhs) _ = try self.ctx.buildBr(merge);

    self.setBlock(false_block);
    const zero = try self.ctx.buildIntConst(self.bool_ty, 0);
    _ = try self.ctx.buildBr(merge);

    self.setBlock(merge);
    var incoming = std.ArrayList(api.PhiIncoming).empty;
    defer incoming.deinit(self.gpa);
    if (has_rhs) try incoming.append(self.gpa, .{ .value = rhs, .block = rhs_pred });
    try incoming.append(self.gpa, .{ .value = zero, .block = false_block });
    return self.ctx.buildPhi(self.bool_ty, incoming.items);
}

pub fn lowerLogicalOr(self: *Lowerer, b: anytype) !api.Value {
    const lhs = try lowerExpr(self, b.left);
    const true_block = try self.ctx.appendBlock();
    const rhs_block = try self.ctx.appendBlock();
    const merge = try self.ctx.appendBlock();
    _ = try self.ctx.buildCondBr(lhs, true_block, rhs_block);

    self.setBlock(true_block);
    const one = try self.ctx.buildIntConst(self.bool_ty, 1);
    _ = try self.ctx.buildBr(merge);

    self.setBlock(rhs_block);
    const rhs = try lowerExpr(self, b.right);
    const has_rhs = !self.block_terminated;
    const rhs_pred = self.current_block;
    if (has_rhs) _ = try self.ctx.buildBr(merge);

    self.setBlock(merge);
    var incoming = std.ArrayList(api.PhiIncoming).empty;
    defer incoming.deinit(self.gpa);
    try incoming.append(self.gpa, .{ .value = one, .block = true_block });
    if (has_rhs) try incoming.append(self.gpa, .{ .value = rhs, .block = rhs_pred });
    return self.ctx.buildPhi(self.bool_ty, incoming.items);
}

/// Packed array/slice elements and dereferenced byte pointers need a
/// narrow memory access. Ordinary locals still use full-slot stores so
/// signed narrow locals retain their canonical extended representation.
pub fn isPackedLvalue(self: *Lowerer, node_idx: NodeIdx, ty: TypeIdx) bool {
    if (self.aggregateByteSize(ty) >= 8) return false;
    return switch (self.constantSyntaxNode(node_idx).*) {
        .index_access, .deref => true,
        else => false,
    };
}

pub fn lowerAssign(self: *Lowerer, node_idx: NodeIdx, b: anytype) !api.Value {
    const addr = try self.lowerLvalue(b.left) orelse {
        self.codegenError(node_idx, "invalid assignment target", .{});
        return self.ctx.buildIntConst(self.i64_ty, 0);
    };
    const rhs = try lowerExpr(self, b.right);

    if (b.op == .assign) {
        const left_ty = self.checker.nodeType(b.left);
        if (self.isAggregateValue(left_ty)) {
            try self.copyAggregate(addr, rhs, left_ty);
        } else {
            const store_ty = if (isPackedLvalue(self, b.left, left_ty)) self.irTypeFor(left_ty) else self.i64_ty;
            _ = try self.ctx.buildStore(store_ty, addr, rhs);
        }
        return rhs;
    }

    const left_ty = self.checker.nodeType(b.left);
    const access_ty = if (isPackedLvalue(self, b.left, left_ty)) self.irTypeFor(left_ty) else self.i64_ty;
    const cur = try self.ctx.buildLoad(access_ty, addr);
    const sem = self.type_pool.get(left_ty);
    const ir_ty = self.irTypeForSem(sem);
    const is_float = sem == .float;
    const result = switch (b.op) {
        .add_assign => if (is_float) try self.ctx.buildFAdd(ir_ty, cur, rhs) else try self.ctx.buildAdd(ir_ty, cur, rhs),
        .sub_assign => if (is_float) try self.ctx.buildFSub(ir_ty, cur, rhs) else try self.ctx.buildSub(ir_ty, cur, rhs),
        .mul_assign => if (is_float) try self.ctx.buildFMul(ir_ty, cur, rhs) else try self.ctx.buildMul(ir_ty, cur, rhs),
        .div_assign => if (is_float) try self.ctx.buildFDiv(ir_ty, cur, rhs) else if (sem.int.signed) try self.ctx.buildSDiv(ir_ty, cur, rhs) else try self.ctx.buildUDiv(ir_ty, cur, rhs),
        else => unreachable,
    };
    _ = try self.ctx.buildStore(access_ty, addr, result);
    return result;
}

/// Load through a reference. Aggregate pointees already use their block
/// address as the value representation; scalar pointees are loaded from it.
pub fn lowerDeref(self: *Lowerer, node_idx: NodeIdx, operand_idx: NodeIdx) !api.Value {
    const addr = try lowerExpr(self, operand_idx);
    const reference_sem = self.type_pool.get(self.exprType(operand_idx));
    if (reference_sem != .pointer) {
        self.codegenError(node_idx, "cannot dereference a non-reference value", .{});
        return self.ctx.buildIntConst(self.i64_ty, 0);
    }
    const pointee = reference_sem.pointer.elem;
    if (self.isAggregateValue(pointee)) return addr;
    return self.ctx.buildLoad(self.irTypeFor(pointee), addr);
}

pub fn lowerUnary(self: *Lowerer, node_idx: NodeIdx, u: anytype) !api.Value {
    if (u.op == .ref or u.op == .mut_ref) return lowerRef(self, node_idx, u.operand);

    const operand = try lowerExpr(self, u.operand);
    const sem = self.type_pool.get(self.checker.nodeType(u.operand));
    const is_float = sem == .float;
    const ir_ty = self.irTypeFor(self.checker.nodeType(u.operand));

    return switch (u.op) {
        .neg => if (is_float)
            self.ctx.buildFSub(ir_ty, try self.ctx.buildFloatConst(ir_ty, 0.0), operand)
        else
            self.ctx.buildSub(ir_ty, try self.ctx.buildIntConst(ir_ty, 0), operand),
        .not => self.ctx.buildXor(self.bool_ty, operand, try self.ctx.buildIntConst(self.bool_ty, 1)),
        .bit_not => self.ctx.buildXor(ir_ty, operand, try self.ctx.buildIntConst(ir_ty, -1)),
        .ref, .mut_ref => unreachable,
    };
}

/// Address-of uses the operand's storage, never the temporary produced by
/// reading it. Scalar parameters are SSA values, so their first address-of
/// spills them to one cached slot; subsequent references alias that slot.
pub fn lowerRef(self: *Lowerer, node_idx: NodeIdx, operand_idx: NodeIdx) !api.Value {
    const node = self.arena.get(operand_idx);
    if (node.* == .identifier) {
        const name = self.nameSlice(node.identifier);
        if (self.params.getPtr(name)) |param| {
            if (self.isAggregateValue(param.ty)) return param.value;
            if (param.address) |address| return address;
            const slot = try self.ctx.buildAllocaBytes(self.ptr_ty, 8);
            _ = try self.ctx.buildStore(self.i64_ty, slot, param.value);
            param.address = slot;
            return slot;
        }
    }

    if (try self.lowerLvalue(operand_idx)) |address| return address;
    self.codegenError(node_idx, "cannot take the address of an rvalue", .{});
    return self.ctx.buildIntConst(self.i64_ty, 0);
}

/// Emit the fallthrough return for a body that did not terminate: a void
/// function returns nothing, a large aggregate zeroes its caller-provided
/// slot, and anything else returns a zero value.
pub fn defaultRet(self: *Lowerer, ret_ty: TypeIdx) !void {
    if (self.block_terminated) return;
    if (self.sret_slot) |sret| {
        // Large aggregate return: zero the caller's slot and return its
        // pointer in rax (R55).
        try self.zeroAggregate(sret, ret_ty);
        _ = try self.ctx.buildRet(sret);
    } else if (self.type_pool.get(ret_ty) == .void) {
        _ = try self.ctx.buildRetVoid();
    } else if (self.isAggregateValue(ret_ty)) {
        const zero = try self.allocVarSlot(ret_ty);
        try self.zeroAggregate(zero, ret_ty);
        _ = try self.ctx.buildRet(zero);
    } else {
        _ = try self.ctx.buildRet(try self.ctx.buildIntConst(self.i64_ty, 0));
    }
}

/// Return a non-void value through the current function's ABI.
pub fn returnValue(self: *Lowerer, value: api.Value, ret_ty: TypeIdx) !void {
    // Copy a large result into caller-owned storage before releasing any
    // arena that owns the source value.
    if (self.sret_slot) |sret| try self.copyAggregate(sret, value, ret_ty);
    try emitRegionResetsFrom(self, 0);
    _ = try self.ctx.buildRet(self.sret_slot orelse value);
}

pub fn lowerReturn(self: *Lowerer, r: anytype) !void {
    // Deferred expressions run before the function leaves, innermost first.
    try flushDefersFrom(self, 0);
    if (r.value) |val_idx| {
        const val = try lowerExpr(self, val_idx);
        try returnValue(self, val, self.sret_ty orelse self.exprType(val_idx));
    } else {
        try emitRegionResetsFrom(self, 0);
        _ = try self.ctx.buildRetVoid();
    }
    self.terminated();
}

/// Terminate a match's no-arm path through the runtime panic contract. The
/// trap is only a backend safeguard for the extern declaration's void type:
/// `wfr_std_panic` writes the message and exits before it can execute.
pub fn emitMatchPanic(self: *Lowerer, node_idx: NodeIdx) !void {
    const loc = diag.locationFromNode(self.arena, self.source, node_idx) orelse diag.Location{ .line = 0, .column = 0 };
    const path = if (loc.source_file) |file| file.path else "<unknown>";
    const message = try std.fmt.allocPrint(self.gpa, "non-exhaustive match at {s}:{d}:{d}", .{ path, loc.line, loc.column });
    defer self.gpa.free(message);
    const msg = try self.buildStringLiteral(message);
    _ = try self.ctx.buildExternCall("wfr_std_panic", self.void_ty, &.{msg});
    _ = try self.ctx.buildTrap();
    self.terminated();
}

/// Materialize an evaluated value with its semantic result type. Aggregate
/// constants use the same address-shaped representation as literals.
pub fn lowerComptimeValue(self: *Lowerer, node_idx: NodeIdx, cv: ComptimeValue) !api.Value {
    return lowerComptimeValueAs(self, node_idx, cv, self.exprType(node_idx));
}

pub fn lowerComptimeValueAs(self: *Lowerer, node_idx: NodeIdx, cv: ComptimeValue, ty: TypeIdx) !api.Value {
    switch (cv) {
        .none => return self.ctx.buildIntConst(self.i64_ty, 0),
        .bool => |v| return self.ctx.buildIntConst(self.bool_ty, if (v) 1 else 0),
        .int => |v| return self.ctx.buildIntConst(self.irTypeFor(ty), v),
        .float => |v| return self.ctx.buildFloatConst(self.irTypeFor(ty), v),
        .string => |s| return self.buildStringLiteral(s),
        .type_value => return self.ctx.buildIntConst(self.i64_ty, 0),
        .array => |elements| {
            const sem = self.type_pool.get(ty);
            if (sem != .array or elements.len != sem.array.size.?) {
                self.codegenError(node_idx, "comptime array result does not match its type", .{});
                return self.ctx.buildIntConst(self.i64_ty, 0);
            }
            const base = try self.allocVarSlot(ty);
            const elem_ty = sem.array.elem;
            const elem_size = self.aggregateByteSize(elem_ty);
            for (elements, 0..) |element, i| {
                const value = try lowerComptimeValueAs(self, node_idx, element, elem_ty);
                const offset = try self.ctx.buildIntConst(self.i64_ty, @intCast(elem_size * @as(u64, @intCast(i))));
                const addr = try self.ctx.buildPtrAdd(self.ptr_ty, base, offset);
                if (self.isAggregateValue(elem_ty)) {
                    try self.copyAggregate(addr, value, elem_ty);
                } else {
                    _ = try self.ctx.buildStore(if (elem_size < 8) self.irTypeFor(elem_ty) else self.i64_ty, addr, value);
                }
            }
            return base;
        },
        .struct_value => |value_struct| {
            const sem = self.type_pool.get(ty);
            const decl_idx: NodeIdx = switch (sem) {
                .struct_type => |decl| decl,
                .applied_struct => |applied| applied.decl,
                else => {
                    self.codegenError(node_idx, "comptime struct result does not match its type", .{});
                    return self.ctx.buildIntConst(self.i64_ty, 0);
                },
            };
            if (decl_idx != value_struct.decl) {
                self.codegenError(node_idx, "comptime struct result does not match its declaration", .{});
                return self.ctx.buildIntConst(self.i64_ty, 0);
            }
            const base = try self.allocVarSlot(ty);
            const fields = self.arena.get(decl_idx).struct_decl.fields.indices;
            for (fields, 0..) |field_idx, i| {
                const field_name = self.nameSlice(self.arena.get(field_idx).field.name);
                const field_ty = self.checker.fieldTypeOf(ty, field_name) orelse continue;
                const value = try lowerComptimeValueAs(self, node_idx, value_struct.values[i], field_ty);
                const offset = try self.ctx.buildIntConst(self.i64_ty, @intCast(i * 8));
                const addr = try self.ctx.buildPtrAdd(self.ptr_ty, base, offset);
                _ = try self.ctx.buildStore(self.i64_ty, addr, value);
            }
            return base;
        },
    }
}

/// Semantic type of a local/param binding by name, if any.
/// Lower a comptime builtin call: `@assert` is a compile-time check with
/// no runtime code, `@field` does a field access, `@hasField`/`@sizeOf`/
/// `@alignOf`/`@typeOf` become their comptime values (R23a).
pub fn lowerComptimeCall(self: *Lowerer, node_idx: NodeIdx, cc: anytype) !api.Value {
    const name = self.nameSlice(cc.name);
    const cv = self.checker.comptimeValue(node_idx);
    if (cv != .none) return try lowerComptimeValue(self, node_idx, cv);
    if (std.mem.eql(u8, name, "assert")) return self.ctx.buildIntConst(self.i64_ty, 0);
    if (std.mem.eql(u8, name, "field")) {
        if (cc.args.indices.len == 2) {
            const field_lit = self.arena.get(cc.args.indices[1]);
            if (field_lit.* == .string_literal) {
                const bare = field_lit.string_literal.slice(self.source);
                const s = if (bare.len >= 2 and bare[0] == '"' and bare[bare.len - 1] == '"') bare[1 .. bare.len - 1] else bare;
                const obj_ty = self.checker.nodeType(cc.args.indices[0]);
                const sem = self.type_pool.get(obj_ty);
                const decl_node: ?NodeIdx = switch (sem) {
                    .struct_type => |n| n,
                    .applied_struct => |a| a.decl,
                    .pointer => |ptr| switch (self.type_pool.get(ptr.elem)) {
                        .struct_type => |n| n,
                        .applied_struct => |a| a.decl,
                        else => null,
                    },
                    else => null,
                };
                if (decl_node) |dn| {
                    if (lower_mod.structFieldOffset(self.arena, self.source, dn, s)) |off| {
                        const obj = try lowerExpr(self, cc.args.indices[0]);
                        const off_val = try self.ctx.buildIntConst(self.i64_ty, @intCast(off));
                        const addr = try self.ctx.buildPtrAdd(self.ptr_ty, obj, off_val);
                        return self.ctx.buildLoad(self.i64_ty, addr);
                    }
                }
            }
        }
        return self.ctx.buildIntConst(self.i64_ty, 0);
    }
    return self.ctx.buildIntConst(self.i64_ty, 0);
}

/// The success variant of `ret_ty` when `body` is a tail `x?` propagating
/// that very enum, else null. The checker pairs a tail propagate
/// expression with the closure's return type at type time (R27a), so the
/// success payload is re-wrapped into this variant to form the implicit
/// return of an expression-bodied closure.
pub fn tailPropagateVariant(self: *Lowerer, body: NodeIdx, ret_ty: TypeIdx) ?ast.EnumVariantInfo {
    const node = self.arena.get(body);
    if (node.* != .try_propagate) return null;
    const sem = self.type_pool.get(ret_ty);
    const enum_node = switch (sem) {
        .enum_type => |n| n,
        .applied_enum => |a| a.decl,
        else => return null,
    };
    const shape = self.checker.propagateShape(enum_node) orelse return null;
    const variants = self.arena.get(enum_node).enum_decl.variants.indices;
    return .{
        .enum_decl = enum_node,
        .variant_node = variants[shape.success_index],
        .index = shape.success_index,
    };
}
