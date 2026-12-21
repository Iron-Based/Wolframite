//! Lowering family: calls. Split out of lower.zig; bodies are unchanged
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

pub fn moduleFieldSymbol(self: *Lowerer, func: NodeIdx) ?scope_mod.Symbol {
    const fa = self.arena.get(func).field_access;
    const object = self.arena.get(fa.object);
    if (object.* != .identifier) return null;
    const module_name = self.nameSlice(object.identifier);
    if (self.locals.contains(module_name) or self.params.contains(module_name)) return null;
    const module_sym = self.checker.scopes.scopes.items[0].symbols.get(module_name) orelse return null;
    if (module_sym.kind != .module) return null;
    const shared_scopes = self.checker.module_scopes orelse return null;
    const target_scope = module_sym.module_scope orelse return null;
    return shared_scopes.scopes.items[target_scope].symbols.get(self.nameSlice(fa.field));
}

pub fn lowerModuleFieldCall(
    self: *Lowerer,
    node_idx: NodeIdx,
    sym: scope_mod.Symbol,
    args: []const NodeIdx,
    piped: ?NodeIdx,
    hole: ?usize,
) !api.Value {
    const f = self.arena.get(sym.decl_node).fn_decl;
    const name = self.nameSlice(f.name);
    var vals = try lowerArgs(self, args, piped, hole);
    defer vals.deinit(self.gpa);
    const ret_ty = self.exprType(node_idx);
    if (f.is_extern) return self.ctx.buildExternCall(name, self.irTypeFor(ret_ty), vals.items);
    const fidx = self.registry.fn_by_node.get(sym.decl_node) orelse {
        self.codegenError(node_idx, "function '{s}' has no lowering", .{name});
        return self.ctx.buildIntConst(self.i64_ty, 0);
    };
    const env: ?api.Value = if (self.isEntryMainDecl(sym.decl_node))
        null
    else
        try self.ctx.buildIntConst(self.i64_ty, 0);
    return self.buildInternalCall(fidx, ret_ty, env, vals.items);
}

pub fn lowerCall(self: *Lowerer, node_idx: NodeIdx, c: anytype) !api.Value {
    // A composition chain: the result of a prelude composition call is
    // applied (`compose(f, g)(x)`, `curry(f)(a)(b)`, `uncurry(h)(a, b)`).
    // The chain is flattened so a statically known operand lowers to a
    // direct call (R31b).
    var applied_buf: [8]NodeIdx = undefined;
    if (self.matchCompositionChain(node_idx, &applied_buf)) |chain| {
        return self.lowerCompositionChain(chain);
    }
    return lowerCallPiped(self, node_idx, c.func, c.args.indices, null, null);
}

