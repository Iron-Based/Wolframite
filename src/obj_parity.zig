//! Seed-side object-emission records for the `.wfir` corpus: one deterministic
//! record per input holding the relocatable object bytes (ELF64 or PE/COFF,
//! chosen by the module target) produced by the seed object writers, compared
//! byte-for-byte against the Wolframite writers.

const std = @import("std");
const Tungsten = @import("Tungsten");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const reader = Tungsten.reader;
const codegen = Tungsten.codegen;
const obj_elf = Tungsten.obj_elf;
const obj_pe = Tungsten.obj_pe;

pub fn produce(gpa: Allocator, io: Io, source_path: []const u8) ![]const u8 {
    const source = try std.Io.Dir.cwd().readFileAlloc(io, source_path, gpa, .unlimited);

    var buffer: std.ArrayList(u8) = .empty;
    var allocating: Io.Writer.Allocating = .fromArrayList(gpa, &buffer);
    const writer = &allocating.writer;
    try writer.writeAll("wfr-object 1\n");

    var diagnostic: reader.Diagnostic = .{};
    var context = reader.parse(gpa, source, &diagnostic) catch |err| {
        try writer.print("status {s}\n", .{@errorName(err)});
        return allocating.toOwnedSlice();
    };
    defer context.deinit();

    var cg = codegen.CodeGen.init(gpa, &context.module);
    defer cg.deinit();
    const input = cg.emitObjectModule() catch |err| {
        try writer.print("status {s}\n", .{@errorName(err)});
        return allocating.toOwnedSlice();
    };

    switch (context.module.target) {
        .linux_x86_64 => {
            try writer.writeAll("format elf\n");
            var w = obj_elf.Writer.init(gpa);
            defer w.deinit();
            const bytes = w.writeObject(input) catch |err| {
                try writer.print("status {s}\n", .{@errorName(err)});
                return allocating.toOwnedSlice();
            };
            defer gpa.free(bytes);
            try writer.writeAll("status ok\nbytes ");
            try writeHex(writer, bytes);
            try writer.writeAll("\n");
        },
        .windows_x86_64 => {
            try writer.writeAll("format pe\n");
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
            const bytes = w.writeObject(pe_input) catch |err| {
                try writer.print("status {s}\n", .{@errorName(err)});
                return allocating.toOwnedSlice();
            };
            defer gpa.free(bytes);
            try writer.writeAll("status ok\nbytes ");
            try writeHex(writer, bytes);
            try writer.writeAll("\n");
        },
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
