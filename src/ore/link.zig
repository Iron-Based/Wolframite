//! Link pipeline for `ore build`, `ore test`, and smelt-driven program runs.
//!
//! Ore compiles the source to one relocatable object or separate per-module
//! objects and links them into an executable using Ferro — the Tungsten
//! backend's internal linker. Runtime: prelude calls such as `print` lower to
//! extern calls into the Wolframite runtime, `libs/std`, built by `zig build`
//! and linked here as a static object/archive. Ferro reads the runtime
//! alongside the program object and resolves `wfr_std_*` symbols against it.
//!
//! The target is always explicit — the host platform by default, or the
//! `--target` triple chosen on the ore command line (see
//! `docs/cross-compilation.md`). The same target drives object emission and
//! linking, and the runtime archive is looked up per target so a cross-link
//! never picks up a wrong-format runtime.

const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");
const ferro = @import("Tungsten").ferro;
const compile_mod = @import("compile.zig");
const diag_mod = @import("compiler").diagnostics;

pub const LinkError = error{
    /// `wfr_std` could not be located on disk.
    StdLibMissing,
    /// The Wolframite compiler pipeline failed to emit an object.
    CompileFailed,
    /// Ferro failed to link the object into an executable.
    LinkFailed,
    /// The program references wfr_abi host entry points but their archive is absent.
    HostLibMissing,
    /// The program references the Wolframite backend boundary but its object is absent.
    BackendLibMissing,
};

/// Directories, relative to the working directory, where `zig build` may have
/// installed the runtime archive. `ore` reads `ore.toml` from the working
/// directory too, so resolving the runtime the same way keeps one notion of
/// "where is this project".
const std_lib_dirs = [_][]const u8{
    "zig-out/lib",
    "build/zig-out/lib",
};

/// Archive/file names for the runtime, per link target. The archive format
/// must match the target — a COFF library for Windows executables, an ELF
/// `ar` archive for Linux ones — so only the selected target's names are
/// tried and a cross-link never picks up a wrong-format runtime.
fn stdLibNames(target: ferro.Target) []const []const u8 {
    return switch (target) {
        .windows_x86_64 => &.{"wfr_std.lib"},
        .linux_x86_64 => &.{ "libwfr_std.a", "wfr_std.a" },
    };
}

fn hostLibNames(target: ferro.Target) []const []const u8 {
    return switch (target) {
        .windows_x86_64 => &.{"wfr_abi_host.lib"},
        .linux_x86_64 => &.{ "libwfr_abi_host.a", "wfr_abi_host.a" },
    };
}

fn backendObjectNames(target: ferro.Target) []const []const u8 {
    return switch (target) {
        .windows_x86_64 => &.{"wfr_backend.obj"},
        .linux_x86_64 => &.{"wfr_backend.o"},
    };
}

