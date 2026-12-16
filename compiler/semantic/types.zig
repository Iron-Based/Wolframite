const std = @import("std");
const ast = @import("../parser/ast.zig");
const StringRef = ast.StringRef;
const NodeIdx = ast.NodeIdx;

pub const TypeIdx = enum(u32) {
    none = 0,
    _,
};

pub const FloatKind = enum {
    f16,
    f32,
    f64,
};

/// The semantic type of a value or a named type. Polymorphism is comptime
/// generics (R19): a `struct` is a plain aggregate (`struct_type`), and the
/// type model has no object-variant types.
///
/// `function` is the first-class fn type `fn(A, B) -> R` (R4). Its captured set
/// is **not** part of the type — two closures with the same visible signature
/// are the same type even when they capture different bindings (R4a).
pub const SemType = union(enum) {
    void,
    bool_type,
    int: struct { signed: bool, bits: u16 },
    float: FloatKind,
    /// A non-null reference. Mutability is part of the type so a shared
    /// reference cannot be used where an exclusive reference is required.
    pointer: struct { elem: TypeIdx, mutable: bool },
    function: struct {
        param_types: []const TypeIdx,
        return_type: TypeIdx,
    },
    struct_type: NodeIdx,
    /// An applied generic struct: `Pair[i32, f64]` denotes the struct
    /// declaration `decl` with type arguments `args` substituted for its
    /// generic parameters.
    applied_struct: struct {
        decl: NodeIdx,
        args: []const TypeIdx,
    },
    enum_type: NodeIdx,
    /// An applied generic enum: `Option[T]` with concrete `args`.
    applied_enum: struct {
        decl: NodeIdx,
        args: []const TypeIdx,
    },
    /// The type of a generic function application used as a value or the
    /// concrete signature of an instantiated generic function.
    applied_fn: struct {
        decl: NodeIdx,
        args: []const TypeIdx,
        /// The concrete `function` type (params + return) after substitution.
        sig: TypeIdx,
    },
    array: struct { elem: TypeIdx, size: ?u64 },
    slice: TypeIdx,
    generic_param: struct { name: StringRef, index: u32 },
    /// The type of a *type value*: the result of `@typeOf(x)`. A type value
    /// is a compile-time thing and has no runtime representation, so it is
    /// only ever compared at comptime (docs/semantics.md §7.5, R23a).
    type_value,
    /// An unresolved type: the placeholder for a closure parameter or closure
    /// return type that is inferred rather than annotated (R11b). Comparisons
    /// against an `inferred` operand are permissive so a not-yet-resolved
    /// closure does not produce a cascade of spurious errors.
    inferred,
};

pub const TypePool = struct {
    types: std.ArrayListUnmanaged(SemType),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) TypePool {
        var pool = TypePool{
            .types = .empty,
            .allocator = allocator,
        };
        pool.types.append(allocator, .void) catch unreachable;
        return pool;
    }

    pub fn deinit(self: *TypePool) void {
        for (self.types.items) |t| {
            switch (t) {
                .function => |f| {
                    self.allocator.free(f.param_types);
                },
                .applied_struct => |a| {
                    if (a.args.len > 0) self.allocator.free(a.args);
                },
                .applied_enum => |a| {
                    if (a.args.len > 0) self.allocator.free(a.args);
                },
                .applied_fn => |a| {
                    if (a.args.len > 0) self.allocator.free(a.args);
                },
                else => {},
            }
        }
        self.types.deinit(self.allocator);
    }

    pub fn add(self: *TypePool, sem_type: SemType) !TypeIdx {
        const idx: u32 = @intCast(self.types.items.len);
        try self.types.append(self.allocator, sem_type);
        return @fromBackingInt(@intCast(idx));
    }

    pub fn get(self: *const TypePool, idx: TypeIdx) SemType {
        return self.types.items[@backingInt(idx)];
    }

    pub fn count(self: *const TypePool) usize {
        return self.types.items.len;
    }
};

