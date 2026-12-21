//! AST → Tungsten IR lowering.
//!
//! Walks a type-checked module and drives the Tungsten `api.Context` to build
//! IR: one function per `fn`, a deduplicated string literal pool, and
//! alloca/field-offset lowering for aggregates.
//!
//! Value convention: every W value occupies one 8-byte slot (matching the
//! backend's slot-based codegen). A slice, including `String` as `[]u8`, is a
//! pointer to a 16-byte `[ptr][len]` block; a struct value is a pointer to its stack-
//! allocated block; an enum value is a pointer to its tag-plus-payload block.
//!
//! Known simplifications:
//! - All integer math runs in 64-bit slots; narrow types are not truncated.
//!
//! Aggregate returns always produce caller-owned storage. Values larger than
//! 16 bytes use a hidden return-slot parameter; smaller values are copied out
//! of the callee's returned storage immediately after the call. By-value
//! aggregate arguments use eight-byte classes through 16 bytes; larger values
//! cross the call boundary as pointers to independent caller-owned copies.

const std = @import("std");
const api = @import("Tungsten").api;
const ferro = @import("Tungsten").ferro;
const verify_ir_mod = @import("Tungsten").verify_ir;
const ast = @import("../parser/ast.zig");
const diag = @import("../diagnostics.zig");
const types_mod = @import("../semantic/types.zig");
const typecheck_mod = @import("../semantic/typecheck.zig");
const call_abi = @import("../semantic/check/abi.zig");
const generics_mod = @import("../semantic/generics.zig");
const scope_mod = @import("../semantic/scope.zig");
const prelude = @import("../prelude.zig");
const module_graph_mod = @import("../semantic/module_graph.zig");
pub const string_mod = @import("string.zig");
const fns = @import("lower/fns.zig");
const flow = @import("lower/flow.zig");
const calls = @import("lower/calls.zig");

pub const LoopControl = flow.LoopControl;
pub const LoopTarget = flow.LoopTarget;
pub const DenseIntArm = flow.DenseIntArm;
pub const table_switch_min_arms = flow.table_switch_min_arms;


pub const slice_data_offset: u64 = 0;
pub const slice_len_offset: u64 = 8;
pub const slice_size: u32 = 16;

/// Aggregates up to two slots use direct load/store copies. Larger values use
/// the runtime's bulk-memory operations instead of emitting one copy per slot.
const inline_aggregate_limit: u64 = call_abi.inline_aggregate_limit;

comptime {
    if (api.fn_value_size != call_abi.fn_value_size) {
        @compileError("semantic and IR fn-value layouts disagree");
    }
}

const Allocator = std.mem.Allocator;
const AstArena = ast.AstArena;
const Node = ast.Node;
const NodeIdx = ast.NodeIdx;
pub const NodeList = ast.NodeList;
const StringRef = ast.StringRef;
const BinaryOp = ast.BinaryOp;
const TypePool = types_mod.TypePool;
const TypeIdx = types_mod.TypeIdx;
const SemType = types_mod.SemType;
pub const GenericInstance = generics_mod.GenericInstance;
const ComptimeValue = generics_mod.ComptimeValue;

/// A name binding inside a function body.
/// `value` is the SSA value (parameters) or slot pointer (locals);
/// `ty` is the semantic type, resolved from the checker's cached node types.
pub const Binding = struct {
    value: api.Value,
    ty: TypeIdx,
    /// Addressable storage for a scalar parameter, spilled on first address-of.
    address: ?api.Value = null,
    /// The materialized composition this binding holds, if any (R31b).
    materialized: ?Materialized = null,
};

/// A statically known module-level `fn` a composition calls directly.
pub const DirectFn = struct {
    /// The callee's IR function index.
    fidx: api.FunctionIdx,
    /// The IR type of the callee's result.
    ret: api.TypeIdx,
    /// The semantic result type, which determines the hidden return-slot ABI.
    ret_ty: TypeIdx,
    /// The IR `function_value` type of the callee — the type of the fn
    /// value a call to it produces.
    fv_ty: api.TypeIdx,
};

/// One operand of a composition (R31): the function the expansion applies.
pub const Operand = union(enum) {
    /// A statically known module-level `fn`: the expansion calls it
    /// directly, with a null env (R31b).
    direct: DirectFn,
    /// A fn value: the expansion calls it through `call_ptr` (R16c).
    fn_value: struct {
        /// The operand's value: the address of its `{ fn_ptr, env_ptr }`
        /// record.
        value: api.Value,
        /// The IR `function_value` type of the value.
        fv_ty: api.TypeIdx,
        /// The IR type of the callee's result.
        ret: api.TypeIdx,
        /// The semantic result type, which determines the hidden return-slot ABI.
        ret_ty: TypeIdx,
        /// Visible parameter types, which determine aggregate argument classes.
        param_types: []const TypeIdx,
    },
};

/// One capture of a lifted composition closure (R31): how the lifted body
/// reads it back out of the env record.
pub const Capture = union(enum) {
    /// A statically known module-level `fn`: the lifted body calls it
    /// directly and it takes no env space (R31b).
    direct: DirectFn,
    /// A fn value captured by value: 16 bytes inline in the env record, and
    /// the body calls it through `call_ptr`.
    fn_value: struct {
        /// The IR `function_value` type of the captured fn.
        fv_ty: api.TypeIdx,
        /// The IR type of the captured fn's result.
        ret: api.TypeIdx,
        /// The semantic result type, which determines the hidden return-slot ABI.
        ret_ty: TypeIdx,
        /// Visible parameter types, which determine aggregate argument classes.
        param_types: []const TypeIdx,
    },
    /// A plain value: 8 bytes inline in the env record. The payload is the
    /// IR type of the captured value.
    value: api.TypeIdx,
};

/// Byte size of one capture in an env record: a fn value stores its 16-byte
/// record inline, a plain value one 8-byte slot, and a statically known fn
/// nothing at all — it is called directly and needs no env slot (R31b).
pub fn captureSize(cap: Capture) u64 {
    return switch (cap) {
        .direct => 0,
        .fn_value => api.fn_value_size,
        .value => 8,
    };
}

/// One capture at its creation site: the layout the lifted body expects and
/// the value the env record copies into it.
pub const EnvSlot = struct {
    capture: Capture,
    value: api.Value,
};

/// The body of a lifted composition closure (R31): the source expansion the
/// closure stands for, together with the capture layout its env record uses.
pub const CompositionBody = union(enum) {
    /// `compose(f, g)`: `|x| f(g(x))`.
    compose: struct { f: Capture, g: Capture },
    /// `curry(f)`: `|a| |b| f(a, b)`. The outer lifted function takes `a`
    /// and returns the inner closure.
    curry_outer: struct {
        f: Capture,
        /// The partially applied argument `a`, captured by the inner
        /// closure.
        a: Capture,
        /// The lifted function that takes `b` and calls `f(a, b)`.
        inner: api.FunctionIdx,
        /// The IR `function_value` type of the inner closure.
        inner_fv_ty: api.TypeIdx,
    },
    /// `curry(f)(a)`: `|b| f(a, b)`.
    curry_inner: struct { f: Capture, a: Capture },
    /// `uncurry(h)`: `|a, b| h(a)(b)`.
    uncurry: struct {
        h: Capture,
        /// The IR type of `h(a)(b)`'s result.
        ret: api.TypeIdx,
        /// The semantic type of `h(a)(b)`'s result.
        ret_ty: TypeIdx,
    },
};

/// A composition chain in the AST (R31): a prelude composition call
/// together with the arguments its result is applied to.
pub const CompositionChain = struct {
    /// The expansion shape of the root call.
    shape: prelude.Shape,
    /// The root call's own operands (`compose(f, g)` → `[f, g]`).
    operands: []const NodeIdx,
    /// The arguments the chain applies to the root's result, in evaluation
    /// order (`curry(f)(a)(b)` → `[a, b]`).
    applied: []const NodeIdx,
    /// The root call's node, whose type is the composition's result type.
    root: NodeIdx,
};

/// A composition a local holds, known statically to the lowerer (R31b).
///
/// A materialized composition is a closure whose body the lowerer wrote, so
/// applying it lowers to the expansion's own calls instead of a call through
/// the fn value — and the expansion's env record is built in the frame that
/// applies it, where it stays alive.
pub const Materialized = union(enum) {
    /// `curry(f)`: the value awaits its first argument. Applying it
    /// materializes the inner closure `|b| f(a, b)` at the application site.
    curry_outer: struct {
        /// The operand the expansion calls.
        f: Operand,
        /// The chain the composition came from: its root node carries the
        /// composition's result type.
        chain: CompositionChain,
    },
    /// `curry(f)(a)`: the value awaits its second argument. Applying it is a
    /// direct call to the lifted inner function with its env record.
    curry_inner: struct {
        /// The lifted inner function.
        fidx: api.FunctionIdx,
        /// The IR type of the call's result.
        ret: api.TypeIdx,
        /// The semantic result type, which determines the hidden return-slot ABI.
        ret_ty: TypeIdx,
        /// The inner closure's env record.
        env: api.Value,
    },
};

/// What a lowered function's body is. Pass 2 walks `all_functions` and emits
/// the body each entry names.
pub const FunctionBody = union(enum) {
    /// A declared `fn` (or a monomorphized instance): the declaration node.
    decl: NodeIdx,
    /// A declared `test`: the declaration node.
    test_decl: NodeIdx,
    /// A lifted closure literal: the closure node. Its captures come from
    /// the closure's inferred env list.
    closure: NodeIdx,
    /// A lifted composition expansion (R31).
    composition: CompositionBody,
};

const LoweringRegistry = struct {
    fn_by_node: std.AutoHashMapUnmanaged(NodeIdx, api.FunctionIdx) = .empty,
    param_types_by_fn: std.AutoHashMapUnmanaged(api.FunctionIdx, []const TypeIdx) = .empty,
    global_by_node: std.AutoHashMapUnmanaged(NodeIdx, api.GlobalIdx) = .empty,

    pub fn create(gpa: Allocator) !*LoweringRegistry {
        const registry = try gpa.create(LoweringRegistry);
        registry.* = .{};
        return registry;
    }

    pub fn destroy(self: *LoweringRegistry, gpa: Allocator) void {
        self.fn_by_node.deinit(gpa);
        var signatures = self.param_types_by_fn.valueIterator();
        while (signatures.next()) |param_types| gpa.free(param_types.*);
        self.param_types_by_fn.deinit(gpa);
        self.global_by_node.deinit(gpa);
        gpa.destroy(self);
    }
};

