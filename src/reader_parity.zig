//! Seed-side reader records for the `.wfir` corpus: one accept/reject record
//! per input, compared byte-for-byte against the Wolframite reader.

const std = @import("std");
const Tungsten = @import("Tungsten");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const reader = Tungsten.reader;

pub fn produce(gpa: Allocator, io: Io, source_path: []const u8) ![]const u8 {
    const source = try std.Io.Dir.cwd().readFileAlloc(io, source_path, gpa, .unlimited);

    var buffer: std.ArrayList(u8) = .empty;
    var allocating: Io.Writer.Allocating = .fromArrayList(gpa, &buffer);
    const writer = &allocating.writer;
    try writer.writeAll("wfr-reader 1\n");

    var diagnostic: reader.Diagnostic = .{};
    if (reader.parse(gpa, source, &diagnostic)) |context| {
        context.deinit();
        try writer.writeAll("accept\n");
    } else |err| {
        switch (err) {
            error.MalformedInput => try writer.print("reject syntax {d} {d}\n", .{ diagnostic.line, diagnostic.column }),
            error.VerificationFailed => try writer.print("reject verification {d} {d}\n", .{ diagnostic.line, diagnostic.column }),
            else => return err,
        }
    }
    return allocating.toOwnedSlice();
}