/// Locate the Wolframite runtime object/archive for `target`, or fail with
/// `StdLibMissing`.
///
/// `ore` first tries the project-local `zig-out/` layout (where `zig build`
/// installs the runtime), then falls back to the system-wide install location
/// used when `ore` is installed outside the repository (`/usr/local/wolframite`
/// on Linux, `%USERPROFILE%\wolframite` on Windows). The install location is
/// resolved two ways:
///
///   From the running `ore` executable: `<exedir>/../lib` (the install
///      scripts mirror the zig-out/ layout, i.e. `<install>/bin/ore` and
///      `<install>/lib/wfr_std.lib`).
///   The POSIX system path `/usr/local/wolframite/lib`.
///
/// Only archive names matching `target` are tried (see `stdLibNames`), so a
/// cross-link either finds the target's runtime or fails with a clear
/// `StdLibMissing` instead of linking a wrong-format archive.
fn findInstalledArchive(io: std.Io, gpa: Allocator, names: []const []const u8) LinkError![]u8 {
    // Project-local layouts (zig-out/), tried first.
    for (std_lib_dirs) |dir| {
        for (names) |name| {
            const candidate = std.fs.path.join(gpa, &.{ dir, name }) catch continue;
            if (fileExists(io, candidate)) return candidate;
            gpa.free(candidate);
        }
    }

    // Install location derived from the running `ore` executable:
    //    <exedir>/../lib. Mirrors the zig-out/ layout used by install scripts.
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_len = std.process.executablePath(io, &exe_buf) catch 0;
    if (exe_len > 0) {
        const exe_path = exe_buf[0..exe_len];
        if (fileExists(io, exe_path)) {
            const bindir = std.fs.path.dirname(exe_path);
            if (bindir) |b| {
                const installdir = std.fs.path.dirname(b);
                if (installdir) |i| {
                    const lib_dir = std.fs.path.join(gpa, &.{ i, "lib" }) catch return error.StdLibMissing;
                    defer gpa.free(lib_dir);
                    for (names) |name| {
                        const candidate = std.fs.path.join(gpa, &.{ lib_dir, name }) catch continue;
                        if (fileExists(io, candidate)) return candidate;
                        gpa.free(candidate);
                    }
                }
            }
        }
    }

    // POSIX system install location, e.g. /usr/local/wolframite/lib.
    const posix_install_dir: []const u8 = "/usr/local/wolframite/lib";
    if (std.fs.path.isAbsolute(posix_install_dir)) {
        for (names) |name| {
            const candidate = std.fs.path.join(gpa, &.{ posix_install_dir, name }) catch continue;
            if (fileExists(io, candidate)) return candidate;
            gpa.free(candidate);
        }
    }

    return error.StdLibMissing;
}

fn findWfrStdLib(io: std.Io, gpa: Allocator, target: ferro.Target) LinkError![]u8 {
    return findInstalledArchive(io, gpa, stdLibNames(target));
}

fn findWfrAbiHostLib(io: std.Io, gpa: Allocator, target: ferro.Target) LinkError![]u8 {
    return findInstalledArchive(io, gpa, hostLibNames(target)) catch |err| switch (err) {
        error.StdLibMissing => error.HostLibMissing,
        else => err,
    };
}

fn findWfrBackendObject(io: std.Io, gpa: Allocator, target: ferro.Target) LinkError![]u8 {
    return findInstalledArchive(io, gpa, backendObjectNames(target)) catch |err| switch (err) {
        error.StdLibMissing => error.BackendLibMissing,
        else => err,
    };
}

pub fn fileExists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// Replace the extension of `path` with `.new_ext` (allocated).
pub fn replaceExt(gpa: Allocator, path: []const u8, new_ext: []const u8) ![]u8 {
    const dir = std.fs.path.dirname(path) orelse "";
    const stem = std.fs.path.stem(path);
    if (dir.len == 0) {
        return std.fmt.allocPrint(gpa, "{s}.{s}", .{ stem, new_ext });
    }
    return std.fmt.allocPrint(gpa, "{s}{c}{s}.{s}", .{ dir, std.fs.path.sep, stem, new_ext });
}

/// Compile `source_path` to one object alongside `exe_path` and link it with
/// the Wolframite runtime via Ferro.
///
/// `target` is the platform to build for — the host platform by default, or a
/// `--target` triple chosen on the ore command line. The same target drives
/// object emission and linking, so cross-compiling (`--target ... --emit-bin`)
/// produces an executable for the target, not the host.
///
/// When `dump_image` is true, Ferro prints the merged image (section sizes,
/// symbol addresses, relocations before/after application) to stderr before
/// writing the executable — a debugging aid for linker issues.
pub fn linkBinary(
    io: std.Io,
    gpa: Allocator,
    source_path: []const u8,
    exe_path: []const u8,
    dump_image: bool,
    test_mode: bool,
    target: ferro.Target,
) LinkError!void {
    return linkBinaryImpl(io, gpa, source_path, exe_path, dump_image, test_mode, target, false);
}