pub const Lowerer = struct {
    gpa: Allocator,
    arena: *AstArena,
    source: []const u8,
    type_pool: *TypePool,
    diagnostics: *diag.Diagnostics,
    checker: *typecheck_mod.TypeChecker,
    ctx: *api.Context,
    strings: string_mod.LiteralPool,

    void_ty: api.TypeIdx,
    bool_ty: api.TypeIdx,
    i8_ty: api.TypeIdx,
    i16_ty: api.TypeIdx,
    i32_ty: api.TypeIdx,
    i64_ty: api.TypeIdx,
    u8_ty: api.TypeIdx,
    u16_ty: api.TypeIdx,
    u32_ty: api.TypeIdx,
    u64_ty: api.TypeIdx,
    f32_ty: api.TypeIdx,
    f64_ty: api.TypeIdx,
    ptr_ty: api.TypeIdx,

    registry: *LoweringRegistry,
    owns_registry: bool,
    module_id: ?u32,
    entry_source_id: ?ast.SourceId,
    /// Function whose body is currently being lowered.
    current_fn: ?api.FunctionIdx = null,
    /// The lowered functions in creation order, for body lowering. Closure and
    /// composition lifting appends entries during body lowering, so this list
    /// is walked by index and the lifted bodies are lowered in the same pass.
    all_functions: std.ArrayListUnmanaged(struct { body: FunctionBody, idx: api.FunctionIdx }),
    /// Source-order counter for unique lifted-closure function names.
    closure_counter: u32 = 0,
    /// Source-order counter for unique lifted-composition function names.
    composition_counter: u32 = 0,

    /// Function parameters of the current function: name -> binding.
    params: std.StringHashMapUnmanaged(Binding),
    /// Mutable locals of the current function: name -> binding (slot pointer).
    locals: std.StringHashMapUnmanaged(Binding),
    /// Shadowed bindings for scope-aware local binding.
    shadows: std.ArrayListUnmanaged(struct { name: []const u8, prev: ?Binding }),
    /// Deferred expressions, innermost scope last.
    pending_defers: std.ArrayListUnmanaged(NodeIdx),
    /// Runtime handles for active regions, innermost last.
    active_regions: std.ArrayListUnmanaged(api.Value),
    /// Active loops, innermost last.
    loop_targets: std.ArrayListUnmanaged(LoopTarget),
    /// The composition the expression being lowered materialized, if any
    /// (R31b). The binding that holds it picks it up.
    pending_materialized: ?Materialized = null,
    test_mode: bool = false,
    test_counter: u32 = 0,
    test_names: std.ArrayListUnmanaged([]const u8) = .empty,
    test_fns: std.ArrayListUnmanaged(api.FunctionIdx) = .empty,
    current_test_failed_ptr: ?api.Value = null,

    block_terminated: bool = false,
    current_block: api.BasicBlockIdx = @fromBackingInt(@intCast(0)),
    /// The hidden return-slot parameter for the current function when its
    /// aggregate result is larger than 16 bytes. Set during body setup and
    /// read by `lowerReturn`/`defaultRet` (docs/semantics.md §3.5 R55).
    sret_slot: ?api.Value = null,
    /// The return type of the current function when sret is active.
    sret_ty: ?TypeIdx = null,
    /// Semantic return type of the function whose body is being lowered.
    /// Propagation uses it to choose between an enum return and a unit return.
    current_ret_ty: TypeIdx,

    pub fn init(
        gpa: Allocator,
        arena: *AstArena,
        source: []const u8,
        type_pool: *TypePool,
        diagnostics: *diag.Diagnostics,
        checker: *typecheck_mod.TypeChecker,
        ctx: *api.Context,
        test_mode: bool,
    ) !Lowerer {
        const registry = try LoweringRegistry.create(gpa);
        errdefer registry.destroy(gpa);
        return initWithRegistry(gpa, arena, source, type_pool, diagnostics, checker, ctx, test_mode, registry, true, null, null);
    }

    pub fn initWithRegistry(
        gpa: Allocator,
        arena: *AstArena,
        source: []const u8,
        type_pool: *TypePool,
        diagnostics: *diag.Diagnostics,
        checker: *typecheck_mod.TypeChecker,
        ctx: *api.Context,
        test_mode: bool,
        registry: *LoweringRegistry,
        owns_registry: bool,
        module_id: ?u32,
        entry_source_id: ?ast.SourceId,
    ) !Lowerer {
        var self = Lowerer{
            .gpa = gpa,
            .arena = arena,
            .source = source,
            .type_pool = type_pool,
            .diagnostics = diagnostics,
            .checker = checker,
            .ctx = ctx,
            .strings = undefined,
            .void_ty = try ctx.voidType(),
            .bool_ty = try ctx.boolType(),
            .i8_ty = try ctx.intType(true, 8),
            .i16_ty = try ctx.intType(true, 16),
            .i32_ty = try ctx.intType(true, 32),
            .i64_ty = try ctx.intType(true, 64),
            .u8_ty = try ctx.intType(false, 8),
            .u16_ty = try ctx.intType(false, 16),
            .u32_ty = try ctx.intType(false, 32),
            .u64_ty = try ctx.intType(false, 64),
            .f32_ty = try ctx.floatType(.f32),
            .f64_ty = try ctx.floatType(.f64),
            .ptr_ty = undefined,
            .registry = registry,
            .owns_registry = owns_registry,
            .module_id = module_id,
            .entry_source_id = entry_source_id,
            .all_functions = .empty,
            .params = .empty,
            .locals = .empty,
            .shadows = .empty,
            .pending_defers = .empty,
            .active_regions = .empty,
            .loop_targets = .empty,
            .test_mode = test_mode,
            .current_ret_ty = checker.void_ty,
        };
        self.ptr_ty = try ctx.ptrType(self.i64_ty);
        self.strings = string_mod.LiteralPool.initModule(gpa, ctx, module_id);
        return self;
    }

    pub fn deinit(self: *Lowerer) void {
        if (self.owns_registry) self.registry.destroy(self.gpa);
        self.all_functions.deinit(self.gpa);
        self.test_names.deinit(self.gpa);
        self.test_fns.deinit(self.gpa);
        self.params.deinit(self.gpa);
        self.locals.deinit(self.gpa);
        self.shadows.deinit(self.gpa);
        self.pending_defers.deinit(self.gpa);
        self.active_regions.deinit(self.gpa);
        self.loop_targets.deinit(self.gpa);
        self.strings.deinit();
    }

    /// Lower the entire checked module into `ctx`.
    pub fn run(self: *Lowerer) !void {
        try self.declareModule();
        try self.lowerBodies();
        if (self.test_mode) try self.generateTestMain();
    }

    pub fn declareModule(self: *Lowerer) !void {
        return fns.declareModule(self);
    }

    pub fn lowerBodies(self: *Lowerer) !void {
        return fns.lowerBodies(self);
    }

    // ========================================================================
    // Declarations
    // ========================================================================

    pub fn isEntryMainDecl(self: *Lowerer, decl_idx: NodeIdx) bool {
        return fns.isEntryMainDecl(self, decl_idx);
    }

    pub fn moduleSymbol(self: *Lowerer, name: []const u8) ![]u8 {
        return fns.moduleSymbol(self, name);
    }

    pub fn createGlobal(self: *Lowerer, decl_idx: NodeIdx) !void {
        return fns.createGlobal(self, decl_idx);
    }

    pub fn appendGlobalWord(self: *Lowerer, bytes: *std.ArrayList(u8), word: u64) !void {
        return fns.appendGlobalWord(self, bytes, word);
    }

    pub fn constantSyntaxNode(self: *Lowerer, node_idx: NodeIdx) *const Node {
        return fns.constantSyntaxNode(self, node_idx);
    }

    /// Append one value in the compiler's static-data layout. Every scalar and
    /// aggregate field occupies an eight-byte slot, matching local storage.

    pub fn appendGlobalConstant(self: *Lowerer,  value: ComptimeValue, ty: TypeIdx, bytes: *std.ArrayList(u8), relocations: *std.ArrayList(api.GlobalDataRelocation), ) !bool {
        return fns.appendGlobalConstant(self, value, ty, bytes, relocations);
    }

    pub fn globalDecl(self: *Lowerer, name: []const u8) ?NodeIdx {
        return fns.globalDecl(self, name);
    }

    pub fn globalAddress(self: *Lowerer, decl_idx: NodeIdx, use_idx: NodeIdx) !api.Value {
        return fns.globalAddress(self, decl_idx, use_idx);
    }

    /// Create an internal function and record its visible signature. Small
    /// aggregates occupy one parameter per eight-byte class; larger aggregates
    /// occupy one pointer parameter. Hidden env and return slots precede them.

    pub fn createFunction(self: *Lowerer, decl_idx: NodeIdx, name: []const u8) !api.FunctionIdx {
        return fns.createFunction(self, decl_idx, name);
    }

    pub fn createTestFunction(self: *Lowerer, decl_idx: NodeIdx, name: []const u8) !api.FunctionIdx {
        return fns.createTestFunction(self, decl_idx, name);
    }

    /// Create the function of one monomorphized instance (R21 step 4).
    ///
    /// The instance's symbol is the mangled name `<base>__<args>` (R22) and
    /// its body is the clone the checker type-checked with the type
    /// arguments bound (R21 step 2). An instance is never `main`, so it
    /// always carries the hidden env parameter.

    pub fn lowerFunctionBody(self: *Lowerer, body: FunctionBody, fidx: api.FunctionIdx) !void {
        return fns.lowerFunctionBody(self, body, fidx);
    }

    pub fn buildStringLiteral(self: *Lowerer, bytes: []const u8) !api.Value {
        const global = try self.strings.globalFor(bytes);
        const repr = try self.ctx.buildAllocaBytes(self.ptr_ty, slice_size);
        const data = try self.ctx.buildGlobalAddr(self.ptr_ty, global);
        const data_addr = try self.ctx.buildPtrAdd(self.ptr_ty, repr, try self.ctx.buildIntConst(self.i64_ty, @intCast(slice_data_offset)));
        _ = try self.ctx.buildStore(self.ptr_ty, data_addr, data);
        const len_addr = try self.ctx.buildPtrAdd(self.ptr_ty, repr, try self.ctx.buildIntConst(self.i64_ty, @intCast(slice_len_offset)));
        _ = try self.ctx.buildStore(self.i64_ty, len_addr, try self.ctx.buildIntConst(self.i64_ty, @intCast(bytes.len)));
        return repr;
    }

    /// Terminate a match's no-arm path through the runtime panic contract. The
    /// trap is only a backend safeguard for the extern declaration's void type:
    /// `wfr_std_panic` writes the message and exits before it can execute.

    pub fn generateTestMain(self: *Lowerer) !void {
        return fns.generateTestMain(self);
    }

    /// Emit the fallthrough return for a body that did not terminate: a void
    /// function returns nothing, a large aggregate zeroes its caller-provided
    /// slot, and anything else returns a zero value.

    /// Lower a lifted closure body (docs/semantics.md §6.2: the uniform
    /// env-first ABI). Visible parameters arrive as hidden argument slots
    /// 1..n; the env record address is argument 0. Each capture is copied out
    /// of the record into a stack slot, so the body sees ordinary locals — a
    /// captured `mut` binding is mutable inside its copy and never aliases
    /// the outer binding (R8d). A fn-value capture is stored inline as two
    /// words, so it is copied back out into a fresh 16-byte record.
    pub fn lowerLiftedBody(self: *Lowerer, closure_node: NodeIdx) !void {
        const cl = self.arena.get(closure_node).closure;
        const ret_ty = self.type_pool.get(self.exprType(closure_node)).function.return_type;
        const visible_start = try self.configureLiftedReturn(ret_ty);

        var param_cursor = visible_start;
        for (cl.params.indices) |param_idx| {
            const param = self.arena.get(param_idx);
            const param_ty = self.checker.nodeType(param_idx);
            const param_value = try self.materializeParam(param_ty, &param_cursor);
            try self.params.put(self.gpa, self.nameSlice(param.param.name), .{
                .value = param_value,
                .ty = param_ty,
            });
        }

        const env_ptr = self.ctx.getParam(0);
        var offset: u64 = 0;
        for (cl.env.indices) |decl_idx| {
            const cap_ty = try self.captureType(decl_idx);
            const name = self.captureName(decl_idx);
            const slot_addr = try self.ctx.buildPtrAdd(
                self.ptr_ty,
                env_ptr,
                try self.ctx.buildIntConst(self.i64_ty, @intCast(offset)),
            );
            if (self.type_pool.get(cap_ty) == .function) {
                const record = try self.ctx.buildAllocaBytes(self.ptr_ty, api.fn_value_size);
                const word0 = try self.ctx.buildLoad(self.i64_ty, slot_addr);
                _ = try self.ctx.buildStore(self.i64_ty, record, word0);
                const src1 = try self.ctx.buildPtrAdd(self.ptr_ty, slot_addr, try self.ctx.buildIntConst(self.i64_ty, 8));
                const word1 = try self.ctx.buildLoad(self.i64_ty, src1);
                const dst1 = try self.ctx.buildPtrAdd(self.ptr_ty, record, try self.ctx.buildIntConst(self.i64_ty, 8));
                _ = try self.ctx.buildStore(self.i64_ty, dst1, word1);
                try self.bindLocal(name, record, cap_ty);
            } else {
                const captured = try self.ctx.buildLoad(self.i64_ty, slot_addr);
                const slot = try self.ctx.buildAllocaBytes(self.ptr_ty, 8);
                _ = try self.ctx.buildStore(self.i64_ty, slot, captured);
                try self.bindLocal(name, slot, cap_ty);
            }
            offset += self.envFieldSize(cap_ty);
        }

        const body = cl.body;
        if (self.arena.get(body).* == .block) {
            const val = try self.lowerBlockValue(self.arena.get(body).block);
            if (!self.block_terminated) {
                if (self.type_pool.get(ret_ty) == .void) {
                    _ = try self.ctx.buildRetVoid();
                } else if (self.tailPropagateVariant(body, ret_ty)) |svi| {
                    // A tail `?` in a block-bodied closure: the checker pairs
                    // it with the closure's return type only in the expression
                    // form; for a block, the propagate is lowered as a statement
                    // expression in lowerBlockValue and returns the success
                    // payload value, so re-wrap it like the expression form.
                    const wrapped = try self.lowerVariantInitValues(svi, &.{val});
                    try self.returnValue(wrapped, ret_ty);
                } else {
                    try self.returnValue(val, ret_ty);
                }
                self.terminated();
            }
        } else {
            // Expression-body shorthand: the body's value is the return value.
            const val = try self.lowerExpr(body);
            if (!self.block_terminated) {
                if (self.type_pool.get(ret_ty) == .void) {
                    _ = try self.ctx.buildRetVoid();
                } else if (self.tailPropagateVariant(body, ret_ty)) |svi| {
                    // A tail `?` whose propagated enum is the closure's
                    // return type (the checker accepts this only then): the
                    // propagate expression's value is the success payload,
                    // so the implicit return re-wraps it into the return
                    // enum's success variant. The error path of `?` already
                    // returned the rebuilt enum itself.
                    const wrapped = try self.lowerVariantInitValues(svi, &.{val});
                    try self.returnValue(wrapped, ret_ty);
                } else {
                    try self.returnValue(val, ret_ty);
                }
                self.terminated();
            }
        }
        if (!self.block_terminated) {
            try self.defaultRet(ret_ty);
        }
    }

    /// The success variant of `ret_ty` when `body` is a tail `x?` propagating
    /// that very enum, else null. The checker pairs a tail propagate
    /// expression with the closure's return type at type time (R27a), so the
    /// success payload is re-wrapped into this variant to form the implicit
    /// return of an expression-bodied closure.

    // ========================================================================
    // Statements
    // ========================================================================

    pub fn lowerStmt(self: *Lowerer, node_idx: NodeIdx) anyerror!void {
        return flow.lowerStmt(self, node_idx);
    }

    pub fn lowerLoopControl(self: *Lowerer, node_idx: NodeIdx, control: LoopControl, label: ?StringRef) !void {
        return flow.lowerLoopControl(self, node_idx, control, label);
    }

    pub fn lowerBlock(self: *Lowerer, stmts: NodeList) anyerror!void {
        return flow.lowerBlock(self, stmts);
    }

    /// Emit pending defers from index `marker` onward, last first.

    /// Emit pending defers from index `marker` onward, last first, without
    /// consuming them. An early-return path (the error branch of `?`) must run
    /// the defers it unwinds, but the enclosing block keeps them for its own
    /// exit, so the list is left intact.

    /// Reset every region unwound by an early exit, innermost first. Normal
    /// region exits emit their own reset after the body's pending defers.

    pub fn popLocalScope(self: *Lowerer, marker: usize) !void {
        return flow.popLocalScope(self, marker);
    }

    pub fn bindLocal(self: *Lowerer, name: []const u8, slot: api.Value, ty: TypeIdx) !void {
        return flow.bindLocal(self, name, slot, ty);
    }

    /// Bind a local, recording the materialized composition it holds, if any
    /// (R31b).

    pub fn lowerLet(self: *Lowerer, node_idx: NodeIdx) !void {
        return flow.lowerLet(self, node_idx);
    }

    /// Whether the value representation is the address of its storage rather
    /// than a scalar loaded into one SSA slot.
    pub fn isAggregateValue(self: *Lowerer, ty: TypeIdx) bool {
        return call_abi.isAggregateValue(self.type_pool, ty);
    }

    /// Byte size of an aggregate type (struct/enum/string/array/slice), or 8 for scalars.
    pub fn aggregateByteSize(self: *Lowerer, ty: TypeIdx) u64 {
        return call_abi.aggregateByteSize(self.arena, self.type_pool, ty);
    }

    /// Large aggregates are returned through caller-owned hidden storage.
    /// Smaller aggregates retain the pointer-shaped return and are copied into
    /// caller-owned storage immediately after the call.
    pub fn needsSret(self: *Lowerer, ty: TypeIdx) bool {
        return call_abi.needsSret(self.arena, self.type_pool, ty);
    }

    /// Number of machine argument slots used by one visible parameter. An
    /// aggregate of at most 16 bytes is split into eight-byte register classes;
    /// a larger aggregate is passed as a pointer to a caller-owned copy.
    pub fn abiParamCount(self: *Lowerer, ty: TypeIdx) u32 {
        return call_abi.abiParamCount(self.arena, self.type_pool, ty);
    }

    /// Reconstruct a by-value parameter in callee-owned storage. Small
    /// aggregates arrive as individual words; large ones already name the
    /// caller's independent argument copy and need no second copy here.
    pub fn materializeParam(self: *Lowerer, ty: TypeIdx, cursor: *u32) !api.Value {
        const count = self.abiParamCount(ty);
        defer cursor.* += count;
        if (!self.isAggregateValue(ty) or self.aggregateByteSize(ty) > inline_aggregate_limit) {
            return self.ctx.getParam(cursor.*);
        }

        const slot = try self.allocVarSlot(ty);
        var word: u32 = 0;
        while (word < count) : (word += 1) {
            const value = self.ctx.getParam(cursor.* + word);
            if (word == 0) {
                _ = try self.ctx.buildStore(self.i64_ty, slot, value);
            } else {
                const offset = try self.ctx.buildIntConst(self.i64_ty, @as(i64, word) * 8);
                const address = try self.ctx.buildPtrAdd(self.ptr_ty, slot, offset);
                _ = try self.ctx.buildStore(self.i64_ty, address, value);
            }
        }
        return slot;
    }

    pub fn currentParamType(self: *Lowerer, index: usize) TypeIdx {
        const fidx = self.current_fn orelse unreachable;
        const param_types = self.registry.param_types_by_fn.get(fidx) orelse unreachable;
        std.debug.assert(index < param_types.len);
        return param_types[index];
    }

    pub fn allocVarSlot(self: *Lowerer, ty: TypeIdx) !api.Value {
        const size: u32 = switch (self.type_pool.get(ty)) {
            .struct_type => |decl_node| structSize(self.arena, decl_node),
            // An applied struct has the layout of its declaration (R20c).
            .applied_struct => |a| structSize(self.arena, a.decl),
            .enum_type, .applied_enum => 16,
            .slice => 16,
            .function => api.fn_value_size,
            .array => @max(8, @as(u32, @intCast(self.aggregateByteSize(ty)))),
            .applied_fn => |a| blk: {
                _ = a;
                break :blk api.fn_value_size;
            },
            else => 8,
        };
        return self.ctx.buildAllocaBytes(self.ptr_ty, size);
    }

    /// Copy an aggregate into independent destination storage. Two-slot and
    /// smaller values stay on the direct slot path; larger values make one
    /// external runtime call with the full byte length.
    pub fn copyAggregate(self: *Lowerer, dst: api.Value, src: api.Value, ty: TypeIdx) !void {
        const size = self.aggregateByteSize(ty);
        if (size > inline_aggregate_limit) {
            const len = try self.ctx.buildIntConst(self.i64_ty, @intCast(size));
            _ = try self.ctx.buildExternCall("wfr_std_memcpy", self.i64_ty, &.{ dst, src, len });
            return;
        }

        var offset: u64 = 0;
        while (offset < size) : (offset += 8) {
            const src_addr = try self.ctx.buildPtrAdd(
                self.ptr_ty,
                src,
                try self.ctx.buildIntConst(self.i64_ty, @intCast(offset)),
            );
            const loaded = try self.ctx.buildLoad(self.i64_ty, src_addr);
            const dst_addr = try self.ctx.buildPtrAdd(
                self.ptr_ty,
                dst,
                try self.ctx.buildIntConst(self.i64_ty, @intCast(offset)),
            );
            _ = try self.ctx.buildStore(self.i64_ty, dst_addr, loaded);
        }
    }

    /// Zero all storage for an aggregate, using the same inline/bulk boundary
    /// as aggregate copies.
    pub fn zeroAggregate(self: *Lowerer, dst: api.Value, ty: TypeIdx) !void {
        const size = self.aggregateByteSize(ty);
        if (size > inline_aggregate_limit) {
            const zero = try self.ctx.buildIntConst(self.i64_ty, 0);
            const len = try self.ctx.buildIntConst(self.i64_ty, @intCast(size));
            _ = try self.ctx.buildExternCall("wfr_std_memset", self.i64_ty, &.{ dst, zero, len });
            return;
        }

        var offset: u64 = 0;
        while (offset < size) : (offset += 8) {
            const dst_addr = try self.ctx.buildPtrAdd(
                self.ptr_ty,
                dst,
                try self.ctx.buildIntConst(self.i64_ty, @intCast(offset)),
            );
            _ = try self.ctx.buildStore(self.i64_ty, dst_addr, try self.ctx.buildIntConst(self.i64_ty, 0));
        }
    }

    /// Give every aggregate call result storage owned by the caller. Large
    /// results already occupy the hidden slot; small results arrive as a
    /// pointer into the callee's frame and must be copied before another call
    /// can reuse that frame.
    pub fn ownCallResult(self: *Lowerer, value: api.Value, ret_ty: TypeIdx) !api.Value {
        if (!self.isAggregateValue(ret_ty) or self.needsSret(ret_ty)) return value;
        const owned = try self.allocVarSlot(ret_ty);
        try self.copyAggregate(owned, value, ret_ty);
        return owned;
    }

    /// Append visible arguments in the internal register-class ABI. Small
    /// aggregates contribute their words directly. A large aggregate is copied
    /// before its address crosses the call boundary, so callee mutation cannot
    /// alias the caller's value.
    pub fn appendAbiArgs(
        self: *Lowerer,
        vals: *std.ArrayList(api.Value),
        args: []const api.Value,
        param_types: []const TypeIdx,
    ) !void {
        std.debug.assert(args.len == param_types.len);
        for (args, param_types) |arg, param_ty| {
            if (!self.isAggregateValue(param_ty)) {
                try vals.append(self.gpa, arg);
                continue;
            }

            const size = self.aggregateByteSize(param_ty);
            if (size > inline_aggregate_limit) {
                const copy = try self.allocVarSlot(param_ty);
                try self.copyAggregate(copy, arg, param_ty);
                try vals.append(self.gpa, copy);
                continue;
            }

            const count = self.abiParamCount(param_ty);
            var word: u32 = 0;
            while (word < count) : (word += 1) {
                if (word == 0) {
                    try vals.append(self.gpa, try self.ctx.buildLoad(self.i64_ty, arg));
                } else {
                    const offset = try self.ctx.buildIntConst(self.i64_ty, @as(i64, word) * 8);
                    const address = try self.ctx.buildPtrAdd(self.ptr_ty, arg, offset);
                    try vals.append(self.gpa, try self.ctx.buildLoad(self.i64_ty, address));
                }
            }
        }
    }

    /// Call an internal function with its explicit env argument, if it has one.
    /// The hidden return slot follows env and precedes all visible arguments.
    pub fn buildInternalCall(
        self: *Lowerer,
        fidx: api.FunctionIdx,
        ret_ty: TypeIdx,
        env: ?api.Value,
        args: []const api.Value,
    ) !api.Value {
        var vals = std.ArrayList(api.Value).empty;
        defer vals.deinit(self.gpa);
        if (env) |value| try vals.append(self.gpa, value);
        if (self.needsSret(ret_ty)) {
            try vals.append(self.gpa, try self.allocVarSlot(ret_ty));
        }
        const param_types = self.registry.param_types_by_fn.get(fidx) orelse unreachable;
        try self.appendAbiArgs(&vals, args, param_types);
        const result = try self.ctx.buildCall(fidx, self.irTypeFor(ret_ty), vals.items);
        return self.ownCallResult(result, ret_ty);
    }

    /// Call a fn value. `call_ptr` supplies env as argument zero, so its first
    /// explicit argument is the hidden return slot when one is required.
    pub fn buildIndirectCall(
        self: *Lowerer,
        callee: api.Value,
        ret_ty: TypeIdx,
        param_types: []const TypeIdx,
        args: []const api.Value,
    ) !api.Value {
        var vals = std.ArrayList(api.Value).empty;
        defer vals.deinit(self.gpa);
        if (self.needsSret(ret_ty)) {
            try vals.append(self.gpa, try self.allocVarSlot(ret_ty));
        }
        try self.appendAbiArgs(&vals, args, param_types);
        const result = try self.ctx.buildCallPtr(self.irTypeFor(ret_ty), callee, vals.items);
        return self.ownCallResult(result, ret_ty);
    }

    /// Set up the hidden return slot of a lifted function and return the first
    /// visible parameter index. Lifted functions always have env at slot zero.
    pub fn configureLiftedReturn(self: *Lowerer, ret_ty: TypeIdx) !u32 {
        self.current_ret_ty = ret_ty;
        if (!self.needsSret(ret_ty)) return 1;
        self.sret_slot = self.ctx.getParam(1);
        self.sret_ty = ret_ty;
        return 2;
    }

    /// Return a non-void value through the current function's ABI.

    pub fn lowerReturn(self: *Lowerer, r: anytype) !void {
        return flow.lowerReturn(self, r);
    }

    // ========================================================================
    // Control flow
    // ========================================================================

    pub fn lowerIf(self: *Lowerer, node_idx: NodeIdx) !void {
        return flow.lowerIf(self, node_idx);
    }

    /// Lower an `if` in expression position: branches contribute values to a
    /// phi at the merge block. Branches that terminate (return) do not
    /// contribute an incoming edge. Void-typed ifs fall back to statement
    /// lowering.

    /// Evaluate a branch body in expression position: blocks yield their last
    /// expression, other nodes lower as expressions.

    pub fn lowerWhile(self: *Lowerer, node_idx: NodeIdx) !void {
        return flow.lowerWhile(self, node_idx);
    }

    pub fn lowerForRange(self: *Lowerer, node_idx: NodeIdx) !void {
        return flow.lowerForRange(self, node_idx);
    }

    /// `for x in iterable` walks Strings by byte and arrays/slices by their
    /// element stride. The loop bound and data pointer are evaluated once.

    pub fn loadSliceData(self: *Lowerer, slice: api.Value) !api.Value {
        return flow.loadSliceData(self, slice);
    }

    pub fn loadSliceLen(self: *Lowerer, slice: api.Value) !api.Value {
        return flow.loadSliceLen(self, slice);
    }

    pub fn lowerForEachSequence(self: *Lowerer, fe: anytype, data: api.Value, len: api.Value, elem_ty: TypeIdx, elem_size: u64) !void {
        return flow.lowerForEachSequence(self, fe, data, len, elem_ty, elem_size);
    }

    /// `obj[index]` reads one element; `obj[a..b]` creates a slice view.

    pub fn emitTrapUnless(self: *Lowerer, condition: api.Value) !void {
        return flow.emitTrapUnless(self, condition);
    }

    pub fn lowerIndexAddr(self: *Lowerer, node_idx: NodeIdx, ia: anytype) !?api.Value {
        return flow.lowerIndexAddr(self, node_idx, ia);
    }

    pub fn lowerSlice(self: *Lowerer, node_idx: NodeIdx, ia: anytype) !api.Value {
        return flow.lowerSlice(self, node_idx, ia);
    }

    pub fn lowerMatch(self: *Lowerer, node_idx: NodeIdx) !void {
        return flow.lowerMatch(self, node_idx);
    }

    /// Lower a match in expression position (value-producing arms).

    /// Whether a type is an enum, generic or not. An applied enum has the
    /// layout of the declaration it was instantiated from (R2a), so both lower
    /// the same way.

    pub fn matchIntValue(self: *Lowerer, pattern_idx: NodeIdx) ?i64 {
        return flow.matchIntValue(self, pattern_idx);
    }

    /// Return source arms sorted into contiguous value order when a table is
    /// both profitable and semantics-preserving. Guards and wildcards retain
    /// the ordinary compare ladder.

    pub fn lowerDenseMatchInt(self: *Lowerer, node_idx: NodeIdx, scrutinee: api.Value, want_value: bool, dense: []const DenseIntArm) !api.Value {
        return flow.lowerDenseMatchInt(self, node_idx, scrutinee, want_value, dense);
    }

    /// Integer-literal match: a dense unguarded run uses a table; other matches
    /// use an icmp chain. A `_` pattern matches every value, and a guard decides
    /// whether a matched arm runs.

    /// Enum match: compare the tag byte, then bind the matched variant's
    /// payload identifiers for the arm body. A `_` pattern matches every
    /// variant, and a guard decides whether a matched arm runs. Returns an
    /// expression value when the match is in expression position.

    /// Whether a match pattern is the `_` wildcard.

    /// Resolve a match arm pattern to an enum variant (either a bare variant
    /// name or a `Variant(...)` call), reporting an error when neither fits.

    // ========================================================================
    // Expressions
    // ========================================================================

    pub fn lowerExpr(self: *Lowerer, node_idx: NodeIdx) !api.Value {
        return flow.lowerExpr(self, node_idx);
    }

    pub fn lowerBlockValue(self: *Lowerer, b: anytype) !api.Value {
        return flow.lowerBlockValue(self, b);
    }

    /// Activate a runtime arena for the dynamic extent of `body`. All runtime
    /// allocations, including those in callees, join this arena until its
    /// reset. The body's defers run while the arena is still active.

    /// Lower `operand as T` (docs/semantics.md R52/R52a) to the conversion
    /// opcodes. Numeric conversions preserve values, while pointer conversions
    /// and equal-width scalar bitcasts preserve their raw slot bits.

    /// IR float width behind a semantic float kind: `f16` shares the `f64`
    /// representation, so both are 64 bits wide in the IR.

    /// Lower `x?` (R28): load the operand's tag, branch to a propagate block on
    /// the error variant and to an ok block otherwise. In an enum-returning
    /// function the propagate block rebuilds and returns that enum; in a void
    /// function it discards the error and returns unit. Both paths run the
    /// cleanup they unwind. The ok block loads the success payload, which is
    /// the value of the expression. The propagate path terminates, so no phi
    /// is needed.

    pub fn lowerChar(self: *Lowerer, ref: StringRef) !api.Value {
        return flow.lowerChar(self, ref);
    }

    pub fn lowerString(self: *Lowerer, ref: StringRef) !api.Value {
        return flow.lowerString(self, ref);
    }

    pub fn lowerIdentifier(self: *Lowerer, node_idx: NodeIdx, id: StringRef) !api.Value {
        return flow.lowerIdentifier(self, node_idx, id);
    }

    pub fn lowerBinary(self: *Lowerer, node_idx: NodeIdx, b: anytype) !api.Value {
        return flow.lowerBinary(self, node_idx, b);
    }

    /// Byte-slice concatenation produces a runtime-owned descriptor and data
    /// allocation. Ordering and equality compare contents lexicographically,
    /// never the addresses of the two descriptors.

    /// Pointer offsets are measured in elements, while Tungsten `ptr_add`
    /// consumes a byte offset. Use the same storage stride as checked indexing.

    pub fn lowerCompare(self: *Lowerer, sem: SemType, ir_ty: api.TypeIdx, op: BinaryOp, lhs: api.Value, rhs: api.Value) !api.Value {
        return flow.lowerCompare(self, sem, ir_ty, op, lhs, rhs);
    }

    pub fn lowerLogicalAnd(self: *Lowerer, b: anytype) !api.Value {
        return flow.lowerLogicalAnd(self, b);
    }

    pub fn lowerLogicalOr(self: *Lowerer, b: anytype) !api.Value {
        return flow.lowerLogicalOr(self, b);
    }

    /// Packed array/slice elements and dereferenced byte pointers need a
    /// narrow memory access. Ordinary locals still use full-slot stores so
    /// signed narrow locals retain their canonical extended representation.

    pub fn lowerAssign(self: *Lowerer, node_idx: NodeIdx, b: anytype) !api.Value {
        return flow.lowerAssign(self, node_idx, b);
    }

    /// Load through a reference. Aggregate pointees already use their block
    /// address as the value representation; scalar pointees are loaded from it.

    pub fn lowerUnary(self: *Lowerer, node_idx: NodeIdx, u: anytype) !api.Value {
        return flow.lowerUnary(self, node_idx, u);
    }

    /// Address-of uses the operand's storage, never the temporary produced by
    /// reading it. Scalar parameters are SSA values, so their first address-of
    /// spills them to one cached slot; subsequent references alias that slot.

    pub fn moduleFieldSymbol(self: *Lowerer, func: NodeIdx) ?scope_mod.Symbol {
        return calls.moduleFieldSymbol(self, func);
    }

    pub fn lowerModuleFieldCall(self: *Lowerer,  node_idx: NodeIdx, sym: scope_mod.Symbol, args: []const NodeIdx, piped: ?NodeIdx, hole: ?usize, ) !api.Value {
        return calls.lowerModuleFieldCall(self, node_idx, sym, args, piped, hole);
    }

    fn lowerCallPiped(self: *Lowerer, node_idx: NodeIdx, func: NodeIdx, args: []const NodeIdx, piped: ?NodeIdx, hole: ?usize) !api.Value {
        return calls.lowerCallPiped(self, node_idx, func, args, piped, hole);
    }

    pub fn lowerCall(self: *Lowerer, node_idx: NodeIdx, c: anytype) !api.Value {
        return calls.lowerCall(self, node_idx, c);
    }

    /// Lower a call, optionally with a piped value (R30): `piped` replaces the
    /// `_` hole at `hole`, or is prepended as argument 0 when there is no hole.

    /// Lower a call to a monomorphized instance: a direct call to the
    /// instance's function, with a null env in the hidden argument slot
    /// (R14a — an instance never captures anything).

    /// Lower a call through a fn value: the callee expression is a `{ fn_ptr,
    /// env_ptr }` record and the call goes through `call_ptr`, which marshals
    /// the record's env as the callee's hidden argument 0 (R14b/R16c). This
    /// covers a local holding a closure, a curried `f(x)(y)`, a fn value in a
    /// struct field, and a pipeline into a bare fn value.

    /// Lower a bare function name in value position (the resolver rewrote it
    /// to `fn_ref`): pair the function's address with a null env into a fn
    /// value (R3a — non-capturing callees ignore the env slot, R14).

    /// Allocate in the region enclosing every region active at this literal
    /// site. If the caller has an active region, the allocation belongs to that
    /// caller-owned arena; otherwise it uses the ordinary non-region allocator.
    pub fn buildOuterAllocation(self: *Lowerer, ty: api.TypeIdx, size: u64) !api.Value {
        const size_value = try self.ctx.buildIntConst(self.u64_ty, @intCast(size));
        const levels = try self.ctx.buildIntConst(self.u64_ty, @intCast(self.active_regions.items.len));
        return self.ctx.buildExternCall("wfr_std_region_alloc_outer", ty, &.{ size_value, levels });
    }

    pub fn buildOuterEnvRecord(self: *Lowerer, fields: []const api.EnvField, captures: NodeList) !api.Value {
        if (fields.len == 0) return .none;
        std.debug.assert(fields.len == captures.indices.len);

        var size: u64 = 0;
        for (captures.indices) |decl_idx| size += self.envFieldSize(try self.captureType(decl_idx));
        const env = try self.buildOuterAllocation(self.ptr_ty, size);

        var offset: u64 = 0;
        for (fields, captures.indices) |field, decl_idx| {
            const cap_ty = try self.captureType(decl_idx);
            const slot = if (offset == 0)
                env
            else
                try self.ctx.buildPtrAdd(self.ptr_ty, env, try self.ctx.buildIntConst(self.i64_ty, @intCast(offset)));
            if (self.type_pool.get(cap_ty) == .function) {
                const word0 = try self.ctx.buildLoad(self.i64_ty, field.value);
                _ = try self.ctx.buildStore(self.i64_ty, slot, word0);
                const src1 = try self.ctx.buildPtrAdd(self.ptr_ty, field.value, try self.ctx.buildIntConst(self.i64_ty, 8));
                const word1 = try self.ctx.buildLoad(self.i64_ty, src1);
                const dst1 = try self.ctx.buildPtrAdd(self.ptr_ty, env, try self.ctx.buildIntConst(self.i64_ty, @intCast(offset + 8)));
                _ = try self.ctx.buildStore(self.i64_ty, dst1, word1);
            } else {
                _ = try self.ctx.buildStore(field.type_idx, slot, field.value);
            }
            offset += self.envFieldSize(cap_ty);
        }
        return env;
    }

    pub fn buildOuterFnValue(self: *Lowerer, fv_ty: api.TypeIdx, fn_addr: api.Value, env_ptr: api.Value) !api.Value {
        const record = try self.buildOuterAllocation(fv_ty, api.fn_value_size);
        _ = try self.ctx.buildStore(self.i64_ty, record, fn_addr);
        const env_slot = try self.ctx.buildPtrAdd(self.ptr_ty, record, try self.ctx.buildIntConst(self.i64_ty, 8));
        _ = try self.ctx.buildStore(self.i64_ty, env_slot, env_ptr);
        return record;
    }

    /// Lower a closure literal: lift its body into a module-level IR function
    /// with the uniform env-first ABI (visible params at slots 1..n, env at
    /// slot 0), copy the captured set by value into an env record at the
    /// literal's site, and pair the lifted callee's address with the record
    /// (docs/semantics.md §5.2, §6.2). An empty capture set produces no record
    /// and pairs with a null env (R8b).
    pub fn lowerClosure(self: *Lowerer, node_idx: NodeIdx, cl: anytype) !api.Value {
        const fn_sem = self.type_pool.get(self.exprType(node_idx));
        if (fn_sem != .function) {
            self.codegenError(node_idx, "closure without a function type", .{});
            return self.ctx.buildIntConst(self.i64_ty, 0);
        }
        const fv_ty = try self.fnValueTypeForFn(fn_sem);
        const ret_ty = fn_sem.function.return_type;
        const ret_ir = self.irTypeFor(ret_ty);

        // Lift the body into its own function; pass 2 lowers it after the
        // current body (the all_functions list is walked by index).
        const name = try std.fmt.allocPrint(self.gpa, "closure_{d}", .{self.closure_counter});
        defer self.gpa.free(name);
        self.closure_counter += 1;
        const fidx = try self.addInternalFunction(name, ret_ir, fn_sem.function.param_types, 1, self.needsSret(ret_ty), false);
        try self.all_functions.append(self.gpa, .{ .body = .{ .closure = node_idx }, .idx = fidx });

        // Env record: one slot per capture, each copied by value at the site
        // (R8c). A fn-value capture stores its two words inline (R16d).
        var fields = std.ArrayList(api.EnvField).empty;
        defer fields.deinit(self.gpa);
        for (cl.env.indices) |decl_idx| {
            const cap_ty = try self.captureType(decl_idx);
            try fields.append(self.gpa, .{
                .type_idx = try self.fieldIrType(cap_ty),
                .value = try self.captureValue(decl_idx),
            });
        }
        const escaping = self.checker.isRegionEscapingFnValue(node_idx);
        const env = if (escaping)
            try self.buildOuterEnvRecord(fields.items, cl.env)
        else
            try self.ctx.buildEnvRecord(fields.items);
        const env_ptr = if (env == .none) try self.ctx.buildIntConst(self.i64_ty, 0) else env;

        const fn_addr = try self.ctx.buildFuncAddr(self.i64_ty, fidx);
        if (escaping) return self.buildOuterFnValue(fv_ty, fn_addr, env_ptr);
        return self.ctx.buildFnValue(fv_ty, fn_addr, env_ptr);
    }

    /// Lower `lhs |> rhs` (R30): the piped value is the callee's argument 0
    /// (or replaces the single `_` hole). A bare-fn rhs is an ordinary call
    /// with one argument, so named fns stay direct calls and fn values go
    /// through `call_ptr`.
    pub fn lowerPipeline(self: *Lowerer, node_idx: NodeIdx, p: anytype) !api.Value {
        const rhs = self.arena.get(p.rhs);
        if (rhs.* == .call) {
            const c = rhs.call;
            var hole: ?usize = null;
            for (c.args.indices, 0..) |arg_idx, i| {
                if (self.isHole(arg_idx)) {
                    hole = i;
                    break;
                }
            }
            return self.lowerCallPiped(node_idx, c.func, c.args.indices, p.lhs, hole);
        }
        // Bare callee (named fn, fn value, closure, or enum variant): the
        // piped value is its single argument.
        return self.lowerCallPiped(node_idx, p.rhs, &.{}, p.lhs, null);
    }

    /// `_` in a piped call's argument list (R30a).
    pub fn isHole(self: *Lowerer, node_idx: NodeIdx) bool {
        const node = self.arena.get(node_idx);
        return node.* == .identifier and std.mem.eql(u8, self.nameSlice(node.identifier), "_");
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

    // ========================================================================
    // Composition prelude (R31)
    // ========================================================================

    /// The number of applications a shape's expansion takes after its own
    /// operands: `compose(f, g)` takes one (`x`), `curry(f)` takes two
    /// (`a`, `b`), `uncurry(h)` takes two, `id`/`pipe` take none.
    pub fn shapeApplications(shape: prelude.Shape) usize {
        return switch (shape) {
            .id, .pipe => 0,
            .compose => 1,
            .curry, .uncurry => 2,
        };
    }

    /// The prelude roster entry named `name`, when the name is one.
    pub fn preludeEntry(self: *Lowerer, name: []const u8) ?prelude.PreludeFn {
        const sym = self.checker.scopes.scopes.items[0].symbols.get(name) orelse return null;
        if (sym.kind != .prelude_fn) return null;
        if (sym.prelude.index >= prelude.roster.len) return null;
        return prelude.roster[sym.prelude.index];
    }

    /// Match a composition chain (R31).
    ///
    /// A composition's result is applied: `compose(f, g)(x)`,
    /// `curry(f)(a)(b)`, `uncurry(h)(a, b)`. The chain is walked from the
    /// outermost call down to the prelude call at its root; every level above
    /// the root contributes one application, and the applications are
    /// collected in evaluation order — the innermost level first.
    pub fn matchCompositionChain(self: *Lowerer, node_idx: NodeIdx, applied_buf: *[8]NodeIdx) ?CompositionChain {
        var levels: [8]NodeList = undefined;
        var n_levels: usize = 0;
        var cur = node_idx;
        while (true) {
            const node = self.arena.get(cur);
            if (node.* != .call) return null;
            const c = node.call;
            const callee = self.arena.get(c.func);
            if (callee.* == .identifier) {
                const entry = self.preludeEntry(self.nameSlice(callee.identifier)) orelse return null;
                if (entry.kind != .composition) return null;
                // The root is the prelude call; the levels above it apply its
                // result. Evaluation order runs from the innermost level out.
                var n: usize = 0;
                var i = n_levels;
                while (i > 0) {
                    i -= 1;
                    for (levels[i].indices) |arg| {
                        if (n >= applied_buf.len) return null;
                        applied_buf[n] = arg;
                        n += 1;
                    }
                }
                return .{
                    .shape = entry.shape.?,
                    .operands = c.args.indices,
                    .applied = applied_buf[0..n],
                    .root = cur,
                };
            }
            if (n_levels >= levels.len) return null;
            levels[n_levels] = c.args;
            n_levels += 1;
            cur = c.func;
        }
    }

    /// The effective argument list of a prelude call: the piped value
    /// replaces the `_` hole (R30a) or is prepended as argument 0 (R30b).

    /// Apply a materialized composition (R31b).
    ///
    /// The composition's expansion is known statically, so the application
    /// lowers to the expansion's own call: `curry(f)` applied to `a`
    /// materializes the inner closure `|b| f(a, b)` right here — its env
    /// record lives in this frame, where it stays alive — and the inner
    /// closure applied to `b` is a direct call to the lifted function.
    pub fn lowerMaterializedCall(
        self: *Lowerer,
        node_idx: NodeIdx,
        desc: Materialized,
        args: []const NodeIdx,
        piped: ?NodeIdx,
        hole: ?usize,
    ) !api.Value {
        var buf: [8]NodeIdx = undefined;
        const effective = effectiveArgNodes(args, piped, hole, &buf) orelse {
            self.codegenError(node_idx, "too many arguments to a curried function", .{});
            return self.ctx.buildIntConst(self.i64_ty, 0);
        };
        switch (desc) {
            .curry_outer => |d| {
                if (effective.len != 1) {
                    self.codegenError(node_idx, "a curried function takes one argument, got {d}", .{effective.len});
                    return self.ctx.buildIntConst(self.i64_ty, 0);
                }
                const a = try self.lowerExpr(effective[0]);
                return self.materializeCurryInner(d.f, a, d.chain);
            },
            .curry_inner => |d| {
                var vals = try self.lowerArgValues(effective);
                defer vals.deinit(self.gpa);
                return self.buildInternalCall(d.fidx, d.ret_ty, d.env, vals.items);
            },
        }
    }

    /// Lower a composition chain (R31).
    ///
    /// The expansion is flattened: a statically known operand lowers to a
    /// direct call (R31b), so `curry(add)(1)(2)` is one `call @fn0(...)`
    /// with no `call_ptr` at all. A composition whose result is *not* fully
    /// applied is materialized as a closure — a lifted function plus a stack
    /// env record (R31c).
    pub fn lowerCompositionChain(self: *Lowerer, chain: CompositionChain) !api.Value {
        const expected = shapeApplications(chain.shape);
        if (chain.applied.len <= expected) {
            return self.lowerCompositionExpanded(chain, chain.applied);
        }
        // The expansion's result is itself applied: `id(f)(x)` is `f(x)`.
        const value = try self.lowerCompositionExpanded(chain, chain.applied[0..expected]);
        var vals = try self.lowerArgValues(chain.applied[expected..]);
        defer vals.deinit(self.gpa);
        const result = try self.applyFnValue(value, vals.items, self.compositionResultType(chain));
        self.pending_materialized = null;
        return result;
    }

    /// Lower a composition's expansion with the given applications.
    pub fn lowerCompositionExpanded(self: *Lowerer, chain: CompositionChain, applied: []const NodeIdx) !api.Value {
        switch (chain.shape) {
            .id => {
                if (applied.len == 0) return self.lowerExpr(chain.operands[0]);
                // `id(f)(x)` is `f(x)`.
                const f = try self.classifyCallee(chain.operands[0]);
                var vals = try self.lowerArgValues(applied);
                defer vals.deinit(self.gpa);
                const result = try self.callOperand(f, vals.items);
                self.pending_materialized = null;
                return result;
            },
            .pipe => {
                const x = try self.lowerExpr(chain.operands[0]);
                const f = try self.classifyCallee(chain.operands[1]);
                var vals = std.ArrayList(api.Value).empty;
                defer vals.deinit(self.gpa);
                try vals.append(self.gpa, x);
                const result = try self.callOperand(f, vals.items);
                self.pending_materialized = null;
                return result;
            },
            .compose => {
                const f = try self.classifyCallee(chain.operands[0]);
                const g = try self.classifyCallee(chain.operands[1]);
                if (applied.len == 0) return self.materializeCompose(f, g, chain);
                const x = try self.lowerExpr(applied[0]);
                const gx = try self.callOperand(g, &.{x});
                const result = try self.callOperand(f, &.{gx});
                self.pending_materialized = null;
                return result;
            },
            .curry => {
                const f = try self.classifyCallee(chain.operands[0]);
                if (applied.len == 2) {
                    const a = try self.lowerExpr(applied[0]);
                    const b = try self.lowerExpr(applied[1]);
                    const result = try self.callOperand(f, &.{ a, b });
                    self.pending_materialized = null;
                    return result;
                }
                if (applied.len == 1) {
                    const a = try self.lowerExpr(applied[0]);
                    return self.materializeCurryInner(f, a, chain);
                }
                return self.materializeCurryOuter(f, chain);
            },
            .uncurry => {
                // `uncurry(curry(f))` is `f` (R31a): the pair list applies
                // `f`'s own argument list, and the unapplied form is `f`'s fn
                // value. Fusing the pair also keeps the intermediate inner
                // closure out of the expansion — its env record would be
                // built in the `curry_outer` frame and die with it.
                if (try self.curryOperand(chain.operands[0])) |f| {
                    switch (applied.len) {
                        2 => {
                            const a = try self.lowerExpr(applied[0]);
                            const b = try self.lowerExpr(applied[1]);
                            self.pending_materialized = null;
                            return self.callOperand(f, &.{ a, b });
                        },
                        1 => {
                            const a = try self.lowerExpr(applied[0]);
                            // The node passed to `uncurry` has type
                            // `fn(A) -> fn(B) -> R`, which is exactly the
                            // type shape `curry`'s inner closure is derived
                            // from.
                            const sub_chain = CompositionChain{
                                .shape = .curry,
                                .operands = chain.operands,
                                .applied = &.{},
                                .root = chain.operands[0],
                            };
                            return self.materializeCurryInner(f, a, sub_chain);
                        },
                        else => {
                            self.pending_materialized = null;
                            return self.fnValueOf(f);
                        },
                    }
                }
                const h = try self.classifyCallee(chain.operands[0]);
                if (applied.len == 2) {
                    const a = try self.lowerExpr(applied[0]);
                    const b = try self.lowerExpr(applied[1]);
                    const inner = try self.callOperand(h, &.{a});
                    // `h(a)` is the inner closure; `b` is applied to it.
                    const result = try self.applyFnValue(inner, &.{b}, self.calleeReturnType(chain.operands[0]));
                    self.pending_materialized = null;
                    return result;
                }
                return self.materializeUncurry(h, chain);
            },
        }
    }

    /// The semantic type of the value a composition's expansion produces.
    pub fn compositionResultType(self: *Lowerer, chain: CompositionChain) TypeIdx {
        return switch (chain.shape) {
            .id => self.exprType(chain.operands[0]),
            .pipe => self.calleeReturnType(chain.operands[1]),
            .compose, .curry => self.calleeReturnType(chain.operands[0]),
            .uncurry => blk: {
                const inner = self.type_pool.get(self.calleeReturnType(chain.operands[0]));
                if (inner != .function) break :blk self.checker.void_ty;
                break :blk inner.function.return_type;
            },
        };
    }

    /// The semantic type of a callee's result.
    pub fn calleeReturnType(self: *Lowerer, node_idx: NodeIdx) TypeIdx {
        const sem = self.type_pool.get(self.exprType(node_idx));
        switch (sem) {
            .function => |f| return f.return_type,
            .applied_fn => |a| {
                const sig = self.type_pool.get(a.sig);
                if (sig == .function) return sig.function.return_type;
            },
            else => {},
        }
        return self.checker.void_ty;
    }

    /// Apply a fn value to already-lowered arguments (R16c): the callee's
    /// visible signature drives the call's result type.
    pub fn applyFnValue(self: *Lowerer, callee: api.Value, args: []const api.Value, fn_ty: TypeIdx) !api.Value {
        const sem = self.type_pool.get(fn_ty);
        if (sem != .function) {
            self.codegenError(NodeIdx.none, "a composition result is not a function", .{});
            return self.ctx.buildIntConst(self.i64_ty, 0);
        }
        return self.buildIndirectCall(callee, sem.function.return_type, sem.function.param_types, args);
    }

    /// Classify a composition operand that is applied to arguments.
    ///
    /// A statically known module-level `fn` is called directly (R31b); every
    /// other operand is a fn value and goes through `call_ptr` (R16c).
    pub fn classifyCallee(self: *Lowerer, node_idx: NodeIdx) !Operand {
        const node = self.arena.get(node_idx);
        if (node.* == .fn_ref) {
            const name = self.nameSlice(node.fn_ref);
            const sym = self.checker.scopes.scopes.items[0].symbols.get(name);
            if (sym != null and sym.?.kind == .function) {
                const decl = sym.?.decl_node;
                if (self.registry.fn_by_node.get(decl)) |fidx| {
                    return .{ .direct = .{
                        .fidx = fidx,
                        .ret = self.irTypeFor(self.checker.nodeType(decl)),
                        .ret_ty = self.checker.nodeType(decl),
                        .fv_ty = try self.fnValueTypeForDecl(decl),
                    } };
                }
            }
        }
        const sem = self.type_pool.get(self.exprType(node_idx));
        if (sem != .function) {
            self.codegenError(node_idx, "a composition operand is not a function", .{});
            return .{ .fn_value = .{
                .value = try self.ctx.buildIntConst(self.i64_ty, 0),
                .fv_ty = self.i64_ty,
                .ret = self.i64_ty,
                .ret_ty = self.checker.void_ty,
                .param_types = &.{},
            } };
        }
        const value = try self.lowerExpr(node_idx);
        return .{ .fn_value = .{
            .value = value,
            .fv_ty = try self.fnValueTypeForFn(sem),
            .ret = self.irTypeFor(sem.function.return_type),
            .ret_ty = sem.function.return_type,
            .param_types = sem.function.param_types,
        } };
    }

    /// Call a composition operand with already-lowered arguments.
    pub fn callOperand(self: *Lowerer, op: Operand, args: []const api.Value) !api.Value {
        switch (op) {
            .direct => |d| {
                const null_env = try self.ctx.buildIntConst(self.i64_ty, 0);
                return self.buildInternalCall(d.fidx, d.ret_ty, null_env, args);
            },
            .fn_value => |fv| {
                return self.buildIndirectCall(fv.value, fv.ret_ty, fv.param_types, args);
            },
        }
    }

    /// The operand of a `curry(f)` the lowerer can see through (R31a): a
    /// directly applied `curry` call, or a local known to hold one. Matching
    /// the pair in `uncurry(curry(f))` lets the expansion produce `f` itself
    /// instead of an intermediate inner closure.
    pub fn curryOperand(self: *Lowerer, node_idx: NodeIdx) !?Operand {
        var buf: [8]NodeIdx = undefined;
        if (self.matchCompositionChain(node_idx, &buf)) |chain| {
            if (chain.shape == .curry and chain.applied.len == 0) {
                return try self.classifyCallee(chain.operands[0]);
            }
        }
        const node = self.arena.get(node_idx);
        if (node.* == .identifier) {
            if (self.locals.get(self.nameSlice(node.identifier))) |binding| {
                if (binding.materialized) |desc| {
                    switch (desc) {
                        .curry_outer => |d| return d.f,
                        .curry_inner => {},
                    }
                }
            }
        }
        return null;
    }

    /// The fn value of a composition operand. A statically known module-level
    /// `fn` pairs its address with a null env (R3a/R14); a fn value is
    /// already that record.
    pub fn fnValueOf(self: *Lowerer, op: Operand) !api.Value {
        switch (op) {
            .direct => |d| {
                const fn_addr = try self.ctx.buildFuncAddr(self.i64_ty, d.fidx);
                const null_env = try self.ctx.buildIntConst(self.i64_ty, 0);
                return self.ctx.buildFnValue(d.fv_ty, fn_addr, null_env);
            },
            .fn_value => |fv| return fv.value,
        }
    }

    /// Lower an argument list into IR values.
    pub fn lowerArgValues(self: *Lowerer, args: []const NodeIdx) !std.ArrayList(api.Value) {
        var vals = std.ArrayList(api.Value).empty;
        errdefer vals.deinit(self.gpa);
        for (args) |arg| {
            try vals.append(self.gpa, try self.lowerExpr(arg));
        }
        return vals;
    }

    /// The env representation of a composition operand.
    pub fn captureOf(op: Operand) Capture {
        return switch (op) {
            .direct => |d| .{ .direct = d },
            .fn_value => |fv| .{ .fn_value = .{
                .fv_ty = fv.fv_ty,
                .ret = fv.ret,
                .ret_ty = fv.ret_ty,
                .param_types = fv.param_types,
            } },
        };
    }

    pub fn captureReturnType(self: *Lowerer, cap: Capture) TypeIdx {
        return switch (cap) {
            .direct => |d| d.ret_ty,
            .fn_value => |fv| fv.ret_ty,
            .value => self.checker.void_ty,
        };
    }

    /// The runtime value of a composition operand, when it has one.
    pub fn operandValue(op: Operand) ?api.Value {
        return switch (op) {
            .direct => null,
            .fn_value => |fv| fv.value,
        };
    }

    /// The env representation of a captured value: a fn value is stored
    /// inline as its 16-byte record, anything else as one 8-byte slot.
    pub fn argumentCapture(self: *Lowerer, sem_ty: TypeIdx) !Capture {
        const sem = self.type_pool.get(sem_ty);
        switch (sem) {
            .function => |f| {
                return .{ .fn_value = .{
                    .fv_ty = try self.fnValueTypeForFn(sem),
                    .ret = self.irTypeFor(f.return_type),
                    .ret_ty = f.return_type,
                    .param_types = f.param_types,
                } };
            },
            else => {},
        }
        return .{ .value = self.irTypeForSem(sem) };
    }

    /// The semantic type of a composition's root call.
    pub fn chainType(self: *Lowerer, chain: CompositionChain) SemType {
        return self.type_pool.get(self.checker.nodeType(chain.root));
    }

    /// The type of `curry`'s first argument — the type the inner closure
    /// captures.
    pub fn curryArgType(self: *Lowerer, chain: CompositionChain) TypeIdx {
        const sem = self.chainType(chain);
        if (sem != .function or sem.function.param_types.len == 0) return self.checker.void_ty;
        return sem.function.param_types[0];
    }

    /// The `fn(B) -> R` type of `curry`'s inner closure.
    pub fn curryInnerType(self: *Lowerer, chain: CompositionChain) TypeIdx {
        const sem = self.chainType(chain);
        if (sem != .function) return self.checker.void_ty;
        return sem.function.return_type;
    }

    /// The IR `function_value` type of `curry`'s inner closure.
    pub fn curryInnerFvType(self: *Lowerer, chain: CompositionChain) !api.TypeIdx {
        const sem = self.type_pool.get(self.curryInnerType(chain));
        if (sem != .function) return self.i64_ty;
        return self.fnValueTypeForFn(sem);
    }

    /// The IR `function_value` type of the whole composition — the type of
    /// the closure a materialization produces.
    pub fn compositionFvType(self: *Lowerer, chain: CompositionChain) !api.TypeIdx {
        const sem = self.chainType(chain);
        if (sem != .function) return self.i64_ty;
        return self.fnValueTypeForFn(sem);
    }

    /// A unique name for a lifted composition function.
    pub fn compositionName(self: *Lowerer, prefix: []const u8) ![]const u8 {
        const name = try std.fmt.allocPrint(self.gpa, "{s}_{d}", .{ prefix, self.composition_counter });
        self.composition_counter += 1;
        return name;
    }

    /// Build an env record for a composition's captures, copying each
    /// capture by value into its slot (R8c).
    pub fn buildCompositionEnv(self: *Lowerer, slots: []const EnvSlot) !api.Value {
        var fields = std.ArrayList(api.EnvField).empty;
        defer fields.deinit(self.gpa);
        for (slots) |slot| {
            switch (slot.capture) {
                .direct => {},
                .fn_value => |fv| {
                    try fields.append(self.gpa, .{ .type_idx = fv.fv_ty, .value = slot.value });
                },
                .value => |ty| {
                    try fields.append(self.gpa, .{ .type_idx = ty, .value = slot.value });
                },
            }
        }
        const env = try self.ctx.buildEnvRecord(fields.items);
        if (env == .none) return try self.ctx.buildIntConst(self.i64_ty, 0);
        return env;
    }

    /// Materialize `compose(f, g)` as a closure (R31c): the lifted function
    /// takes `x` and computes `f(g(x))`, capturing `f` and `g`.
    pub fn materializeCompose(self: *Lowerer, f: Operand, g: Operand, chain: CompositionChain) !api.Value {
        const f_capture = captureOf(f);
        const g_capture = captureOf(g);
        const sem = self.chainType(chain);
        const ret_ty = if (sem == .function) sem.function.return_type else self.checker.void_ty;
        const ret = self.irTypeFor(ret_ty);

        const name = try self.compositionName("compose");
        defer self.gpa.free(name);
        std.debug.assert(sem == .function);
        const fidx = try self.addInternalFunction(name, ret, sem.function.param_types, 1, self.needsSret(ret_ty), false);
        try self.all_functions.append(self.gpa, .{
            .body = .{ .composition = .{ .compose = .{ .f = f_capture, .g = g_capture } } },
            .idx = fidx,
        });

        var slots: [2]EnvSlot = undefined;
        var n: usize = 0;
        if (operandValue(f)) |v| {
            slots[n] = .{ .capture = f_capture, .value = v };
            n += 1;
        }
        if (operandValue(g)) |v| {
            slots[n] = .{ .capture = g_capture, .value = v };
            n += 1;
        }
        const env = try self.buildCompositionEnv(slots[0..n]);
        const fn_addr = try self.ctx.buildFuncAddr(self.i64_ty, fidx);
        self.pending_materialized = null;
        return self.ctx.buildFnValue(try self.compositionFvType(chain), fn_addr, env);
    }

    /// Materialize `curry(f)` as a closure (R31c): the outer lifted function
    /// takes `a` and returns the inner closure `|b| f(a, b)`, which captures
    /// `f` and `a`.
    pub fn materializeCurryOuter(self: *Lowerer, f: Operand, chain: CompositionChain) !api.Value {
        const f_capture = captureOf(f);
        const a_capture = try self.argumentCapture(self.curryArgType(chain));
        const inner_fv_ty = try self.curryInnerFvType(chain);
        const inner_sem = self.type_pool.get(self.curryInnerType(chain));
        const inner_ret_ty = if (inner_sem == .function) inner_sem.function.return_type else self.checker.void_ty;
        const inner_ret = self.irTypeFor(inner_ret_ty);

        // The inner closure `|b| f(a, b)`.
        const inner_name = try self.compositionName("curry_inner");
        defer self.gpa.free(inner_name);
        std.debug.assert(inner_sem == .function);
        const inner_fidx = try self.addInternalFunction(inner_name, inner_ret, inner_sem.function.param_types, 1, self.needsSret(inner_ret_ty), false);
        try self.all_functions.append(self.gpa, .{
            .body = .{ .composition = .{ .curry_inner = .{ .f = f_capture, .a = a_capture } } },
            .idx = inner_fidx,
        });

        // The outer closure `|a| |b| f(a, b)`.
        const outer_name = try self.compositionName("curry_outer");
        defer self.gpa.free(outer_name);
        const outer_sem = self.chainType(chain);
        std.debug.assert(outer_sem == .function);
        const outer_fidx = try self.addInternalFunction(outer_name, inner_fv_ty, outer_sem.function.param_types, 1, false, false);
        try self.all_functions.append(self.gpa, .{
            .body = .{ .composition = .{ .curry_outer = .{
                .f = f_capture,
                .a = a_capture,
                .inner = inner_fidx,
                .inner_fv_ty = inner_fv_ty,
            } } },
            .idx = outer_fidx,
        });

        // The outer's env record holds `f`; `a` arrives as its argument.
        var slots: [1]EnvSlot = undefined;
        var n: usize = 0;
        if (operandValue(f)) |v| {
            slots[n] = .{ .capture = f_capture, .value = v };
            n += 1;
        }
        const env = try self.buildCompositionEnv(slots[0..n]);
        const fn_addr = try self.ctx.buildFuncAddr(self.i64_ty, outer_fidx);
        // The binding that holds this value knows the composition, so an
        // application of it materializes the inner closure at the
        // application site (R31b).
        self.pending_materialized = .{ .curry_outer = .{ .f = f, .chain = chain } };
        return self.ctx.buildFnValue(try self.compositionFvType(chain), fn_addr, env);
    }

    /// Materialize `curry(f)(a)` as a closure (R31c): the lifted function
    /// takes `b` and calls `f(a, b)`, capturing `f` and `a`.
    pub fn materializeCurryInner(self: *Lowerer, f: Operand, a: api.Value, chain: CompositionChain) !api.Value {
        const f_capture = captureOf(f);
        const a_capture = try self.argumentCapture(self.curryArgType(chain));
        const inner_fv_ty = try self.curryInnerFvType(chain);
        const inner_sem = self.type_pool.get(self.curryInnerType(chain));
        const inner_ret_ty = if (inner_sem == .function) inner_sem.function.return_type else self.checker.void_ty;
        const inner_ret = self.irTypeFor(inner_ret_ty);

        const name = try self.compositionName("curry_inner");
        defer self.gpa.free(name);
        std.debug.assert(inner_sem == .function);
        const fidx = try self.addInternalFunction(name, inner_ret, inner_sem.function.param_types, 1, self.needsSret(inner_ret_ty), false);
        try self.all_functions.append(self.gpa, .{
            .body = .{ .composition = .{ .curry_inner = .{ .f = f_capture, .a = a_capture } } },
            .idx = fidx,
        });

        var slots: [2]EnvSlot = undefined;
        var n: usize = 0;
        if (operandValue(f)) |v| {
            slots[n] = .{ .capture = f_capture, .value = v };
            n += 1;
        }
        slots[n] = .{ .capture = a_capture, .value = a };
        n += 1;
        const env = try self.buildCompositionEnv(slots[0..n]);
        const fn_addr = try self.ctx.buildFuncAddr(self.i64_ty, fidx);
        // The binding that holds this value knows the composition, so an
        // application of it is a direct call to the lifted inner function
        // (R31b).
        self.pending_materialized = .{ .curry_inner = .{ .fidx = fidx, .ret = inner_ret, .ret_ty = inner_ret_ty, .env = env } };
        return self.ctx.buildFnValue(inner_fv_ty, fn_addr, env);
    }

    /// Materialize `uncurry(h)` as a closure (R31c): the lifted function
    /// takes `a` and `b` and computes `h(a)(b)`, capturing `h`.
    pub fn materializeUncurry(self: *Lowerer, h: Operand, chain: CompositionChain) !api.Value {
        const h_capture = captureOf(h);
        const sem = self.chainType(chain);
        const ret_ty = if (sem == .function) sem.function.return_type else self.checker.void_ty;
        const ret = self.irTypeFor(ret_ty);

        const name = try self.compositionName("uncurry");
        defer self.gpa.free(name);
        std.debug.assert(sem == .function);
        const fidx = try self.addInternalFunction(name, ret, sem.function.param_types, 1, self.needsSret(ret_ty), false);
        try self.all_functions.append(self.gpa, .{
            .body = .{ .composition = .{ .uncurry = .{ .h = h_capture, .ret = ret, .ret_ty = ret_ty } } },
            .idx = fidx,
        });

        var slots: [1]EnvSlot = undefined;
        var n: usize = 0;
        if (operandValue(h)) |v| {
            slots[n] = .{ .capture = h_capture, .value = v };
            n += 1;
        }
        const env = try self.buildCompositionEnv(slots[0..n]);
        const fn_addr = try self.ctx.buildFuncAddr(self.i64_ty, fidx);
        self.pending_materialized = null;
        return self.ctx.buildFnValue(try self.compositionFvType(chain), fn_addr, env);
    }

    // -----------------------------------------------------------------------
    // Lifted composition bodies
    // -----------------------------------------------------------------------

    pub fn lowerCompositionBody(self: *Lowerer, comp: CompositionBody) !void {
        switch (comp) {
            .compose => |c| try self.lowerComposeBody(c),
            .curry_outer => |c| try self.lowerCurryOuterBody(c),
            .curry_inner => |c| try self.lowerCurryInnerBody(c),
            .uncurry => |c| try self.lowerUncurryBody(c),
        }
    }

    /// `compose(f, g)`: `|x| f(g(x))`. The env record holds `f` and `g`.
    pub fn lowerComposeBody(self: *Lowerer, c: anytype) !void {
        const ret_ty = self.captureReturnType(c.f);
        const visible_start = try self.configureLiftedReturn(ret_ty);
        const env = self.ctx.getParam(0);
        var param_cursor = visible_start;
        const x = try self.materializeParam(self.currentParamType(0), &param_cursor);
        const gx = try self.callCapture(c.g, env, captureSize(c.f), &.{x});
        const result = try self.callCapture(c.f, env, 0, &.{gx});
        try self.returnValue(result, ret_ty);
        self.terminated();
    }

    /// `curry(f)`: `|a| |b| f(a, b)`. The env record holds `f`; the applied
    /// argument `a` arrives as the parameter and is copied into the inner
    /// closure's own env record.
    pub fn lowerCurryOuterBody(self: *Lowerer, c: anytype) !void {
        const env = self.ctx.getParam(0);
        var param_cursor: u32 = 1;
        const a = try self.materializeParam(self.currentParamType(0), &param_cursor);

        var slots: [2]EnvSlot = undefined;
        var n: usize = 0;
        switch (c.f) {
            .direct => {},
            .fn_value => {
                const record = try self.loadCapture(env, 0, c.f);
                slots[n] = .{ .capture = c.f, .value = record };
                n += 1;
            },
            .value => {},
        }
        slots[n] = .{ .capture = c.a, .value = a };
        n += 1;

        const inner_env = try self.buildCompositionEnv(slots[0..n]);
        const fn_addr = try self.ctx.buildFuncAddr(self.i64_ty, c.inner);
        const value = try self.ctx.buildFnValue(c.inner_fv_ty, fn_addr, inner_env);
        _ = try self.ctx.buildRet(value);
        self.terminated();
    }

    /// `curry(f)(a)`: `|b| f(a, b)`. The env record holds `f` and `a`.
    pub fn lowerCurryInnerBody(self: *Lowerer, c: anytype) !void {
        const ret_ty = self.captureReturnType(c.f);
        const visible_start = try self.configureLiftedReturn(ret_ty);
        const env = self.ctx.getParam(0);
        var param_cursor = visible_start;
        const b = try self.materializeParam(self.currentParamType(0), &param_cursor);
        const a = try self.loadCapture(env, captureSize(c.f), c.a);
        const result = try self.callCapture(c.f, env, 0, &.{ a, b });
        try self.returnValue(result, ret_ty);
        self.terminated();
    }

    /// `uncurry(h)`: `|a, b| h(a)(b)`. The env record holds `h`.
    pub fn lowerUncurryBody(self: *Lowerer, c: anytype) !void {
        const visible_start = try self.configureLiftedReturn(c.ret_ty);
        const env = self.ctx.getParam(0);
        var param_cursor = visible_start;
        const a = try self.materializeParam(self.currentParamType(0), &param_cursor);
        const b = try self.materializeParam(self.currentParamType(1), &param_cursor);
        const inner = try self.callCapture(c.h, env, 0, &.{a});
        const inner_fn = self.type_pool.get(self.captureReturnType(c.h));
        std.debug.assert(inner_fn == .function);
        const result = try self.buildIndirectCall(inner, c.ret_ty, inner_fn.function.param_types, &.{b});
        try self.returnValue(result, c.ret_ty);
        self.terminated();
    }

    /// Load a capture out of the env record (R8a): a fn value is copied into
    /// a fresh 16-byte record, a plain value is loaded from its slot.
    pub fn loadCapture(self: *Lowerer, env: api.Value, offset: u64, cap: Capture) !api.Value {
        const slot = try self.ctx.buildPtrAdd(
            self.ptr_ty,
            env,
            try self.ctx.buildIntConst(self.i64_ty, @intCast(offset)),
        );
        switch (cap) {
            .direct => {
                self.codegenError(NodeIdx.none, "a direct operand has no env slot", .{});
                return self.ctx.buildIntConst(self.i64_ty, 0);
            },
            .fn_value => {
                const record = try self.ctx.buildAllocaBytes(self.ptr_ty, api.fn_value_size);
                const word0 = try self.ctx.buildLoad(self.i64_ty, slot);
                _ = try self.ctx.buildStore(self.i64_ty, record, word0);
                const src1 = try self.ctx.buildPtrAdd(self.ptr_ty, slot, try self.ctx.buildIntConst(self.i64_ty, 8));
                const word1 = try self.ctx.buildLoad(self.i64_ty, src1);
                const dst1 = try self.ctx.buildPtrAdd(self.ptr_ty, record, try self.ctx.buildIntConst(self.i64_ty, 8));
                _ = try self.ctx.buildStore(self.i64_ty, dst1, word1);
                return record;
            },
            .value => |ty| {
                return self.ctx.buildLoad(ty, slot);
            },
        }
    }

    /// Call a captured operand from a lifted composition body: a statically
    /// known fn is called directly, a captured fn value through `call_ptr`.
    pub fn callCapture(
        self: *Lowerer,
        cap: Capture,
        env: api.Value,
        offset: u64,
        args: []const api.Value,
    ) !api.Value {
        switch (cap) {
            .direct => |d| {
                const null_env = try self.ctx.buildIntConst(self.i64_ty, 0);
                return self.buildInternalCall(d.fidx, d.ret_ty, null_env, args);
            },
            .fn_value => |fv| {
                const record = try self.loadCapture(env, offset, cap);
                return self.buildIndirectCall(record, fv.ret_ty, fv.param_types, args);
            },
            .value => {
                self.codegenError(NodeIdx.none, "a plain value is not callable", .{});
                return self.ctx.buildIntConst(self.i64_ty, 0);
            },
        }
    }

    /// Lower an enum variant constructor (`Some(x)`): stack block with the
    /// variant index in slot 0 and payloads after it.

    /// Lower an enum variant constructor from already-lowered payload values.

    /// Lower an argument list, threading a piped value through it (R30):
    /// `piped` replaces the `_` hole at index `hole`, or is prepended as
    /// argument 0 when there is no hole.

    pub fn lowerArrayLiteral(self: *Lowerer, node_idx: NodeIdx, elements: NodeList) !api.Value {
        const array_ty = self.checker.nodeType(node_idx);
        const sem = self.type_pool.get(array_ty);
        if (sem != .array) {
            self.codegenError(node_idx, "array literal has no fixed array type", .{});
            return self.ctx.buildIntConst(self.i64_ty, 0);
        }

        const base = try self.allocVarSlot(array_ty);
        const elem_ty = sem.array.elem;
        const elem_size = self.aggregateByteSize(elem_ty);
        for (elements.indices, 0..) |element, i| {
            const value = try self.lowerExpr(element);
            const byte_offset = elem_size * @as(u64, @intCast(i));
            const addr = try self.ctx.buildPtrAdd(
                self.ptr_ty,
                base,
                try self.ctx.buildIntConst(self.i64_ty, @intCast(byte_offset)),
            );
            if (self.isAggregateValue(elem_ty)) {
                try self.copyAggregate(addr, value, elem_ty);
            } else {
                const store_ty = if (elem_size < 8) self.irTypeFor(elem_ty) else self.i64_ty;
                _ = try self.ctx.buildStore(store_ty, addr, value);
            }
        }
        return base;
    }

    pub fn lowerStructInit(self: *Lowerer, node_idx: NodeIdx, si: anytype) !api.Value {
        const ty = self.checker.nodeType(si.ty);
        const sem = self.type_pool.get(ty);
        const decl_node = switch (sem) {
            // An applied struct has the layout of the declaration it was
            // instantiated from, with the type arguments substituted into
            // the field types (R20c, R25).
            .struct_type => |n| n,
            .applied_struct => |a| a.decl,
            else => {
                self.codegenError(node_idx, "struct init on a non-struct type", .{});
                return self.ctx.buildIntConst(self.i64_ty, 0);
            },
        };

        const base = try self.ctx.buildAllocaBytes(self.ptr_ty, structSize(self.arena, decl_node));

        const decl = self.arena.get(decl_node);
        const fields: []const NodeIdx = switch (decl.*) {
            .struct_decl => |s| s.fields.indices,
            else => &.{},
        };

        // A large initializer with omitted fields clears the object in one
        // runtime call. Small objects retain their per-field zero stores.
        const bulk_zero = si.fields.indices.len < fields.len and
            self.aggregateByteSize(ty) > inline_aggregate_limit;
        if (bulk_zero) try self.zeroAggregate(base, ty);

        // Each field slot gets its initializer, or zero if omitted.
        for (fields, 0..) |field_idx, i| {
            const field_name = self.nameSlice(self.arena.get(field_idx).field.name);
            const offset: u64 = 8 * @as(u64, @intCast(i));
            var init_val: ?api.Value = null;
            for (si.fields.indices) |init_idx| {
                const init_field = self.arena.get(init_idx).struct_init_field;
                if (std.mem.eql(u8, self.nameSlice(init_field.name), field_name)) {
                    init_val = try self.lowerExpr(init_field.value);
                    break;
                }
            }
            const addr = try self.ctx.buildPtrAdd(self.ptr_ty, base, try self.ctx.buildIntConst(self.i64_ty, @intCast(offset)));
            if (init_val) |v| {
                _ = try self.ctx.buildStore(self.i64_ty, addr, v);
            } else if (!bulk_zero) {
                _ = try self.ctx.buildStore(self.i64_ty, addr, try self.ctx.buildIntConst(self.i64_ty, 0));
            }
        }
        return base;
    }

    pub fn lowerFieldAddr(self: *Lowerer, node_idx: NodeIdx, fa: anytype) anyerror!?api.Value {
        const obj = try self.lowerExpr(fa.object);
        const obj_ty = self.exprType(fa.object);
        const sem = self.type_pool.get(obj_ty);
        const field_name = self.nameSlice(fa.field);

        if (std.mem.eql(u8, field_name, "len")) {
            var len_sem = sem;
            if (len_sem == .pointer) len_sem = self.type_pool.get(len_sem.pointer.elem);
            const offset: ?u64 = switch (len_sem) {
                .slice => slice_len_offset,
                else => null,
            };
            if (offset) |off| {
                return try self.ctx.buildPtrAdd(self.ptr_ty, obj, try self.ctx.buildIntConst(self.i64_ty, @intCast(off)));
            }
        }

        var decl_node: ?NodeIdx = null;
        switch (sem) {
            .struct_type => |n| decl_node = n,
            .applied_struct => |a| decl_node = a.decl,
            .pointer => |ptr| switch (self.type_pool.get(ptr.elem)) {
                .struct_type => |n| decl_node = n,
                .applied_struct => |a| decl_node = a.decl,
                else => {},
            },
            else => {},
        }
        const target = decl_node orelse {
            self.codegenError(node_idx, "field access on a non-struct type", .{});
            return null;
        };

        const offset = structFieldOffset(self.arena, self.source, target, field_name);
        const off = offset orelse {
            self.codegenError(node_idx, "no such field '{s}'", .{field_name});
            return null;
        };

        const off_val = try self.ctx.buildIntConst(self.i64_ty, @intCast(off));
        return try self.ctx.buildPtrAdd(self.ptr_ty, obj, off_val);
    }

    pub fn lowerLvalue(self: *Lowerer, node_idx: NodeIdx) !?api.Value {
        const node = self.arena.get(node_idx);
        return switch (node.*) {
            .identifier => |id| blk: {
                const name = self.nameSlice(id);
                if (self.locals.get(name)) |binding| break :blk binding.value;
                if (self.params.get(name) != null) {
                    self.codegenError(node_idx, "cannot assign to parameter '{s}'", .{name});
                    break :blk null;
                }
                if (self.globalDecl(name)) |decl_idx| {
                    break :blk try self.globalAddress(decl_idx, node_idx);
                }
                self.codegenError(node_idx, "unknown identifier '{s}'", .{name});
                break :blk null;
            },
            .field_access => |fa| try self.lowerFieldAddr(node_idx, fa),
            .index_access => |ia| try self.lowerIndexAddr(node_idx, ia),
            .deref => |operand| try self.lowerExpr(operand),
            .paren_expr => |inner| try self.lowerLvalue(inner),
            else => null,
        };
    }

    // ========================================================================
    // Types
    // ========================================================================

    pub fn irTypeFor(self: *Lowerer, ty: TypeIdx) api.TypeIdx {
        return self.irTypeForSem(self.type_pool.get(ty));
    }

    pub fn irTypeForSem(self: *Lowerer, sem: SemType) api.TypeIdx {
        return switch (sem) {
            .void => self.void_ty,
            .bool_type => self.bool_ty,
            .int => |i| if (i.signed)
                switch (i.bits) {
                    8 => self.i8_ty,
                    16 => self.i16_ty,
                    32 => self.i32_ty,
                    else => self.i64_ty,
                }
            else switch (i.bits) {
                8 => self.u8_ty,
                16 => self.u16_ty,
                32 => self.u32_ty,
                else => self.u64_ty,
            },
            .float => |f| switch (f) {
                .f32 => self.f32_ty,
                .f64 => self.f64_ty,
                .f16 => self.f64_ty,
            },
            // Pointers, strings, structs and enums all live in one slot.
            else => self.ptr_ty,
        };
    }

    /// Semantic type of a function parameter's type node, rebuilt when the
    /// parameter uses reference syntax so its mutability is explicit here.
    pub fn paramType(self: *Lowerer, ty_node: NodeIdx) !TypeIdx {
        const node = self.arena.get(ty_node);
        if (node.* == .unary_op) {
            switch (node.unary_op.op) {
                .ref, .mut_ref => {
                    const pointee = self.checker.nodeType(node.unary_op.operand);
                    return try self.type_pool.add(.{ .pointer = .{
                        .elem = pointee,
                        .mutable = node.unary_op.op == .mut_ref,
                    } });
                },
                else => {},
            }
        }
        return self.checker.nodeType(ty_node);
    }

    /// Semantic type of a captured binding. Capture lists hold the *binder*
    /// declaration nodes (a `param` or a `let_stmt`), and the checker records
    /// each binder's type on its own node (R7/R8).
    pub fn captureType(self: *Lowerer, decl_idx: NodeIdx) !TypeIdx {
        const node = self.arena.get(decl_idx);
        switch (node.*) {
            .param, .let_stmt => {},
            else => {
                self.codegenError(decl_idx, "captured binding is not a parameter or local", .{});
                return self.checker.void_ty;
            },
        }
        return self.checker.nodeType(decl_idx);
    }

    /// Name of a captured binding, from its binder declaration node.
    pub fn captureName(self: *Lowerer, decl_idx: NodeIdx) []const u8 {
        const node = self.arena.get(decl_idx);
        return switch (node.*) {
            .param => |p| self.nameSlice(p.name),
            .let_stmt => |l| self.nameSlice(l.name),
            else => "_",
        };
    }

    /// Current value of a captured binding at a closure literal's site: a
    /// local's slot is loaded (capture by value, R8c), a parameter is already
    /// an SSA value. A fn-value binding is itself a `{ fn_ptr, env_ptr }`
    /// record address; `buildEnvRecord` copies its two words inline (R16d).
    pub fn captureValue(self: *Lowerer, decl_idx: NodeIdx) !api.Value {
        const name = self.captureName(decl_idx);
        if (self.locals.get(name)) |binding| {
            return self.ctx.buildLoad(self.i64_ty, binding.value);
        }
        if (self.params.get(name)) |param| {
            return param.value;
        }
        self.codegenError(decl_idx, "captured binding '{s}' has no slot in this frame", .{name});
        return self.ctx.buildIntConst(self.i64_ty, 0);
    }

    /// IR type for one slot of a closure env record: fn values are their
    /// 16-byte record type, everything else the ordinary one-slot type.
    pub fn fieldIrType(self: *Lowerer, ty: TypeIdx) !api.TypeIdx {
        const sem = self.type_pool.get(ty);
        if (sem == .function) return self.fnValueTypeForFn(sem);
        return self.irTypeForSem(sem);
    }

    /// Byte size of one capture slot in an env record: one 8-byte slot per
    /// value, or the inline 16-byte `{ fn_ptr, env_ptr }` record for a fn
    /// value (docs/semantics.md §5.2 R8a, §6.4 R16d).
    pub fn envFieldSize(self: *Lowerer, ty: TypeIdx) u64 {
        return if (self.type_pool.get(ty) == .function) api.fn_value_size else 8;
    }

    /// IR `function_value` type for a semantic `function` type.
    pub fn fnValueTypeForFn(self: *Lowerer, sem: SemType) !api.TypeIdx {
        const f = sem.function;
        var params = std.ArrayList(api.TypeIdx).empty;
        defer params.deinit(self.gpa);
        for (f.param_types) |pt| {
            try params.append(self.gpa, self.irTypeFor(pt));
        }
        const sig = try self.ctx.funcType(self.irTypeFor(f.return_type), params.items);
        return self.ctx.fnValueType(sig);
    }

    /// IR `function_value` type for a declared function: its visible
    /// signature (params + return), without the hidden env parameter (R14).
    pub fn fnValueTypeForDecl(self: *Lowerer, decl_idx: NodeIdx) !api.TypeIdx {
        const f = self.arena.get(decl_idx).fn_decl;
        var params = std.ArrayList(api.TypeIdx).empty;
        defer params.deinit(self.gpa);
        for (f.params.indices) |param_idx| {
            try params.append(self.gpa, self.irTypeFor(try self.paramType(self.arena.get(param_idx).param.ty)));
        }
        const sig = try self.ctx.funcType(self.irTypeFor(self.checker.nodeType(decl_idx)), params.items);
        return self.ctx.fnValueType(sig);
    }

    /// Semantic type of a local/param binding by name, if any.
    /// Lower a comptime builtin call: `@assert` is a compile-time check with
    /// no runtime code, `@field` does a field access, `@hasField`/`@sizeOf`/
    /// `@alignOf`/`@typeOf` become their comptime values (R23a).

    /// Materialize an evaluated value with its semantic result type. Aggregate
    /// constants use the same address-shaped representation as literals.

    pub fn lowerComptimeValueAs(self: *Lowerer, node_idx: NodeIdx, cv: ComptimeValue, ty: TypeIdx) !api.Value {
        return flow.lowerComptimeValueAs(self, node_idx, cv, ty);
    }

    pub fn bindingType(self: *Lowerer, name: []const u8) ?TypeIdx {
        if (self.params.get(name)) |p| return p.ty;
        if (self.locals.get(name)) |l| return l.ty;
        if (self.globalDecl(name)) |decl_idx| return self.checker.nodeType(decl_idx);
        return null;
    }

    /// Type of an expression node, falling back to the binding map for
    /// identifiers the checker did not directly cache a type for.
    pub fn exprType(self: *Lowerer, node_idx: NodeIdx) TypeIdx {
        const node = self.arena.get(node_idx);
        if (node.* == .identifier) {
            if (self.bindingType(self.nameSlice(node.identifier))) |ty| return ty;
        }
        return self.checker.nodeType(node_idx);
    }

    // ========================================================================
    // Misc
    // ========================================================================

    pub fn setBlock(self: *Lowerer, block: api.BasicBlockIdx) void {
        self.ctx.setCurrentBlock(block);
        self.current_block = block;
        self.block_terminated = false;
    }

    pub fn terminated(self: *Lowerer) void {
        self.block_terminated = true;
    }

    pub fn nameSlice(self: *const Lowerer, ref: StringRef) []const u8 {
        return self.arena.sourceSlice(ref, self.source);
    }

    pub fn codegenError(self: *Lowerer, node: NodeIdx, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.gpa, fmt, args) catch |err| {
            std.debug.panic("OOM in codegen: {s}", .{@errorName(err)});
        };
        const loc = diag.locationFromNode(self.arena, self.source, node);
        self.diagnostics.add(.@"error", .codegen, msg, loc) catch {};
    }
    fn addInternalFunction(self: *Lowerer, name: []const u8, ret_ir: api.TypeIdx, param_types: []const TypeIdx, env_hole: u32, sret: bool, preserve_name: bool) !api.FunctionIdx {
        return fns.addInternalFunction(self, name, ret_ir, param_types, env_hole, sret, preserve_name);
    }

    pub fn createInstanceFunction(self: *Lowerer, inst: *GenericInstance) !api.FunctionIdx {
        return fns.createInstanceFunction(self, inst);
    }

    pub fn flushDefersFrom(self: *Lowerer, marker: usize) !void {
        return flow.flushDefersFrom(self, marker);
    }

    pub fn emitDefersFrom(self: *Lowerer, marker: usize) !void {
        return flow.emitDefersFrom(self, marker);
    }

    pub fn emitRegionResetsFrom(self: *Lowerer, marker: usize) !void {
        return flow.emitRegionResetsFrom(self, marker);
    }

    pub fn lowerIfExpr(self: *Lowerer, node_idx: NodeIdx, i: anytype) !api.Value {
        return flow.lowerIfExpr(self, node_idx, i);
    }

    pub fn lowerBranchValue(self: *Lowerer, node_idx: NodeIdx) !api.Value {
        return flow.lowerBranchValue(self, node_idx);
    }

    pub fn lowerForEach(self: *Lowerer, node_idx: NodeIdx, fe: anytype) !void {
        return flow.lowerForEach(self, node_idx, fe);
    }

    pub fn lowerIndexAccess(self: *Lowerer, node_idx: NodeIdx, ia: anytype) !api.Value {
        return flow.lowerIndexAccess(self, node_idx, ia);
    }

    pub fn lowerMatchExpr(self: *Lowerer, node_idx: NodeIdx) !api.Value {
        return flow.lowerMatchExpr(self, node_idx);
    }

    pub fn isEnumType(self: *Lowerer, ty: TypeIdx) bool {
        return flow.isEnumType(self, ty);
    }

    pub fn denseIntMatchArms(self: *Lowerer, m: anytype) !?[]DenseIntArm {
        return flow.denseIntMatchArms(self, m);
    }

    pub fn lowerMatchInt(self: *Lowerer, node_idx: NodeIdx, m: anytype, scrutinee: api.Value, want_value: bool) !api.Value {
        return flow.lowerMatchInt(self, node_idx, m, scrutinee, want_value);
    }

    pub fn lowerMatchEnum(self: *Lowerer, node_idx: NodeIdx, m: anytype, scrutinee: api.Value, want_value: bool) !api.Value {
        return flow.lowerMatchEnum(self, node_idx, m, scrutinee, want_value);
    }

    pub fn isWildcardPattern(self: *Lowerer, pattern: *const Node) bool {
        return flow.isWildcardPattern(self, pattern);
    }

    pub fn matchVariantFor(self: *Lowerer, arm_idx: NodeIdx, pattern: *const Node) ?ast.EnumVariantInfo {
        return flow.matchVariantFor(self, arm_idx, pattern);
    }

    pub fn lowerRegion(self: *Lowerer, r: anytype) !api.Value {
        return flow.lowerRegion(self, r);
    }

    pub fn lowerCast(self: *Lowerer, node_idx: NodeIdx, c: anytype) !api.Value {
        return flow.lowerCast(self, node_idx, c);
    }

    pub fn lowerPropagate(self: *Lowerer, node_idx: NodeIdx, inner: NodeIdx) !api.Value {
        return flow.lowerPropagate(self, node_idx, inner);
    }

    pub fn lowerStringBinary(self: *Lowerer, node_idx: NodeIdx, op: BinaryOp, lhs: api.Value, rhs: api.Value) !api.Value {
        return flow.lowerStringBinary(self, node_idx, op, lhs, rhs);
    }

    pub fn lowerPointerArithmetic(self: *Lowerer, op: BinaryOp, elem_ty: TypeIdx, ptr: api.Value, index: api.Value) !api.Value {
        return flow.lowerPointerArithmetic(self, op, elem_ty, ptr, index);
    }

    pub fn isPackedLvalue(self: *Lowerer, node_idx: NodeIdx, ty: TypeIdx) bool {
        return flow.isPackedLvalue(self, node_idx, ty);
    }

    pub fn lowerDeref(self: *Lowerer, node_idx: NodeIdx, operand_idx: NodeIdx) !api.Value {
        return flow.lowerDeref(self, node_idx, operand_idx);
    }

    pub fn lowerRef(self: *Lowerer, node_idx: NodeIdx, operand_idx: NodeIdx) !api.Value {
        return flow.lowerRef(self, node_idx, operand_idx);
    }

    pub fn defaultRet(self: *Lowerer, ret_ty: TypeIdx) !void {
        return flow.defaultRet(self, ret_ty);
    }

    pub fn returnValue(self: *Lowerer, value: api.Value, ret_ty: TypeIdx) !void {
        return flow.returnValue(self, value, ret_ty);
    }

    pub fn emitMatchPanic(self: *Lowerer, node_idx: NodeIdx) !void {
        return flow.emitMatchPanic(self, node_idx);
    }

    pub fn lowerComptimeValue(self: *Lowerer, node_idx: NodeIdx, cv: ComptimeValue) !api.Value {
        return flow.lowerComptimeValue(self, node_idx, cv);
    }

    pub fn lowerComptimeCall(self: *Lowerer, node_idx: NodeIdx, cc: anytype) !api.Value {
        return flow.lowerComptimeCall(self, node_idx, cc);
    }

    pub fn tailPropagateVariant(self: *Lowerer, body: NodeIdx, ret_ty: TypeIdx) ?ast.EnumVariantInfo {
        return flow.tailPropagateVariant(self, body, ret_ty);
    }

    pub fn lowerFnRef(self: *Lowerer, node_idx: NodeIdx, id: StringRef) !api.Value {
        return calls.lowerFnRef(self, node_idx, id);
    }

    pub fn lowerVariantInit(self: *Lowerer, vi: ast.EnumVariantInfo, c: anytype) !api.Value {
        return calls.lowerVariantInit(self, vi, c);
    }

    pub fn lowerVariantInitValues(self: *Lowerer, vi: ast.EnumVariantInfo, values: []const api.Value) !api.Value {
        return calls.lowerVariantInitValues(self, vi, values);
    }
};

