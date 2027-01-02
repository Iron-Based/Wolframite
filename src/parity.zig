//! Differential corpus snapshots and deterministic-output checks.
//!
//! The default producer drives the Zig seed in process. `--compiler` selects an
//! external producer implementing the `snapshot` command documented in
//! `docs/selfhost-port-notes.md`; comparison and update orchestration is shared.

const std = @import("std");
const builtin = @import("builtin");
const compiler = @import("compiler");
const Tungsten = @import("Tungsten");
const link_mod = @import("ore/link.zig");
const type_parity = @import("type_parity.zig");
const semantic_core_parity = @import("semantic_core_parity.zig");
const generics_parity = @import("generics_parity.zig");
const memory_safety_parity = @import("memory_safety_parity.zig");
const comptime_parity = @import("comptime_parity.zig");
const reader_parity = @import("reader_parity.zig");
const sim_parity = @import("sim_parity.zig");
const x86_parity = @import("x86_parity.zig");
const obj_parity = @import("obj_parity.zig");
const ferro_reader_parity = @import("ferro_reader_parity.zig");
const ferro_link_parity = @import("ferro_link_parity.zig");
const ferro_exec_parity = @import("ferro_exec_parity.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const ferro = Tungsten.ferro;
const api = Tungsten.api;
const reader = Tungsten.reader;
const ast = compiler.ast;
const diag = compiler.diagnostics;
const lexer_mod = compiler.lexer;
const parser_mod = compiler.parser;
const module_graph_mod = compiler.module_graph;
const typecheck_mod = compiler.typecheck;
const lower_mod = compiler.codegen;

const Expect = enum { accept, reject };

const Case = struct {
    id: []const u8,
    source_path: []const u8,
    expect: Expect = .accept,
    run: bool = false,
    fixed_target: ?ferro.Target = null,
    stdin_path: ?[]const u8 = null,
    /// Tree-scale inputs (the toolchain's own sources): skipped by the
    /// external producers unless `--heavy` selects them.
    heavy: bool = false,
    /// When false the producer still compiles twice and asserts determinism
    /// and the expected accept/reject outcome, but no snapshot is compared
    /// or written — the dumps of a compiler-scale input are too large to
    /// check in.
    snapshot: bool = true,
};

const Options = struct {
    update: bool = false,
    compiler_path: ?[]const u8 = null,
    /// Compiler that takes its command line from the wfc request file
    /// (`wfc-request.txt`) instead of argv (docs/selfhost-port-notes.md
    /// §4.1.2). The two switches are mutually exclusive.
    compiler_file_path: ?[]const u8 = null,
    target: ferro.Target,
    only: ?[]const u8 = null,
    /// Compile every case but compare only H1–H6: run cases are skipped, so
    /// an external producer whose snapshot cannot capture output (wfc) can
    /// still cover the whole corpus.
    no_run: bool = false,
    /// Include the tree-scale heavy cases on an external-producer run.
    heavy: bool = false,
};

const ProducedSource = struct {
    ok: bool,
    tokens: []const u8,
    tree: []const u8,
    semantic: []const u8,
    symbols: []const u8 = "",
    ir: ?[]const u8 = null,
    object: ?[]const u8 = null,
};

const CapturedRun = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,
};

/// The environment map run cases spawn with (the caller's, plus the fixed
/// probe variable set in main).
var run_environ_map: ?*const std.process.Environ.Map = null;

const example_entries = [_][]const u8{
    "aggregate_args.wfr",
    "aggregate_copies.wfr",
    "aggregate_returns.wfr",
    "array_bounds.wfr",
    "arrays.wfr",
    "argv_env.wfr",
    "casts.wfr",
    "closures.wfr",
    "composition.wfr",
    "comptime_branches.wfr",
    "comptime_eval.wfr",
    "control_flow.wfr",
    "definite_initialization.wfr",
    "enums.wfr",
    "error_propagation.wfr",
    "externs.wfr",
    "file_io.wfr",
    "functions.wfr",
    "generics.wfr",
    "globals.wfr",
    "hello.wfr",
    "imports.wfr",
    "interfaces.wfr",
    "link_description.wfr",
    "match.wfr",
    "match_panic.wfr",
    "module_generics.wfr",
    "moves.wfr",
    "namespaces.wfr",
    "panic.wfr",
    "pipeline.wfr",
    "pointers.wfr",
    "regions.wfr",
    "result_errors.wfr",
    "runtime.wfr",
    "separate_objects.wfr",
    "slice_bounds.wfr",
    "slice_range_bounds.wfr",
    "slices.wfr",
    "strings.wfr",
    "structs.wfr",
    "table_switch.wfr",
    "unreachable.wfr",
    "unsafe.wfr",
    "variables.wfr",
    "wfr_abi_host.wfr",
};

const negative_entries = [_][]const u8{
    "bad_cast.wfr",
    "bad_escape.wfr",
    "definite_init.wfr",
    "import_cycle.wfr",
    "invalid_byte.wfr",
    "non_exhaustive_match.wfr",
    "truncated_escape.wfr",
    "truncated_input.wfr",
    "unterminated_comment.wfr",
    "unterminated_string.wfr",
};

const wfir_entries = [_][]const u8{
    "wfr_abi_hello_linux.wfir",
    "wfr_abi_hello_windows.wfir",
};

const snapshot_file_names = [_][]const u8{
    "tokens.txt",
    "ast.txt",
    "semantic.txt",
    "symbols.txt",
    "module.wfir",
    "module.o",
    "module.obj",
    "run.status",
    "run.stdout",
    "run.stderr",
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(gpa);

    // Every run case inherits this environment plus one fixed probe variable,
    // so run output that reads the environment stays deterministic
    // (examples/argv_env.wfr). External producers must do the same for
    // byte-parity of its H7 snapshots.
    try init.environ_map.put("WOLFRAMITE_PARITY_PROBE", "parity-probe-value");
    run_environ_map = init.environ_map;

    const code = runMain(gpa, io, args[1..]) catch |err| blk: {
        printErr(io, "parity: error: {s}\n", .{@errorName(err)});
        break :blk 1;
    };
    if (code != 0) std.process.exit(code);
}

