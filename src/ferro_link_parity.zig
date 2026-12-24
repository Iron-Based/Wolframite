//! Seed-side Ferro link records: one canonical merged-image record per
//! manifest case, compared byte-for-byte against the Wolframite linker port.
//!
//! Manifest lines:
//!   link <id> <program-object>... wfir=<runtime-source>
//!   linkarch <id> <program-object>... wfir=<runtime-source> archive=<object>...
//!   linkobj <id> <runtime-object> <program-object>...
//!
//! `link` compiles the runtime source through the seed pipeline and links the
//! program objects against it; `linkarch` wraps the compiled runtime and each
//! named object in synthesized single-member GNU ar containers and merges
//! them canonically; `linkobj` uses the named object as the runtime directly.
//! The link target comes from the runtime side (the compiled module's target,
//! or the runtime object's format).

const std = @import("std");
const Tungsten = @import("Tungsten");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const ferro = Tungsten.ferro;
const reader = Tungsten.reader;
const codegen = Tungsten.codegen;
const obj_elf = Tungsten.obj_elf;
const obj_pe = Tungsten.obj_pe;

pub fn produce(gpa: Allocator, io: Io, manifest_path: []const u8) ![]const u8 {
    const manifest = try std.Io.Dir.cwd().readFileAlloc(io, manifest_path, gpa, .unlimited);

    var buffer: std.ArrayList(u8) = .empty;
    var allocating: Io.Writer.Allocating = .fromArrayList(gpa, &buffer);
    const writer = &allocating.writer;
    try writer.writeAll("wfr-ferro-link 1\n");

    var lines = std.mem.splitScalar(u8, manifest, '\n');
    while (lines.next()) |raw_line| {
        var line = raw_line;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        if (line.len == 0 or line[0] == '#') continue;
        var tokens = std.mem.tokenizeScalar(u8, line, ' ');
        const verb = tokens.next() orelse continue;
        const id = tokens.next() orelse return error.BadManifest;
        if (std.mem.eql(u8, verb, "link") or std.mem.eql(u8, verb, "linkarch")) {
            try produceCompileCase(gpa, io, writer, id, &tokens, std.mem.eql(u8, verb, "linkarch"));
        } else if (std.mem.eql(u8, verb, "linkobj")) {
            try produceObjectCase(gpa, io, writer, id, &tokens);
        } else {
            return error.BadManifest;
        }
    }
    return allocating.toOwnedSlice();
}