/// Lower a fully checked module into `ctx`.
pub fn lowerAll(
    gpa: Allocator,
    arena: *AstArena,
    source: []const u8,
    type_pool: *TypePool,
    diagnostics: *diag.Diagnostics,
    checker: *typecheck_mod.TypeChecker,
    ctx: *api.Context,
    test_mode: bool,
) !void {
    var lowerer = try Lowerer.init(gpa, arena, source, type_pool, diagnostics, checker, ctx, test_mode);
    defer lowerer.deinit();
    try lowerer.run();
}

/// The source module that owns each lowered function and global. Object
/// emission uses these indices to define each symbol in exactly one object.
pub const GraphOwnership = struct {
    functions: []u32,
    globals: []u32,

    pub fn deinit(self: *GraphOwnership, gpa: Allocator) void {
        gpa.free(self.functions);
        gpa.free(self.globals);
    }
};

pub fn lowerGraph(
    gpa: Allocator,
    graph: *module_graph_mod.ModuleGraph,
    checkers: []const *typecheck_mod.TypeChecker,
    ctx: *api.Context,
    test_mode: bool,
) !void {
    var ownership = try lowerGraphTracked(gpa, graph, checkers, ctx, test_mode);
    ownership.deinit(gpa);
}

pub fn lowerGraphTracked(
    gpa: Allocator,
    graph: *module_graph_mod.ModuleGraph,
    checkers: []const *typecheck_mod.TypeChecker,
    ctx: *api.Context,
    test_mode: bool,
) !GraphOwnership {
    std.debug.assert(graph.modules.items.len == checkers.len);
    const entry_module = graph.entry() orelse {
        const functions = try gpa.alloc(u32, 0);
        errdefer gpa.free(functions);
        const globals = try gpa.alloc(u32, 0);
        return .{ .functions = functions, .globals = globals };
    };
    const entry_id = graph.entry_module.?;
    const registry = try LoweringRegistry.create(gpa);
    defer registry.destroy(gpa);

    var function_owners: std.ArrayListUnmanaged(u32) = .empty;
    errdefer function_owners.deinit(gpa);
    var global_owners: std.ArrayListUnmanaged(u32) = .empty;
    errdefer global_owners.deinit(gpa);

    var lowerers: std.ArrayList(Lowerer) = .empty;
    defer {
        for (lowerers.items) |*lowerer| lowerer.deinit();
        lowerers.deinit(gpa);
    }
    try lowerers.ensureTotalCapacity(gpa, graph.modules.items.len);

    for (graph.modules.items, 0..) |module, i| {
        const is_entry = i == entry_id;
        const lowerer = try Lowerer.initWithRegistry(
            gpa,
            &graph.arena,
            module.source,
            &graph.type_pool,
            graph.diagnostics,
            checkers[i],
            ctx,
            test_mode and is_entry,
            registry,
            false,
            @intCast(i),
            entry_module.source_id,
        );
        lowerers.appendAssumeCapacity(lowerer);
    }

    for (lowerers.items, 0..) |*lowerer, i| {
        const function_start = ctx.getFunctionCount();
        const global_start = ctx.getGlobalCount();
        try lowerer.declareModule();
        for (function_start..ctx.getFunctionCount()) |_| try function_owners.append(gpa, @intCast(i));
        for (global_start..ctx.getGlobalCount()) |_| try global_owners.append(gpa, @intCast(i));
    }
    for (lowerers.items, 0..) |*lowerer, i| {
        const function_start = ctx.getFunctionCount();
        const global_start = ctx.getGlobalCount();
        try lowerer.lowerBodies();
        for (function_start..ctx.getFunctionCount()) |_| try function_owners.append(gpa, @intCast(i));
        for (global_start..ctx.getGlobalCount()) |_| try global_owners.append(gpa, @intCast(i));
    }
    if (test_mode) {
        const function_start = ctx.getFunctionCount();
        const global_start = ctx.getGlobalCount();
        const entry_lowerer = &lowerers.items[entry_id];
        for (lowerers.items, 0..) |*lowerer, i| {
            if (i == entry_id) continue;
            try entry_lowerer.test_names.appendSlice(gpa, lowerer.test_names.items);
            try entry_lowerer.test_fns.appendSlice(gpa, lowerer.test_fns.items);
        }
        try entry_lowerer.generateTestMain();
        for (function_start..ctx.getFunctionCount()) |_| try function_owners.append(gpa, @intCast(entry_id));
        for (global_start..ctx.getGlobalCount()) |_| try global_owners.append(gpa, @intCast(entry_id));
    }

    const functions = try function_owners.toOwnedSlice(gpa);
    errdefer gpa.free(functions);
    const globals = try global_owners.toOwnedSlice(gpa);
    return .{ .functions = functions, .globals = globals };
}