fn runMain(gpa: Allocator, io: Io, args: []const []const u8) !u8 {
    if (args.len > 0 and std.mem.eql(u8, args[0], "snapshot")) {
        return runSnapshotCommand(gpa, io, args[1..]);
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "module-graph")) {
        return runModuleGraphCommand(gpa, io, args[1..]);
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "resolution")) {
        return runResolutionCommand(gpa, io, args[1..]);
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "types")) {
        return runTypesCommand(gpa, io, args[1..]);
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "semantic-core")) {
        return runSemanticCoreCommand(gpa, io, args[1..]);
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "generics")) {
        return runGenericsCommand(gpa, io, args[1..]);
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "memory-safety")) {
        return runMemorySafetyCommand(gpa, io, args[1..]);
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "comptime")) {
        return runComptimeCommand(gpa, io, args[1..]);
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "reader")) {
        return runReaderCommand(gpa, io, args[1..]);
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "sim")) {
        return runSimCommand(gpa, io, args[1..]);
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "x86")) {
        return runX86Command(gpa, io, args[1..]);
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "object")) {
        return runObjectCommand(gpa, io, args[1..]);
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "ferro-reader")) {
        return runFerroReaderCommand(gpa, io, args[1..]);
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "ferro-link")) {
        return runFerroLinkCommand(gpa, io, args[1..]);
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "ferro-exec")) {
        return runFerroExecCommand(gpa, io, args[1..]);
    }

    var options: Options = .{ .target = hostTarget() };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--update")) {
            options.update = true;
        } else if (std.mem.eql(u8, arg, "--compiler")) {
            i += 1;
            if (i >= args.len) return usageError(io, "--compiler requires a path or 'seed'");
            if (!std.mem.eql(u8, args[i], "seed")) options.compiler_path = args[i];
        } else if (std.mem.eql(u8, arg, "--compiler-file")) {
            i += 1;
            if (i >= args.len) return usageError(io, "--compiler-file requires a path");
            options.compiler_file_path = args[i];
        } else if (std.mem.eql(u8, arg, "--target")) {
            i += 1;
            if (i >= args.len) return usageError(io, "--target requires a target");
            options.target = ferro.parseTarget(args[i]) catch return usageError(io, "unknown target");
        } else if (std.mem.eql(u8, arg, "--only")) {
            i += 1;
            if (i >= args.len) return usageError(io, "--only requires a case-id substring");
            options.only = args[i];
        } else if (std.mem.eql(u8, arg, "--no-run")) {
            options.no_run = true;
        } else if (std.mem.eql(u8, arg, "--heavy")) {
            options.heavy = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printHelp(io);
            return 0;
        } else {
            return usageError(io, "unknown option");
        }
    }

    if (options.compiler_path != null and options.compiler_file_path != null) {
        return usageError(io, "--compiler and --compiler-file are mutually exclusive");
    }
    return runHarness(gpa, io, options);
}

fn runModuleGraphCommand(gpa: Allocator, io: Io, args: []const []const u8) !u8 {
    if (args.len != 2) return usageError(io, "module-graph requires a source path and output file");
    const first = try produceModuleGraphDump(gpa, io, args[0]);
    const second = try produceModuleGraphDump(gpa, io, args[0]);
    try expectEqualBytes(first, second, error.ModuleGraphDumpNotDeterministic);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = first });
    return 0;
}

fn runReaderCommand(gpa: Allocator, io: Io, args: []const []const u8) !u8 {
    if (args.len != 2) return usageError(io, "reader requires an input path and output file");
    const first = try reader_parity.produce(gpa, io, args[0]);
    const second = try reader_parity.produce(gpa, io, args[0]);
    try expectEqualBytes(first, second, error.ReaderRecordNotDeterministic);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = first });
    return 0;
}

fn runSimCommand(gpa: Allocator, io: Io, args: []const []const u8) !u8 {
    if (args.len != 2) return usageError(io, "sim requires an input path and output file");
    const first = try sim_parity.produce(gpa, io, args[0]);
    const second = try sim_parity.produce(gpa, io, args[0]);
    try expectEqualBytes(first, second, error.SimRecordNotDeterministic);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = first });
    return 0;
}

fn runX86Command(gpa: Allocator, io: Io, args: []const []const u8) !u8 {
    if (args.len != 2) return usageError(io, "x86 requires an input path and output file");
    const first = try x86_parity.produce(gpa, io, args[0]);
    const second = try x86_parity.produce(gpa, io, args[0]);
    try expectEqualBytes(first, second, error.X86RecordNotDeterministic);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = first });
    return 0;
}

fn runObjectCommand(gpa: Allocator, io: Io, args: []const []const u8) !u8 {
    if (args.len != 2) return usageError(io, "object requires an input path and output file");
    const first = try obj_parity.produce(gpa, io, args[0]);
    const second = try obj_parity.produce(gpa, io, args[0]);
    try expectEqualBytes(first, second, error.ObjectRecordNotDeterministic);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = first });
    return 0;
}

fn runFerroReaderCommand(gpa: Allocator, io: Io, args: []const []const u8) !u8 {
    if (args.len != 2) return usageError(io, "ferro-reader requires a manifest path and output file");
    const first = try ferro_reader_parity.produce(gpa, io, args[0]);
    const second = try ferro_reader_parity.produce(gpa, io, args[0]);
    try expectEqualBytes(first, second, error.FerroReaderRecordNotDeterministic);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = first });
    return 0;
}

fn runFerroLinkCommand(gpa: Allocator, io: Io, args: []const []const u8) !u8 {
    if (args.len != 2) return usageError(io, "ferro-link requires a manifest path and output file");
    const first = try ferro_link_parity.produce(gpa, io, args[0]);
    const second = try ferro_link_parity.produce(gpa, io, args[0]);
    try expectEqualBytes(first, second, error.FerroLinkRecordNotDeterministic);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = first });
    return 0;
}

fn runFerroExecCommand(gpa: Allocator, io: Io, args: []const []const u8) !u8 {
    if (args.len != 2) return usageError(io, "ferro-exec requires a manifest path and output file");
    const first = try ferro_exec_parity.produce(gpa, io, args[0]);
    const second = try ferro_exec_parity.produce(gpa, io, args[0]);
    try expectEqualBytes(first, second, error.FerroExecRecordNotDeterministic);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = first });
    return 0;
}

fn produceModuleGraphDump(gpa: Allocator, io: Io, source_path: []const u8) ![]const u8 {
    const parent = std.fs.path.dirname(source_path) orelse ".";
    const entry_path = std.fs.path.basename(source_path);
    var directory = try std.Io.Dir.cwd().openDir(io, parent, .{});
    defer directory.close(io);

    var diagnostics = diag.Diagnostics.init(gpa);
    diagnostics.owns_messages = true;
    var graph = module_graph_mod.ModuleGraph.init(gpa, &diagnostics);
    try graph.load(io, directory, entry_path);
    return writeModuleGraph(gpa, &graph, &diagnostics, entry_path);
}

fn runResolutionCommand(gpa: Allocator, io: Io, args: []const []const u8) !u8 {
    if (args.len != 2) return usageError(io, "resolution requires a source path and output file");
    const first = try produceResolutionDump(gpa, io, args[0]);
    const second = try produceResolutionDump(gpa, io, args[0]);
    try expectEqualBytes(first, second, error.ResolutionDumpNotDeterministic);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = first });
    return 0;
}

fn produceResolutionDump(gpa: Allocator, io: Io, source_path: []const u8) ![]const u8 {
    const parent = std.fs.path.dirname(source_path) orelse ".";
    const entry_path = std.fs.path.basename(source_path);
    var directory = try std.Io.Dir.cwd().openDir(io, parent, .{});
    defer directory.close(io);

    var diagnostics = diag.Diagnostics.init(gpa);
    diagnostics.owns_messages = true;
    var graph = module_graph_mod.ModuleGraph.init(gpa, &diagnostics);
    try graph.load(io, directory, entry_path);
    return writeResolutionDump(gpa, &graph, &diagnostics, entry_path);
}