/// The target-independent builtin type identities. Pointer-width aliases are
/// currently x86-64 aliases, but retain distinct handles for diagnostics.
pub const BuiltinTypes = struct {
    void_ty: TypeIdx,
    bool_ty: TypeIdx,
    i8_ty: TypeIdx,
    i16_ty: TypeIdx,
    i32_ty: TypeIdx,
    i64_ty: TypeIdx,
    u8_ty: TypeIdx,
    u16_ty: TypeIdx,
    u32_ty: TypeIdx,
    u64_ty: TypeIdx,
    usize_ty: TypeIdx,
    isize_ty: TypeIdx,
    f32_ty: TypeIdx,
    f64_ty: TypeIdx,
    string_ty: TypeIdx,
    type_value_ty: TypeIdx,
};

/// Create builtins in the seed's stable pool order. The initial `u8` entry is
/// shared by `u8`, `char`, and the element type of `String`.
pub fn initBuiltins(pool: *TypePool) !BuiltinTypes {
    const u8_ty = try pool.add(.{ .int = .{ .signed = false, .bits = 8 } });
    return .{
        .void_ty = try pool.add(.void),
        .bool_ty = try pool.add(.bool_type),
        .i8_ty = try pool.add(.{ .int = .{ .signed = true, .bits = 8 } }),
        .i16_ty = try pool.add(.{ .int = .{ .signed = true, .bits = 16 } }),
        .i32_ty = try pool.add(.{ .int = .{ .signed = true, .bits = 32 } }),
        .i64_ty = try pool.add(.{ .int = .{ .signed = true, .bits = 64 } }),
        .u8_ty = u8_ty,
        .u16_ty = try pool.add(.{ .int = .{ .signed = false, .bits = 16 } }),
        .u32_ty = try pool.add(.{ .int = .{ .signed = false, .bits = 32 } }),
        .u64_ty = try pool.add(.{ .int = .{ .signed = false, .bits = 64 } }),
        .usize_ty = try pool.add(.{ .int = .{ .signed = false, .bits = 64 } }),
        .isize_ty = try pool.add(.{ .int = .{ .signed = true, .bits = 64 } }),
        .f32_ty = try pool.add(.{ .float = .f32 }),
        .f64_ty = try pool.add(.{ .float = .f64 }),
        .string_ty = try pool.add(.{ .slice = u8_ty }),
        .type_value_ty = try pool.add(.type_value),
    };
}

pub const LiteralKind = enum { int, float };

/// Numeric literals default to i32/f64 and adopt only a matching expected
/// numeric family. An expected integer never changes a float literal, and an
/// expected float never changes an integer literal.
pub fn inferLiteralType(
    pool: *const TypePool,
    builtins: BuiltinTypes,
    kind: LiteralKind,
    expected: ?TypeIdx,
) TypeIdx {
    if (expected) |expected_ty| {
        const sem = pool.get(expected_ty);
        if ((kind == .int and sem == .int) or (kind == .float and sem == .float)) return expected_ty;
    }
    return if (kind == .int) builtins.i32_ty else builtins.f64_ty;
}

pub const IntegerMismatch = enum { none, width, signedness };

/// Integer conversion is always explicit, including equal-width signedness
/// changes. Other semantic mismatches are diagnosed by the checker pass.
pub fn integerMismatch(pool: *const TypePool, left: TypeIdx, right: TypeIdx) IntegerMismatch {
    if (left == right) return .none;
    const left_sem = pool.get(left);
    const right_sem = pool.get(right);
    if (left_sem != .int or right_sem != .int) return .none;
    if (left_sem.int.bits != right_sem.int.bits) return .width;
    if (left_sem.int.signed != right_sem.int.signed) return .signedness;
    return .none;
}

