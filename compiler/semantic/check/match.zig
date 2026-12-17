//! Match and enum-pattern checking over the shared type-checker context.

const std = @import("std");
const ast = @import("../../parser/ast.zig");
const types_mod = @import("../types.zig");

const Node = ast.Node;
const NodeIdx = ast.NodeIdx;
const TypeIdx = types_mod.TypeIdx;

pub fn checkMatchGuard(self: anytype, arm_idx: NodeIdx) void {
    const arm = self.arena.get(arm_idx);
    const guard = arm.match_arm.guard orelse return;
    const guard_ty = self.inferExprType(guard);
    if (!self.typesEqual(guard_ty, self.bool_ty)) {
        self.errorAt(guard, "match guard must be bool, got '{s}'", .{self.typeName(guard_ty)});
    }
}

pub fn checkMatchStmt(self: anytype, stmt_idx: NodeIdx, m: anytype) anyerror!void {
    const scrut_ty = self.inferExprType(m.scrutinee);
    const scrut_sem = self.type_pool.get(scrut_ty);
    if (scrut_sem == .enum_type) {
        const enum_node = scrut_sem.enum_type;
        for (m.arms.indices) |arm_idx| {
            _ = try checkEnumArm(self, arm_idx, enum_node, &.{});
        }
    } else if (scrut_sem == .applied_enum) {
        const enum_node = scrut_sem.applied_enum.decl;
        const args = scrut_sem.applied_enum.args;
        for (m.arms.indices) |arm_idx| {
            _ = try checkEnumArm(self, arm_idx, enum_node, args);
        }
    } else {
        for (m.arms.indices) |arm_idx| {
            const arm = self.arena.get(arm_idx);
            _ = self.inferExprType(arm.match_arm.pattern);
            checkMatchGuard(self, arm_idx);
            _ = self.inferExprType(arm.match_arm.body);
        }
    }
    self.setNodeType(stmt_idx, self.void_ty);
}

/// Check one enum match arm: verify the pattern names a variant of
/// `enum_node`, bind its payload identifiers in an arm-local scope, and
/// type the body. Returns the body's type (for expression-position
/// matches). `args` are the scrutinee's type arguments, substituted into
/// the payload types (R25/R27b).
pub fn checkEnumArm(
    self: anytype,
    arm_idx: NodeIdx,
    enum_node: NodeIdx,
    args: []const TypeIdx,
) anyerror!TypeIdx {
    const arm = self.arena.get(arm_idx);
    const pattern = self.arena.get(arm.match_arm.pattern);
    // The `_` wildcard matches every variant and binds no payload.
    if (isWildcardPattern(self, pattern)) {
        _ = try self.pushBorrowScope(self.scopes.currentScope());
        defer self.popBorrowScope();
        _ = self.inferExprType(arm.match_arm.pattern);
        checkMatchGuard(self, arm_idx);
        return self.inferExprType(arm.match_arm.body);
    }
    const variant = enumVariantFor(self, enum_node, pattern) orelse {
        self.errorAt(arm_idx, "match arm pattern must be a variant of this enum", .{});
        _ = self.inferExprType(arm.match_arm.pattern);
        return self.inferExprType(arm.match_arm.body);
    };

    _ = try self.pushBorrowScope(self.scopes.currentScope());
    const variant_node = self.arena.get(variant.variant_node);
    const gparams = self.arena.get(enum_node).enum_decl.generic_params;
    if (pattern.* == .call) {
        for (pattern.call.args.indices, 0..) |arg_idx, i| {
            if (i >= variant_node.enum_variant.fields.indices.len) break;
            const arg = self.arena.get(arg_idx);
            if (arg.* != .identifier) continue;
            const field_ty = self.enumPayloadType(gparams, args, variant_node.enum_variant.fields.indices[i]);
            self.recordStorage(arg_idx);
            self.scopes.insert(self.nameSlice(arg.identifier), .{
                .name = arg.identifier,
                .kind = .local,
                .decl_node = arg_idx,
                .type_idx = field_ty,
            }) catch @panic("OOM");
        }
    }
    _ = self.inferExprType(arm.match_arm.pattern);
    checkMatchGuard(self, arm_idx);
    const body_ty = self.inferExprType(arm.match_arm.body);
    self.popBorrowScope();
    return body_ty;
}

/// Whether a match pattern is the `_` wildcard.
pub fn isWildcardPattern(self: anytype, pattern: *const Node) bool {
    return pattern.* == .identifier and std.mem.eql(u8, self.nameSlice(pattern.identifier), "_");
}

/// Match a pattern node against the variants of `enum_node`.
pub fn enumVariantFor(self: anytype, enum_node: NodeIdx, pattern: *const Node) ?ast.EnumVariantInfo {
    const name: []const u8 = switch (pattern.*) {
        .identifier => |id| self.nameSlice(id),
        .call => |c| blk: {
            const callee = self.arena.get(c.func);
            if (callee.* != .identifier) return null;
            break :blk self.nameSlice(callee.identifier);
        },
        else => return null,
    };
    const vi = ast.findEnumVariant(self.arena, self.source, self.module_node, name) orelse return null;
    if (vi.enum_decl != enum_node) return null;
    return vi;
}
