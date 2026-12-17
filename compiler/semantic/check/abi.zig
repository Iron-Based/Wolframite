//! Target-independent value and call ABI classification.
//!
//! Semantic checking and lowering share these routines so argument validation,
//! aggregate copies, hidden return slots, and register words cannot drift apart.

const ast = @import("../../parser/ast.zig");
const types = @import("../types.zig");

const AstArena = ast.AstArena;
const NodeIdx = ast.NodeIdx;
const TypePool = types.TypePool;
const TypeIdx = types.TypeIdx;

pub const inline_aggregate_limit: u64 = 16;
pub const fn_value_size: u64 = 16;

pub const CopyClass = enum { scalar, inline_copy, bulk };
pub const ReturnClass = enum { scalar, value, sret };
pub const ParamClass = union(enum) {
    scalar,
    register_words: u32,
    indirect,
};

/// Whether the value representation is the address of its storage rather than
/// a scalar loaded into one SSA slot.
pub fn isAggregateValue(pool: *const TypePool, ty: TypeIdx) bool {
    return switch (pool.get(ty)) {
        .struct_type, .applied_struct, .enum_type, .applied_enum, .function, .array, .slice => true,
        else => false,
    };
}

pub fn structFieldCount(arena: *const AstArena, decl_idx: NodeIdx) u64 {
    const decl = arena.get(decl_idx);
    return switch (decl.*) {
        .struct_decl => |s| @intCast(s.fields.indices.len),
        else => 0,
    };
}

pub fn structByteSize(arena: *const AstArena, decl_idx: NodeIdx) u32 {
    return @intCast(8 * structFieldCount(arena, decl_idx));
}

/// Byte size of an aggregate type, or eight bytes for scalar values.
pub fn aggregateByteSize(arena: *const AstArena, pool: *const TypePool, ty: TypeIdx) u64 {
    return switch (pool.get(ty)) {
        .struct_type => |decl_node| structByteSize(arena, decl_node),
        .applied_struct => |a| structByteSize(arena, a.decl),
        .slice => 16,
        .function => fn_value_size,
        .enum_type, .applied_enum => 16,
        .array => |a| (a.size orelse 0) * aggregateByteSize(arena, pool, a.elem),
        // Byte arrays and slices use packed storage so string literals, array
        // views, and runtime byte operations share one layout.
        .int => |i| if (i.bits == 8) 1 else 8,
        else => 8,
    };
}

pub fn copyClass(arena: *const AstArena, pool: *const TypePool, ty: TypeIdx) CopyClass {
    if (!isAggregateValue(pool, ty)) return .scalar;
    return if (aggregateByteSize(arena, pool, ty) > inline_aggregate_limit) .bulk else .inline_copy;
}

/// Large aggregates are returned through caller-owned hidden storage.
pub fn needsSret(arena: *const AstArena, pool: *const TypePool, ty: TypeIdx) bool {
    return isAggregateValue(pool, ty) and aggregateByteSize(arena, pool, ty) > inline_aggregate_limit;
}

pub fn returnClass(arena: *const AstArena, pool: *const TypePool, ty: TypeIdx) ReturnClass {
    if (!isAggregateValue(pool, ty)) return .scalar;
    return if (needsSret(arena, pool, ty)) .sret else .value;
}

/// Number of machine argument slots used by one visible parameter. Aggregates
/// through 16 bytes split into eight-byte classes; larger values pass by pointer.
pub fn abiParamCount(arena: *const AstArena, pool: *const TypePool, ty: TypeIdx) u32 {
    if (!isAggregateValue(pool, ty)) return 1;
    const size = aggregateByteSize(arena, pool, ty);
    if (size > inline_aggregate_limit) return 1;
    return @intCast(@max(@as(u64, 1), (size + 7) / 8));
}

pub fn paramClass(arena: *const AstArena, pool: *const TypePool, ty: TypeIdx) ParamClass {
    if (!isAggregateValue(pool, ty)) return .scalar;
    if (aggregateByteSize(arena, pool, ty) > inline_aggregate_limit) return .indirect;
    return .{ .register_words = abiParamCount(arena, pool, ty) };
}

test "aggregate copy, sret, and register classes share the 16-byte boundary" {
    const allocator = std.testing.allocator;
    var arena = AstArena.init(allocator);
    defer arena.deinit();
    const source = "PairWide";
    _ = try arena.addSource("abi.zig", source);
    const pair = try arena.append(.{ .struct_decl = .{
        .name = .{ .start = 0, .end = 4 },
        .generic_params = .{ .indices = &.{} },
        .fields = .{ .indices = &.{} },
    } });
    const fields = try allocator.alloc(NodeIdx, 3);
    defer allocator.free(fields);
    for (fields, 0..) |*field, i| {
        field.* = try arena.append(.{ .field = .{
            .name = .{ .start = 4, .end = 8 },
            .ty = .{ .plain = .none },
        } });
        _ = i;
    }
    const wide = try arena.append(.{ .struct_decl = .{
        .name = .{ .start = 4, .end = 8 },
        .generic_params = .{ .indices = &.{} },
        .fields = .{ .indices = fields[0..2] },
    } });
    const large = try arena.append(.{ .struct_decl = .{
        .name = .{ .start = 4, .end = 8 },
        .generic_params = .{ .indices = &.{} },
        .fields = .{ .indices = fields },
    } });

    var pool = TypePool.init(allocator);
    defer pool.deinit();
    const builtins = try types.initBuiltins(&pool);
    const pair_ty = try pool.add(.{ .struct_type = pair });
    const wide_ty = try pool.add(.{ .struct_type = wide });
    const large_ty = try pool.add(.{ .struct_type = large });
    const bytes_ty = try pool.add(.{ .array = .{ .elem = builtins.u8_ty, .size = 24 } });

    try std.testing.expectEqual(CopyClass.scalar, copyClass(&arena, &pool, builtins.i32_ty));
    try std.testing.expectEqual(CopyClass.inline_copy, copyClass(&arena, &pool, wide_ty));
    try std.testing.expectEqual(CopyClass.bulk, copyClass(&arena, &pool, large_ty));
    try std.testing.expectEqual(ReturnClass.value, returnClass(&arena, &pool, wide_ty));
    try std.testing.expectEqual(ReturnClass.sret, returnClass(&arena, &pool, large_ty));
    try std.testing.expectEqual(@as(u32, 1), abiParamCount(&arena, &pool, pair_ty));
    try std.testing.expectEqual(@as(u32, 2), abiParamCount(&arena, &pool, wide_ty));
    try std.testing.expectEqual(ParamClass.indirect, paramClass(&arena, &pool, large_ty));
    try std.testing.expectEqual(ParamClass{ .register_words = 2 }, paramClass(&arena, &pool, wide_ty));
    try std.testing.expectEqual(@as(u64, 24), aggregateByteSize(&arena, &pool, bytes_ty));
    try std.testing.expect(needsSret(&arena, &pool, bytes_ty));
}

const std = @import("std");