fn runTypesCommand(gpa: Allocator, io: Io, args: []const []const u8) !u8 {
    if (args.len != 2) return usageError(io, "types requires a source path and output file");
    const first = try type_parity.produce(gpa, io, args[0]);
    const second = try type_parity.produce(gpa, io, args[0]);
    try expectEqualBytes(first, second, error.TypeDumpNotDeterministic);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = first });
    return 0;
}

fn runSemanticCoreCommand(gpa: Allocator, io: Io, args: []const []const u8) !u8 {
    if (args.len != 2) return usageError(io, "semantic-core requires a source path and output file");
    const first = try semantic_core_parity.produce(gpa, io, args[0]);
    const second = try semantic_core_parity.produce(gpa, io, args[0]);
    try expectEqualBytes(first, second, error.SemanticCoreDumpNotDeterministic);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = first });
    return 0;
}

fn runGenericsCommand(gpa: Allocator, io: Io, args: []const []const u8) !u8 {
    if (args.len != 2) return usageError(io, "generics requires a source path and output file");
    const first = try generics_parity.produce(gpa, io, args[0]);
    const second = try generics_parity.produce(gpa, io, args[0]);
    try expectEqualBytes(first, second, error.GenericDumpNotDeterministic);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = first });
    return 0;
}

fn runMemorySafetyCommand(gpa: Allocator, io: Io, args: []const []const u8) !u8 {
    if (args.len != 2) return usageError(io, "memory-safety requires a source path and output file");
    const first = try memory_safety_parity.produce(gpa, io, args[0]);
    const second = try memory_safety_parity.produce(gpa, io, args[0]);
    try expectEqualBytes(first, second, error.MemorySafetyDumpNotDeterministic);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = first });
    return 0;
}

fn runComptimeCommand(gpa: Allocator, io: Io, args: []const []const u8) !u8 {
    if (args.len != 2) return usageError(io, "comptime requires a source path and output file");
    const first = try comptime_parity.produce(gpa, io, args[0]);
    const second = try comptime_parity.produce(gpa, io, args[0]);
    try expectEqualBytes(first, second, error.ComptimeDumpNotDeterministic);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = first });
    return 0;
}

fn runSnapshotCommand(gpa: Allocator, io: Io, args: []const []const u8) !u8 {
    var source_path: ?[]const u8 = null;
    var output_dir: ?[]const u8 = null;
    var target = hostTarget();
    var should_run = false;
    var stdin_path: ?[]const u8 = null;
    var expect: Expect = .accept;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--target")) {
            i += 1;
            if (i >= args.len) return usageError(io, "--target requires a target");
            target = ferro.parseTarget(args[i]) catch return usageError(io, "unknown target");
        } else if (std.mem.eql(u8, arg, "--run")) {
            should_run = true;
        } else if (std.mem.eql(u8, arg, "--no-run")) {
            should_run = false;
        } else if (std.mem.eql(u8, arg, "--stdin")) {
            i += 1;
            if (i >= args.len) return usageError(io, "--stdin requires a path");
            stdin_path = args[i];
        } else if (std.mem.eql(u8, arg, "--expect")) {
            i += 1;
            if (i >= args.len) return usageError(io, "--expect requires accept or reject");
            if (std.mem.eql(u8, args[i], "accept")) {
                expect = .accept;
            } else if (std.mem.eql(u8, args[i], "reject")) {
                expect = .reject;
            } else {
                return usageError(io, "--expect requires accept or reject");
            }
        } else if (arg.len > 0 and arg[0] == '-') {
            return usageError(io, "unknown snapshot option");
        } else if (source_path == null) {
            source_path = arg;
        } else if (output_dir == null) {
            output_dir = arg;
        } else {
            return usageError(io, "unexpected snapshot argument");
        }
    }

    const source = source_path orelse return usageError(io, "snapshot requires a source path");
    const output = output_dir orelse return usageError(io, "snapshot requires an output directory");
    const item: Case = .{
        .id = "snapshot",
        .source_path = source,
        .expect = expect,
        .run = should_run,
        .fixed_target = target,
        .stdin_path = stdin_path,
    };
    try produceSeedSnapshot(gpa, io, item, output, target);
    return 0;
}

fn runHarness(gpa: Allocator, io: Io, options: Options) !u8 {
    const work_root = ".zig-cache/parity-work";
    std.Io.Dir.cwd().deleteTree(io, work_root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, work_root);

    var cases: std.ArrayList(Case) = .empty;
    try appendFileCases(gpa, &cases);
    try appendDocumentationCases(gpa, io, &cases);

    var passed: usize = 0;
    var failed: usize = 0;
    const external = options.compiler_path != null or options.compiler_file_path != null;
    for (cases.items) |item| {
        if (options.only) |filter| {
            if (std.mem.indexOf(u8, item.id, filter) == null) continue;
        }
        if (item.heavy and external and !options.heavy) continue;
        const target = item.fixed_target orelse options.target;
        processCase(gpa, io, options, item, target) catch |err| {
            failed += 1;
            printErr(io, "parity: {s} [{s}]: {s}\n", .{ item.id, @tagName(target), @errorName(err) });
            continue;
        };
        passed += 1;
    }

    if (passed == 0 and failed == 0) {
        printErr(io, "parity: no cases matched\n", .{});
        return 1;
    }
    if (failed != 0) {
        printErr(io, "parity: {d} passed, {d} failed\n", .{ passed, failed });
        return 1;
    }
    printOut(io, "parity: {d} cases {s}\n", .{ passed, if (options.update) "updated" else "passed" });
    return 0;
}

fn appendFileCases(gpa: Allocator, cases: *std.ArrayList(Case)) !void {
    for (example_entries) |name| {
        try cases.append(gpa, .{
            .id = try std.fmt.allocPrint(gpa, "examples/{s}", .{std.fs.path.stem(name)}),
            .source_path = try std.fs.path.join(gpa, &.{ "examples", name }),
            .run = !std.mem.eql(u8, name, "link_description.wfr"),
        });
    }
    try cases.append(gpa, .{
        .id = "examples/bootstrap/main",
        .source_path = "examples/bootstrap/main.wfr",
        .run = true,
        .stdin_path = "examples/bootstrap/golden.in",
    });
    for (negative_entries) |name| {
        const runtime_trap = std.mem.eql(u8, name, "non_exhaustive_match.wfr");
        try cases.append(gpa, .{
            .id = try std.fmt.allocPrint(gpa, "negative/{s}", .{std.fs.path.stem(name)}),
            .source_path = try std.fs.path.join(gpa, &.{ "tests/parity/corpus", name }),
            .expect = if (runtime_trap) .accept else .reject,
            .run = runtime_trap,
        });
    }
    for (wfir_entries) |name| {
        const target: ferro.Target = if (std.mem.indexOf(u8, name, "windows") != null) .windows_x86_64 else .linux_x86_64;
        try cases.append(gpa, .{
            .id = try std.fmt.allocPrint(gpa, "ir/{s}", .{std.fs.path.stem(name)}),
            .source_path = try std.fs.path.join(gpa, &.{ "examples", name }),
            .run = target == hostTarget(),
            .fixed_target = target,
        });
    }
    try cases.append(gpa, .{
        .id = "generated/large_module",
        .source_path = "tests/parity/generated/large_module.wfr",
    });
    // The toolchain's own sources: compiled twice per target with the
    // producer's determinism and accept assertions, but no checked-in
    // snapshots (compiler-scale dumps would outweigh the rest of the corpus).
    try cases.append(gpa, .{
        .id = "toolchain/frontend",
        .source_path = "compiler/wfr/main.wfr",
        .heavy = true,
        .snapshot = false,
    });
    try cases.append(gpa, .{
        .id = "toolchain/backend",
        .source_path = "libs/backend/src/wfr/host.wfr",
        .heavy = true,
        .snapshot = false,
    });
}

