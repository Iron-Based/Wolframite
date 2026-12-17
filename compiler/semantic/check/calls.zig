//! Call checking over the shared type-checker context.
//!
//! Direct, indirect, ordinary, and piped calls all use this argument path so
//! arity, expected-type propagation, and mismatch diagnostics stay identical.

const ast = @import("../../parser/ast.zig");
const prelude = @import("../../prelude.zig");
const scope_mod = @import("../scope.zig");
const types_mod = @import("../types.zig");

const NodeIdx = ast.NodeIdx;
const NodeList = ast.NodeList;
const TypeIdx = types_mod.TypeIdx;

/// Type a call to a declared `fn` by name (R14a, no env at the call site).
pub fn checkDirectCall(self: anytype, node_idx: NodeIdx, sym: scope_mod.Symbol, args: NodeList) TypeIdx {
    const sig = self.fnSignatureType(sym.decl_node);
    const f = self.type_pool.get(sig).function;
    checkArgList(self, node_idx, f.param_types, args, null, null);
    return f.return_type;
}

/// Type a call through a fn value. The visible signature drives arity and
/// argument typing; the capture environment is not a source-level argument.
pub fn checkFnValueCall(self: anytype, expr_idx: NodeIdx, c: anytype) TypeIdx {
    const callee_ty = self.inferExprType(c.func);
    const sem = self.type_pool.get(callee_ty);
    if (sem == .function) {
        checkArgList(self, expr_idx, sem.function.param_types, c.args, null, null);
        return sem.function.return_type;
    }
    if (sem == .applied_fn) {
        const sig = self.type_pool.get(sem.applied_fn.sig).function;
        checkArgList(self, expr_idx, sig.param_types, c.args, null, null);
        return sig.return_type;
    }
    for (c.args.indices) |arg| _ = self.inferExprType(arg);
    self.errorAt(expr_idx, "cannot call a value of type '{s}'", .{self.typeName(callee_ty)});
    return self.void_ty;
}

/// Check an argument list against a parameter-type list, optionally with a
/// piped value replacing a `_` hole or prepended as argument zero.
pub fn checkArgList(
    self: anytype,
    node_idx: NodeIdx,
    param_types: []const TypeIdx,
    args: NodeList,
    piped: ?NodeIdx,
    hole: ?usize,
) void {
    const effective_count = args.indices.len + (if (piped != null and hole == null) @as(usize, 1) else 0);
    if (param_types.len != effective_count) {
        self.errorAt(node_idx, "call has {d} arguments but the function takes {d}", .{
            effective_count, param_types.len,
        });
    }

    var effective: std.ArrayList(NodeIdx) = .empty;
    defer effective.deinit(self.allocator);
    if (piped != null and hole == null) {
        effective.append(self.allocator, piped.?) catch @panic("OOM");
    }
    for (args.indices, 0..) |arg, ai| {
        if (hole != null and ai == hole.?) {
            effective.append(self.allocator, piped.?) catch @panic("OOM");
            continue;
        }
        effective.append(self.allocator, arg) catch @panic("OOM");
    }
    for (effective.items, 0..) |arg, pi| {
        checkOneArg(self, node_idx, param_types, pi, arg);
    }
    self.checkCallBorrowConflicts(effective.items);
}

/// Check one argument against its parameter, threading the expected type into
/// closure and numeric-literal inference.
pub fn checkOneArg(self: anytype, node_idx: NodeIdx, param_types: []const TypeIdx, pi: usize, arg: NodeIdx) void {
    if (self.isHole(arg)) {
        self.errorAt(node_idx, "'_' hole outside a pipeline", .{});
        return;
    }
    if (pi >= param_types.len) {
        _ = self.inferExprType(arg);
        return;
    }
    const et = param_types[pi];
    if (et != self.void_ty) {
        const got = self.inferExprTypeExpected(arg, et);
        if (!self.typesEqual(et, got)) {
            self.errorAt(node_idx, "argument {d} expects '{s}' but got '{s}'", .{
                pi + 1, self.typeName(et), self.typeName(got),
            });
        }
    } else {
        _ = self.inferExprType(arg);
    }
}

pub fn typeForParam(self: anytype, param: prelude.ParamType) TypeIdx {
    return switch (param) {
        .string => self.string_ty,
        .bool => self.bool_ty,
        .i64 => self.i64_ty,
        .u64 => self.u64_ty,
        .i32 => self.i32_ty,
        .f64 => self.f64_ty,
        .void => self.void_ty,
    };
}

const std = @import("std");