/// Emit one object per module into the directory derived from `exe_path`,
/// then link the complete object set with the same options as `linkBinary`.
pub fn linkBinarySeparate(
    io: std.Io,
    gpa: Allocator,
    source_path: []const u8,
    exe_path: []const u8,
    dump_image: bool,
    test_mode: bool,
    target: ferro.Target,
) LinkError!void {
    return linkBinaryImpl(io, gpa, source_path, exe_path, dump_image, test_mode, target, true);
}

/// Directory containing separately emitted objects for an executable.
pub fn separateObjectDir(gpa: Allocator, exe_path: []const u8) ![]u8 {
    return replaceExt(gpa, exe_path, "modules");
}

fn linkBinaryImpl(
    io: std.Io,
    gpa: Allocator,
    source_path: []const u8,
    exe_path: []const u8,
    dump_image: bool,
    test_mode: bool,
    target: ferro.Target,
    separate_objects: bool,
) LinkError!void {
    const obj_path = if (!separate_objects)
        replaceExt(gpa, exe_path, targetObjectExt(target)) catch return error.LinkFailed
    else
        null;
    defer if (obj_path) |path| gpa.free(path);

    const source = std.Io.Dir.cwd().readFileAlloc(io, source_path, gpa, .unlimited) catch return error.CompileFailed;
    defer gpa.free(source);

    // All compiler allocations (AST, types, diagnostics, object bytes) are
    // owned by this arena and released when linking completes.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    const result = if (separate_objects)
        compile_mod.compileFileSeparate(arena_alloc, io, source_path, target, test_mode) catch return error.CompileFailed
    else
        compile_mod.compileFile(arena_alloc, io, source_path, .obj, target, test_mode) catch return error.CompileFailed;
    if (!result.ok) {
        // Tests deliberately compile invalid sources to assert CompileFailed;
        // rendering diagnostics to stderr in a test binary makes Zig's test
        // runner report unexpected stderr even when the test passes.
        if (!builtin.is_test) {
            var buf: [4096]u8 = undefined;
            var w: std.Io.File.Writer = .init(.stderr(), io, &buf);
            result.diagnostics.render(&w.interface, source, source_path) catch {};
            w.interface.flush() catch {};
        }
        return error.CompileFailed;
    }

    var object_paths: std.ArrayList([]const u8) = .empty;
    defer object_paths.deinit(gpa);
    if (separate_objects) {
        const object_dir = separateObjectDir(arena_alloc, exe_path) catch return error.LinkFailed;
        std.Io.Dir.cwd().createDirPath(io, object_dir) catch return error.CompileFailed;
        for (result.objects, 0..) |object, module_idx| {
            const module_stem = std.fs.path.stem(object.module_path);
            const object_path = std.fmt.allocPrint(
                arena_alloc,
                "{s}{c}{d}_{s}.{s}",
                .{ object_dir, std.fs.path.sep, module_idx, module_stem, targetObjectExt(target) },
            ) catch return error.LinkFailed;
            std.Io.Dir.cwd().writeFile(io, .{
                .sub_path = object_path,
                .data = object.bytes,
            }) catch return error.CompileFailed;
            object_paths.append(gpa, object_path) catch return error.LinkFailed;
        }
    } else {
        const obj_bytes = result.text orelse return error.CompileFailed;
        std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = obj_path.?,
            .data = obj_bytes,
        }) catch return error.CompileFailed;
        object_paths.append(gpa, obj_path.?) catch return error.LinkFailed;
    }

    return linkObjectFiles(io, gpa, object_paths.items, exe_path, dump_image, target);
}

/// Link an already-emitted relocatable object with the target runtime. This is
/// also the final step of the frontend-independent `.wfir` pipeline.
pub fn linkObjectFile(
    io: std.Io,
    gpa: Allocator,
    obj_path: []const u8,
    exe_path: []const u8,
    dump_image: bool,
    target: ferro.Target,
) LinkError!void {
    return linkObjectFiles(io, gpa, &.{obj_path}, exe_path, dump_image, target);
}