/// Numeric operators whose operands and result share one expected type.
pub fn binaryPropagatesExpected(op: ast.BinaryOp) bool {
    return switch (op) {
        .add,
        .sub,
        .mul,
        .div,
        .mod,
        .bit_and,
        .bit_or,
        .bit_xor,
        .shift_left,
        .shift_right,
        => true,
        else => false,
    };
}

fn declName(arena: *const ast.AstArena, decl: NodeIdx) []const u8 {
    const node = arena.get(decl);
    const name: StringRef = switch (node.*) {
        .fn_decl => |f| f.name,
        .struct_decl => |s| s.name,
        .enum_decl => |e| e.name,
        .let_stmt => |l| l.name,
        .field => |f| f.name,
        .param => |p| p.name,
        .identifier => |id| id,
        else => return "<anonymous>",
    };
    return arena.sourceSlice(name, "");
}

fn writeApplied(
    pool: *const TypePool,
    arena: *const ast.AstArena,
    writer: *std.Io.Writer,
    decl: NodeIdx,
    args: []const TypeIdx,
) anyerror!void {
    try writer.writeAll(declName(arena, decl));
    try writer.writeByte('[');
    for (args, 0..) |arg, i| {
        if (i != 0) try writer.writeAll(", ");
        try writeCanonical(pool, arena, writer, arg);
    }
    try writer.writeByte(']');
}

/// Stable structural spelling used by type-dump parity. Unlike diagnostic
/// abbreviations, this retains every parameter, argument, element, and return
/// type, so two structurally different pool entries cannot share a dump line.
pub fn writeCanonical(
    pool: *const TypePool,
    arena: *const ast.AstArena,
    writer: *std.Io.Writer,
    idx: TypeIdx,
) anyerror!void {
    if (idx == .none) {
        try writer.writeAll("none");
        return;
    }
    switch (pool.get(idx)) {
        .void => try writer.writeAll("void"),
        .bool_type => try writer.writeAll("bool"),
        .int => |i| try writer.print("{s}{d}", .{ if (i.signed) "i" else "u", i.bits }),
        .float => |f| try writer.writeAll(@tagName(f)),
        .pointer => |p| {
            try writer.writeAll(if (p.mutable) "&mut " else "&");
            try writeCanonical(pool, arena, writer, p.elem);
        },
        .function => |f| {
            try writer.writeAll("fn(");
            for (f.param_types, 0..) |param, i| {
                if (i != 0) try writer.writeAll(", ");
                try writeCanonical(pool, arena, writer, param);
            }
            try writer.writeAll(") -> ");
            try writeCanonical(pool, arena, writer, f.return_type);
        },
        .struct_type, .enum_type => try writer.writeAll(declName(arena, switch (pool.get(idx)) {
            .struct_type => |decl| decl,
            .enum_type => |decl| decl,
            else => unreachable,
        })),
        .applied_struct => |a| try writeApplied(pool, arena, writer, a.decl, a.args),
        .applied_enum => |a| try writeApplied(pool, arena, writer, a.decl, a.args),
        .applied_fn => |a| try writeApplied(pool, arena, writer, a.decl, a.args),
        .array => |a| {
            if (a.size) |size| {
                try writer.print("[{d}]", .{size});
            } else {
                try writer.writeAll("[?]");
            }
            try writeCanonical(pool, arena, writer, a.elem);
        },
        .slice => |elem| {
            try writer.writeAll("[]");
            try writeCanonical(pool, arena, writer, elem);
        },
        .generic_param => |g| try writer.writeAll(arena.sourceSlice(g.name, "")),
        .type_value => try writer.writeAll("type"),
        .inferred => try writer.writeAll("inferred"),
    }
}

test "type pool lifecycle" {
    var pool = TypePool.init(std.testing.allocator);
    defer pool.deinit();
    try std.testing.expectEqual(@as(usize, 1), pool.count());
}

