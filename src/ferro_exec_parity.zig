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
    try writer.writeAll("wfr-ferro-exec 1\n");

    var lines = std.mem.splitScalar(u8, manifest, '\n');
    while (lines.next()) |raw_line| {
        var line = raw_line;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        if (line.len == 0 or line[0] == '#') continue;
        var tokens = std.mem.tokenizeScalar(u8, line, ' ');
        const verb = tokens.next() orelse continue;
        const id = tokens.next() orelse return error.BadManifest;

        var program_paths: std.ArrayList([]const u8) = .empty;
        defer program_paths.deinit(gpa);
        var wfir_path: ?[]const u8 = null;
        while (tokens.next()) |token| {
            if (std.mem.startsWith(u8, token, "wfir=")) {
                wfir_path = token["wfir=".len..];
            } else {
                try program_paths.append(gpa, token);
            }
        }
        const runtime_wfir = wfir_path orelse return error.BadManifest;
        const gui = std.mem.eql(u8, verb, "execgui");
        if (!gui and !std.mem.eql(u8, verb, "exec")) return error.BadManifest;
        try writer.print("case {s} {s}\n", .{ id, if (gui) "pe-gui" else "pe" });
        try produceCase(gpa, io, writer, id, program_paths.items, runtime_wfir, gui);
    }
    return allocating.toOwnedSlice();
}

fn produceCase(
    gpa: Allocator,
    io: Io,
    writer: *Io.Writer,
    id: []const u8,
    program_paths: []const []const u8,
    wfir_path: []const u8,
    gui: bool,
) !void {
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
    var program = ferro.mergeProgramObjects(gpa, "exec-program", objects.items) catch |err| {
        try writer.print("status {s}\n", .{statusName(err)});
        return;
    };
    defer program.deinit(gpa);

    const runtime_bytes = compileRuntime(gpa, io, wfir_path) catch |err| {
        try writer.print("status {s}\n", .{statusName(err)});
        return;
    };
    defer gpa.free(runtime_bytes);
    const runtime_path = try std.fmt.allocPrint(gpa, "zig-out/ferro_exec_seed_{s}.bin", .{id});
    defer gpa.free(runtime_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = runtime_path, .data = runtime_bytes });
    defer std.Io.Dir.cwd().deleteFile(io, runtime_path) catch {};
    var runtime = ferro.readObject(io, gpa, runtime_path) catch |err| {
        try writer.print("status {s}\n", .{statusName(err)});
        return;
    };
    defer runtime.deinit(gpa);

    const target = targetForPath(program_paths[0]);
    var resolved = ferro.resolveSymbols(&program, &runtime, target, gpa) catch |err| {
        try writer.print("status {s}\n", .{statusName(err)});
        return;
    };
    defer resolved.deinit(gpa);
    var image = ferro.applyRelocations(&program, &runtime, &resolved, gpa, target) catch |err| {
        try writer.print("status {s}\n", .{statusName(err)});
        return;
    };
    defer image.deinit(gpa);

    const main_addr = image.symbols.get("_main") orelse {
        try writer.writeAll("status UndefinedSymbol\n");
        return;
    };
    const bytes = switch (target) {
        .linux_x86_64 => try ferro.writeExecutableElf(&image, main_addr.value, gpa),
        .windows_x86_64 => try ferro.writeExecutablePe(&image, main_addr.value, if (gui) .gui else .console, gpa),
    };
    defer gpa.free(bytes);
    try writer.print("status ok\nbytes {d}\n", .{bytes.len});
    try writeHex(writer, bytes);
    try writer.writeAll("\n");
}

fn compileRuntime(gpa: Allocator, io: Io, wfir_path: []const u8) ![]const u8 {
    const source = try std.Io.Dir.cwd().readFileAlloc(io, wfir_path, gpa, .unlimited);
    var diagnostic: reader.Diagnostic = .{};
    const context = try reader.parse(gpa, source, &diagnostic);
    defer context.deinit();
    var cg = codegen.CodeGen.init(gpa, &context.module);
    defer cg.deinit();
    const input = try cg.emitObjectModule();
    switch (context.module.target) {
        .linux_x86_64 => {
            var w = obj_elf.Writer.init(gpa);
            defer w.deinit();
            return try w.writeObject(input);
        },
        .windows_x86_64 => {
            var w = obj_pe.Writer.init(gpa);
            defer w.deinit();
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
            return try w.writeObject(pe_input);
        },
    }
}

fn targetForPath(path: []const u8) ferro.Target {
    if (std.mem.indexOf(u8, path, "windows_x86_64") != null) return .windows_x86_64;
    return .linux_x86_64;
}

fn statusName(err: anyerror) []const u8 {
    return switch (err) {
        error.ObjectMissing => "ObjectMissing",
        error.ObjectReadFailed => "ObjectReadFailed",
        error.UndefinedSymbol => "UndefinedSymbol",
        error.RelocationFailed => "RelocationFailed",
        error.WriteFailed => "WriteFailed",
        else => @errorName(err),
    };
}

fn writeHex(writer: *Io.Writer, bytes: []const u8) !void {
    const digits = "0123456789abcdef";
    for (bytes) |b| {
        try writer.writeByte(digits[b >> 4]);
        try writer.writeByte(digits[b & 15]);
    }
}