fn objectUsesWfrAbiHost(object: *const ferro.Object) bool {
    for (object.symbols.items) |symbol| {
        if (symbol.section == null and std.mem.startsWith(u8, symbol.name, "wfr_abi_host_")) return true;
    }
    return false;
}

// The backend's boundary entry points are the R22-mangled spellings of its
// entry module's functions: `___wfr_m<module>_wfr_abi_host_*`. A program that
// declares one needs the backend object linked alongside it.
fn isBackendBoundarySymbol(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "___wfr_m") and std.mem.indexOf(u8, name, "_wfr_abi_host_") != null;
}

fn objectUsesBackend(object: *const ferro.Object) bool {
    for (object.symbols.items) |symbol| {
        if (symbol.section == null and isBackendBoundarySymbol(symbol.name)) return true;
    }
    return false;
}

fn objectsUse(io: std.Io, gpa: Allocator, object_paths: []const []const u8, predicate: *const fn (*const ferro.Object) bool) LinkError!bool {
    for (object_paths) |path| {
        var object = ferro.readObject(io, gpa, path) catch |err| {
            reportFerroError(io, err);
            return error.LinkFailed;
        };
        defer object.deinit(gpa);
        if (predicate(&object)) return true;
    }
    return false;
}

fn objectsUseWfrAbiHost(io: std.Io, gpa: Allocator, object_paths: []const []const u8) LinkError!bool {
    return objectsUse(io, gpa, object_paths, &objectUsesWfrAbiHost);
}

fn objectsUseBackend(io: std.Io, gpa: Allocator, object_paths: []const []const u8) LinkError!bool {
    return objectsUse(io, gpa, object_paths, &objectUsesBackend);
}

fn linkObjectFiles(
    io: std.Io,
    gpa: Allocator,
    object_paths: []const []const u8,
    exe_path: []const u8,
    dump_image: bool,
    target: ferro.Target,
) LinkError!void {
    if (object_paths.len == 0) return error.LinkFailed;

    var archive_paths: std.ArrayList([]const u8) = .empty;
    defer archive_paths.deinit(gpa);

    // The backend object joins the program objects on demand, exactly where
    // the wfr_abi host archive joins the archives.
    var objects_with_backend: std.ArrayList([]const u8) = .empty;
    defer objects_with_backend.deinit(gpa);
    var backend_obj: ?[]u8 = null;
    defer if (backend_obj) |path| gpa.free(path);
    var linked_objects = object_paths;
    if (try objectsUseBackend(io, gpa, object_paths)) {
        backend_obj = try findWfrBackendObject(io, gpa, target);
        objects_with_backend.appendSlice(gpa, object_paths) catch return error.LinkFailed;
        objects_with_backend.append(gpa, backend_obj.?) catch return error.LinkFailed;
        linked_objects = objects_with_backend.items;
    }

    var host_lib: ?[]u8 = null;
    defer if (host_lib) |path| gpa.free(path);
    if (try objectsUseWfrAbiHost(io, gpa, linked_objects)) {
        host_lib = try findWfrAbiHostLib(io, gpa, target);
    }

    const wfr_std_lib = try findWfrStdLib(io, gpa, target);
    defer gpa.free(wfr_std_lib);
    archive_paths.append(gpa, wfr_std_lib) catch return error.LinkFailed;
    if (host_lib) |path| archive_paths.append(gpa, path) catch return error.LinkFailed;

    var opts = ferro.defaultLinkOptions(target);
    opts.dump = dump_image;
    ferro.linkObjectsWithArchives(io, gpa, linked_objects, archive_paths.items, exe_path, opts) catch |err| {
        reportFerroError(io, err);
        return error.LinkFailed;
    };
}

fn reportFerroError(io: std.Io, err: anyerror) void {
    // Name the underlying Ferro error: "link failed" alone gives the user
    // nothing to act on (undefined symbol vs. bad object vs. I/O).
    var buf: [4096]u8 = undefined;
    var w: std.Io.File.Writer = .init(.stderr(), io, &buf);
    w.interface.print("ferro link error: {s}\n", .{@errorName(err)}) catch {};
    w.interface.flush() catch {};
}

