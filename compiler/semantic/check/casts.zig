//! Cast typing and conversion classification over the shared type-checker
//! context.

const ast = @import("../../parser/ast.zig");
const types_mod = @import("../types.zig");

const NodeIdx = ast.NodeIdx;
const TypeIdx = types_mod.TypeIdx;
const FloatKind = types_mod.FloatKind;

/// The conversion selected for an `as` expression. Pointer conversions and
/// bitcasts are distinct because they are the unsafe-only part of the matrix.
pub const CastKind = enum {
    identity,
    numeric,
    enum_tag,
    ptr_to_int,
    int_to_ptr,
    bitcast,
    invalid,
};

/// Type `operand as Target`: the result is the target type, checked against
/// the legal conversion matrix. An unresolved operand (a closure
/// placeholder) is accepted permissively, mirroring R11b comparisons.
pub fn inferCast(self: anytype, expr_idx: NodeIdx, c: anytype) TypeIdx {
    const operand_ty = self.inferExprType(c.operand);
    const target_ty = self.inferTypeRef(c.target);
    const operand_sem = self.type_pool.get(operand_ty);
    // An unresolved operand or target stays permissive (R11b): the cast
    // produces the target type and unification resolves the rest.
    if (operand_sem == .inferred or self.type_pool.get(target_ty) == .inferred) return target_ty;

    switch (castKind(self, operand_ty, target_ty)) {
        .invalid => self.errorAt(expr_idx, "invalid cast from '{s}' to '{s}': expected a numeric/enum conversion or an unsafe pointer, pointer-width integer, or same-size scalar bitcast", .{
            self.typeName(operand_ty), self.typeName(target_ty),
        }),
        .ptr_to_int, .int_to_ptr, .bitcast => if (self.unsafe_depth == 0) {
            self.errorAt(expr_idx, "cast from '{s}' to '{s}' requires an 'unsafe' block", .{
                self.typeName(operand_ty), self.typeName(target_ty),
            });
        },
        else => {},
    }
    return target_ty;
}

/// Classify the legal cast matrix (R52/R52a). Equal-width f32/f64 and
/// integer conversions are bitcasts rather than numeric conversions;
/// differing widths retain ordinary `sitofp`/`fptosi` behavior.
pub fn castKind(self: anytype, operand_ty: TypeIdx, target_ty: TypeIdx) CastKind {
    if (self.typesEqual(operand_ty, target_ty)) return .identity;
    const operand_sem = self.type_pool.get(operand_ty);
    const target_sem = self.type_pool.get(target_ty);

    if (operand_sem == .pointer and (target_ty == self.usize_ty or target_ty == self.isize_ty)) {
        return .ptr_to_int;
    }
    if ((operand_ty == self.usize_ty or operand_ty == self.isize_ty) and target_sem == .pointer) {
        return .int_to_ptr;
    }
    if (operand_sem == .pointer and target_sem == .pointer) return .bitcast;

    const operand_is_num = operand_sem == .int or operand_sem == .float;
    const target_is_num = target_sem == .int or target_sem == .float;
    if (operand_is_num and target_is_num) {
        if (operand_sem == .float and operand_sem.float != .f16 and target_sem == .int and
            floatBits(operand_sem.float) == target_sem.int.bits) return .bitcast;
        if (operand_sem == .int and target_sem == .float and target_sem.float != .f16 and
            operand_sem.int.bits == floatBits(target_sem.float)) return .bitcast;
        return .numeric;
    }

    // An enum value converts to its tag: a plain integer type reads the
    // variant index the aggregate carries in its first slot.
    const operand_is_enum = operand_sem == .enum_type or operand_sem == .applied_enum;
    if (operand_is_enum and target_sem == .int) return .enum_tag;
    return .invalid;
}

fn floatBits(kind: FloatKind) u16 {
    return switch (kind) {
        .f16 => 16,
        .f32 => 32,
        .f64 => 64,
    };
}