test "type pool add and get" {
    var pool = TypePool.init(std.testing.allocator);
    defer pool.deinit();

    const i32_ty = try pool.add(.{ .int = .{ .signed = true, .bits = 32 } });
    const f64_ty = try pool.add(.{ .float = .f64 });
    const bool_ty = try pool.add(.bool_type);

    try std.testing.expectEqual(@as(usize, 4), pool.count());
    try std.testing.expectEqual(SemType{ .int = .{ .signed = true, .bits = 32 } }, pool.get(i32_ty));
    try std.testing.expectEqual(SemType{ .float = .f64 }, pool.get(f64_ty));
    try std.testing.expectEqual(SemType.bool_type, pool.get(bool_ty));
}

test "literal inference and strict integer mismatches" {
    var pool = TypePool.init(std.testing.allocator);
    defer pool.deinit();
    const builtins = try initBuiltins(&pool);

    try std.testing.expectEqual(builtins.i32_ty, inferLiteralType(&pool, builtins, .int, null));
    try std.testing.expectEqual(builtins.f64_ty, inferLiteralType(&pool, builtins, .float, null));
    try std.testing.expectEqual(builtins.u16_ty, inferLiteralType(&pool, builtins, .int, builtins.u16_ty));
    try std.testing.expectEqual(builtins.f32_ty, inferLiteralType(&pool, builtins, .float, builtins.f32_ty));
    try std.testing.expectEqual(builtins.i32_ty, inferLiteralType(&pool, builtins, .int, builtins.f64_ty));
    try std.testing.expectEqual(builtins.f64_ty, inferLiteralType(&pool, builtins, .float, builtins.u64_ty));
    try std.testing.expectEqual(IntegerMismatch.width, integerMismatch(&pool, builtins.i32_ty, builtins.i64_ty));
    try std.testing.expectEqual(IntegerMismatch.signedness, integerMismatch(&pool, builtins.i32_ty, builtins.u32_ty));
    try std.testing.expectEqual(IntegerMismatch.none, integerMismatch(&pool, builtins.i32_ty, builtins.i32_ty));
    try std.testing.expectEqual(IntegerMismatch.none, integerMismatch(&pool, builtins.i32_ty, builtins.f32_ty));
}

test "canonical type spelling retains structure" {
    const allocator = std.testing.allocator;
    var arena = ast.AstArena.init(allocator);
    defer arena.deinit();
    _ = try arena.addSource("test.wfr", "Pair");
    const pair_decl = try arena.append(.{ .struct_decl = .{
        .name = .{ .start = 0, .end = 4, .source_id = 0 },
        .generic_params = .{ .indices = &.{} },
        .fields = .{ .indices = &.{} },
    } });

    var pool = TypePool.init(allocator);
    defer pool.deinit();
    const builtins = try initBuiltins(&pool);
    const pair_ty = try pool.add(.{ .struct_type = pair_decl });
    const args = try allocator.alloc(TypeIdx, 2);
    args[0] = builtins.i32_ty;
    args[1] = builtins.f64_ty;
    const applied_ty = try pool.add(.{ .applied_struct = .{ .decl = pair_decl, .args = args } });
    const array_ty = try pool.add(.{ .array = .{ .elem = builtins.i16_ty, .size = 3 } });
    const params = try allocator.alloc(TypeIdx, 2);
    params[0] = applied_ty;
    params[1] = array_ty;
    const fn_ty = try pool.add(.{ .function = .{ .param_types = params, .return_type = builtins.string_ty } });
    const pointer_ty = try pool.add(.{ .pointer = .{ .elem = fn_ty, .mutable = true } });

    var output: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&output);
    try writeCanonical(&pool, &arena, &writer, pair_ty);
    try writer.writeByte('\n');
    try writeCanonical(&pool, &arena, &writer, pointer_ty);
    try writer.writeByte('\n');
    try writeCanonical(&pool, &arena, &writer, builtins.string_ty);
    try std.testing.expectEqualStrings(
        "Pair\n&mut fn(Pair[i32, f64], [3]i16) -> []u8\n[]u8",
        output[0..writer.end],
    );
}