pub fn effectiveArgNodes(
    args: []const NodeIdx,
    piped: ?NodeIdx,
    hole: ?usize,
    buf: *[8]NodeIdx,
) ?[]const NodeIdx {
    var n: usize = 0;
    if (piped) |p| {
        if (hole) |h| {
            for (args, 0..) |arg, i| {
                if (n >= buf.len) return null;
                buf[n] = if (i == h) p else arg;
                n += 1;
            }
        } else {
            if (n >= buf.len) return null;
            buf[n] = p;
            n += 1;
            for (args) |arg| {
                if (n >= buf.len) return null;
                buf[n] = arg;
                n += 1;
            }
        }
    } else {
        for (args) |arg| {
            if (n >= buf.len) return null;
            buf[n] = arg;
            n += 1;
        }
    }
    return buf[0..n];
}

// ============================================================================
// Aggregate layout
// ============================================================================
//
// Structs are plain aggregates: fields packed in declaration order with no
// header preamble, each occupying one 8-byte slot to match the backend's
// slot-based codegen. A struct lives on the stack in one `allocaBytes`
// region.
//
// An enum value is a pointer to a stack block laid out as:
//
// ```text
// [ tag: i64 ][ payload 0 ][ payload 1 ] ...
// ```
//
// The tag is the variant's index in declaration order. Payload slots are
// 8 bytes each; the block is sized by the constructing variant's own
// payload count.

