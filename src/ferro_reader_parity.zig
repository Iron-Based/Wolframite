//! Seed-side Ferro object records: one canonical dump per manifest case,
//! compared byte-for-byte against the Wolframite Ferro reader.
//!
//! Manifest lines:
//!   object <id> <path>
//!   archive <id> <member-path> [<member-path> ...]
//!
//! Archive cases synthesize a GNU `ar` container from the member files (an
//! object member merges; a non-object member is skipped), so archive-selection
//! semantics are exercised without checked-in binary archives.

const std = @import("std");
const Tungsten = @import("Tungsten");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const ferro = Tungsten.ferro;

pub fn produce(gpa: Allocator, io: Io, manifest_path: []const u8) ![]const u8 {
    const manifest = try std.Io.Dir.cwd().readFileAlloc(io, manifest_path, gpa, .unlimited);

    var buffer: std.ArrayList(u8) = .empty;
    var allocating: Io.Writer.Allocating = .fromArrayList(gpa, &buffer);
    const writer = &allocating.writer;
    try writer.writeAll("wfr-ferro 1\n");

    var lines = std.mem.splitScalar(u8, manifest, '\n');
    while (lines.next()) |raw_line| {
        var line = raw_line;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        if (line.len == 0 or line[0] == '#') continue;
        var tokens = std.mem.tokenizeScalar(u8, line, ' ');
        const verb = tokens.next() orelse continue;
        const id = tokens.next() orelse return error.BadManifest;
        if (std.mem.eql(u8, verb, "object")) {
            const path = tokens.next() orelse return error.BadManifest;
            try writer.print("case {s} object\n", .{id});
            var object = ferro.readObject(io, gpa, path) catch |err| {
                try writer.print("wfr-ferro-object 1\nstatus {s}\n", .{statusName(err)});
                continue;
            };
            defer object.deinit(gpa);
            try dumpObject(writer, &object);
        } else if (std.mem.eql(u8, verb, "archive")) {
            try writer.print("case {s} archive\n", .{id});
            const archive_path = try buildArchive(gpa, io, &tokens, id);
            var object = ferro.readArchiveObject(io, gpa, archive_path) catch |err| {
                std.Io.Dir.cwd().deleteFile(io, archive_path) catch {};
                try writer.print("wfr-ferro-object 1\nstatus {s}\n", .{statusName(err)});
                continue;
            };
            std.Io.Dir.cwd().deleteFile(io, archive_path) catch {};
            defer object.deinit(gpa);
            try dumpObject(writer, &object);
        } else {
            return error.BadManifest;
        }
    }
    return allocating.toOwnedSlice();
}

fn statusName(err: anyerror) []const u8 {
    return switch (err) {
        error.ObjectMissing => "ObjectMissing",
        error.ObjectReadFailed => "ObjectReadFailed",
        else => @errorName(err),
    };
}

fn buildArchive(
    gpa: Allocator,
    io: Io,
    tokens: *std.mem.TokenIterator(u8, .scalar),
    id: []const u8,
) ![]const u8 {
    var archive: std.ArrayList(u8) = .empty;
    defer archive.deinit(gpa);
    try archive.appendSlice(gpa, "!<arch>\n");

    var index: usize = 0;
    while (tokens.next()) |member_path| {
        const member = try std.Io.Dir.cwd().readFileAlloc(io, member_path, gpa, .unlimited);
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
        index += 1;
    }

    try std.Io.Dir.cwd().createDirPath(io, "zig-out");
    const path = try std.fmt.allocPrint(gpa, "zig-out/ferro_parity_seed_{s}.a", .{id});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = archive.items });
    return path;
}

fn dumpObject(writer: anytype, object: *const ferro.Object) !void {
    try writer.writeAll("wfr-ferro-object 1\n");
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
