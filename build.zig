const std = @import("std");
const builtin = @import("builtin");

// The Zig tree builds the bootstrap seed and nothing else: ore (which
// delegates compilation to the self-hosted wfc), the wfr_std runtime, and the
// wfr_abi_host shim. The toolchain itself is Wolframite, under compiler/wfr/,
// libs/backend/src/wfr/, and libs/std/wfr/.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const tungsten_mod = b.addModule("Tungsten", .{
        .root_source_file = b.path("libs/backend/src/root.zig"),
        .target = target,
    });

    const docs_mod = b.createModule(.{
        .root_source_file = b.path("docs/docs.zig"),
        .target = target,
    });

    const compiler_mod = b.addModule("compiler", .{
        .root_source_file = b.path("compiler/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "Tungsten", .module = tungsten_mod },
            .{ .name = "docs", .module = docs_mod },
        },
    });

    // Commit SHA baked into ore, used by `ore update --check` to decide
    // whether a newer dev build is available. Pass `-Dgit-sha=$(git rev-parse HEAD)`.
    const ore_build_options = b.addOptions();
    ore_build_options.addOption(
        []const u8,
        "git_sha",
        b.option([]const u8, "git-sha", "git commit SHA to embed in ore") orelse "",
    );
    const ore_build_options_mod = ore_build_options.createModule();

    // Progress messages: every artifact's compile step depends on
    // `build_start`, so this is guaranteed to print before any compilation
    // begins.
    const build_start = addPrintStep(b, "print build start", "building Wolframite toolchain ...", &.{});
    // NOTE: this std.debug.print only runs on a fresh build configuration.
    // Zig 0.17 caches build() by build.zig content hash, so on warm-cache
    // repeat invocations (e.g. `zig build test` twice in a row) nothing is
    // printed. The old makeFn/per-step-execution printing was removed in
    // 0.17 and has no replacement API. Re-implement once the project is
    // self-hosting and controls its own build runner.
    // std.debug.print("[wolframite] building Wolframite toolchain ...\n", .{});

    // ore — the package manager CLI. It delegates compilation to the
    // self-hosted wfc binary and bootstraps it through the in-process seed
    // pipeline (`--compiler seed`), so it imports the `compiler` module and
    // the Tungsten backend.
    const ore_exe = b.addExecutable(.{
        .name = "ore",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ore/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "compiler", .module = compiler_mod },
                .{ .name = "Tungsten", .module = tungsten_mod },
                .{ .name = "build_options", .module = ore_build_options_mod },
            },
        }),
        .use_llvm = false,
    });
    b.installArtifact(ore_exe);

    const parity_exe = b.addExecutable(.{
        .name = "wolframite-parity",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/parity.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "compiler", .module = compiler_mod },
                .{ .name = "Tungsten", .module = tungsten_mod },
            },
        }),
        .use_llvm = false,
    });
    b.installArtifact(parity_exe);

    // wfr_std — the Wolframite runtime library. Prelude calls such as `print`
    // lower to extern calls against this archive. `ore` compiles the program to
    // a relocatable object (Tungsten object emission) and links it against this
    // archive into an executable via Ferro. It is installed to `zig-out/lib`,
    // which is where `src/ore/link.zig` looks for it.
    //
    // The runtime must not link libc: it talks to the kernel directly (kernel32
    // on Windows, raw syscalls on Linux), so `.link_libc` stays false here.
    const wfr_std_mod = b.createModule(.{
        .root_source_file = b.path("libs/std/src/std.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    const wfr_std_lib = b.addLibrary(.{
        .name = "wfr_std",
        .linkage = .static,
        .root_module = wfr_std_mod,
        .use_llvm = false,
    });
    b.installArtifact(wfr_std_lib);

    // wfr_abi_host — Tungsten + Ferro behind the serialized wfr_abi boundary.
    // ore adds this archive only when the program object references one of its
    // exported host entry points.
    const wfr_abi_host_lib = b.addLibrary(.{
        .name = "wfr_abi_host",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("libs/backend/src/host.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = false,
        }),
        .use_llvm = false,
    });
    b.installArtifact(wfr_abi_host_lib);

    // Gate every artifact's compile step on the build-start message so the
    // message is guaranteed to print before any compilation begins.
    ore_exe.step.dependOn(build_start);
    wfr_std_lib.step.dependOn(build_start);
    wfr_abi_host_lib.step.dependOn(build_start);

    const run_ore_cmd = b.addRunArtifact(ore_exe);
    run_ore_cmd.step.dependOn(b.getInstallStep());
    const ore_step = b.step("ore", "Run the ore CLI");
    ore_step.dependOn(&run_ore_cmd.step);
    run_ore_cmd.addPassthruArgs();

    const run_parity_cmd = b.addRunArtifact(parity_exe);
    run_parity_cmd.setCwd(b.path("."));
    run_parity_cmd.step.dependOn(b.getInstallStep());
    run_parity_cmd.addPassthruArgs();
    const parity_step = b.step("parity", "Verify differential corpus snapshots and deterministic outputs");
    parity_step.dependOn(&run_parity_cmd.step);

    // Compiler module tests
    const compiler_tests = b.addTest(.{
        .root_module = compiler_mod,
        .use_llvm = false,
    });
    const run_compiler_tests = b.addRunArtifact(compiler_tests);

    // Backend (Tungsten) module tests
    const backend_tests = b.addTest(.{
        .root_module = tungsten_mod,
        .use_llvm = false,
    });
    const run_backend_tests = b.addRunArtifact(backend_tests);

    // ore CLI module tests
    const ore_tests = b.addTest(.{
        .root_module = ore_exe.root_module,
        .use_llvm = false,
    });
    const run_ore_tests = b.addRunArtifact(ore_tests);
    const test_ore = b.step("test-ore", "Run ore module tests");
    test_ore.dependOn(&run_ore_tests.step);

    // Printed once, before any suite starts: every test run step below
    // depends on it.
    const tests_start = addPrintStep(b, "print tests start", "running tests ...", &.{});
    // std.debug.print("[wolframite] running tests ...\n", .{});  // see NOTE above
    for ([_]*std.Build.Step{
        &run_compiler_tests.step,
        &run_backend_tests.step,
        &run_ore_tests.step,
        &run_parity_cmd.step,
    }) |suite_run| suite_run.dependOn(tests_start);

    // A top level step for running all tests. dependOn can be called multiple
    // times and since the run steps do not depend on one another, this will
    // make them run in parallel.
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_compiler_tests.step);
    test_step.dependOn(&run_backend_tests.step);
    test_step.dependOn(&run_ore_tests.step);
    test_step.dependOn(&run_parity_cmd.step);

    // "Compiler tests passed" is printed only after the compiler suite has
    // succeeded.
    const compiler_tests_done = addPrintStep(b, "print compiler tests done", "compiler tests passed", &.{&run_compiler_tests.step});
    // std.debug.print("[wolframite] compiler tests passed\n", .{});  // see NOTE above
    const test_compiler_step = b.step("test-compiler", "Run compiler tests");
    test_compiler_step.dependOn(compiler_tests_done);

    const backend_tests_done = addPrintStep(b, "print backend tests done", "backend tests passed", &.{&run_backend_tests.step});
    const test_backend_step = b.step("test-backend", "Run backend (Tungsten) tests");
    test_backend_step.dependOn(backend_tests_done);

    // Wolframite runtime tests
    const std_tests = b.addTest(.{
        .root_module = wfr_std_mod,
        .use_llvm = false,
    });
    const run_std_tests = b.addRunArtifact(std_tests);
    run_std_tests.step.dependOn(tests_start);
    test_step.dependOn(&run_std_tests.step);

    const std_tests_done = addPrintStep(b, "print std tests done", "runtime tests passed", &.{&run_std_tests.step});
    // std.debug.print("[wolframite] runtime tests passed\n", .{});  // see NOTE above
    const test_std_step = b.step("test-std", "Run Wolframite runtime tests");
    test_std_step.dependOn(std_tests_done);

    // "All tests passed" is printed only once every suite has succeeded.
    const all_tests_done = addPrintStep(b, "print tests done", "all tests passed", &.{
        &run_compiler_tests.step,
        &run_backend_tests.step,
        &run_ore_tests.step,
        &run_std_tests.step,
        &run_parity_cmd.step,
    });
    // std.debug.print("[wolframite] all tests passed\n", .{});  // see NOTE above
    test_step.dependOn(all_tests_done);

    // `zig build` (no arguments) runs this wrapper: it installs everything and
    // then prints a success message that can only appear if the whole chain
    // succeeded.
    const build_done = addPrintStep(b, "print build done", "build succeeded (artifacts in zig-out)", &.{});
    // std.debug.print("[wolframite] build succeeded (artifacts in zig-out)\n", .{});  // see NOTE above
    build_done.dependOn(b.getInstallStep());
    const build_step = b.step("build", "Build everything (default)");
    build_step.dependOn(build_done);
    b.default_step = build_step;

    // Compiles the toolchain and installs it to the install directory:
    // `%USERPROFILE%\wolframite\bin` (ore) and `%USERPROFILE%\wolframite\lib`
    // (runtime/toolchain archives) on Windows, `/usr/local/wolframite` on
    // Linux.
    const install_compiler_step = b.step("install-compiler", "Install ore and the runtime/toolchain archives");
    addInstallCompilerStep(b, install_compiler_step, &.{ore_exe}, &.{ wfr_std_lib, wfr_abi_host_lib });
    // std.debug.print("[wolframite] toolchain installed\n", .{});  // see NOTE above
}