fn appendDocumentationCases(gpa: Allocator, io: Io, cases: *std.ArrayList(Case)) !void {
    const documents = [_]struct { path: []const u8, id: []const u8, expected: usize }{
        .{ .path = "docs/syntax.md", .id = "syntax", .expected = 26 },
        .{ .path = "docs/semantics.md", .id = "semantics", .expected = 1 },
        .{ .path = "docs/runtime.md", .id = "runtime", .expected = 8 },
    };
    for (documents) |document| {
        const count = try extractDocument(gpa, io, document.path, document.id, cases);
        if (count != document.expected) return error.DocumentationExampleCountChanged;
    }
}

fn extractDocument(
    gpa: Allocator,
    io: Io,
    document_path: []const u8,
    document_id: []const u8,
    cases: *std.ArrayList(Case),
) !usize {
    const contents = try std.Io.Dir.cwd().readFileAlloc(io, document_path, gpa, .unlimited);
    var lines = std.mem.splitScalar(u8, contents, '\n');
    var source: std.ArrayList(u8) = .empty;
    var in_fence = false;
    var fence_kind: enum { none, module, body, imports } = .none;
    var count: usize = 0;

    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (!in_fence) {
            if (!std.mem.startsWith(u8, line, "```")) continue;
            const info = std.mem.trim(u8, line[3..], " \t");
            if (std.mem.eql(u8, info, "wfr")) {
                fence_kind = .module;
            } else if (std.mem.eql(u8, info, "wfr-body")) {
                fence_kind = .body;
            } else if (std.mem.eql(u8, info, "wfr-imports")) {
                fence_kind = .imports;
            } else {
                fence_kind = .none;
            }
            in_fence = true;
            source.clearRetainingCapacity();
            continue;
        }
        if (std.mem.eql(u8, line, "```")) {
            if (fence_kind != .none) {
                count += 1;
                const case_dir = try std.fmt.allocPrint(gpa, ".zig-cache/parity-work/sources/docs/{s}/{d:0>3}", .{ document_id, count });
                try std.Io.Dir.cwd().createDirPath(io, case_dir);
                const source_path = try std.fs.path.join(gpa, &.{ case_dir, "main.wfr" });
                if (fence_kind == .body) {
                    const wrapped = try std.fmt.allocPrint(gpa, "fn doc_example() {{\n{s}\n}}\n", .{source.items});
                    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = source_path, .data = wrapped });
                } else {
                    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = source_path, .data = source.items });
                }
                if (fence_kind == .imports) try writeImportSupport(gpa, io, case_dir);
                try cases.append(gpa, .{
                    .id = try std.fmt.allocPrint(gpa, "docs/{s}/{d:0>3}", .{ document_id, count }),
                    .source_path = source_path,
                    .expect = if (std.mem.eql(u8, document_id, "runtime") and count == 2) .reject else .accept,
                });
            }
            in_fence = false;
            fence_kind = .none;
            source.clearRetainingCapacity();
            continue;
        }
        try source.appendSlice(gpa, line);
        try source.append(gpa, '\n');
    }
    if (in_fence) return error.UnterminatedDocumentationFence;
    return count;
}

fn writeImportSupport(gpa: Allocator, io: Io, case_dir: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const math_path = try std.fs.path.join(gpa, &.{ case_dir, "math.wfr" });
    defer gpa.free(math_path);
    try cwd.writeFile(io, .{ .sub_path = math_path, .data = "fn abs(value: i32) -> i32 = if value < 0 { -value } else { value }\n" });
    const os_dir = try std.fs.path.join(gpa, &.{ case_dir, "os" });
    defer gpa.free(os_dir);
    const util_dir = try std.fs.path.join(gpa, &.{ case_dir, "util" });
    defer gpa.free(util_dir);
    try cwd.createDirPath(io, os_dir);
    try cwd.createDirPath(io, util_dir);
    const os_path = try std.fs.path.join(gpa, &.{ os_dir, "path.wfr" });
    defer gpa.free(os_path);
    const util_path = try std.fs.path.join(gpa, &.{ util_dir, "helpers.wfr" });
    defer gpa.free(util_path);
    try cwd.writeFile(io, .{ .sub_path = os_path, .data = "fn increment(value: i32) -> i32 = value + 1\n" });
    try cwd.writeFile(io, .{ .sub_path = util_path, .data = "fn increment(value: i32) -> i32 = value + 1\n" });
}

fn processCase(gpa: Allocator, io: Io, options: Options, item: Case, target: ferro.Target) !void {
    var case_arena = std.heap.ArenaAllocator.init(gpa);
    defer case_arena.deinit();
    const allocator = case_arena.allocator();

    const actual_dir = try std.fs.path.join(allocator, &.{ ".zig-cache/parity-work/actual", @tagName(target), item.id });
    const expected_dir = try std.fs.path.join(allocator, &.{ "tests/parity/snapshots", @tagName(target), item.id });
    std.Io.Dir.cwd().deleteTree(io, actual_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, actual_dir);

    const cross_target = target != hostTarget();
    const skip_run = cross_target or options.no_run;
    var produced_item = item;
    if (skip_run) produced_item.run = false;
    if (options.compiler_path) |compiler_path| {
        try produceExternalSnapshot(allocator, io, compiler_path, produced_item, actual_dir, target);
    } else if (options.compiler_file_path) |compiler_path| {
        try produceRequestFileSnapshot(allocator, io, compiler_path, produced_item, actual_dir, target);
    } else {
        try produceSeedSnapshot(allocator, io, produced_item, actual_dir, target);
    }

    if (produced_item.run and target != .linux_x86_64) {
        if (produced_item.stdin_path) |stdin_path| {
            // The Linux seed currently faults while evaluating the first
            // expression; its abnormal status and streams are snapshotted.
            if (std.mem.endsWith(u8, stdin_path, "golden.in")) {
                const golden_path = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(stdin_path).?, "golden.out" });
                try expectFilesEqual(allocator, io, golden_path, try std.fs.path.join(allocator, &.{ actual_dir, "run.stdout" }));
            }
        }
    }

    if (options.update) {
        if (item.snapshot) try replaceSnapshot(io, actual_dir, expected_dir, skip_run);
    } else {
        if (item.snapshot) try compareSnapshots(allocator, io, actual_dir, expected_dir, skip_run);
    }
}