/// Total byte size of a stack-allocated struct.
fn structSize(arena: *const AstArena, decl_idx: NodeIdx) u32 {
    return call_abi.structByteSize(arena, decl_idx);
}

/// Byte offset of a named field inside a struct.
pub fn structFieldOffset(arena: *const AstArena, source: []const u8, decl_idx: NodeIdx, field_name: []const u8) ?u64 {
    const decl = arena.get(decl_idx);
    const fields: []const NodeIdx = switch (decl.*) {
        .struct_decl => |s| s.fields.indices,
        else => return null,
    };
    for (fields, 0..) |field_idx, i| {
        const field = arena.get(field_idx);
        const name = switch (field.*) {
            .field => |f| f.name,
            else => continue,
        };
        if (std.mem.eql(u8, arena.sourceSlice(name, source), field_name)) {
            return 8 * @as(u64, @intCast(i));
        }
    }
    return null;
}

/// Byte offset of enum payload slot `index`, after the 8-byte tag.
pub fn enumPayloadOffset(index: u64) u64 {
    return 8 * (index + 1);
}

/// Total byte size of an enum block holding `payload_count` payload slots.
pub fn enumSizeFor(payload_count: u64) u32 {
    return @intCast(8 * (payload_count + 1));
}

// ============================================================================
// Tests
// ============================================================================

const TestResult = struct {
    arena: AstArena,
    type_pool: TypePool,
    diagnostics: diag.Diagnostics,
    ctx: *api.Context,

    pub fn deinit(self: *TestResult) void {
        self.ctx.deinit();
        self.arena.deinit();
        self.type_pool.deinit();
        self.diagnostics.deinit();
    }

    pub fn text(self: *TestResult, buf: []u8) []const u8 {
        var w = std.Io.Writer.fixed(buf);
        self.ctx.print(&w) catch unreachable;
        return buf[0..w.end];
    }
};

fn runLower(allocator: Allocator, source: []const u8) !TestResult {
    return runLowerTarget(allocator, source, .linux_x86_64);
}

fn runLowerTarget(allocator: Allocator, source: []const u8, target: ferro.Target) !TestResult {
    var arena = AstArena.init(allocator);
    var lex = @import("../lexer/lexer.zig").Lexer.init(allocator, source);
    defer lex.deinit();
    const tokens = try lex.tokenize();
    var diags = diag.Diagnostics.init(allocator);
    diags.owns_messages = true;
    var parser = @import("../parser/parser.zig").Parser.init(allocator, tokens, source, &arena, &diags);
    const module_node = parser.parseModule();
    var type_pool = TypePool.init(allocator);
    var checker: typecheck_mod.TypeChecker = undefined;
    {
        var resolver = @import("../semantic/resolve.zig").Resolver.init(allocator, &arena, source, &type_pool, &diags, module_node);
        defer resolver.deinit();
        try resolver.resolve();
        checker = typecheck_mod.TypeChecker.init(allocator, &arena, source, &type_pool, &diags, &resolver.scopes, module_node);
        try checker.check();
    }
    const ctx = try api.Context.init(allocator, target);
    errdefer ctx.deinit();
    try lowerAll(allocator, &arena, source, &type_pool, &diags, &checker, ctx, false);
    checker.deinit();
    return .{ .arena = arena, .type_pool = type_pool, .diagnostics = diags, .ctx = ctx };
}

fn expectBranchCount(text: []const u8, target: []const u8, expected: usize) !void {
    var count: usize = 0;
    var offset: usize = 0;
    while (std.mem.indexOfPos(u8, text, offset, target)) |pos| {
        count += 1;
        offset = pos + target.len;
    }
    try std.testing.expectEqual(expected, count);
}

fn checkLower(allocator: Allocator, source: []const u8) !TestResult {
    var res = try runLower(allocator, source);
    errdefer {
        res.ctx.deinit();
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(!res.diagnostics.hasErrors());
    return res;
}

fn checkLowerTarget(allocator: Allocator, source: []const u8, target: ferro.Target) !TestResult {
    var res = try runLowerTarget(allocator, source, target);
    errdefer res.deinit();
    try std.testing.expect(!res.diagnostics.hasErrors());
    return res;
}

fn findTestFunction(res: *TestResult, name: []const u8) api.FunctionIdx {
    for (0..res.ctx.getFunctionCount()) |i| {
        const fidx: api.FunctionIdx = @fromBackingInt(@intCast(i));
        if (std.mem.eql(u8, res.ctx.getFunctionName(fidx), name)) return fidx;
    }
    unreachable;
}

test "lower: module graph emits direct cross-module calls with unique symbols" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.wfr", .data =
        \\import math as m
        \\fn main() -> i32 { return m.value(2, 3) - 10 }
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "math.wfr", .data =
        \\import ops
        \\fn value(a: i32, b: i32) -> i32 { return ops.value(a, b) * 2 }
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ops.wfr", .data =
        \\fn value(a: i32, b: i32) -> i32 { return a + b }
    });

    var diagnostics = diag.Diagnostics.init(std.testing.allocator);
    diagnostics.owns_messages = true;
    defer diagnostics.deinit();
    var graph = module_graph_mod.ModuleGraph.init(std.testing.allocator, &diagnostics);
    defer graph.deinit();
    try graph.load(std.testing.io, tmp.dir, "main.wfr");
    try std.testing.expect(!diagnostics.hasErrors());

    var checkers: std.ArrayList(*typecheck_mod.TypeChecker) = .empty;
    defer {
        for (checkers.items) |checker| {
            checker.deinit();
            std.testing.allocator.destroy(checker);
        }
        checkers.deinit(std.testing.allocator);
    }
    for (graph.modules.items) |module| {
        const checker = try std.testing.allocator.create(typecheck_mod.TypeChecker);
        checker.* = typecheck_mod.TypeChecker.initInGraphShared(
            std.testing.allocator,
            &graph.arena,
            module.source,
            &graph.type_pool,
            &diagnostics,
            &graph.scopes,
            module.scope,
            module.node,
            module.source_id,
            &graph.semantic_state,
        );
        try checkers.append(std.testing.allocator, checker);
        try checker.check();
    }
    try std.testing.expect(!diagnostics.hasErrors());

    const ctx = try api.Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();
    try lowerGraph(std.testing.allocator, &graph, checkers.items, ctx, false);
    try std.testing.expect(!diagnostics.hasErrors());

    var buf: [32768]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try ctx.print(&writer);
    const text = buf[0..writer.end];
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @main()") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @__wfr_m1_value(") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @__wfr_m2_value(") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "call @fn1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "call @fn2") != null);
}