fn produceCompileCase(
    gpa: Allocator,
    io: Io,
    writer: *Io.Writer,
    id: []const u8,
    tokens: *std.mem.TokenIterator(u8, .scalar),
    archive_mode: bool,
) !void {
    var program_paths: std.ArrayList([]const u8) = .empty;
    defer program_paths.deinit(gpa);
    var runtime_wfir: ?[]const u8 = null;
    var archive_members: std.ArrayList([]const u8) = .empty;
    defer archive_members.deinit(gpa);
    while (tokens.next()) |token| {
        if (std.mem.startsWith(u8, token, "wfir=")) {
            runtime_wfir = token["wfir=".len..];
        } else if (std.mem.startsWith(u8, token, "archive=")) {
            try archive_members.append(gpa, token["archive=".len..]);
        } else {
            try program_paths.append(gpa, token);
        }
    }
    const wfir_path = runtime_wfir orelse return error.BadManifest;

    try writer.print("case {s} link\n", .{id});

    // Compile the runtime source with the seed pipeline; its module target
    // also selects the link target.
    const source = std.Io.Dir.cwd().readFileAlloc(io, wfir_path, gpa, .unlimited) catch {
        try writer.writeAll("status ObjectReadFailed\n");
        return;
    };
    var diagnostic: reader.Diagnostic = .{};
    const context = reader.parse(gpa, source, &diagnostic) catch {
        try writer.writeAll("status ObjectReadFailed\n");
        return;
    };
    defer context.deinit();
    var cg = codegen.CodeGen.init(gpa, &context.module);
    defer cg.deinit();
    const input = cg.emitObjectModule() catch {
        try writer.writeAll("status ObjectReadFailed\n");
        return;
    };
    const runtime_bytes = switch (context.module.target) {
        .linux_x86_64 => blk: {
            var w = obj_elf.Writer.init(gpa);
            defer w.deinit();
            break :blk w.writeObject(input) catch {
                try writer.writeAll("status ObjectReadFailed\n");
                return;
            };
        },
        .windows_x86_64 => blk: {
            var w = obj_pe.Writer.init(gpa);
            defer w.deinit();
            // obj_pe.ObjectInput is layout-identical to obj_elf.ObjectInput
            // (see api.emitObject); reconstruct it so codegen feeds both.
            const pe_syms_ptr: [*]const obj_pe.Symbol = @ptrCast(input.symbols.ptr);
            const pe_syms = pe_syms_ptr[0..input.symbols.len];
            const pe_relocs_ptr: [*]const obj_pe.Reloc = @ptrCast(input.relocs.ptr);
            const pe_relocs = pe_relocs_ptr[0..input.relocs.len];
            const pe_input = obj_pe.ObjectInput{
                .text = input.text,
                .data = input.data,
                .bss_size = input.bss_size,
                .symbols = pe_syms,
                .relocs = pe_relocs,
            };
            break :blk w.writeObject(pe_input) catch {
                try writer.writeAll("status ObjectReadFailed\n");
                return;
            };
        },
    };
    defer gpa.free(runtime_bytes);
    const target = context.module.target;

    const runtime_path = try std.fmt.allocPrint(gpa, "zig-out/ferro_parity_link_{s}.bin", .{id});
    defer gpa.free(runtime_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = runtime_path, .data = runtime_bytes });

    if (archive_mode) {
        var runtime_inputs: std.ArrayList([]const u8) = .empty;
        defer runtime_inputs.deinit(gpa);
        var archive_paths_to_free: std.ArrayList([]const u8) = .empty;
        defer archive_paths_to_free.deinit(gpa);
        const runtime_archive = try buildArchive(gpa, io, id, "rt", &.{runtime_path});
        try archive_paths_to_free.append(gpa, runtime_archive);
        try runtime_inputs.append(gpa, runtime_archive);
        for (archive_members.items, 0..) |member, index| {
            const member_archive = try buildArchive(gpa, io, id, member_index_name(index), &.{member});
            try archive_paths_to_free.append(gpa, member_archive);
            try runtime_inputs.append(gpa, member_archive);
        }
        try produceLink(gpa, io, writer, target, program_paths.items, runtime_inputs.items, "", true);
        for (archive_paths_to_free.items) |path| std.Io.Dir.cwd().deleteFile(io, path) catch {};
        for (archive_paths_to_free.items) |path| gpa.free(path);
    } else {
        try produceLink(gpa, io, writer, target, program_paths.items, &.{}, runtime_path, false);
    }
}

fn member_index_name(index: usize) []const u8 {
    return switch (index) {
        0 => "m0",
        1 => "m1",
        2 => "m2",
        3 => "m3",
        else => "mn",
    };
}

fn produceObjectCase(
    gpa: Allocator,
    io: Io,
    writer: *Io.Writer,
    id: []const u8,
    tokens: *std.mem.TokenIterator(u8, .scalar),
) !void {
    const runtime_path = tokens.next() orelse return error.BadManifest;
    var program_paths: std.ArrayList([]const u8) = .empty;
    defer program_paths.deinit(gpa);
    while (tokens.next()) |token| {
        try program_paths.append(gpa, token);
    }
    try writer.print("case {s} link\n", .{id});

    // The runtime object's format selects the target.
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, runtime_path, gpa, .unlimited) catch {
        try writer.writeAll("status ObjectMissing\n");
        return;
    };
    defer gpa.free(bytes);
    const is_elf = bytes.len >= 4 and bytes[0] == 127 and bytes[1] == 'E' and bytes[2] == 'L' and bytes[3] == 'F';
    const target: ferro.Target = if (is_elf) .linux_x86_64 else .windows_x86_64;
    try produceLink(gpa, io, writer, target, program_paths.items, &.{}, runtime_path, false);
}