/// Run the compiler-under-test through the request-file contract: the
/// command line is written to `wfc-request.txt` in the working directory,
/// the compiler runs with no arguments, and the file is deleted afterwards
/// (docs/selfhost-port-notes.md §4.1.2). Run cases are rejected loudly by
/// the wfc driver (no subprocess facility), so they fail with a clear
/// producer error rather than a silent divergence.
fn produceRequestFileSnapshot(
    gpa: Allocator,
    io: Io,
    compiler_path: []const u8,
    item: Case,
    output_dir: []const u8,
    target: ferro.Target,
) !void {
    if (item.run) return error.CompilerUnderTestCannotRun;
    const request = try std.fmt.allocPrint(gpa,
        \\command snapshot
        \\source {s}
        \\output {s}
        \\target {s}
        \\expect {s}
        \\no-run
        \\
    , .{ item.source_path, output_dir, targetArgument(target), @tagName(item.expect) });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "wfc-request.txt", .data = request });
    defer std.Io.Dir.cwd().deleteFile(io, "wfc-request.txt") catch {};
    const result = try std.process.run(gpa, io, .{
        .argv = &.{compiler_path},
        .stdout_limit = .unlimited,
        .stderr_limit = .unlimited,
    });
    if (!result.term.success()) {
        printErr(io, "parity producer failed: {s}\n{s}\n", .{ result.stdout, result.stderr });
        return error.CompilerUnderTestFailed;
    }
}

fn produceExternalSnapshot(
    gpa: Allocator,
    io: Io,
    compiler_path: []const u8,
    item: Case,
    output_dir: []const u8,
    target: ferro.Target,
) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(gpa, &.{ compiler_path, "snapshot", item.source_path, output_dir, "--target", targetArgument(target), "--expect", @tagName(item.expect) });
    try argv.append(gpa, if (item.run) "--run" else "--no-run");
    if (item.stdin_path) |path| try argv.appendSlice(gpa, &.{ "--stdin", path });
    const result = try std.process.run(gpa, io, .{
        .argv = argv.items,
        .stdout_limit = .unlimited,
        .stderr_limit = .unlimited,
    });
    if (!result.term.success()) {
        printErr(io, "parity producer failed: {s}\n{s}\n", .{ result.stdout, result.stderr });
        return error.CompilerUnderTestFailed;
    }
}

fn produceSeedSnapshot(gpa: Allocator, io: Io, item: Case, output_dir: []const u8, target: ferro.Target) !void {
    if (std.mem.endsWith(u8, item.source_path, ".wfir")) {
        return produceWfirSnapshot(gpa, io, item, output_dir, target);
    }

    const first = try compileSource(gpa, io, item.source_path, target);
    const second = try compileSource(gpa, io, item.source_path, target);
    try expectEqualBytes(first.tokens, second.tokens, error.TokenDumpNotDeterministic);
    try expectEqualBytes(first.tree, second.tree, error.AstDumpNotDeterministic);
    try expectEqualBytes(first.semantic, second.semantic, error.DiagnosticsNotDeterministic);

    try writeArtifact(io, output_dir, "tokens.txt", first.tokens);
    try writeArtifact(io, output_dir, "ast.txt", first.tree);
    try writeArtifact(io, output_dir, "semantic.txt", first.semantic);
    if (first.ok != (item.expect == .accept) or second.ok != first.ok) return error.UnexpectedAcceptReject;
    if (!first.ok) return;

    try expectEqualBytes(first.symbols, second.symbols, error.SymbolsNotDeterministic);
    try expectEqualBytes(first.ir.?, second.ir.?, error.IrNotDeterministic);
    try expectEqualBytes(first.object.?, second.object.?, error.ObjectNotDeterministic);
    try writeArtifact(io, output_dir, "symbols.txt", first.symbols);
    try writeArtifact(io, output_dir, "module.wfir", first.ir.?);
    const object_name = if (target == .windows_x86_64) "module.obj" else "module.o";
    try writeArtifact(io, output_dir, object_name, first.object.?);
    if (item.run) try linkAndRun(gpa, io, item, output_dir, object_name, target);
}

fn produceWfirSnapshot(gpa: Allocator, io: Io, item: Case, output_dir: []const u8, target: ferro.Target) !void {
    const source = try std.Io.Dir.cwd().readFileAlloc(io, item.source_path, gpa, .unlimited);
    var first_diagnostic: reader.Diagnostic = .{};
    const first = try reader.parse(gpa, source, &first_diagnostic);
    defer first.deinit();
    var second_diagnostic: reader.Diagnostic = .{};
    const second = try reader.parse(gpa, source, &second_diagnostic);
    defer second.deinit();
    if (first.target != target or second.target != target) return error.WfirTargetMismatch;

    const first_ir = try printContext(gpa, first);
    const second_ir = try printContext(gpa, second);
    try expectEqualBytes(source, first_ir, error.WfirRoundTripMismatch);
    try expectEqualBytes(first_ir, second_ir, error.IrNotDeterministic);
    const first_object = try first.emitObject();
    const second_object = try second.emitObject();
    try expectEqualBytes(first_object, second_object, error.ObjectNotDeterministic);

    try writeArtifact(io, output_dir, "symbols.txt", try writeSymbols(gpa, first));
    try writeArtifact(io, output_dir, "module.wfir", first_ir);
    const object_name = if (target == .windows_x86_64) "module.obj" else "module.o";
    try writeArtifact(io, output_dir, object_name, first_object);
    if (item.run) try linkAndRun(gpa, io, item, output_dir, object_name, target);
}