test "lower: module graph shares generic instances and qualifies nominal type mangling" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.wfr", .data =
        \\import left
        \\import right
        \\import ops
        \\fn main() -> i32 {
        \\    let pair: ops.Pair[i32, i32] = left.make_pair(7, 9)
        \\    let choice: ops.Choice[i32] = ops.choose(11)
        \\    let l = left.make_token(2)
        \\    let r = right.make_token(3)
        \\    return right.pair_sum(pair) + right.read_choice(choice) + l.value + r.value - 32
        \\}
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "left.wfr", .data =
        \\import ops
        \\struct Token { value: i32 }
        \\fn twice(value: i32) -> i32 { return ops.identity(value) * 2 }
        \\fn make_pair(first: i32, second: i32) -> ops.Pair[i32, i32] { return ops.make_pair(first, second) }
        \\fn make_token(value: i32) -> Token { return ops.identity(Token{ .value = value }) }
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "right.wfr", .data =
        \\import ops
        \\struct Token { value: i32 }
        \\fn twice(value: i32) -> i32 { return ops.identity[i32](value) * 2 }
        \\fn pair_sum(pair: ops.Pair[i32, i32]) -> i32 { return pair.first + pair.second }
        \\fn read_choice(choice: ops.Choice[i32]) -> i32 { return ops.choice_value(choice) }
        \\fn make_token(value: i32) -> Token { return ops.identity(Token{ .value = value }) }
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ops.wfr", .data =
        \\struct Pair[A, B] { first: A, second: B }
        \\enum Choice[T] { Some(T), None }
        \\fn identity[T](value: T) -> T { return value }
        \\fn make_pair[A, B](first: A, second: B) -> Pair[A, B] { return Pair{ .first = first, .second = second } }
        \\fn choose(value: i32) -> Choice[i32] { return Some(value) }
        \\fn choice_value(choice: Choice[i32]) -> i32 { return match choice { Some(value) => value, None => 0 } }
    });

    var diagnostics = diag.Diagnostics.init(std.testing.allocator);
    diagnostics.owns_messages = true;
    defer diagnostics.deinit();
    var graph = module_graph_mod.ModuleGraph.init(std.testing.allocator, &diagnostics);
    defer graph.deinit();
    try graph.load(std.testing.io, tmp.dir, "main.wfr");
    try std.testing.expect(!diagnostics.hasErrors());

    var checkers: std.ArrayList(*typecheck_mod.TypeChecker) = .empty;
    defer {
        for (checkers.items) |checker| {
            checker.deinit();
            std.testing.allocator.destroy(checker);
        }
        checkers.deinit(std.testing.allocator);
    }
    for (graph.modules.items) |module| {
        const checker = try std.testing.allocator.create(typecheck_mod.TypeChecker);
        checker.* = typecheck_mod.TypeChecker.initInGraphShared(
            std.testing.allocator,
            &graph.arena,
            module.source,
            &graph.type_pool,
            &diagnostics,
            &graph.scopes,
            module.scope,
            module.node,
            module.source_id,
            &graph.semantic_state,
        );
        try checkers.append(std.testing.allocator, checker);
        try checker.check();
    }
    try std.testing.expect(!diagnostics.hasErrors());
    try std.testing.expectEqual(@as(usize, 4), graph.semantic_state.instance_list.items.len);

    const ctx = try api.Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();
    try lowerGraph(std.testing.allocator, &graph, checkers.items, ctx, false);
    try std.testing.expect(!diagnostics.hasErrors());

    var buf: [131072]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try ctx.print(&writer);
    const text = buf[0..writer.end];
    try expectBranchCount(text, "fn @__wfr_m2_identity__i32(", 1);
    try expectBranchCount(text, "fn @__wfr_m2_identity__m1_Token(", 1);
    try expectBranchCount(text, "fn @__wfr_m2_identity__m3_Token(", 1);
    try expectBranchCount(text, "fn @__wfr_m2_make_pair__i32_i32(", 1);
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @main()") != null);

    const bytes = try ctx.emitObject();
    defer ctx.gpa.free(bytes);
    try std.testing.expect(bytes.len != 0);
}

test "lower: int return" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    return 42
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @main() {") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "iconst 42") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ret %0") != null);
}

test "lower: unreachable emits a trap without a fallthrough return" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    unreachable
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "    trap\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ret %") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ret_void") == null);
}

test "lower: arithmetic and calls" {
    var res = try checkLower(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 {
        \\    return a + b
        \\}
        \\fn main() -> i32 {
        \\    return add(3, 4)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // R14: `add` takes a hidden env parameter first, so its visible params
    // occupy slots 1 and 2.
    try std.testing.expect(std.mem.indexOf(u8, text, "add %1, %2") != null);
    // The call site primes the hidden env argument with a null env.
    try std.testing.expect(std.mem.indexOf(u8, text, "call @fn0(%") != null);
}

test "lower: print lowers to an extern call into the runtime" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    print("Hello, world!")
        \\    return 42
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // The prelude name is gone: what reaches the IR is the runtime symbol.
    try std.testing.expect(std.mem.indexOf(u8, text, "wfr_std_print") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "extern_call") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "iconst 42") != null);
}

test "lower: panic prelude calls the runtime panic path" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    panic("explicit failure")
        \\    return 0
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "extern_call wfr_std_panic(") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "call @") == null);
}

test "lower: extern calls have no env and return usable SSA values" {
    var res = try checkLower(std.testing.allocator,
        \\extern fn external_len(value: String) -> i64
        \\extern fn external_print(value: i64)
        \\fn main() -> i32 {
        \\    external_print(external_len("abc"))
        \\    return 0
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "extern external_len") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "extern external_print") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @external_len") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @external_print") == null);

    const main = res.ctx.getFunction(findTestFunction(&res, "main"));
    var extern_count: usize = 0;
    var len_result: u32 = 0;
    for (main.instructions.items, 0..) |inst, inst_idx| {
        if (inst.opcode != .extern_call) continue;
        const ops = main.getOperands(inst.operands);
        // Operand zero is the extern symbol; the only other operand is the
        // visible C argument, with no hidden environment slot.
        try std.testing.expectEqual(@as(usize, 2), ops.len);
        if (extern_count == 0) {
            len_result = main.param_count + @as(u32, @intCast(inst_idx));
        } else {
            try std.testing.expectEqual(len_result, ops[1]);
        }
        extern_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), extern_count);
}

test "lower: a generic fn is monomorphized per type argument" {
    var res = try checkLower(std.testing.allocator,
        \\fn first[T](a: T, b: T) -> T {
        \\    return a
        \\}
        \\fn main() -> i32 {
        \\    let x = first(1, 2)
        \\    return x
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // The template has no function of its own; the instance carries the
    // mangled symbol `first__i32` (R22).
    try std.testing.expect(std.mem.indexOf(u8, text, "first__i32") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @first__i32(") != null);
}

test "lower: expression-body fn shorthand returns its value" {
    var res = try checkLower(std.testing.allocator,
        \\fn dbl(x: i32) -> i32 = x * 2
        \\fn main() -> i32 {
        \\    return dbl(21)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "mul %1, %2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ret %3") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "call @fn0(%") != null);
}

test "lower: if statement with else and assignment" {
    var res = try checkLower(std.testing.allocator,
        \\fn sign(x: i32) -> i32 {
        \\    mut r: i32 = 0
        \\    if x > 0 {
        \\        r = 1
        \\    } else {
        \\        r = -1
        \\    }
        \\    return r
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "cond_br") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "bb3:") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "store") != null);
}

test "lower: while loop" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    mut s: i32 = 0
        \\    mut i: i32 = 0
        \\    while i < 10 {
        \\        s = s + i
        \\        i = i + 1
        \\    }
        \\    return s
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp slt") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "bb1:") != null);
}

test "lower: break and continue target while exit and header through if and match" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    mut i: i32 = 0
        \\    while i < 10 {
        \\        i = i + 1
        \\        if i == 3 { continue }
        \\        match i {
        \\            8 => { break },
        \\            _ => { i = i + 0 },
        \\        }
        \\    }
        \\    return i
        \\}
    );
    defer res.deinit();

    var buf: [16384]u8 = undefined;
    const text = res.text(&buf);
    // bb1 is the header: entry, continue, and the ordinary back edge.
    try expectBranchCount(text, "br bb1\n", 3);
    // bb3 is the loop exit, reached by the break inside the match arm.
    try expectBranchCount(text, "br bb3\n", 1);
}

test "lower: break and continue target for-range exit and latch" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    mut total: i32 = 0
        \\    for i in 0..10 {
        \\        if i == 3 { continue }
        \\        if i == 8 { break }
        \\        total = total + i
        \\    }
        \\    return total
        \\}
    );
    defer res.deinit();

    var buf: [16384]u8 = undefined;
    const text = res.text(&buf);
    // bb3 is the increment latch: continue and ordinary body fallthrough.
    try expectBranchCount(text, "br bb3\n", 2);
    // bb4 is the loop exit, reached by the break in the nested if.
    try expectBranchCount(text, "br bb4\n", 1);
}

test "lower: labels target outer while and inner for loop blocks" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    mut total: i32 = 0
        \\    mut i: i32 = 0
        \\    outer: while i < 4 {
        \\        i = i + 1
        \\        inner: for j in 0..5 {
        \\            if i == 4 { break outer }
        \\            if j == 2 { continue inner }
        \\            if j == 3 { continue outer }
        \\            total = total + 1
        \\        }
        \\    }
        \\    return total
        \\}
    );
    defer res.deinit();

    var buf: [16384]u8 = undefined;
    const text = res.text(&buf);
    // bb3 is the outer while exit, targeted from inside the inner for.
    try expectBranchCount(text, "br bb3\n", 1);
    // bb6 is the inner for latch: targeted continue plus ordinary fallthrough.
    try expectBranchCount(text, "br bb6\n", 2);
    // bb1 is the outer while header: entry, targeted continue, and back edge.
    try expectBranchCount(text, "br bb1\n", 3);
}

test "lower: for range loop" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    mut s: i32 = 0
        \\    for i in 0..10 {
        \\        s = s + i
        \\    }
        \\    return s
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp slt") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "load") != null);
}

test "lower: short-circuit and with phi" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> bool {
        \\    let b = 1 < 2 && 3 < 4
        \\    return b
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "phi") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "cond_br") != null);
}

test "lower: short-circuit checked indexing has verified phi predecessors" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> bool {
        \\    let text = "abc"
        \\    return text.len == 3 && text[1] == 'b' || text.len != 3 || text[0] == 'a'
        \\}
    );
    defer res.deinit();

    const verify_ir = @import("Tungsten").verify_ir;
    var verifier = verify_ir.init(std.testing.allocator, &res.ctx.module);
    defer verify_ir.deinit(&verifier);
    _ = try verify_ir.verifyAll(&verifier);
    for (verifier.reports.items) |report| {
        try std.testing.expect(std.mem.indexOf(u8, report.message, "not a predecessor") == null);
    }
}

test "lower: struct init and field access" {
    var res = try checkLower(std.testing.allocator,
        \\struct Vec2 {
        \\    x: f64
        \\    y: f64
        \\}
        \\fn main() -> f64 {
        \\    let v: Vec2 = Vec2{ .x = 1.0, .y = 2.0 }
        \\    return v.x
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "alloca 16") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ptr_add") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fconst 0x3ff0000000000000") != null);
}

test "lower: small aggregate copies stay on the inline slot path" {
    var res = try checkLower(std.testing.allocator,
        \\struct Pair {
        \\    x: i32
        \\    y: i32
        \\}
        \\fn sum(value: Pair) -> i32 {
        \\    return value.x + value.y
        \\}
        \\fn main() -> i32 {
        \\    let original = Pair{ .x = 3, .y = 4 }
        \\    let copy = original
        \\    return sum(copy)
        \\}
    );
    defer res.deinit();

    var buf: [16384]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "alloca 16") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "load") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "store") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "wfr_std_memcpy") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "wfr_std_memset") == null);
}

test "lower: aggregate arguments use eight-byte classes and caller-owned large copies" {
    var res = try checkLower(std.testing.allocator,
        \\struct Single { x: i32 }
        \\struct Pair { x: i32, y: i32 }
        \\struct Wide { x: i32, y: i32, z: i32 }
        \\fn readSingle(value: Single) -> i32 { return value.x }
        \\fn sumPair(value: Pair) -> i32 { return value.x + value.y }
        \\fn sumWide(value: Wide) -> i32 { return value.x + value.y + value.z }
        \\fn applyPair(f: fn(Pair) -> i32, value: Pair) -> i32 { return f(value) }
        \\fn applyWide(f: fn(Wide) -> i32, value: Wide) -> i32 { return f(value) }
        \\fn sumSlice(values: []i32) -> i32 { return values[0] + values[1] }
        \\fn main() -> i32 {
        \\    let one = Single{ .x = 1 }
        \\    let pair = Pair{ .x = 2, .y = 3 }
        \\    let wide = Wide{ .x = 4, .y = 5, .z = 6 }
        \\    let array = [2, 4]
        \\    let slice: []i32 = array[..]
        \\    return readSingle(one) + sumPair(pair) + sumWide(wide) + applyPair(sumPair, pair) + applyWide(sumWide, wide) + sumSlice(slice)
        \\}
    );
    defer res.deinit();

    const single_fidx = findTestFunction(&res, "readSingle");
    const pair_fidx = findTestFunction(&res, "sumPair");
    const wide_fidx = findTestFunction(&res, "sumWide");
    const apply_fidx = findTestFunction(&res, "applyPair");
    const apply_wide_fidx = findTestFunction(&res, "applyWide");
    const slice_fidx = findTestFunction(&res, "sumSlice");
    try std.testing.expectEqual(@as(u32, 2), res.ctx.getFunction(single_fidx).param_count);
    try std.testing.expectEqual(@as(u32, 3), res.ctx.getFunction(pair_fidx).param_count);
    try std.testing.expectEqual(@as(u32, 2), res.ctx.getFunction(wide_fidx).param_count);
    try std.testing.expectEqual(@as(u32, 5), res.ctx.getFunction(apply_fidx).param_count);
    try std.testing.expectEqual(@as(u32, 4), res.ctx.getFunction(apply_wide_fidx).param_count);
    try std.testing.expectEqual(@as(u32, 3), res.ctx.getFunction(slice_fidx).param_count);

    const main_fn = res.ctx.getFunction(findTestFunction(&res, "main"));
    var saw_single = false;
    var saw_pair = false;
    var saw_wide = false;
    var saw_apply = false;
    var saw_apply_wide = false;
    var saw_slice = false;
    for (main_fn.instructions.items) |inst| {
        if (inst.opcode != .call) continue;
        const ops = main_fn.getOperands(inst.operands);
        if (ops[0] == @backingInt(single_fidx)) {
            try std.testing.expectEqual(@as(usize, 3), ops.len);
            try std.testing.expectEqual(api.Opcode.load, main_fn.instructions.items[ops[2] - main_fn.param_count].opcode);
            saw_single = true;
        } else if (ops[0] == @backingInt(pair_fidx)) {
            try std.testing.expectEqual(@as(usize, 4), ops.len);
            try std.testing.expectEqual(api.Opcode.load, main_fn.instructions.items[ops[2] - main_fn.param_count].opcode);
            try std.testing.expectEqual(api.Opcode.load, main_fn.instructions.items[ops[3] - main_fn.param_count].opcode);
            saw_pair = true;
        } else if (ops[0] == @backingInt(wide_fidx)) {
            try std.testing.expectEqual(@as(usize, 3), ops.len);
            const copy = main_fn.instructions.items[ops[2] - main_fn.param_count];
            try std.testing.expectEqual(api.Opcode.alloca, copy.opcode);
            try std.testing.expectEqual(@as(u32, 24), main_fn.getOperands(copy.operands)[0]);
            saw_wide = true;
        } else if (ops[0] == @backingInt(apply_fidx)) {
            try std.testing.expectEqual(@as(usize, 6), ops.len);
            for (ops[2..6]) |operand| {
                try std.testing.expectEqual(api.Opcode.load, main_fn.instructions.items[operand - main_fn.param_count].opcode);
            }
            saw_apply = true;
        } else if (ops[0] == @backingInt(apply_wide_fidx)) {
            try std.testing.expectEqual(@as(usize, 5), ops.len);
            try std.testing.expectEqual(api.Opcode.load, main_fn.instructions.items[ops[2] - main_fn.param_count].opcode);
            try std.testing.expectEqual(api.Opcode.load, main_fn.instructions.items[ops[3] - main_fn.param_count].opcode);
            try std.testing.expectEqual(api.Opcode.alloca, main_fn.instructions.items[ops[4] - main_fn.param_count].opcode);
            saw_apply_wide = true;
        } else if (ops[0] == @backingInt(slice_fidx)) {
            try std.testing.expectEqual(@as(usize, 4), ops.len);
            try std.testing.expectEqual(api.Opcode.load, main_fn.instructions.items[ops[2] - main_fn.param_count].opcode);
            try std.testing.expectEqual(api.Opcode.load, main_fn.instructions.items[ops[3] - main_fn.param_count].opcode);
            saw_slice = true;
        }
    }
    try std.testing.expect(saw_single and saw_pair and saw_wide and saw_apply and saw_apply_wide and saw_slice);

    const apply_fn = res.ctx.getFunction(apply_fidx);
    var saw_indirect_pair = false;
    for (apply_fn.instructions.items) |inst| {
        if (inst.opcode != .call_ptr) continue;
        const ops = apply_fn.getOperands(inst.operands);
        try std.testing.expectEqual(@as(usize, 3), ops.len);
        saw_indirect_pair = true;
    }
    try std.testing.expect(saw_indirect_pair);

    const apply_wide_fn = res.ctx.getFunction(apply_wide_fidx);
    var saw_indirect_wide = false;
    for (apply_wide_fn.instructions.items) |inst| {
        if (inst.opcode != .call_ptr) continue;
        const ops = apply_wide_fn.getOperands(inst.operands);
        try std.testing.expectEqual(@as(usize, 2), ops.len);
        const copy = apply_wide_fn.instructions.items[ops[1] - apply_wide_fn.param_count];
        try std.testing.expectEqual(api.Opcode.alloca, copy.opcode);
        try std.testing.expectEqual(@as(u32, 24), apply_wide_fn.getOperands(copy.operands)[0]);
        saw_indirect_wide = true;
    }
    try std.testing.expect(saw_indirect_wide);

    // The caller performs the large-argument copy; the callee only reads it.
    for (res.ctx.getFunction(wide_fidx).instructions.items) |inst| {
        try std.testing.expect(inst.opcode != .extern_call);
    }
    var buf: [65536]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "extern_call wfr_std_memcpy(") != null);
}

test "lower: aggregate argument registers follow SysV and Win64" {
    const source =
        \\struct Pair { x: i32, y: i32 }
        \\fn sumPair(value: Pair) -> i32 { return value.x + value.y }
        \\fn main() -> i32 {
        \\    return sumPair(Pair{ .x = 3, .y = 4 })
        \\}
    ;

    var sysv = try checkLowerTarget(std.testing.allocator, source, .linux_x86_64);
    defer sysv.deinit();
    const sysv_bytes = try sysv.ctx.emitObject();
    defer sysv.ctx.gpa.free(sysv_bytes);
    try std.testing.expectEqualSlices(u8, sysv_bytes[0..4], &.{ 0x7f, 'E', 'L', 'F' });
    // The two Pair words are marshalled through RSI and RDX after the env in RDI.
    try std.testing.expect(std.mem.indexOf(u8, sysv_bytes, &.{ 0x48, 0x8b, 0xb5 }) != null);
    try std.testing.expect(std.mem.indexOf(u8, sysv_bytes, &.{ 0x48, 0x8b, 0x95 }) != null);
    try std.testing.expect(std.mem.indexOf(u8, sysv_bytes, &.{ 0x48, 0x89, 0xb5 }) != null);
    try std.testing.expect(std.mem.indexOf(u8, sysv_bytes, &.{ 0x48, 0x89, 0x95 }) != null);

    var win = try checkLowerTarget(std.testing.allocator, source, .windows_x86_64);
    defer win.deinit();
    const win_bytes = try win.ctx.emitObject();
    defer win.ctx.gpa.free(win_bytes);
    try std.testing.expectEqualSlices(u8, win_bytes[0..2], &.{ 0x64, 0x86 });
    // Win64 uses RDX and R8 for those words after the env in RCX.
    try std.testing.expect(std.mem.indexOf(u8, win_bytes, &.{ 0x48, 0x8b, 0x95 }) != null);
    try std.testing.expect(std.mem.indexOf(u8, win_bytes, &.{ 0x4c, 0x8b, 0x85 }) != null);
    try std.testing.expect(std.mem.indexOf(u8, win_bytes, &.{ 0x48, 0x89, 0x95 }) != null);
    try std.testing.expect(std.mem.indexOf(u8, win_bytes, &.{ 0x4c, 0x89, 0x85 }) != null);
}

test "lower: large aggregate copies and zero-init use runtime bulk operations" {
    var res = try checkLower(std.testing.allocator,
        \\struct Wide {
        \\    x: i32
        \\    y: i32
        \\    z: i32
        \\}
        \\fn sum(value: Wide) -> i32 {
        \\    return value.x + value.y + value.z
        \\}
        \\fn main() -> i32 {
        \\    let original = Wide{ .x = 3, .z = 5 }
        \\    let copy = original
        \\    mut assigned = Wide{ .x = 0, .y = 0, .z = 0 }
        \\    assigned = copy
        \\    return sum(assigned)
        \\}
    );
    defer res.deinit();

    var buf: [32768]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "alloca 24") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "iconst 24") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "extern_call wfr_std_memcpy(") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "extern_call wfr_std_memset(") != null);
}