fn produceLink(
    gpa: Allocator,
    io: Io,
    writer: *Io.Writer,
    target: ferro.Target,
    program_paths: []const []const u8,
    archive_paths: []const []const u8,
    single_runtime: []const u8,
    archive_mode: bool,
) !void {
    if (program_paths.len == 0) {
        try writer.writeAll("status ObjectReadFailed\n");
        return;
    }

    var objects: std.ArrayList(ferro.Object) = .empty;
    defer {
        for (objects.items) |*object| object.deinit(gpa);
        objects.deinit(gpa);
    }
    for (program_paths) |path| {
        const object = ferro.readObject(io, gpa, path) catch |err| {
            try writer.print("status {s}\n", .{statusName(err)});
            return;
        };
        try objects.append(gpa, object);
    }

    var program = ferro.mergeProgramObjects(gpa, "link-program", objects.items) catch |err| {
        try writer.print("status {s}\n", .{statusName(err)});
        return;
    };
    defer program.deinit(gpa);

    var runtime = blk: {
        if (archive_mode) {
            var archives: std.ArrayList(ferro.Object) = .empty;
            defer {
                for (archives.items) |*archive| archive.deinit(gpa);
                archives.deinit(gpa);
            }
            for (archive_paths) |path| {
                const archive = ferro.readArchiveObject(io, gpa, path) catch |err| {
                    try writer.print("status {s}\n", .{statusName(err)});
                    return;
                };
                try archives.append(gpa, archive);
            }
            break :blk ferro.mergeCanonicalArchives(gpa, "link-runtime", archives.items) catch |err| {
                try writer.print("status {s}\n", .{statusName(err)});
                return;
            };
        }
        break :blk ferro.readObject(io, gpa, single_runtime) catch |err| {
            try writer.print("status {s}\n", .{statusName(err)});
            return;
        };
    };
    defer runtime.deinit(gpa);

    try dumpObject(writer, "program", &program);
    try dumpObject(writer, "runtime", &runtime);

    var resolved = ferro.resolveSymbols(&program, &runtime, target, gpa) catch |err| {
        if (err == error.UndefinedSymbol) {
            try writer.writeAll("status UndefinedSymbol\n");
            try dumpUndefined(writer, &program, &runtime, target);
        } else {
            try writer.print("status {s}\n", .{statusName(err)});
        }
        return;
    };
    defer resolved.deinit(gpa);

    var image = ferro.applyRelocations(&program, &runtime, &resolved, gpa, target) catch |err| {
        try writer.print("status {s}\n", .{statusName(err)});
        return;
    };
    defer image.deinit(gpa);

    try dumpImage(gpa, writer, &image);
}

fn statusName(err: anyerror) []const u8 {
    return switch (err) {
        error.ObjectMissing => "ObjectMissing",
        error.ObjectReadFailed => "ObjectReadFailed",
        error.UndefinedSymbol => "UndefinedSymbol",
        error.RelocationFailed => "RelocationFailed",
        else => @errorName(err),
    };
}

/// Re-derive the resolver's undefined list: every program symbol that stays
/// undefined after the program and runtime definitions and OS imports, in
/// program symbol order.
fn dumpUndefined(
    writer: *Io.Writer,
    program: *const ferro.Object,
    runtime: *const ferro.Object,
    target: ferro.Target,
) !void {
    var count: usize = 0;
    for (program.symbols.items) |sym| {
        if (isUnresolved(program, runtime, sym, target)) count += 1;
    }
    try writer.print("undefined {d}\n", .{count});
    for (program.symbols.items) |sym| {
        if (isUnresolved(program, runtime, sym, target)) {
            try writer.print("undefined {s}\n", .{sym.name});
        }
    }
}

fn isUnresolved(
    program: *const ferro.Object,
    runtime: *const ferro.Object,
    sym: ferro.Symbol,
    target: ferro.Target,
) bool {
    if (sym.section != null) return false;
    if (sym.name.len == 0) return false;
    if (target == .windows_x86_64 and std.mem.eql(u8, sym.name, "_tls_index")) return false;
    if (programDefines(program, sym.name)) return false;
    if (runtimeDefines(runtime, sym.name)) return false;
    if (ferro.isOsImport(sym.name, target)) return false;
    return true;
}

fn programDefines(program: *const ferro.Object, name: []const u8) bool {
    for (program.symbols.items) |sym| {
        if (sym.section != null and std.mem.eql(u8, sym.name, name)) return true;
    }
    return false;
}

fn runtimeDefines(runtime: *const ferro.Object, name: []const u8) bool {
    for (runtime.symbols.items) |sym| {
        if (sym.section != null and std.mem.eql(u8, sym.name, name)) return true;
    }
    return false;
}