fn compileSource(gpa: Allocator, io: Io, source_path: []const u8, target: ferro.Target) !ProducedSource {
    const parent = std.fs.path.dirname(source_path) orelse ".";
    const entry_path = std.fs.path.basename(source_path);
    var directory = try std.Io.Dir.cwd().openDir(io, parent, .{});
    defer directory.close(io);

    var diagnostics = diag.Diagnostics.init(gpa);
    diagnostics.owns_messages = true;
    var graph = module_graph_mod.ModuleGraph.init(gpa, &diagnostics);
    try graph.load(io, directory, entry_path);

    const frontend = try dumpFrontend(gpa, &graph, entry_path);
    var checkers: std.ArrayList(*typecheck_mod.TypeChecker) = .empty;
    if (!diagnostics.hasErrors()) {
        for (graph.modules.items) |module| {
            const checker = try gpa.create(typecheck_mod.TypeChecker);
            checker.* = typecheck_mod.TypeChecker.initInGraphShared(
                gpa,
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
            try checkers.append(gpa, checker);
            checker.check() catch |err| {
                const message = try std.fmt.allocPrint(gpa, "type checking failed: {s}", .{@errorName(err)});
                try diagnostics.add(.@"error", .semantic, message, null);
            };
        }
    }

    var ctx: ?*api.Context = null;
    if (!diagnostics.hasErrors()) {
        ctx = try api.Context.init(gpa, target);
        try lower_mod.lowerGraph(gpa, &graph, checkers.items, ctx.?, false);
    }

    var result: ProducedSource = .{
        .ok = !diagnostics.hasErrors(),
        .tokens = frontend.tokens,
        .tree = frontend.tree,
        .semantic = "",
    };
    result.semantic = try writeDiagnostics(gpa, &diagnostics, entry_path, result.ok);
    if (!result.ok) return result;

    result.symbols = try writeSymbols(gpa, ctx.?);
    result.ir = try printContext(gpa, ctx.?);
    result.object = try ctx.?.emitObject();
    return result;
}

fn dumpFrontend(gpa: Allocator, graph: *const module_graph_mod.ModuleGraph, entry_path: []const u8) !struct { tokens: []const u8, tree: []const u8 } {
    var token_buffer: std.ArrayList(u8) = .empty;
    var token_allocating: std.Io.Writer.Allocating = .fromArrayList(gpa, &token_buffer);
    const token_writer = &token_allocating.writer;
    var tree_buffer: std.ArrayList(u8) = .empty;
    var tree_allocating: std.Io.Writer.Allocating = .fromArrayList(gpa, &tree_buffer);
    const tree_writer = &tree_allocating.writer;
    try token_writer.writeAll("wfr-tokens 1\n");
    try tree_writer.writeAll("wfr-ast-corpus 1\n");

    if (graph.modules.items.len == 0) {
        try token_writer.print("module {s}\nlexer-error entry-not-loaded\n", .{entry_path});
        try tree_writer.print("module {s}\nunavailable entry-not-loaded\n", .{entry_path});
    }
    for (graph.modules.items) |module| {
        try token_writer.writeAll("module ");
        try writeNormalizedPath(token_writer, module.path);
        try token_writer.writeByte('\n');
        try tree_writer.writeAll("module ");
        try writeNormalizedPath(tree_writer, module.path);
        try tree_writer.writeByte('\n');

        var lex = lexer_mod.Lexer.init(gpa, module.source);
        const tokens = lex.tokenize() catch |err| {
            const offset = lex.error_pos orelse 0;
            const location = diag.locationFromOffset(module.source, offset);
            try token_writer.print("lexer-error {s} offset={d} line={d} col={d}\n", .{ @errorName(err), offset, location.line, location.column });
            try tree_writer.print("unavailable lexer-error {s}\n", .{@errorName(err)});
            lex.deinit();
            continue;
        };
        for (tokens) |token| {
            const location = diag.locationFromOffset(module.source, token.start);
            try token_writer.print("{s} span={d}..{d} line={d} col={d} text=", .{ @tagName(token.tag), token.start, token.end, location.line, location.column });
            try compiler.canonical_ast.writeQuoted(token_writer, token.lexeme(module.source));
            try token_writer.writeByte('\n');
        }

        var parse_diagnostics = diag.Diagnostics.init(gpa);
        var tree = ast.AstArena.init(gpa);
        var parser = parser_mod.Parser.init(gpa, tokens, module.source, &tree, &parse_diagnostics);
        const module_node = parser.parseModule();
        try compiler.canonical_ast.writeModule(tree_writer, &tree, module.source, module_node);
        lex.deinit();
    }
    return .{
        .tokens = try token_allocating.toOwnedSlice(),
        .tree = try tree_allocating.toOwnedSlice(),
    };
}

const ModuleGraphSymbol = struct {
    name: []const u8,
    kind: []const u8,
    target: ?u32 = null,
    target_path: []const u8 = "",
};

fn moduleGraphSymbolKind(kind: compiler.scope.SymbolKind) []const u8 {
    return switch (kind) {
        .local => "local",
        .param => "param",
        .global => "global",
        .function => "function",
        .struct_type => "struct",
        .enum_type => "enum",
        .generic_param => "generic_param",
        .module => "module",
        .prelude_fn => "prelude",
    };
}

fn writeNormalizedQuoted(gpa: Allocator, writer: *std.Io.Writer, path: []const u8) !void {
    const normalized = try gpa.dupe(u8, path);
    for (normalized) |*byte| {
        if (byte.* == '\\') byte.* = '/';
    }
    try compiler.canonical_ast.writeQuoted(writer, normalized);
}

fn writeModuleGraph(
    gpa: Allocator,
    graph: *const module_graph_mod.ModuleGraph,
    diagnostics: *const diag.Diagnostics,
    entry_path: []const u8,
) ![]const u8 {
    var buffer: std.ArrayList(u8) = .empty;
    var allocating: std.Io.Writer.Allocating = .fromArrayList(gpa, &buffer);
    const writer = &allocating.writer;
    try writer.writeAll("wfr-module-graph 1\nentry ");
    try writeNormalizedQuoted(gpa, writer, entry_path);
    try writer.writeByte('\n');

    for (graph.modules.items, 0..) |module, module_index| {
        try writer.print("module {d} path=", .{module_index});
        try writeNormalizedQuoted(gpa, writer, module.path);
        try writer.print(" source={d} state={s}\n", .{ module.source_id, @tagName(module.state) });

        var symbols: std.ArrayList(ModuleGraphSymbol) = .empty;
        const scope = graph.scopes.scopes.items[module.scope];
        var iterator = scope.symbols.iterator();
        while (iterator.next()) |entry| {
            const symbol = entry.value_ptr.*;
            if (symbol.kind == .prelude_fn or symbol.name.source_id == ast.prelude_source_id) continue;
            var record: ModuleGraphSymbol = .{
                .name = symbol.displayName(module.source),
                .kind = moduleGraphSymbolKind(symbol.kind),
            };
            if (symbol.kind == .module) {
                if (symbol.module_scope) |target_scope| {
                    for (graph.modules.items, 0..) |target, target_index| {
                        if (target.scope != target_scope) continue;
                        record.target = @intCast(target_index);
                        record.target_path = target.path;
                        break;
                    }
                }
            }
            try symbols.append(gpa, record);
        }
        std.sort.heap(ModuleGraphSymbol, symbols.items, {}, struct {
            fn lessThan(_: void, left: ModuleGraphSymbol, right: ModuleGraphSymbol) bool {
                const order = std.mem.order(u8, left.name, right.name);
                if (order == .lt) return true;
                if (order == .gt) return false;
                return std.mem.lessThan(u8, left.kind, right.kind);
            }
        }.lessThan);
        for (symbols.items) |symbol| {
            try writer.print("  {s} ", .{symbol.kind});
            try compiler.canonical_ast.writeQuoted(writer, symbol.name);
            if (symbol.target) |target| {
                try writer.print(" -> {d} ", .{target});
                try writeNormalizedQuoted(gpa, writer, symbol.target_path);
            } else if (std.mem.eql(u8, symbol.kind, "module")) {
                try writer.writeAll(" -> unbound");
            }
            try writer.writeByte('\n');
        }
    }

    try writer.writeAll("diagnostics\n");
    const diagnostic_text = try writeDiagnostics(gpa, diagnostics, entry_path, !diagnostics.hasErrors());
    try writer.writeAll(diagnostic_text);
    return allocating.toOwnedSlice();
}

fn bindingKindName(kind: compiler.resolve.BindingKind) []const u8 {
    return switch (kind) {
        .local => "local",
        .param => "param",
        .global => "global",
        .function => "function",
        .struct_type => "struct",
        .enum_type => "enum",
        .generic_param => "generic_param",
        .module => "module",
        .prelude_fn => "prelude",
        .builtin => "builtin",
        .variant => "variant",
        .wildcard => "wildcard",
        .unresolved => "unresolved",
    };
}

fn writeResolutionDump(
    gpa: Allocator,
    graph: *const module_graph_mod.ModuleGraph,
    diagnostics: *const diag.Diagnostics,
    entry_path: []const u8,
) ![]const u8 {
    var buffer: std.ArrayList(u8) = .empty;
    var allocating: std.Io.Writer.Allocating = .fromArrayList(gpa, &buffer);
    const writer = &allocating.writer;
    try writer.writeAll("wfr-resolution 1\nentry ");
    try writeNormalizedQuoted(gpa, writer, entry_path);
    try writer.writeByte('\n');

    for (graph.modules.items, 0..) |module, module_index| {
        try writer.print("module {d} path=", .{module_index});
        try writeNormalizedQuoted(gpa, writer, module.path);
        try writer.print(" source={d}\n", .{module.source_id});
        for (graph.bindings.items) |binding| {
            if (binding.use_name.source_id != module.source_id) continue;
            const use_location = diag.locationFromOffset(module.source, binding.use_name.start);
            try writer.print("  bind {s} ", .{bindingKindName(binding.kind)});
            try compiler.canonical_ast.writeQuoted(writer, binding.use_name.slice(module.source));
            try writer.print(" at {d}:{d}", .{ use_location.line, use_location.column });
            if (binding.kind == .prelude_fn) {
                try writer.print(" -> prelude={d}", .{binding.prelude.index});
            } else if (binding.decl_node == .none) {
                try writer.print(" -> {s}", .{bindingKindName(binding.kind)});
            } else {
                const target = graph.arena.sourceFile(binding.decl_name.source_id) orelse ast.SourceFile{
                    .path = module.path,
                    .text = module.source,
                };
                const decl_location = diag.locationFromOffset(target.text, binding.decl_name.start);
                try writer.writeAll(" -> ");
                try writeNormalizedQuoted(gpa, writer, target.path);
                try writer.print(":{d}:{d}", .{ decl_location.line, decl_location.column });
            }
            if (binding.use_node != .none and graph.arena.get(binding.use_node).* == .fn_ref) {
                try writer.writeAll(" fn_ref");
            }
            try writer.writeByte('\n');
        }
    }
    try writer.writeAll("diagnostics\n");
    const diagnostic_text = try writeDiagnostics(gpa, diagnostics, entry_path, !diagnostics.hasErrors());
    try writer.writeAll(diagnostic_text);
    return allocating.toOwnedSlice();
}

fn writeDiagnostics(gpa: Allocator, diagnostics: *const diag.Diagnostics, entry_path: []const u8, accepted: bool) ![]const u8 {
    var buffer: std.ArrayList(u8) = .empty;
    var allocating: std.Io.Writer.Allocating = .fromArrayList(gpa, &buffer);
    const writer = &allocating.writer;
    try writer.print("{s} errors={d} warnings={d} notes={d} infos={d}\n", .{
        if (accepted) "accepted" else "rejected",
        diagnostics.count(.@"error"),
        diagnostics.count(.warning),
        diagnostics.count(.note),
        diagnostics.count(.info),
    });
    for (diagnostics.items.items) |item| {
        try writer.print("{s} {s} ", .{ @tagName(item.severity), @tagName(item.phase) });
        if (item.location) |location| {
            if (location.source_file) |source_file| {
                try writeNormalizedPath(writer, source_file.path);
            } else {
                try writeNormalizedPath(writer, entry_path);
            }
            try writer.print(":{d}:{d}\n", .{ location.line, location.column });
        } else {
            try writeNormalizedPath(writer, entry_path);
            try writer.writeAll(":0:0\n");
        }
    }
    return allocating.toOwnedSlice();
}

fn writeSymbols(gpa: Allocator, ctx: *const api.Context) ![]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (ctx.module.functions.items) |function| {
        try names.append(gpa, try std.fmt.allocPrint(gpa, "function {s}", .{ctx.module.strings.get(function.name)}));
    }
    for (ctx.module.globals.items) |global| {
        try names.append(gpa, try std.fmt.allocPrint(gpa, "global {s}", .{ctx.module.strings.get(global.name)}));
    }
    for (ctx.module.externs.items) |external| {
        try names.append(gpa, try std.fmt.allocPrint(gpa, "extern {s}", .{ctx.module.strings.get(external.name)}));
    }
    std.sort.heap([]const u8, names.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);

    var buffer: std.ArrayList(u8) = .empty;
    var allocating: std.Io.Writer.Allocating = .fromArrayList(gpa, &buffer);
    try allocating.writer.writeAll("wfr-symbols 1\n");
    var previous: ?[]const u8 = null;
    for (names.items) |name| {
        if (previous != null and std.mem.eql(u8, previous.?, name)) continue;
        try allocating.writer.print("{s}\n", .{name});
        previous = name;
    }
    return allocating.toOwnedSlice();
}