test "lower: large aggregate returns use hidden caller slots" {
    var res = try checkLower(std.testing.allocator,
        \\struct Wide {
        \\    a: i32
        \\    b: i32
        \\    c: i32
        \\    d: i32
        \\    e: i32
        \\    f: i32
        \\    g: i32
        \\    h: i32
        \\}
        \\struct Pair { x: i32, y: i32 }
        \\fn makeWide() -> Wide {
        \\    return Wide{ .a = 1, .b = 2, .c = 3, .d = 4, .e = 5, .f = 6, .g = 7, .h = 8 }
        \\}
        \\fn makePair() -> Pair {
        \\    return Pair{ .x = 10, .y = 20 }
        \\}
        \\fn main() -> i32 {
        \\    let wide = makeWide()
        \\    let pair = makePair()
        \\    return wide.a + pair.x
        \\}
    );
    defer res.deinit();

    const wide_fidx = findTestFunction(&res, "makeWide");
    const pair_fidx = findTestFunction(&res, "makePair");
    const main_fidx = findTestFunction(&res, "main");
    const wide_fn = res.ctx.getFunction(wide_fidx);
    const main_fn = res.ctx.getFunction(main_fidx);

    // env + hidden return slot for Wide; only env for the 16-byte Pair.
    try std.testing.expectEqual(@as(u32, 2), wide_fn.param_count);
    try std.testing.expectEqual(@as(u32, 1), res.ctx.getFunction(pair_fidx).param_count);

    var saw_wide_return = false;
    var saw_wide_call = false;
    var saw_pair_call = false;
    for (wide_fn.instructions.items) |inst| {
        if (inst.opcode != .ret) continue;
        const ops = wide_fn.getOperands(inst.operands);
        try std.testing.expectEqual(@as(u32, 1), ops[0]);
        saw_wide_return = true;
    }
    for (main_fn.instructions.items) |inst| {
        if (inst.opcode != .call) continue;
        const ops = main_fn.getOperands(inst.operands);
        if (ops[0] == @backingInt(wide_fidx)) {
            // Callee index, null env, then the caller's 64-byte alloca.
            try std.testing.expectEqual(@as(usize, 3), ops.len);
            const sret_inst = main_fn.instructions.items[ops[2] - main_fn.param_count];
            try std.testing.expectEqual(api.Opcode.alloca, sret_inst.opcode);
            try std.testing.expectEqual(@as(u32, 64), main_fn.getOperands(sret_inst.operands)[0]);
            saw_wide_call = true;
        } else if (ops[0] == @backingInt(pair_fidx)) {
            // A small aggregate has no hidden return-slot argument.
            try std.testing.expectEqual(@as(usize, 2), ops.len);
            saw_pair_call = true;
        }
    }
    try std.testing.expect(saw_wide_return);
    try std.testing.expect(saw_wide_call);
    try std.testing.expect(saw_pair_call);

    var buf: [32768]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "extern_call wfr_std_memcpy(") != null);
}

test "lower: small aggregate fallthrough returns zeroed storage" {
    var res = try checkLower(std.testing.allocator,
        \\struct Pair { x: i32, y: i32 }
        \\fn defaultPair() -> Pair {}
        \\fn main() -> i32 {
        \\    let pair = defaultPair()
        \\    return pair.x
        \\}
    );
    defer res.deinit();

    const pair_fn = res.ctx.getFunction(findTestFunction(&res, "defaultPair"));
    var zero_alloca: ?u32 = null;
    for (pair_fn.instructions.items, 0..) |inst, i| {
        if (inst.opcode == .alloca and pair_fn.getOperands(inst.operands)[0] == 16) {
            zero_alloca = pair_fn.param_count + @as(u32, @intCast(i));
        }
        if (inst.opcode == .ret) {
            const result = pair_fn.getOperands(inst.operands)[0];
            try std.testing.expect(zero_alloca != null);
            try std.testing.expectEqual(zero_alloca.?, result);
        }
    }
    try std.testing.expect(zero_alloca != null);
}

test "lower: aggregate layout has no header preamble" {
    // Structs are plain aggregates (8-byte slots, no header preamble) and
    // enums are tag + payload slots at fixed offsets.
    try std.testing.expectEqual(@as(u64, 8), enumPayloadOffset(0));
    try std.testing.expectEqual(@as(u64, 16), enumPayloadOffset(1));
    try std.testing.expectEqual(@as(u32, 16), enumSizeFor(1));
    try std.testing.expectEqual(@as(u32, 24), enumSizeFor(2));
}

test "lower: free function over a struct is a named call over gep fields" {
    var res = try checkLower(std.testing.allocator,
        \\struct Vec2 {
        \\    x: f64
        \\    y: f64
        \\}
        \\fn sum(v: Vec2) -> f64 {
        \\    return v.x + v.y
        \\}
        \\fn main() -> f64 {
        \\    let v: Vec2 = Vec2{ .x = 1.0, .y = 2.0 }
        \\    return sum(v)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // The declaration keeps its name and the call is a direct call — there is
    // no receiver argument and no dispatch through a table.
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @sum()") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "call @fn") != null);
    // Field reads are static byte-offset geps on the aggregate parameter.
    try std.testing.expect(std.mem.indexOf(u8, text, "ptr_add") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fadd") != null);
}

test "lower: a free function mutates a struct through a `&mut` parameter" {
    var res = try checkLower(std.testing.allocator,
        \\struct Vec2 {
        \\    x: f64
        \\    y: f64
        \\}
        \\fn scale(v: &mut Vec2, factor: f64) {
        \\    v.x = v.x * factor
        \\    v.y = v.y * factor
        \\}
        \\fn main() -> f64 {
        \\    mut v: Vec2 = Vec2{ .x = 3.0, .y = 4.0 }
        \\    scale(&mut v, 2.0)
        \\    return v.x
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // The `&mut T` parameter arrives as the aggregate's block pointer, so the
    // mutation is a store through a static field offset of that pointer.
    try std.testing.expect(std.mem.indexOf(u8, text, "ptr_add") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fmul") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "store") != null);
    // `scale(&mut v, 2.0)` is a plain direct call with the block and the factor.
    try std.testing.expect(std.mem.indexOf(u8, text, "call @fn") != null);
}

test "lower: scalar reference dereference loads and stores" {
    var res = try checkLower(std.testing.allocator,
        \\fn swap(a: &mut i32, b: &mut i32) {
        \\    let tmp = a.*
        \\    a.* = b.*
        \\    b.* = tmp
        \\}
        \\fn read(p: &i32) -> i32 {
        \\    return p.*
        \\}
        \\fn main() -> i32 {
        \\    mut x = 3
        \\    mut y = 7
        \\    {
        \\        swap(&mut x, &mut y)
        \\    }
        \\    return read(&x) * 10 + read(&y)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "= load %1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "= load %2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "store %1,") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "store %2,") != null);
}

test "lower: address-of uses field index deref and pointer storage" {
    var res = try checkLower(std.testing.allocator,
        \\struct Box { value: i32 }
        \\fn set(pp: &mut &mut i32, value: i32) { pp.*.* = value }
        \\fn main() -> i32 {
        \\    mut b = Box{ .value = 1 }
        \\    let field = &b.value
        \\    mut x = 2
        \\    {
        \\        mut p: &mut i32 = &mut x
        \\        set(&mut p, 3)
        \\    }
        \\    let same = &x
        \\    let text = "a"
        \\    let ch = &text[0]
        \\    return field.* + same.* + ch.* as i32
        \\}
    );
    defer res.deinit();

    var buf: [16384]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "ptr_add") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "load") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "store") != null);
}

test "lower: pointer arithmetic scales elements and compares addresses unsigned" {
    var res = try checkLower(std.testing.allocator,
        \\fn advance(p: &i32, distance: i32) -> &i32 { return p + distance }
        \\fn retreat(p: &i32, distance: i32) -> &i32 { return p - distance }
        \\fn main() -> bool {
        \\    let values = [10, 20, 30, 40]
        \\    let start = &values[0]
        \\    let third = advance(start, 2)
        \\    let second = retreat(third, 1)
        \\    return start == start && start != second && second < third && third > start && start <= second && third >= second
        \\}
    );
    defer res.deinit();

    var buf: [32768]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.count(u8, text, "ptr_add") >= 3);
    try std.testing.expect(std.mem.count(u8, text, "mul") >= 3);
    try std.testing.expect(std.mem.indexOf(u8, text, "sub") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp eq") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp ne") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp ult") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp ugt") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp ule") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp uge") != null);
}

test "lower: unsafe block lowers as its ordinary block with no runtime marker" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let values = [10, 20, 30]
        \\    let p = &values[0]
        \\    return unsafe { (p + 1).* }
        \\}
    );
    defer res.deinit();

    var buf: [16384]u8 = undefined;
    const text = res.text(&buf);
    // An `unsafe` block has no runtime representation (R50): the walk inside
    // it is the same scaled `ptr_add` plus load that R49/R43 produce.
    try std.testing.expect(std.mem.indexOf(u8, text, "ptr_add") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "mul") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "= load") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ret %") != null);
}

test "lower: repeated address-of a scalar parameter reuses its spill slot" {
    var res = try checkLower(std.testing.allocator,
        \\fn both(x: i32) -> i32 {
        \\    let p = &x
        \\    let q = &x
        \\    return p.* + q.*
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // Two pointer locals plus one shared spill for the parameter, not two spills.
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, text, "alloca 8"));
}

test "lower: dot-call on a struct value is not method dispatch" {
    var res = try runLower(std.testing.allocator,
        \\struct Vec2 {
        \\    x: f64
        \\    y: f64
        \\}
        \\fn add(a: Vec2, b: Vec2) -> Vec2 {
        \\    return Vec2{ .x = a.x + b.x, .y = a.y + b.y }
        \\}
        \\fn main() -> f64 {
        \\    let u: Vec2 = Vec2{ .x = 1.0, .y = 2.0 }
        \\    let w = u.add(u)
        \\    return w.x
        \\}
    );
    defer res.deinit();
    try std.testing.expect(res.diagnostics.hasErrors());
}

test "lower: string literal pool" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let s: String = "hi"
        \\    return 0
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "global @__wfr_$str_0 = string \"hi\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "alloca 16") != null);
}

test "lower: string operators and helpers call the runtime" {
    var res = try checkLower(std.testing.allocator,
        \\fn concatenate() -> String {
        \\    return "Hello, " + "world!"
        \\}
        \\fn compare() -> bool {
        \\    return "abc" < "abd"
        \\}
        \\fn helpers() -> bool {
        \\    let text = string_concat("a", "b")
        \\    return string_len(text) == 2 && string_compare(text, "ab") == 0 && string_eq(text, "ab")
        \\}
    );
    defer res.deinit();

    var buf: [32768]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "extern_call wfr_std_string_concat("));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "extern_call wfr_std_string_compare("));
    try std.testing.expect(std.mem.indexOf(u8, text, "extern_call wfr_std_string_len(") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "extern_call wfr_std_string_eq(") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp slt") != null);
}

test "lower: integer conversion helpers call the runtime" {
    var res = try checkLower(std.testing.allocator,
        \\fn signed() -> String {
        \\    return itoa(-42)
        \\}
        \\fn unsigned(value: u64) -> String {
        \\    return utoa(value)
        \\}
    );
    defer res.deinit();

    var buf: [16384]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "extern_call wfr_std_itoa(") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "extern_call wfr_std_utoa(") != null);
}

test "lower: char and String use their byte and slice representations" {
    var res = try checkLower(std.testing.allocator,
        \\fn first(text: []u8) -> char {
        \\    return text[0]
        \\}
        \\fn main() -> u8 {
        \\    let text: String = "abc"
        \\    return first(text)
        \\}
    );
    defer res.deinit();

    var buf: [16384]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "alloca 16") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "global_addr @__wfr_$str_0") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp ult") != null);
}

test "lower: module constants and mutable globals use static data" {
    var res = try checkLower(std.testing.allocator,
        \\let threshold = 7
        \\let table = [3, 5, 8]
        \\mut counter: i32 = 0
        \\fn bump(amount: i32) -> i32 {
        \\    counter += amount
        \\    return counter
        \\}
        \\fn main() -> i32 {
        \\    return bump(table[2] - threshold)
        \\}
    );
    defer res.deinit();

    var buf: [32768]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "global @threshold = const data [7, 0, 0, 0, 0, 0, 0, 0]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "global @table = const data [3, 0, 0, 0, 0, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "global @counter = mut data [0, 0, 0, 0, 0, 0, 0, 0]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "global_addr @threshold") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "global_addr @table") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "global_addr @counter") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "store") != null);
}

test "lower: comptime evaluator emits computed aggregate static data" {
    var res = try checkLower(std.testing.allocator,
        \\struct Pair { first: i32, second: i32 }
        \\let count = comptime { 2 + 2 }
        \\let lookup = comptime {
        \\    mut values: [count]i32 = [0, 0, 0, 0]
        \\    mut i: i32 = 0
        \\    while i < count {
        \\        values[i] = i * i
        \\        i += 1
        \\    }
        \\    values
        \\}
        \\let pair = comptime {
        \\    mut value = Pair{ .first = 5, .second = 0 }
        \\    value.second = value.first + lookup[2]
        \\    value
        \\}
        \\fn main() -> i32 {
        \\    let local = comptime { lookup }
        \\    let selected = match 4 {
        \\        count => 40,
        \\        comptime { 1 + 2 } => 30,
        \\        _ => 0,
        \\    }
        \\    return local[3] + pair.second + selected
        \\}
    );
    defer res.deinit();

    var buf: [32768]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "global @count = const data [4, 0, 0, 0, 0, 0, 0, 0]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "global @lookup = const data [0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 9, 0, 0, 0, 0, 0, 0, 0]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "global @pair = const data [5, 0, 0, 0, 0, 0, 0, 0, 9, 0, 0, 0, 0, 0, 0, 0]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "global_addr @pair") != null);
}

test "lower: comptime if emits only the selected branch" {
    var res = try checkLower(std.testing.allocator,
        \\let use_primary = true
        \\fn main() -> i32 {
        \\    let value = comptime if use_primary { 42 } else { "dead branch must not be emitted" }
        \\    comptime if false {
        \\        return 99
        \\    } else {
        \\        return value
        \\    }
        \\}
    );
    defer res.deinit();

    var buf: [16384]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "iconst 42") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "iconst 99") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "dead branch must not be emitted") == null);

    var terminated = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    comptime if true { return 42 } else { return 0 }
        \\}
    );
    defer terminated.deinit();
    var terminated_buf: [4096]u8 = undefined;
    const terminated_text = terminated.text(&terminated_buf);
    try std.testing.expect(std.mem.indexOf(u8, terminated_text, "iconst 42") != null);
    try std.testing.expect(std.mem.indexOf(u8, terminated_text, "iconst 0") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, terminated_text, "ret "));
}

test "lower: as casts pick the conversion opcode per width and signedness" {
    var res = try checkLower(std.testing.allocator,
        \\fn widen_signed(x: i32) -> i64 {
        \\    return x as i64
        \\}
        \\fn widen_unsigned(x: u32) -> u64 {
        \\    return x as u64
        \\}
        \\fn narrow(x: i64) -> i32 {
        \\    return x as i32
        \\}
        \\fn resign(x: i32) -> u32 {
        \\    return x as u32
        \\}
    );
    defer res.deinit();

    var buf: [32768]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "sext %") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "zext %") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "trunc %") != null);
}

test "lower: as casts convert between integers and floats" {
    var res = try checkLower(std.testing.allocator,
        \\fn to_float(x: i32) -> f64 {
        \\    return x as f64
        \\}
        \\fn to_int(x: f64) -> i32 {
        \\    return x as i32
        \\}
        \\fn narrow_float(x: f64) -> f32 {
        \\    return x as f32
        \\}
        \\fn widen_float(x: f32) -> f64 {
        \\    return x as f64
        \\}
    );
    defer res.deinit();

    var buf: [32768]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "sitofp %") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fptosi %") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fptrunc %") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fpext %") != null);
}

test "lower: unsafe pointer interop and scalar reinterpretation use raw conversions" {
    var res = try checkLower(std.testing.allocator,
        \\fn roundTrip(p: &i32) -> &i32 {
        \\    let address = unsafe { p as usize }
        \\    return unsafe { address as &i32 }
        \\}
        \\fn hash(value: f64) -> u64 {
        \\    return unsafe { value as u64 }
        \\}
        \\fn unhash(bits: u64) -> f64 {
        \\    return unsafe { bits as f64 }
        \\}
        \\fn bytes(p: &i32) -> &u8 {
        \\    return unsafe { p as &u8 }
        \\}
    );
    defer res.deinit();

    var buf: [32768]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "ptrtoint %"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "inttoptr %"));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, text, "bitcast %"));
}

test "lower: an enum cast loads the tag word from the aggregate" {
    var res = try checkLower(std.testing.allocator,
        \\enum Color { Red, Green, Blue }
        \\
        \\fn tag(c: Color) -> u64 {
        \\    return c as u64
        \\}
        \\
        \\fn main() -> i32 {
        \\    let t = tag(Green)
        \\    return t as i32
        \\}
    );
    defer res.deinit();

    var buf: [32768]u8 = undefined;
    const text = res.text(&buf);
    // The enum value is its block address; offset 0 holds the variant index,
    // so the cast loads the tag word before any integer conversion.
    try std.testing.expect(std.mem.indexOf(u8, text, "load %") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "iconst 1") != null);
    // The tag is already 64 bits wide, so the conversion to u64 only
    // reinterprets the signedness and the conversion back to i32 truncates.
    try std.testing.expect(std.mem.indexOf(u8, text, "trunc %") != null);
}

test "lower: string global uses slice layout and points at interned bytes" {
    var res = try checkLower(std.testing.allocator,
        \\let greeting = "hi"
        \\let letters = ['h', 'i']
        \\fn main() -> i32 {
        \\    print(greeting)
        \\    return 0
        \\}
    );
    defer res.deinit();

    var buf: [16384]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "global @greeting = const data [0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0] reloc [0:@__wfr_$str_0]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "global @letters = const data [104, 105]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "global_addr @greeting") != null);
}

test "lower: defers run before return" {
    var res = try checkLower(std.testing.allocator,
        \\fn g() {
        \\}
        \\fn f() -> i32 {
        \\    defer g()
        \\    return 1
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    const call_pos = std.mem.indexOf(u8, text, "call @fn0(").?;
    const ret_pos = std.mem.indexOf(u8, text, "ret %").?;
    try std.testing.expect(call_pos < ret_pos);
}

test "lower: float arithmetic and compare" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> bool {
        \\    return 1.5 + 2.5 >= 3.0
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "fadd") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fcmp oge") != null);
}

test "lower: emit object for a module" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    return 42
        \\}
    );
    defer res.deinit();

    const bytes = try res.ctx.emitObject();
    defer res.ctx.gpa.free(bytes);

    // ELF64 relocatable object.
    try std.testing.expectEqualSlices(u8, bytes[0..4], &[_]u8{ 0x7f, 'E', 'L', 'F' });
    try std.testing.expectEqual(2, bytes[4]); // ELFCLASS64
    try std.testing.expectEqual(1, bytes[5]); // ELFDATA2LSB
    // _main's body: mov rax, 42; ...; ret.
    try std.testing.expect(std.mem.indexOf(u8, bytes, &[_]u8{ 0x48, 0xb8, 0x2a, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 }) != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, &[_]u8{0xc3}) != null); // ret
}

test "lower: if expression produces a phi at the merge" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    return if true { 1 } else { 2 }
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "phi") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ret %") != null);
}

test "lower: match on a prelude Option with payload binding" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    mut x: Option[i32] = Some(7)
        \\    match x {
        \\        None => 0
        \\        Some(n) => n * 2
        \\    }
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp eq") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ptr_add") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "mul") != null);
}

test "lower: match expression as a value" {
    var res = try checkLower(std.testing.allocator,
        \\enum Color {
        \\    Red
        \\    Green
        \\    Blue
        \\}
        \\fn main() -> i32 {
        \\    mut c: Color = Blue
        \\    return match c {
        \\        Red => 1
        \\        Green => 2
        \\        Blue => 3
        \\    }
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "phi") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp eq") != null);
}

test "lower: non-exhaustive enum match panics with its source location" {
    var res = try checkLower(std.testing.allocator,
        \\enum Choice { First Second }
        \\fn choose(choice: Choice) -> i32 {
        \\    return match choice {
        \\        First => 1,
        \\    }
        \\}
    );
    defer res.deinit();

    var saw_location = false;
    for (res.ctx.module.globals.items) |global| {
        switch (global.kind) {
            .string => |ref| {
                const bytes = res.ctx.module.strings.get(ref);
                if (std.mem.eql(u8, bytes, "non-exhaustive match at <unknown>:3:12")) saw_location = true;
            },
            else => {},
        }
    }
    try std.testing.expect(saw_location);

    var buf: [16384]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "extern_call wfr_std_panic(") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "trap") != null);
}

test "lower: 64 dense integer arms use a native table switch" {
    var source_buf: [32768]u8 = undefined;
    var source_w = std.Io.Writer.fixed(&source_buf);
    try source_w.writeAll("fn dense(x: i32) -> i32 {\n    return match x {\n");
    for (0..64) |i| {
        const value = 31 - @as(i64, @intCast(i));
        try source_w.print("        {d} => {d},\n", .{ value, value * 2 });
    }
    try source_w.writeAll("    }\n}\nfn main() -> i32 { return dense(21) }\n");

    var res = try checkLower(std.testing.allocator, source_buf[0..source_w.end]);
    defer res.deinit();
    const dense_fn = res.ctx.getFunction(findTestFunction(&res, "dense"));
    var saw_table = false;
    for (dense_fn.instructions.items) |inst| {
        if (inst.opcode != .table_switch) continue;
        saw_table = true;
        const ops = dense_fn.getOperands(inst.operands);
        try std.testing.expectEqual(@as(usize, 68), ops.len);
        try std.testing.expectEqual(@as(u32, 64), ops[3]);
        const first_value: i64 = @bitCast((@as(u64, ops[2]) << 32) | ops[1]);
        try std.testing.expectEqual(@as(i64, -32), first_value);
    }
    try std.testing.expect(saw_table);

    var text_buf: [262144]u8 = undefined;
    const text = res.text(&text_buf);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "table_switch"));
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp eq") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp ult") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "extern_call wfr_std_panic(") != null);

    const bytes = try res.ctx.emitObject();
    defer res.ctx.gpa.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "__wfr_switch_dense_0") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, &.{ 0x48, 0x63, 0x0c, 0x8a, 0x48, 0x03, 0xd1, 0xff, 0xe2 }) != null);
}

test "lower: wildcard prevents dense table switch lowering" {
    var source_buf: [16384]u8 = undefined;
    var source_w = std.Io.Writer.fixed(&source_buf);
    try source_w.writeAll("fn dense(x: i32) -> i32 { return match x {\n");
    for (0..8) |i| try source_w.print("    {d} => {d},\n", .{ i, i * 2 });
    try source_w.writeAll("    _ => 99,\n} }\nfn main() -> i32 { return dense(3) }\n");

    var res = try checkLower(std.testing.allocator, source_buf[0..source_w.end]);
    defer res.deinit();
    var buf: [65536]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "table_switch") == null);
    try std.testing.expectEqual(@as(usize, 8), std.mem.count(u8, text, "icmp eq"));
}

test "lower: for...in iterates string bytes" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> u8 {
        \\    mut s: u8 = 0
        \\    for c in "ab" {
        \\        s = s + c
        \\    }
        \\    return s
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp ult") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ptr_add") != null);
}

test "lower: array values copy and indexing traps out of bounds" {
    var res = try checkLower(std.testing.allocator,
        \\fn sum(values: [3]i32) -> i32 {
        \\    return values[0] + values[1] + values[2]
        \\}
        \\fn main() -> i32 {
        \\    mut values: [3]i32 = [1, 2, 3]
        \\    values[1] = 9
        \\    let copy = values
        \\    return sum(copy)
        \\}
    );
    defer res.deinit();

    var buf: [32768]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "alloca 24") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "extern_call wfr_std_memcpy(") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp ult") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "trap") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "mul") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ptr_add") != null);
}

test "lower: slice views check indices and ranges and iterate by element" {
    var res = try checkLower(std.testing.allocator,
        \\fn middle(values: []i32) -> []i32 {
        \\    return values[1..3]
        \\}
        \\fn sum(values: []i32) -> i32 {
        \\    mut total = 0
        \\    for value in values {
        \\        total += value
        \\    }
        \\    return total
        \\}
        \\fn main() -> i32 {
        \\    mut values = [2, 4, 6, 8]
        \\    let all: []i32 = values[..]
        \\    let view = middle(all)
        \\    view[0] = 10
        \\    mut index = 1
        \\    if view[0] != 10 || view[index] != 6 {
        \\        return 1
        \\    }
        \\    return sum(view) + view.len
        \\}
    );
    defer res.deinit();

    var buf: [65536]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "alloca 16") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp ult") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp ule") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "trap") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "mul") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ptr_add") != null);
}