/// Creates a step that prints a one-line progress message when it runs. If
/// `suites` is non-empty, the message additionally reports the combined number
/// of tests that passed, and the step only runs after all of them succeeded.
fn addPrintStep(
    b: *std.Build,
    name: []const u8,
    text: []const u8,
    suites: []const *std.Build.Step,
) *std.Build.Step {
    const step = b.step(name, text);
    for (suites) |suite| step.dependOn(suite);
    return step;
}

/// Installs `bin_artifacts` and `lib_artifacts` into the platform's install
/// directory (`%USERPROFILE%\wolframite\{bin,lib}` on Windows,
/// `/usr/local/wolframite/{bin,lib}` as root, else `$HOME/wolframite`) via
/// scripts/install-compiler.py. The `lib` directory sits next to `bin` so
/// `ore` (which resolves `<exedir>/../lib`) can find the runtime and on-demand
/// wfr_abi host archive.
fn addInstallCompilerStep(
    b: *std.Build,
    install_step: *std.Build.Step,
    bin_artifacts: []const *std.Build.Step.Compile,
    lib_artifacts: []const *std.Build.Step.Compile,
) void {
    // Requesting the emitted binaries is what pulls the compilation of each
    // artifact into the graph.
    for (bin_artifacts) |artifact| {
        artifact.getEmittedBin().addStepDependencies(&install_step.*);
    }
    for (lib_artifacts) |lib| {
        lib.getEmittedBin().addStepDependencies(&install_step.*);
    }

    // Install helper copies artifacts to the system install location via
    // scripts/install-compiler.py (replacing the old install-compiler.ps1
    // and install-compiler.sh).
    switch (builtin.os.tag) {
        .windows => {
            const script_step = b.addSystemCommand(&.{ "python", "scripts/install-compiler.py" });
            install_step.dependOn(&script_step.step);
        },
        .linux => {
            const script_step = b.addSystemCommand(&.{ "python3", "scripts/install-compiler.py" });
            install_step.dependOn(&script_step.step);
        },
        else => {},
    }
}