fn dumpObject(writer: *Io.Writer, label: []const u8, object: *const ferro.Object) !void {
    try writer.print("{s} wfr-ferro-object 1\n", .{label});
    try writer.print("format {s}\n", .{@tagName(object.format)});
    try writer.print("sections {d}\n", .{object.sections.items.len});
    for (object.sections.items, 0..) |section, index| {
        try writer.print(
            "section {d} {s} off={d} size={d} flags={d} type={d} align={d} content={d}\n",
            .{ index, section.name, section.offset, section.size, section.flags, section.type_, section.alignment, section.content.len },
        );
    }
    try writer.print("symbols {d}\n", .{object.symbols.items.len});
    for (object.symbols.items, 0..) |symbol, index| {
        const section_name = if (symbol.section) |name| name else "-";
        try writer.print(
            "symbol {d} {s} sec={s} value={d} size={d} binding={s}\n",
            .{ index, symbol.name, section_name, symbol.value, symbol.size, @tagName(symbol.binding) },
        );
    }
    try writer.print("relocations {d}\n", .{object.relocations.items.len});
    for (object.relocations.items, 0..) |relocation, index| {
        try writer.print(
            "reloc {d} sec={d} off={d} sym={s} kind={s} addend={d}\n",
            .{ index, relocation.section_idx, relocation.offset, relocation.symbol, @tagName(relocation.kind), relocation.addend },
        );
    }
}

fn dumpImage(gpa: Allocator, writer: *Io.Writer, image: *const ferro.MergedImage) !void {
    try writer.writeAll("status ok\n");
    try writer.print("text {d}\n", .{image.text.len});
    try writer.print("data {d}\n", .{image.data.len});
    try writer.print("bss {d}\n", .{image.bss_size});
    try writer.print("tls {d} {d} {d}\n", .{ image.tls.len, image.tls_zero_fill_size, image.tls_alignment });
    try writer.print("sites {d} {d}\n", .{ image.abs32_sites.items.len, image.addr64_sites.items.len });
    try writer.print("thunks {d}\n", .{image.import_thunks.items.len});
    for (image.import_thunks.items) |thunk| {
        try writer.print("thunk {s} {d} {d} {d}\n", .{ thunk.name, thunk.rva, thunk.iat_slot_addr, thunk.name_entry_addr });
    }
    try writer.print("desc {d} {d}\n", .{ image.import_desc_addr, image.import_desc_size });

    // The symbol map is a hash map on the seed side: sort by name so the
    // record is implementation-independent.
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    var it = image.symbols.iterator();
    while (it.next()) |node| try names.append(gpa, node.key_ptr.*);
    std.mem.sort([]const u8, names.items, {}, lessThanBytes);
    try writer.print("symbols {d}\n", .{names.items.len});
    for (names.items) |name| {
        const addr = image.symbols.get(name).?;
        try writer.print("symbol {s} {s} {d}\n", .{ name, addr.section, addr.value });
    }
}

fn lessThanBytes(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Synthesize a single-member GNU ar container around `paths` (the link
/// parity only needs one member per archive).
fn buildArchive(gpa: Allocator, io: Io, id: []const u8, suffix: []const u8, paths: []const []const u8) ![]const u8 {
    var archive: std.ArrayList(u8) = .empty;
    defer archive.deinit(gpa);
    try archive.appendSlice(gpa, "!<arch>\n");
    for (paths, 0..) |path, index| {
        const member = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
        defer gpa.free(member);
        var hdr: [60]u8 = @splat(' ');
        const name = try std.fmt.bufPrint(hdr[0..16], "m{d}.o/", .{index});
        @memset(hdr[name.len..16], ' ');
        var size_buf: [10]u8 = @splat(' ');
        const size_str = try std.fmt.bufPrint(&size_buf, "{d}", .{member.len});
        @memcpy(hdr[48 .. 48 + size_str.len], size_str);
        hdr[58] = '`';
        hdr[59] = '\n';
        try archive.appendSlice(gpa, &hdr);
        try archive.appendSlice(gpa, member);
        if (member.len % 2 == 1) try archive.append(gpa, '\n');
    }
    const out_path = try std.fmt.allocPrint(gpa, "zig-out/ferro_parity_link_{s}_{s}.a", .{ id, suffix });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = archive.items });
    return out_path;
}