/// Lower a call, optionally with a piped value (R30): `piped` replaces the
/// `_` hole at `hole`, or is prepended as argument 0 when there is no hole.
pub fn lowerCallPiped(
    self: *Lowerer,
    node_idx: NodeIdx,
    func: NodeIdx,
    args: []const NodeIdx,
    piped: ?NodeIdx,
    hole: ?usize,
) !api.Value {
    const callee = self.arena.get(func);
    switch (callee.*) {
        .identifier => |id| {
            const name = self.nameSlice(id);
            if (ast.findEnumVariant(self.arena, self.source, self.checker.module_node, name)) |vi| {
                var vals = try lowerArgs(self, args, piped, hole);
                defer vals.deinit(self.gpa);
                return lowerVariantInitValues(self, vi, vals.items);
            }
            // A local or parameter shadows any module-level name; it holds
            // a fn value, so the call goes through the record. A local
            // that holds a materialized composition is known statically,
            // so its application lowers to the expansion's own call
            // (R31b).
            if (self.locals.get(name)) |binding| {
                if (binding.materialized) |desc| {
                    return self.lowerMaterializedCall(node_idx, desc, args, piped, hole);
                }
                return lowerCallIndirect(self, node_idx, func, args, piped, hole);
            }
            if (self.params.get(name) != null) {
                return lowerCallIndirect(self, node_idx, func, args, piped, hole);
            }
            const sym = self.checker.scopes.scopes.items[0].symbols.get(name) orelse {
                self.codegenError(node_idx, "unknown function '{s}'", .{name});
                return self.ctx.buildIntConst(self.i64_ty, 0);
            };
            if (sym.kind == .prelude_fn) {
                return lowerPreludeCall(self, node_idx, sym, args, piped, hole);
            }
            if (sym.kind != .function) {
                self.codegenError(node_idx, "'{s}' is not a function", .{name});
                return self.ctx.buildIntConst(self.i64_ty, 0);
            }
            if (self.arena.get(sym.decl_node).fn_decl.is_extern) {
                var vals = try lowerArgs(self, args, piped, hole);
                defer vals.deinit(self.gpa);
                const ret_ty = self.checker.nodeType(sym.decl_node);
                return self.ctx.buildExternCall(name, self.irTypeFor(ret_ty), vals.items);
            }
            // A generic fn is a template: the call names an *instance*,
            // which the checker resolved while type-checking the call
            // site (R21).
            if (self.checker.instanceForCallee(func)) |inst| {
                return lowerInstanceCall(self, node_idx, inst, args, piped, hole);
            }
            const fidx = self.registry.fn_by_node.get(sym.decl_node) orelse {
                self.codegenError(node_idx, "function '{s}' has no lowering", .{name});
                return self.ctx.buildIntConst(self.i64_ty, 0);
            };
            const ret_ty = self.checker.nodeType(sym.decl_node);
            var vals = try lowerArgs(self, args, piped, hole);
            defer vals.deinit(self.gpa);
            // R14a: direct named calls pass a null env; `main` is exempt.
            const env: ?api.Value = if (self.isEntryMainDecl(sym.decl_node))
                null
            else
                try self.ctx.buildIntConst(self.i64_ty, 0);
            return self.buildInternalCall(fidx, ret_ty, env, vals.items);
        },
        .field_access => {
            if (self.checker.instanceForCallee(func)) |inst| {
                return lowerInstanceCall(self, node_idx, inst, args, piped, hole);
            }
            if (moduleFieldSymbol(self, func)) |sym| {
                if (sym.kind != .function) {
                    self.codegenError(node_idx, "module member is not a function", .{});
                    return self.ctx.buildIntConst(self.i64_ty, 0);
                }
                return lowerModuleFieldCall(self, node_idx, sym, args, piped, hole);
            }
            // A struct field of fn type is an ordinary fn value; anything
            // else that reached here as a callee is a non-callable field.
            const sem = self.type_pool.get(self.exprType(func));
            if (sem == .function) return lowerCallIndirect(self, node_idx, func, args, piped, hole);
            const fa = self.arena.get(func).field_access;
            self.codegenError(node_idx, "'{s}' is not callable; call a free function or use a fn value", .{
                self.nameSlice(fa.field),
            });
            return self.ctx.buildIntConst(self.i64_ty, 0);
        },
        .index_access, .generic_app => {
            // A type application in callee position (`first[i32](...)`)
            // names a generic fn: the call goes to the instance the
            // checker resolved for those type arguments (R21).
            if (self.checker.instanceForCallee(func)) |inst| {
                return lowerInstanceCall(self, node_idx, inst, args, piped, hole);
            }
            return lowerCallIndirect(self, node_idx, func, args, piped, hole);
        },
        else => return lowerCallIndirect(self, node_idx, func, args, piped, hole),
    }
}

/// Lower a call to a monomorphized instance: a direct call to the
/// instance's function, with a null env in the hidden argument slot
/// (R14a — an instance never captures anything).
pub fn lowerInstanceCall(
    self: *Lowerer,
    node_idx: NodeIdx,
    inst: *lower_mod.GenericInstance,
    args: []const NodeIdx,
    piped: ?NodeIdx,
    hole: ?usize,
) !api.Value {
    const fidx = self.registry.fn_by_node.get(inst.clone) orelse {
        self.codegenError(node_idx, "instance '{s}' has no lowering", .{inst.mangled});
        return self.ctx.buildIntConst(self.i64_ty, 0);
    };
    var vals = try lowerArgs(self, args, piped, hole);
    defer vals.deinit(self.gpa);
    const null_env = try self.ctx.buildIntConst(self.i64_ty, 0);
    return self.buildInternalCall(fidx, inst.return_type, null_env, vals.items);
}

