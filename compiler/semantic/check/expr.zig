//! Expression typing over the shared type-checker context.
//!
//! The checker owns node types and diagnostics. This module owns operator,
//! literal-propagation, and mismatch rules without duplicating that state.

const std = @import("std");
const ast = @import("../../parser/ast.zig");
const types_mod = @import("../types.zig");

const NodeIdx = ast.NodeIdx;
const TypeIdx = types_mod.TypeIdx;

pub const UnifiedPair = struct {
    left: TypeIdx,
    right: TypeIdx,
};

pub fn binaryOpName(op: ast.BinaryOp) []const u8 {
    return switch (op) {
        .add => "+",
        .sub => "-",
        .mul => "*",
        .div => "/",
        .mod => "%",
        .bit_and => "&",
        .bit_or => "|",
        .bit_xor => "^",
        .shift_left => "<<",
        .shift_right => ">>",
        .eq => "==",
        .ne => "!=",
        .lt => "<",
        .gt => ">",
        .le => "<=",
        .ge => ">=",
        .and_op => "&&",
        .or_op => "||",
        .assign => "=",
        .add_assign => "+=",
        .sub_assign => "-=",
        .mul_assign => "*=",
        .div_assign => "/=",
        .range => "..",
    };
}

/// Type a binary expression, optionally with the type expected from its
/// surrounding context. Integer literals adopt that type directly; typed
/// operands are never implicitly converted to it.
pub fn inferBinaryType(self: anytype, expr_idx: NodeIdx, b: anytype, expected: ?TypeIdx) TypeIdx {
    if (b.op == .assign or b.op == .add_assign or b.op == .sub_assign or
        b.op == .mul_assign or b.op == .div_assign)
    {
        const left_raw = self.inferExprType(b.left);
        // The left side supplies the right side's expected type. Keep the
        // dedicated null diagnostic in one place rather than reporting it
        // once here and once in expected-type inference.
        const right_raw = if (self.isConcrete(left_raw) and self.arena.get(b.right).* != .null_literal)
            self.inferExprTypeExpected(b.right, left_raw)
        else
            self.inferExprType(b.right);
        const unified = self.unifyOperands(left_raw, right_raw);
        const left_ty = unified.left;
        const right_ty = unified.right;

        self.checkAssignmentTarget(b.left);
        self.checkEscapeAssignment(b.left, b.right);
        self.markComputedPointerAssignment(b.left, b.right);
        const null_rejected = self.rejectNullForReference(b.right, left_ty);
        if (!null_rejected and !self.typesEqual(left_ty, right_ty)) {
            reportTypeMismatch(self, expr_idx, left_ty, right_ty, "assignment type mismatch: '{s}' and '{s}'");
        }
        return left_ty;
    }

    // Propagate an unresolved closure-parameter placeholder between the
    // operands before comparing them (R11b, "unification only").
    const unified = inferBinaryOperands(self, b, expected);
    const left_ty = unified.left;
    const right_ty = unified.right;

    if (b.op == .eq or b.op == .ne or b.op == .lt or b.op == .gt or
        b.op == .le or b.op == .ge)
    {
        if (!self.typesEqual(left_ty, right_ty)) {
            reportTypeMismatch(self, expr_idx, left_ty, right_ty, "comparison of incompatible types: '{s}' and '{s}'");
        }
        return self.bool_ty;
    }

    if (b.op == .and_op or b.op == .or_op) {
        if (!self.typesEqual(left_ty, self.bool_ty)) {
            self.errorAt(expr_idx, "logical op requires bool operands", .{});
        }
        return self.bool_ty;
    }

    const left_sem = self.type_pool.get(left_ty);
    const right_sem = self.type_pool.get(right_ty);
    if (isStringType(self, left_ty) or isStringType(self, right_ty)) {
        if (!self.typesEqual(left_ty, right_ty)) {
            reportTypeMismatch(self, expr_idx, left_ty, right_ty, "binary op type mismatch: '{s}' and '{s}'");
            return left_ty;
        }
        if (b.op == .add) return left_ty;
        self.errorAt(expr_idx, "operator '{s}' is not defined for String operands; use '+' for concatenation or a comparison", .{binaryOpName(b.op)});
        return left_ty;
    }
    if (left_sem == .pointer or right_sem == .pointer) {
        if (b.op != .add and b.op != .sub) {
            self.errorAt(expr_idx, "operator '{s}' is not defined for pointer operands", .{binaryOpName(b.op)});
        } else if (left_sem != .pointer or right_sem != .int) {
            self.errorAt(expr_idx, "pointer arithmetic requires a pointer on the left and an integer offset, got '{s}' and '{s}'", .{
                self.typeName(left_ty), self.typeName(right_ty),
            });
        }
        return left_ty;
    }

    if (!self.typesEqual(left_ty, right_ty)) {
        reportTypeMismatch(self, expr_idx, left_ty, right_ty, "binary op type mismatch: '{s}' and '{s}'");
    }

    if (b.op == .range) return self.i32_ty;
    return left_ty;
}