test "lower: string index access loads a byte" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> u8 {
        \\    return "ab"[1]
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "ptr_add") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "load") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp ult") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "trap") != null);
}

test "lower: interface method call no longer parses" {
    var res = try runLower(std.testing.allocator,
        \\interface Shape {
        \\    fn area(self: &Shape) -> i32
        \\    fn name(self: &Shape) -> i32
        \\}
        \\struct Square {
        \\    side: i32
        \\    fn area(self: &Square) -> i32 {
        \\        return self.side * self.side
        \\    }
        \\    fn name(self: &Square) -> i32 {
        \\        return 1
        \\    }
        \\}
        \\fn describe(s: &impl Shape) -> i32 {
        \\    return s.area()
        \\}
        \\fn main() -> i32 {
        \\    mut sq: Square = Square{ .side = 4 }
        \\    return describe(sq)
        \\}
    );
    defer res.deinit();
    try std.testing.expect(res.diagnostics.hasErrors());
}

test "lower: a named fn used as a value becomes a fn value" {
    var res = try checkLower(std.testing.allocator,
        \\fn inc(x: i32) -> i32 {
        \\    return x + 1
        \\}
        \\fn main() -> i32 {
        \\    let f = inc
        \\    return f(1)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // A named fn lowered as a value pairs its address with a null env (R14).
    try std.testing.expect(std.mem.indexOf(u8, text, "func_addr @fn0") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "iconst 0") != null);
    // Calling through the local is indirect: no direct `call @fn0` remains.
    try std.testing.expect(std.mem.indexOf(u8, text, "call_ptr") != null);
}

test "lower: region allocations run before defers and arena reset" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    region work {
        \\        let base = 40
        \\        let add = |x| x + base
        \\        let text = "a" + "b"
        \\        defer assert(add(2) == 42)
        \\    }
        \\    return 0
        \\}
    );
    defer res.deinit();

    var buf: [16384]u8 = undefined;
    const text = res.text(&buf);
    const region_new = std.mem.indexOf(u8, text, "extern_call wfr_std_region_new()").?;
    const env_alloc = std.mem.indexOfPos(u8, text, region_new, "malloc").?;
    const concat = std.mem.indexOfPos(u8, text, env_alloc, "extern_call wfr_std_string_concat(").?;
    const deferred_call = std.mem.indexOfPos(u8, text, concat, "call_ptr").?;
    const assertion = std.mem.indexOfPos(u8, text, deferred_call, "extern_call wfr_std_assert(").?;
    const reset = std.mem.indexOfPos(u8, text, assertion, "extern_call wfr_std_region_reset(").?;
    try std.testing.expect(region_new < env_alloc);
    try std.testing.expect(env_alloc < concat);
    try std.testing.expect(concat < deferred_call);
    try std.testing.expect(deferred_call < assertion);
    try std.testing.expect(assertion < reset);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "extern_call wfr_std_region_reset("));
}

test "lower: nested region return resets innermost first without trailing instructions" {
    var res = try checkLower(std.testing.allocator,
        \\fn choose() -> i32 {
        \\    region outer {
        \\        region inner {
        \\            return 7
        \\        }
        \\    }
        \\    return 0
        \\}
        \\fn main() -> i32 { return choose() }
    );
    defer res.deinit();

    var buf: [16384]u8 = undefined;
    const text = res.text(&buf);
    const outer_new = std.mem.indexOf(u8, text, "extern_call wfr_std_region_new()").?;
    const inner_new = std.mem.indexOfPos(u8, text, outer_new + 1, "extern_call wfr_std_region_new()").?;
    const inner_reset = std.mem.indexOfPos(u8, text, inner_new, "extern_call wfr_std_region_reset(").?;
    const outer_reset = std.mem.indexOfPos(u8, text, inner_reset + 1, "extern_call wfr_std_region_reset(").?;
    const returned = std.mem.indexOfPos(u8, text, outer_reset, "ret ").?;
    try std.testing.expect(outer_new < inner_new);
    try std.testing.expect(inner_new < inner_reset);
    try std.testing.expect(inner_reset < outer_reset);
    try std.testing.expect(outer_reset < returned);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "extern_call wfr_std_region_reset("));
}

test "lower: loop exit resets only regions it unwinds" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    region outer {
        \\        while true {
        \\            region inner {
        \\                break
        \\            }
        \\        }
        \\    }
        \\    return 0
        \\}
    );
    defer res.deinit();

    var buf: [16384]u8 = undefined;
    const text = res.text(&buf);
    const outer_new = std.mem.indexOf(u8, text, "extern_call wfr_std_region_new()").?;
    const inner_new = std.mem.indexOfPos(u8, text, outer_new + 1, "extern_call wfr_std_region_new()").?;
    const inner_reset = std.mem.indexOfPos(u8, text, inner_new, "extern_call wfr_std_region_reset(").?;
    const outer_reset = std.mem.indexOfPos(u8, text, inner_reset + 1, "extern_call wfr_std_region_reset(").?;
    try std.testing.expect(outer_new < inner_new);
    try std.testing.expect(inner_new < inner_reset);
    try std.testing.expect(inner_reset < outer_reset);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "extern_call wfr_std_region_reset("));
}

test "lower: escaping closure records allocate outside the region before its reset" {
    var res = try checkLower(std.testing.allocator,
        \\fn make_adder(base: i32) -> fn(i32) -> i32 {
        \\    region work {
        \\        let captured = base
        \\        return |x| x + captured
        \\    }
        \\    return |x| x
        \\}
        \\fn main() -> i32 {
        \\    region caller {
        \\        let add = make_adder(40)
        \\        assert(add(2) == 42)
        \\    }
        \\    return 0
        \\}
    );
    defer res.deinit();

    var buf: [24576]u8 = undefined;
    const text = res.text(&buf);
    const region_new = std.mem.indexOf(u8, text, "extern_call wfr_std_region_new()").?;
    const env_alloc = std.mem.indexOfPos(u8, text, region_new, "extern_call wfr_std_region_alloc_outer(").?;
    const record_alloc = std.mem.indexOfPos(u8, text, env_alloc + 1, "extern_call wfr_std_region_alloc_outer(").?;
    const reset = std.mem.indexOfPos(u8, text, record_alloc, "extern_call wfr_std_region_reset(").?;
    try std.testing.expect(region_new < env_alloc);
    try std.testing.expect(env_alloc < record_alloc);
    try std.testing.expect(record_alloc < reset);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "extern_call wfr_std_region_alloc_outer("));
}

test "lower: propagation runs defers then resets nested regions innermost first" {
    var res = try checkLower(std.testing.allocator,
        \\fn fail() -> Result[i32, i32] { return Err(9) }
        \\fn propagate() -> Result[i32, i32] {
        \\    region outer {
        \\        region inner {
        \\            defer assert(true)
        \\            let value = fail()?
        \\            return Ok(value)
        \\        }
        \\    }
        \\    return Ok(0)
        \\}
        \\fn main() -> i32 { return 0 }
    );
    defer res.deinit();

    var buf: [32768]u8 = undefined;
    const text = res.text(&buf);
    const outer_new = std.mem.indexOf(u8, text, "extern_call wfr_std_region_new()").?;
    const inner_new = std.mem.indexOfPos(u8, text, outer_new + 1, "extern_call wfr_std_region_new()").?;
    const deferred = std.mem.indexOfPos(u8, text, inner_new, "extern_call wfr_std_assert(").?;
    const inner_reset = std.mem.indexOfPos(u8, text, deferred, "extern_call wfr_std_region_reset(").?;
    const outer_reset = std.mem.indexOfPos(u8, text, inner_reset + 1, "extern_call wfr_std_region_reset(").?;
    const returned = std.mem.indexOfPos(u8, text, outer_reset, "ret ").?;
    try std.testing.expect(outer_new < inner_new);
    try std.testing.expect(inner_new < deferred);
    try std.testing.expect(deferred < inner_reset);
    try std.testing.expect(inner_reset < outer_reset);
    try std.testing.expect(outer_reset < returned);
}

test "lower: custom region allocator annotations are rejected" {
    var res = try runLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    region work: i32 { }
        \\    return 0
        \\}
    );
    defer res.deinit();
    try std.testing.expect(res.diagnostics.hasErrors());
}

test "lower: closure literal lifts to a function and is called indirectly" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let inc = |x| x + 1
        \\    return inc(5)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // The literal lifts to a module-level `closure_0` with an env-first ABI
    // (R14): its visible param is slot 1.
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @closure_0()") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "add %1,") != null);
    // The fn value pairs the address with a null env; the call goes indirect.
    try std.testing.expect(std.mem.indexOf(u8, text, "func_addr @fn1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "call_ptr %") != null);
    // No capture set: the env slot is still primed with a null env (there is
    // no second `alloca` for an env record).
    try std.testing.expect(std.mem.indexOf(u8, text, "iconst 0") != null);
}

test "lower: a lifted closure body has exactly one return terminator" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let inc = |x| x + 1
        \\    return inc(5)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // Isolate the lifted function and count its return terminators: an
    // expression-body closure must not emit its own `ret` and then fall
    // through to the default `ret` in the same block.
    const start = std.mem.indexOf(u8, text, "fn @closure_0()").?;
    const rest = text[start..];
    const end = std.mem.indexOf(u8, rest, "\n}\n").?;
    const body = rest[0..end];
    var rets: usize = 0;
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, body, idx, "ret ")) |pos| {
        rets += 1;
        idx = pos + 4;
    }
    try std.testing.expectEqual(@as(usize, 1), rets);
}

test "lower: closure capturing a local copies it into an env record" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let n = 10
        \\    let add = |x| x + n
        \\    return add(5)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // One 8-byte capture => an 8-byte env record whose bytes are copied from
    // the captured local, then stored into the fn value's env slot (R16).
    try std.testing.expect(std.mem.indexOf(u8, text, "malloc") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ptr_add") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @closure_0()") != null);
    // The lifted body reads its capture back out of the env (slot 0) and
    // binds it to a fresh slot.
    try std.testing.expect(std.mem.indexOf(u8, text, "call_ptr %") != null);
}

test "lower: closure capturing a parameter works in a non-main function" {
    var res = try checkLower(std.testing.allocator,
        \\fn outer(n: i32) -> i32 {
        \\    let inner = |x| x * n
        \\    return inner(3)
        \\}
        \\fn main() -> i32 {
        \\    return outer(4)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @outer()") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @closure_0()") != null);
    // The capture is copied out of a stack slot (`n` at slot 1) into the env.
    try std.testing.expect(std.mem.indexOf(u8, text, "store") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "mul %1,") != null);
    // `main` calls `outer` directly with a null env followed by the argument.
    try std.testing.expect(std.mem.indexOf(u8, text, "call @fn0(%1, %0)") != null);
}

test "lower: a closure nested inside a closure lifts to its own function" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let mk = || |x| x + 1
        \\    let f = mk()
        \\    return f(5)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // Both literals become module-level functions; the outer returns the inner
    // as a 16-byte fn value (R16d).
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @closure_0()") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @closure_1()") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "func_addr @fn2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ret %") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "call_ptr %") != null);
}

test "lower: pipeline feeds a value into a closure" {
    var res = try checkLower(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let f = |x| x + 1
        \\    return 2 |> f
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // The piped value is prepended as argument 0 to the indirect call.
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @closure_0()") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "call_ptr %") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "iconst 2") != null);
}

test "lower: `?` inside a closure body branches out of the lifted function" {
    var res = try checkLower(std.testing.allocator,
        \\enum Res {
        \\    Ok(i32)
        \\    Err(i32)
        \\}
        \\fn get() -> Res {
        \\    return Ok(1)
        \\}
        \\fn main() -> Res {
        \\    let unwrap = |r: Res| {
        \\        let v = r?
        \\        return Ok(v)
        \\    }
        \\    return unwrap(get())
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // The closure lifts; its `?` lowers to a compare + conditional branch +
    // `ret` on the taken path, all inside `closure_0`.
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @closure_0()") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp eq") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "cond_br") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "call_ptr %") != null);
}

test "lower: `?` branches to an early return on the error variant" {
    var res = try checkLower(std.testing.allocator,
        \\enum Maybe {
        \\    None
        \\    Some(i32)
        \\}
        \\fn get() -> Maybe {
        \\    return Some(1)
        \\}
        \\fn main() -> Maybe {
        \\    let v = get()?
        \\    return Some(v)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // The propagate path is a compare of the tag against the error variant
    // index, a conditional branch, and a `ret` on the taken path (R28/R28a).
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp eq") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "cond_br") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ret %") != null);
}

test "lower: `?` rebuilds the error variant from its payload" {
    var res = try checkLower(std.testing.allocator,
        \\enum Res {
        \\    Ok(i32)
        \\    Err(i32)
        \\}
        \\fn get() -> Res {
        \\    return Err(5)
        \\}
        \\fn main() -> Res {
        \\    let v = get()?
        \\    return Ok(v)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // The error variant carries one field, so the propagate path copies it:
    // one payload slot plus the tag is a 16-byte block.
    try std.testing.expect(std.mem.indexOf(u8, text, "icmp eq") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "alloca 16") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ptr_add") != null);
}

test "lower: a tail `?` closure re-wraps the payload into the return enum" {
    var res = try checkLower(std.testing.allocator,
        \\enum Res {
        \\    Ok(i32)
        \\    Err(i32)
        \\}
        \\fn main() -> i32 {
        \\    let f: fn(Res) -> Res = |r| r?
        \\    return 1
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // Isolate the lifted function. Its by-value parameter receives one copy,
    // its error path rebuilds the enum, and its success path re-wraps the
    // payload: three 16-byte enum blocks and exactly two `ret` terminators,
    // one per path, with no fallthrough to the default return.
    const start = std.mem.indexOf(u8, text, "fn @closure_0()").?;
    const rest = text[start..];
    const end = std.mem.indexOf(u8, rest, "\n}\n").?;
    const body = rest[0..end];
    try std.testing.expect(std.mem.indexOf(u8, body, "icmp eq") != null);
    var allocas: usize = 0;
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, body, idx, "alloca 16")) |pos| {
        allocas += 1;
        idx = pos + 9;
    }
    try std.testing.expectEqual(@as(usize, 3), allocas);
    var rets: usize = 0;
    idx = 0;
    while (std.mem.indexOfPos(u8, body, idx, "ret ")) |pos| {
        rets += 1;
        idx = pos + 4;
    }
    try std.testing.expectEqual(@as(usize, 2), rets);
}

test "lower: void propagation returns unit after running defers" {
    var res = try checkLower(std.testing.allocator,
        \\fn consume(result: Result[i32, String]) {
        \\    defer assert(true)
        \\    let value = result?
        \\}
        \\fn main() -> i32 {
        \\    consume(Ok(1))
        \\    return 0
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    const start = std.mem.indexOf(u8, text, "fn @consume()").?;
    const rest = text[start..];
    const end = std.mem.indexOf(u8, rest, "\n}\n").?;
    const body = rest[0..end];
    const deferred = std.mem.indexOf(u8, body, "extern_call wfr_std_assert(").?;
    const error_ret = std.mem.indexOfPos(u8, body, deferred, "ret_void").?;
    const fallthrough_ret = std.mem.indexOfPos(u8, body, error_ret + 1, "ret_void").?;
    try std.testing.expect(std.mem.indexOf(u8, body, "cond_br") != null);
    try std.testing.expect(deferred < error_ret);
    try std.testing.expect(error_ret < fallthrough_ret);
    try std.testing.expect(std.mem.indexOf(u8, body, "ret %") == null);
}

test "lower: match arm propagation gives phi the actual success predecessor" {
    var res = try checkLower(std.testing.allocator,
        \\fn choose(first: Result[i32, String], second: Result[i32, String]) -> Result[i32, String] {
        \\    return match first {
        \\        Ok(value) => Ok(value + second?),
        \\        Err(error) => Err(error),
        \\    }
        \\}
        \\fn choose_int(value: i32, second: Result[i32, String]) -> Result[i32, String] {
        \\    return match value {
        \\        0 => Ok(0),
        \\        _ => Ok(second?),
        \\    }
        \\}
        \\fn choose_dense(value: i32, second: Result[i32, String]) -> Result[i32, String] {
        \\    return match value {
        \\        0 => Ok(0),
        \\        1 => Ok(1),
        \\        2 => Ok(2),
        \\        3 => Ok(3),
        \\        4 => Ok(4),
        \\        5 => Ok(5),
        \\        6 => Ok(6),
        \\        7 => Ok(second?),
        \\    }
        \\}
        \\fn main() -> i32 { return 0 }
    );
    defer res.deinit();

    var verifier = verify_ir_mod.init(std.testing.allocator, &res.ctx.module);
    defer verify_ir_mod.deinit(&verifier);
    _ = try verify_ir_mod.verifyAll(&verifier);
    for (verifier.reports.items) |report| {
        try std.testing.expect(std.mem.indexOf(u8, report.message, "not a predecessor") == null);
    }
}

test "lower: propagation wraps each completed pipeline stage" {
    var res = try checkLower(std.testing.allocator,
        \\fn read(value: i32) -> Result[i32, String] { return Ok(value) }
        \\fn piped(value: i32) -> Result[i32, String] {
        \\    let item = value |> read()? |> read?
        \\    return Ok(item)
        \\}
        \\fn main() -> i32 { return 0 }
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    const start = std.mem.indexOf(u8, text, "fn @piped()").?;
    const rest = text[start..];
    const end = std.mem.indexOf(u8, rest, "\n}\n").?;
    const body = rest[0..end];
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, body, "cond_br"));
    try std.testing.expect(std.mem.indexOf(u8, body, "call @fn0(") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "call_ptr") != null);

    var verifier = verify_ir_mod.init(std.testing.allocator, &res.ctx.module);
    defer verify_ir_mod.deinit(&verifier);
    _ = try verify_ir_mod.verifyAll(&verifier);
    for (verifier.reports.items) |report| {
        try std.testing.expect(std.mem.indexOf(u8, report.message, "not a predecessor") == null);
    }
}

test "lower: explicit-return closure leaves ret as the block terminator" {
    var res = try checkLower(std.testing.allocator,
        \\fn apply(result: Result[i32, String]) -> Result[i32, String] {
        \\    let identity = |value: Result[i32, String]| { return value }
        \\    return identity(result)
        \\}
        \\fn main() -> i32 { return 0 }
    );
    defer res.deinit();

    const bytes = try res.ctx.emitObject();
    defer res.ctx.gpa.free(bytes);
}

test "lower: a fn-valued struct field read loads its record pointer" {
    var res = try checkLower(std.testing.allocator,
        \\struct Reader { read: fn(i32) -> i32 }
        \\fn read(value: i32) -> i32 { return value }
        \\fn main() -> i32 {
        \\    let reader = Reader{ .read = read }
        \\    return reader.read(1)
        \\}
    );
    defer res.deinit();

    const function = res.ctx.getFunction(findTestFunction(&res, "main"));
    var saw_indirect_call = false;
    for (function.instructions.items) |inst| {
        if (inst.opcode != .call_ptr) continue;
        const ops = function.getOperands(inst.operands);
        const callee_def: usize = @intCast(ops[0] - function.param_count);
        try std.testing.expect(callee_def < function.instructions.items.len);
        try std.testing.expectEqual(@as(api.Opcode, .load), function.instructions.items[callee_def].opcode);
        saw_indirect_call = true;
    }
    try std.testing.expect(saw_indirect_call);
}

test "lower: prelude curry(add)(1)(2) expands to direct calls with no call_ptr" {
    var res = try checkLower(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 { return a + b }
        \\fn main() -> i32 {
        \\    return curry(add)(1)(2)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "call_ptr") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "call @") != null);
}

test "lower: prelude compose(f,g)(x) expands to two direct calls" {
    var res = try checkLower(std.testing.allocator,
        \\fn inc(x: i32) -> i32 { return x + 1 }
        \\fn double(x: i32) -> i32 { return x * 2 }
        \\fn main() -> i32 {
        \\    let f: fn(i32) -> i32 = compose(double, inc)
        \\    return f(3)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // compose expands to direct calls in the expanded form
    var call_count: usize = 0;
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, text, idx, "call @")) |pos| {
        call_count += 1;
        idx = pos + 6;
    }
    try std.testing.expect(call_count >= 2);
}

test "lower: prelude id and pipe expand directly" {
    var res = try checkLower(std.testing.allocator,
        \\fn inc(x: i32) -> i32 { return x + 1 }
        \\fn main() -> i32 {
        \\    let a = id(5)
        \\    let b = pipe(3, inc)
        \\    return a + b
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "call_ptr") == null);
}

test "lower: uncurry(h)(a,b) expands to direct calls" {
    var res = try checkLower(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 { return a + b }
        \\fn main() -> i32 {
        \\    let h = curry(add)
        \\    return uncurry(h)(1, 2)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "call @") != null);
}

test "lower: uncurry(curry(f))(a,b) fuses to a direct call" {
    var res = try checkLower(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 { return a + b }
        \\fn main() -> i32 {
        \\    return uncurry(curry(add))(1, 2)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "call_ptr") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "call @") != null);
}

test "lower: a stored uncurry(curry(f)) holds f without an intermediate closure" {
    var res = try checkLower(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 { return a + b }
        \\fn main() -> i32 {
        \\    let u = uncurry(curry(add))
        \\    return u(1, 2)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // The fused pair holds `add`'s own fn value, so no closure of the pair
    // (whose env would die with its frame) is lifted.
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @curry_outer_") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @curry_inner_") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @uncurry_") == null);
}

test "lower: uncurrying a stored curry keeps the searchable operand" {
    var res = try checkLower(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 { return a + b }
        \\fn main() -> i32 {
        \\    let h = curry(add)
        \\    let u = uncurry(h)
        \\    return u(1, 2)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // `u` holds `add`'s own fn value, not `curry(add)`'s, so the pair does
    // not lift an `uncurry` function.
    try std.testing.expect(std.mem.indexOf(u8, text, "fn @uncurry_") == null);
}

test "lower: materialized curry(f) produces a fn value with env record" {
    var res = try checkLower(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 { return a + b }
        \\fn main() -> i32 {
        \\    let f = curry(add)
        \\    let g = f(1)
        \\    return g(2)
        \\}
    );
    defer res.deinit();

    var buf: [8192]u8 = undefined;
    const text = res.text(&buf);
    // Materialized forms use fn values/indirect calls
    try std.testing.expect(std.mem.indexOf(u8, text, "func_addr") != null or std.mem.indexOf(u8, text, "call_ptr") != null);
}

test "lower: move is identical to lowering its operand" {
    var ordinary = try checkLower(std.testing.allocator,
        \\struct Box { value: i32 }
        \\fn main() -> i32 {
        \\    let original = Box{ .value = 42 }
        \\    let transferred = original
        \\    return transferred.value
        \\}
    );
    defer ordinary.deinit();
    var explicit = try checkLower(std.testing.allocator,
        \\struct Box { value: i32 }
        \\fn main() -> i32 {
        \\    let original = Box{ .value = 42 }
        \\    let transferred = move original
        \\    return transferred.value
        \\}
    );
    defer explicit.deinit();

    var ordinary_buf: [16384]u8 = undefined;
    var explicit_buf: [16384]u8 = undefined;
    try std.testing.expectEqualStrings(ordinary.text(&ordinary_buf), explicit.text(&explicit_buf));
}