/// The default object-file extension for a target: `.obj` for Windows
/// targets, `.o` for Linux targets (mirrors Tungsten's object-format
/// mapping). Cross-compiling with `--target` names the object after the
/// target platform, not the host.
pub fn targetObjectExt(target: ferro.Target) []const u8 {
    return switch (target) {
        .windows_x86_64 => "obj",
        .linux_x86_64 => "o",
    };
}

/// The default object-file extension for the host OS: `.obj` on Windows, `.o`
/// elsewhere (mirrors Tungsten's object-format mapping).
pub fn hostObjectExt() []const u8 {
    return targetObjectExt(hostTarget());
}

/// The `zig build -Dtarget=` argument that builds the Wolframite runtime
/// archive for `target` (used in cross-compilation error hints).
///
/// This uses zig's own `arch-os` spelling — zig's build-system target flag
/// has no vendor component, so it differs from ore's canonical triple
/// spelling (`x86_64-microsoft-windows` / `x86_64-unknown-linux`).
pub fn zigTargetName(target: ferro.Target) []const u8 {
    return switch (target) {
        .windows_x86_64 => "x86_64-windows",
        .linux_x86_64 => "x86_64-linux",
    };
}

/// The `ferro.Target` for the host OS ore is running on.
pub fn hostTarget() ferro.Target {
    return switch (builtin.os.tag) {
        .windows => .windows_x86_64,
        .linux => .linux_x86_64,
        else => .linux_x86_64,
    };
}

const testing = std.testing;

test "findWfrStdLib reports a missing runtime instead of guessing" {
    // The test binary runs from the build cache, where no runtime is installed,
    // so this only asserts the error is reachable and carries a name the
    // caller can report.
    if (findWfrStdLib(testing.io, testing.allocator, hostTarget())) |path| {
        testing.allocator.free(path);
    } else |err| {
        try testing.expectEqual(LinkError.StdLibMissing, err);
    }
}

test "targetObjectExt and zigTargetName follow the target platform" {
    try testing.expectEqualStrings("obj", targetObjectExt(.windows_x86_64));
    try testing.expectEqualStrings("o", targetObjectExt(.linux_x86_64));
    if (builtin.os.tag == .windows) {
        try testing.expectEqualStrings("obj", hostObjectExt());
    } else {
        try testing.expectEqualStrings("o", hostObjectExt());
    }
    try testing.expectEqualStrings("x86_64-windows", zigTargetName(.windows_x86_64));
    try testing.expectEqualStrings("x86_64-linux", zigTargetName(.linux_x86_64));
}

test "linkBinary reports CompileFailed for source that does not compile" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const source_path = "link_binary_compile_failed.wfr";
    const exe_path = "link_binary_compile_failed.exe";
    const obj_path = replaceExt(gpa, exe_path, hostObjectExt()) catch {
        return;
    };
    defer gpa.free(obj_path);
    defer {
        _ = std.Io.Dir.cwd().deleteFile(io, source_path) catch {};
        _ = std.Io.Dir.cwd().deleteFile(io, exe_path) catch {};
        _ = std.Io.Dir.cwd().deleteFile(io, obj_path) catch {};
    }

    const bad_source = "fn main() -> i32 { return \n";
    if (std.Io.Dir.cwd().writeFile(io, .{ .sub_path = source_path, .data = bad_source })) |_| {} else |_| {
        // The test working directory is not writable; nothing meaningful to assert.
        return;
    }

    if (linkBinary(io, gpa, source_path, exe_path, false, false, hostTarget())) |_| {
        try std.testing.expect(false);
    } else |err| {
        try std.testing.expectEqual(LinkError.CompileFailed, err);
    }
}

