//! Seed-side simulator records for the `.wfir` corpus: one deterministic
//! outcome record per input (status, exit code, executed instructions, memory
//! words), compared byte-for-byte against the Wolframite simulator.

const std = @import("std");
const Tungsten = @import("Tungsten");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const reader = Tungsten.reader;
const sim = Tungsten.sim;

const instruction_limit: u64 = 10_000;

pub fn produce(gpa: Allocator, io: Io, source_path: []const u8) ![]const u8 {
    const source = try std.Io.Dir.cwd().readFileAlloc(io, source_path, gpa, .unlimited);

    var buffer: std.ArrayList(u8) = .empty;
    var allocating: Io.Writer.Allocating = .fromArrayList(gpa, &buffer);
    const writer = &allocating.writer;
    try writer.writeAll("wfr-sim 1\n");

    var diagnostic: reader.Diagnostic = .{};
    var context = try reader.parse(gpa, source, &diagnostic);
    defer context.deinit();

    var main_index: ?usize = null;
    for (context.module.functions.items, 0..) |function, index| {
        if (std.mem.eql(u8, context.module.strings.get(function.name), "main")) main_index = index;
    }
    const entry = main_index orelse {
        try writer.writeAll("status no-main\n");
        return allocating.toOwnedSlice();
    };

    var simulator = try sim.Simulator.init(gpa, &context.module, entry);
    defer simulator.deinit();
    simulator.instruction_limit = instruction_limit;
    if (simulator.run()) |_| {
        try writer.writeAll("status ok\n");
        try writer.print("exit {d}\n", .{simulator.retval});
    } else |err| {
        try writer.print("status {s}\n", .{@errorName(err)});
    }
    try writer.print("instructions {d}\n", .{simulator.instructions_executed});
    try writer.print("memory {d}\n", .{simulator.memory.items.len});
    return allocating.toOwnedSlice();
}