/// Lower a call through a fn value: the callee expression is a `{ fn_ptr,
/// env_ptr }` record and the call goes through `call_ptr`, which marshals
/// the record's env as the callee's hidden argument 0 (R14b/R16c). This
/// covers a local holding a closure, a curried `f(x)(y)`, a fn value in a
/// struct field, and a pipeline into a bare fn value.
pub fn lowerCallIndirect(
    self: *Lowerer,
    node_idx: NodeIdx,
    func: NodeIdx,
    args: []const NodeIdx,
    piped: ?NodeIdx,
    hole: ?usize,
) !api.Value {
    const callee_ty = self.exprType(func);
    const sem = self.type_pool.get(callee_ty);
    if (sem != .function) {
        self.codegenError(node_idx, "callee is not a function value", .{});
        return self.ctx.buildIntConst(self.i64_ty, 0);
    }
    const callee = try self.lowerExpr(func);
    var vals = try lowerArgs(self, args, piped, hole);
    defer vals.deinit(self.gpa);
    return self.buildIndirectCall(callee, sem.function.return_type, sem.function.param_types, vals.items);
}

/// Lower a bare function name in value position (the resolver rewrote it
/// to `fn_ref`): pair the function's address with a null env into a fn
/// value (R3a — non-capturing callees ignore the env slot, R14).
pub fn lowerFnRef(self: *Lowerer, node_idx: NodeIdx, id: StringRef) !api.Value {
    const name = self.nameSlice(id);
    const sym = self.checker.scopes.scopes.items[0].symbols.get(name) orelse {
        self.codegenError(node_idx, "unknown function '{s}'", .{name});
        return self.ctx.buildIntConst(self.i64_ty, 0);
    };
    if (sym.kind != .function) {
        self.codegenError(node_idx, "'{s}' is not a function", .{name});
        return self.ctx.buildIntConst(self.i64_ty, 0);
    }
    const fidx = self.registry.fn_by_node.get(sym.decl_node) orelse {
        self.codegenError(node_idx, "function '{s}' has no lowering", .{name});
        return self.ctx.buildIntConst(self.i64_ty, 0);
    };
    const fv_ty = try self.fnValueTypeForDecl(sym.decl_node);
    const fn_addr = try self.ctx.buildFuncAddr(self.i64_ty, fidx);
    const null_env = try self.ctx.buildIntConst(self.i64_ty, 0);
    if (self.checker.isRegionEscapingFnValue(node_idx)) return self.buildOuterFnValue(fv_ty, fn_addr, null_env);
    return self.ctx.buildFnValue(fv_ty, fn_addr, null_env);
}

/// Lower an enum variant constructor (`Some(x)`): stack block with the
/// variant index in slot 0 and payloads after it.
pub fn lowerVariantInit(self: *Lowerer, vi: ast.EnumVariantInfo, c: anytype) !api.Value {
    var vals = try lowerArgs(self, c.args.indices, null, null);
    defer vals.deinit(self.gpa);
    return lowerVariantInitValues(self, vi, vals.items);
}

/// Lower an enum variant constructor from already-lowered payload values.
pub fn lowerVariantInitValues(self: *Lowerer, vi: ast.EnumVariantInfo, values: []const api.Value) !api.Value {
    const variant = self.arena.get(vi.variant_node);
    const payload_count = variant.enum_variant.fields.indices.len;
    const block = try self.ctx.buildAllocaBytes(self.ptr_ty, lower_mod.enumSizeFor(payload_count));
    _ = try self.ctx.buildStore(self.i64_ty, block, try self.ctx.buildIntConst(self.i64_ty, @intCast(vi.index)));
    for (values, 0..) |val, i| {
        const addr = try self.ctx.buildPtrAdd(self.ptr_ty, block, try self.ctx.buildIntConst(self.i64_ty, @intCast(lower_mod.enumPayloadOffset(i))));
        _ = try self.ctx.buildStore(self.i64_ty, addr, val);
    }
    return block;
}