test "linkBinary reports StdLibMissing when the runtime archive is absent" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const source_path = "link_binary_stdlib_missing.wfr";
    const exe_path = "link_binary_stdlib_missing.exe";
    const obj_path = replaceExt(gpa, exe_path, hostObjectExt()) catch {
        return;
    };
    defer gpa.free(obj_path);
    defer {
        _ = std.Io.Dir.cwd().deleteFile(io, source_path) catch {};
        _ = std.Io.Dir.cwd().deleteFile(io, exe_path) catch {};
        _ = std.Io.Dir.cwd().deleteFile(io, obj_path) catch {};
    }

    const good_source = "fn main() -> i32 { return 0 }\n";
    if (std.Io.Dir.cwd().writeFile(io, .{ .sub_path = source_path, .data = good_source })) |_| {} else |_| {
        return;
    }

    var runtime_absent: bool = true;
    if (findWfrStdLib(io, gpa, hostTarget())) |path| {
        gpa.free(path);
        runtime_absent = false;
    } else |_| {}

    if (linkBinary(io, gpa, source_path, exe_path, false, false, hostTarget())) |_| {
        // Only reachable when a runtime is installed in the test environment.
        try std.testing.expectEqual(false, runtime_absent);
        if (std.Io.Dir.cwd().statFile(io, exe_path, .{})) |_| {} else |_| {
            try std.testing.expect(false);
        }
    } else |err| {
        try std.testing.expectEqual(true, runtime_absent);
        try std.testing.expectEqual(LinkError.StdLibMissing, err);
    }
}

test "linkBinary links the wfr_abi host archive on demand" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const source_path = "link_binary_host_on_demand.wfr";
    const exe_path = "link_binary_host_on_demand.exe";
    const obj_path = replaceExt(gpa, exe_path, hostObjectExt()) catch {
        return;
    };
    defer gpa.free(obj_path);
    defer {
        _ = std.Io.Dir.cwd().deleteFile(io, source_path) catch {};
        _ = std.Io.Dir.cwd().deleteFile(io, exe_path) catch {};
        _ = std.Io.Dir.cwd().deleteFile(io, obj_path) catch {};
    }

    // The extern reference is what the on-demand archive detection scans for.
    const source = "extern fn wfr_abi_host_version() -> u32\n\nfn main() -> i32 { return wfr_abi_host_version() as i32 }\n";
    if (std.Io.Dir.cwd().writeFile(io, .{ .sub_path = source_path, .data = source })) |_| {} else |_| {
        return;
    }

    // Whether the host archive is present decides the outcome: a successful
    // link+run of a program referencing the shim requires it on disk.
    var host_absent: bool = true;
    if (findWfrAbiHostLib(io, gpa, hostTarget())) |path| {
        gpa.free(path);
        host_absent = false;
    } else |_| {}

    if (host_absent) {
        if (linkBinary(io, gpa, source_path, exe_path, false, false, hostTarget())) |_| {
            try std.testing.expect(false);
        } else |err| {
            try std.testing.expectEqual(LinkError.HostLibMissing, err);
        }
        return;
    }

    if (linkBinary(io, gpa, source_path, exe_path, false, false, hostTarget())) |_| {
        if (std.Io.Dir.cwd().statFile(io, exe_path, .{})) |_| {} else |_| {
            try std.testing.expect(false);
        }
    } else |err| {
        // A present archive can still fail if wfr_std is missing; that error
        // must not be masked as HostLibMissing.
        try std.testing.expectEqual(LinkError.StdLibMissing, err);
    }
}

test "replaceExt rewrites the extension, keeping the directory" {
    const gpa = testing.allocator;
    const got = try replaceExt(gpa, "build/out/hello.obj", "o");
    defer gpa.free(got);
    const expected = try std.fmt.allocPrint(gpa, "build/out{c}hello.o", .{std.fs.path.sep});
    defer gpa.free(expected);
    try testing.expectEqualStrings(expected, got);

    const bare = try replaceExt(gpa, "hello.o", "obj");
    defer gpa.free(bare);
    try testing.expectEqualStrings("hello.obj", bare);
}