/// Infer both operands. A surrounding numeric type flows through numeric
/// operators; otherwise a literal-only operand adopts its typed sibling's
/// numeric type in either source order.
fn inferBinaryOperands(self: anytype, b: anytype, expected: ?TypeIdx) UnifiedPair {
    if (expected) |expected_ty| {
        if (types_mod.binaryPropagatesExpected(b.op) and isNumericType(self, expected_ty)) {
            const left = self.inferExprTypeExpected(b.left, expected_ty);
            const right = self.inferExprTypeExpected(b.right, expected_ty);
            return self.unifyOperands(left, right);
        }
    }

    const left_literal = isNumericLiteralExpression(self, b.left);
    const right_literal = isNumericLiteralExpression(self, b.right);
    if (left_literal != right_literal) {
        if (left_literal) {
            const right = self.inferExprType(b.right);
            const left = inferLiteralSibling(self, b.left, right);
            return self.unifyOperands(left, right);
        }
        const left = self.inferExprType(b.left);
        const right = inferLiteralSibling(self, b.right, left);
        return self.unifyOperands(left, right);
    }

    const left = self.inferExprType(b.left);
    const right = self.inferExprType(b.right);
    return self.unifyOperands(left, right);
}

fn inferLiteralSibling(self: anytype, literal: NodeIdx, sibling_ty: TypeIdx) TypeIdx {
    if (isNumericType(self, sibling_ty)) {
        return self.inferExprTypeExpected(literal, sibling_ty);
    }
    return self.inferExprType(literal);
}

pub fn isNumericType(self: anytype, ty: TypeIdx) bool {
    return switch (self.type_pool.get(ty)) {
        .int, .float => true,
        else => false,
    };
}

pub fn checkUnaryOperandType(self: anytype, expr_idx: NodeIdx, op: ast.UnaryOp, operand_ty: TypeIdx) void {
    const sem = self.type_pool.get(operand_ty);
    switch (op) {
        .neg => switch (sem) {
            .int, .float, .inferred, .generic_param, .void => {},
            else => self.errorAt(expr_idx, "operator '-' requires a numeric operand, got '{s}'", .{self.typeName(operand_ty)}),
        },
        .not => switch (sem) {
            .bool_type, .inferred, .generic_param, .void => {},
            else => self.errorAt(expr_idx, "operator '!' requires a bool operand, got '{s}'", .{self.typeName(operand_ty)}),
        },
        .bit_not => switch (sem) {
            .int, .inferred, .generic_param, .void => {},
            else => self.errorAt(expr_idx, "operator '~' requires an integer operand, got '{s}'", .{self.typeName(operand_ty)}),
        },
        .ref, .mut_ref => {},
    }
}

/// `String` is the source-level alias for a byte slice. There is no separate
/// string semantic type or descriptor layout.
pub fn isStringType(self: anytype, ty: TypeIdx) bool {
    const sem = self.type_pool.get(ty);
    if (sem != .slice) return false;
    const elem = self.type_pool.get(sem.slice);
    return elem == .int and !elem.int.signed and elem.int.bits == 8;
}

/// Whether this expression consists only of numeric literals and operators
/// whose result can adopt an expected numeric type. Casts deliberately stop
/// the walk: their result type is already explicit.
pub fn isNumericLiteralExpression(self: anytype, expr_idx: NodeIdx) bool {
    return switch (self.arena.get(expr_idx).*) {
        .int_literal, .float_literal => true,
        .paren_expr => |inner| isNumericLiteralExpression(self, inner),
        .unary_op => |u| (u.op == .neg or u.op == .bit_not) and isNumericLiteralExpression(self, u.operand),
        .binary_op => |b| types_mod.binaryPropagatesExpected(b.op) and
            isNumericLiteralExpression(self, b.left) and
            isNumericLiteralExpression(self, b.right),
        else => false,
    };
}

pub fn reportTypeMismatch(
    self: anytype,
    expr_idx: NodeIdx,
    left_ty: TypeIdx,
    right_ty: TypeIdx,
    comptime fallback_fmt: []const u8,
) void {
    switch (types_mod.integerMismatch(self.type_pool, left_ty, right_ty)) {
        .width => {
            self.errorAt(expr_idx, "integer widths differ, use `as` to convert explicitly ('{s}' and '{s}')", .{
                self.typeName(left_ty), self.typeName(right_ty),
            });
            return;
        },
        .signedness => {
            self.errorAt(expr_idx, "integer signedness differs, use `as` to convert explicitly ('{s}' and '{s}')", .{
                self.typeName(left_ty), self.typeName(right_ty),
            });
            return;
        },
        .none => {},
    }
    self.errorAt(expr_idx, fallback_fmt, .{ self.typeName(left_ty), self.typeName(right_ty) });
}

test "operator spellings stay stable across the checker split" {
    try std.testing.expectEqualStrings("+", binaryOpName(.add));
    try std.testing.expectEqualStrings("<<", binaryOpName(.shift_left));
    try std.testing.expectEqualStrings("..", binaryOpName(.range));
}