/// Lower an argument list, threading a piped value through it (R30):
/// `piped` replaces the `_` hole at index `hole`, or is prepended as
/// argument 0 when there is no hole.
pub fn lowerArgs(
    self: *Lowerer,
    args: []const NodeIdx,
    piped: ?NodeIdx,
    hole: ?usize,
) !std.ArrayList(api.Value) {
    var vals = std.ArrayList(api.Value).empty;
    errdefer vals.deinit(self.gpa);
    if (piped) |p| {
        if (hole) |h| {
            for (args, 0..) |arg_idx, i| {
                try vals.append(self.gpa, if (i == h) try self.lowerExpr(p) else try self.lowerExpr(arg_idx));
            }
        } else {
            try vals.append(self.gpa, try self.lowerExpr(p));
            for (args) |arg_idx| {
                try vals.append(self.gpa, try self.lowerExpr(arg_idx));
            }
        }
    } else {
        for (args) |arg_idx| {
            try vals.append(self.gpa, try self.lowerExpr(arg_idx));
        }
    }
    return vals;
}

/// Lower a prelude call.
///
/// A runtime entry names a symbol in the object file and the linker
/// resolves it against `libs/std`. Slice arguments arrive as pointers to
/// their two-word descriptors, exactly what the runtime's `*const String`
/// parameters expect. Concatenation returns a pointer to runtime-owned
/// descriptor storage, while scalar helpers use their declared result
/// types. Extern C calls keep the plain C ABI: no hidden env parameter
/// (R17).
///
/// A composition entry has no runtime identity (R31c): it is a source
/// expansion over ordinary functions, so the lowerer materializes it as
/// direct calls and stack env records.
pub fn lowerPreludeCall(
    self: *Lowerer,
    node_idx: NodeIdx,
    sym: scope_mod.Symbol,
    args: []const NodeIdx,
    piped: ?NodeIdx,
    hole: ?usize,
) !api.Value {
    if (sym.prelude.index >= prelude.roster.len) {
        self.codegenError(node_idx, "prelude function '{s}' is not in the roster", .{
            sym.displayName(self.source),
        });
        return self.ctx.buildIntConst(self.i64_ty, 0);
    }
    const entry = prelude.roster[sym.prelude.index];

    switch (entry.kind) {
        .io => {
            if (std.mem.eql(u8, entry.name, "assert")) {
                var vals = try lowerArgs(self, args, piped, hole);
                defer vals.deinit(self.gpa);
                const cond = vals.items[0];
                const zero = try self.ctx.buildIntConst(self.bool_ty, 0);
                const is_false = try self.ctx.buildIcmp(.icmp_eq, self.bool_ty, cond, zero);

                if (self.current_test_failed_ptr) |failed_ptr| {
                    const store_block = try self.ctx.appendBlock();
                    const merge_block = try self.ctx.appendBlock();
                    _ = try self.ctx.buildCondBr(is_false, store_block, merge_block);

                    self.setBlock(store_block);
                    _ = try self.ctx.buildStore(self.i64_ty, failed_ptr, try self.ctx.buildIntConst(self.i64_ty, 1));
                    _ = try self.ctx.buildBr(merge_block);
                    self.terminated();

                    self.setBlock(merge_block);
                    return try self.ctx.buildIntConst(self.i64_ty, 0);
                }

                // Outside a test, fall back to the runtime assertion.
                return self.ctx.buildExternCall(entry.symbol.?, self.void_ty, vals.items);
            }
            var vals = try lowerArgs(self, args, piped, hole);
            defer vals.deinit(self.gpa);
            if (std.mem.eql(u8, entry.name, "string_eq")) {
                const equal = try self.ctx.buildExternCall(entry.symbol.?, self.i32_ty, vals.items);
                const zero = try self.ctx.buildIntConst(self.i32_ty, 0);
                return self.ctx.buildIcmp(.icmp_ne, self.bool_ty, equal, zero);
            }
            return self.ctx.buildExternCall(entry.symbol.?, self.irTypeFor(self.exprType(node_idx)), vals.items);
        },
        .composition => {
            const shape = entry.shape.?;
            var buf: [8]NodeIdx = undefined;
            const operands = lower_mod.effectiveArgNodes(args, piped, hole, &buf) orelse {
                self.codegenError(node_idx, "too many arguments to prelude function '{s}'", .{entry.name});
                return self.ctx.buildIntConst(self.i64_ty, 0);
            };
            const chain = lower_mod.CompositionChain{
                .shape = shape,
                .operands = operands,
                .applied = &.{},
                .root = node_idx,
            };
            return self.lowerCompositionChain(chain);
        },
    }
}
