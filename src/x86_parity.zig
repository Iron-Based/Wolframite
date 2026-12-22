//! Seed-side x86-64 emission records for the `.wfir` corpus: one deterministic
//! machine-code record per input (text/data bytes, symbol table, relocations),
//! compared byte-for-byte against the Wolframite emitter.

const std = @import("std");
const Tungsten = @import("Tungsten");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const reader = Tungsten.reader;
const codegen = Tungsten.codegen;

pub fn produce(gpa: Allocator, io: Io, source_path: []const u8) ![]const u8 {
    const source = try std.Io.Dir.cwd().readFileAlloc(io, source_path, gpa, .unlimited);

    var buffer: std.ArrayList(u8) = .empty;
    var allocating: Io.Writer.Allocating = .fromArrayList(gpa, &buffer);
    const writer = &allocating.writer;
    try writer.writeAll("wfr-x86 1\n");

    var diagnostic: reader.Diagnostic = .{};
    var context = reader.parse(gpa, source, &diagnostic) catch |err| {
        try writer.print("status {s} {d} {d}\n", .{ @errorName(err), diagnostic.line, diagnostic.column });
        return allocating.toOwnedSlice();
    };
    defer context.deinit();

    var cg = codegen.CodeGen.init(gpa, &context.module);
    defer cg.deinit();
    if (cg.emitObjectModule()) |_| {} else |err| {
        try writer.print("status {s}\n", .{@errorName(err)});
        return allocating.toOwnedSlice();
    }

    try writer.writeAll("status ok\n");
    try writer.writeAll("text ");
    try writeHex(writer, cg.obj_text.items);
    try writer.writeAll("\ndata ");
    try writeHex(writer, cg.obj_data.items);
    try writer.writeAll("\n");

    try writer.print("symbols {d}\n", .{cg.obj_symbols.items.len});
    for (cg.obj_symbols.items) |sym| {
        try writer.print("{s} {d} {d} {d} {d}\n", .{
            sym.name, sym.section_idx, sym.value, sym.size, @intFromBool(sym.is_func),
        });
    }
    try writer.print("relocs {d}\n", .{cg.obj_relocs.items.len});
    for (cg.obj_relocs.items) |rel| {
        try writer.print("{d} {d} {s} {s} {d}\n", .{
            rel.section_idx, rel.offset, rel.symbol, @tagName(rel.kind), rel.addend,
        });
    }
    return allocating.toOwnedSlice();
}

fn writeHex(writer: *Io.Writer, bytes: []const u8) !void {
    const digits = "0123456789abcdef";
    for (bytes) |b| {
        try writer.writeByte(digits[b >> 4]);
        try writer.writeByte(digits[b & 15]);
    }
}