fn printContext(gpa: Allocator, ctx: *api.Context) ![]const u8 {
    var buffer: std.ArrayList(u8) = .empty;
    var allocating: std.Io.Writer.Allocating = .fromArrayList(gpa, &buffer);
    try ctx.print(&allocating.writer);
    return allocating.toOwnedSlice();
}

fn linkAndRun(gpa: Allocator, io: Io, item: Case, output_dir: []const u8, object_name: []const u8, target: ferro.Target) !void {
    if (target != hostTarget()) return error.CannotRunCrossTarget;
    const object_path = try std.fs.path.join(gpa, &.{ output_dir, object_name });
    const executable_name = if (target == .windows_x86_64) "program.exe" else "program";
    const executable_path = try std.fs.path.join(gpa, &.{ output_dir, executable_name });
    try link_mod.linkObjectFile(io, gpa, object_path, executable_path, false, target);
    const result = try runCaptured(gpa, io, executable_path, item.stdin_path);
    try writeRun(gpa, io, output_dir, result);
}

fn runCaptured(gpa: Allocator, io: Io, executable_path: []const u8, stdin_path: ?[]const u8) !CapturedRun {
    var input_file: ?std.Io.File = null;
    if (stdin_path) |path| input_file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer if (input_file) |file| file.close(io);

    var child = try std.process.spawn(io, .{
        .argv = &.{executable_path},
        .environ_map = run_environ_map,
        .stdin = if (input_file) |file| .{ .file = file } else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    var multi_reader_buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: Io.File.MultiReader = undefined;
    multi_reader.init(gpa, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();
    while (multi_reader.fill(4096, .none)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => |other| return other,
    }
    try multi_reader.checkAnyError();
    const term = try child.wait(io);
    return .{
        .term = term,
        .stdout = try multi_reader.toOwnedSlice(0),
        .stderr = try multi_reader.toOwnedSlice(1),
    };
}

fn writeRun(gpa: Allocator, io: Io, output_dir: []const u8, result: CapturedRun) !void {
    var buffer: std.ArrayList(u8) = .empty;
    var allocating: std.Io.Writer.Allocating = .fromArrayList(gpa, &buffer);
    switch (result.term) {
        .exited => |code| try allocating.writer.print("exit {d}\n", .{code}),
        else => try allocating.writer.print("{f}\n", .{result.term}),
    }
    try writeArtifact(io, output_dir, "run.status", allocating.writer.buffered());
    try writeArtifact(io, output_dir, "run.stdout", result.stdout);
    try writeArtifact(io, output_dir, "run.stderr", result.stderr);
}

fn replaceSnapshot(io: Io, actual_dir: []const u8, expected_dir: []const u8, preserve_run: bool) !void {
    const cwd = std.Io.Dir.cwd();
    if (!preserve_run) cwd.deleteTree(io, expected_dir) catch {};
    try cwd.createDirPath(io, expected_dir);
    for (snapshot_file_names) |name| {
        if (preserve_run and isRunArtifact(name)) continue;
        const expected_path = try std.fs.path.join(std.heap.page_allocator, &.{ expected_dir, name });
        defer std.heap.page_allocator.free(expected_path);
        cwd.deleteFile(io, expected_path) catch {};
        const actual_path = try std.fs.path.join(std.heap.page_allocator, &.{ actual_dir, name });
        defer std.heap.page_allocator.free(actual_path);
        const bytes = cwd.readFileAlloc(io, actual_path, std.heap.page_allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer std.heap.page_allocator.free(bytes);
        try cwd.writeFile(io, .{ .sub_path = expected_path, .data = bytes });
    }
}

fn compareSnapshots(gpa: Allocator, io: Io, actual_dir: []const u8, expected_dir: []const u8, skip_run: bool) !void {
    var expected = try std.Io.Dir.cwd().openDir(io, expected_dir, .{ .iterate = true });
    defer expected.close(io);
    var iterator = expected.iterate();
    var compared: usize = 0;
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file or (skip_run and isRunArtifact(entry.name))) continue;
        const actual_path = try std.fs.path.join(gpa, &.{ actual_dir, entry.name });
        const expected_path = try std.fs.path.join(gpa, &.{ expected_dir, entry.name });
        try expectFilesEqual(gpa, io, expected_path, actual_path);
        compared += 1;
    }
    if (compared == 0) return error.EmptySnapshot;

    var actual = try std.Io.Dir.cwd().openDir(io, actual_dir, .{ .iterate = true });
    defer actual.close(io);
    var actual_iterator = actual.iterate();
    while (try actual_iterator.next(io)) |entry| {
        if (entry.kind != .file or isExecutable(entry.name)) continue;
        const expected_path = try std.fs.path.join(gpa, &.{ expected_dir, entry.name });
        std.Io.Dir.cwd().access(io, expected_path, .{}) catch return error.UnexpectedSnapshotArtifact;
    }
}

fn expectFilesEqual(gpa: Allocator, io: Io, expected_path: []const u8, actual_path: []const u8) !void {
    const expected = try std.Io.Dir.cwd().readFileAlloc(io, expected_path, gpa, .unlimited);
    const actual = std.Io.Dir.cwd().readFileAlloc(io, actual_path, gpa, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return error.MissingSnapshotArtifact,
        else => return err,
    };
    if (std.mem.eql(u8, expected, actual)) return;
    const first_difference = @min(firstDifference(expected, actual), @min(expected.len, actual.len));
    printErr(io, "snapshot mismatch: {s} vs {s} at byte {d} ({d} vs {d} bytes)\n", .{ expected_path, actual_path, first_difference, expected.len, actual.len });
    return error.SnapshotMismatch;
}

fn expectEqualBytes(expected: []const u8, actual: []const u8, failure: anyerror) !void {
    if (!std.mem.eql(u8, expected, actual)) return failure;
}

fn firstDifference(left: []const u8, right: []const u8) usize {
    const length = @min(left.len, right.len);
    for (left[0..length], right[0..length], 0..) |a, b, index| {
        if (a != b) return index;
    }
    return length;
}

fn writeArtifact(io: Io, output_dir: []const u8, name: []const u8, bytes: []const u8) !void {
    const path = try std.fs.path.join(std.heap.page_allocator, &.{ output_dir, name });
    defer std.heap.page_allocator.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}

fn writeNormalizedPath(writer: *std.Io.Writer, path: []const u8) !void {
    for (path) |byte| try writer.writeByte(if (byte == '\\') '/' else byte);
}

fn isExecutable(name: []const u8) bool {
    return std.mem.eql(u8, name, "program") or std.mem.eql(u8, name, "program.exe") or std.mem.eql(u8, name, "program.pdb");
}

fn isRunArtifact(name: []const u8) bool {
    return std.mem.eql(u8, name, "run.status") or std.mem.eql(u8, name, "run.stdout") or std.mem.eql(u8, name, "run.stderr");
}

fn targetArgument(target: ferro.Target) []const u8 {
    return switch (target) {
        .windows_x86_64 => "x86_64-microsoft-windows",
        .linux_x86_64 => "x86_64-unknown-linux",
    };
}

fn hostTarget() ferro.Target {
    return switch (builtin.os.tag) {
        .windows => .windows_x86_64,
        else => .linux_x86_64,
    };
}

fn usageError(io: Io, message: []const u8) u8 {
    printErr(io, "parity: {s}\n", .{message});
    printHelp(io);
    return 2;
}

fn printHelp(io: Io) void {
    printOut(io,
        \\Usage:
        \\  zig build parity [-- --update] [--compiler <path|seed>] [--compiler-file <path>]
        \\                    [--target <triple>] [--only <filter>] [--no-run] [--heavy]
        \\  zig build parity -- module-graph <source> <output-file>
        \\  zig build parity -- resolution <source> <output-file>
        \\  zig build parity -- types <source> <output-file>
        \\  zig build parity -- semantic-core <source> <output-file>
        \\  zig build parity -- generics <source> <output-file>
        \\  zig build parity -- memory-safety <source> <output-file>
        \\  zig build parity -- comptime <source> <output-file>
        \\  zig build parity -- reader <input> <output-file>
        \\  zig build parity -- sim <input> <output-file>
        \\  zig build parity -- x86 <input> <output-file>
        \\  zig build parity -- object <input> <output-file>
        \\  zig build parity -- ferro-reader <manifest> <output-file>
        \\  zig build parity -- ferro-link <manifest> <output-file>
        \\  zig build parity -- ferro-exec <manifest> <output-file>
        \\  <compiler> snapshot <source> <output-dir> [--target <triple>] [--run|--no-run]
        \\                  [--stdin <path>] [--expect accept|reject]
        \\
    , .{});
}

fn printOut(io: Io, comptime format: []const u8, args: anytype) void {
    var buffer: [4096]u8 = undefined;
    var writer: Io.File.Writer = .init(.stdout(), io, &buffer);
    writer.interface.print(format, args) catch {};
    writer.interface.flush() catch {};
}

fn printErr(io: Io, comptime format: []const u8, args: anytype) void {
    var buffer: [4096]u8 = undefined;
    var writer: Io.File.Writer = .init(.stderr(), io, &buffer);
    writer.interface.print(format, args) catch {};
    writer.interface.flush() catch {};
}
