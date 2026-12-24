const std = @import("std");
const zerde = @import("zerde");

const max_input_bytes = 128 * 1024 * 1024;

const WireFormat = enum {
    json,
    toml,
    yaml,
    zon,
    cbor,
    bson,
    msgpack,

    fn parse(raw: []const u8) ?WireFormat {
        if (std.mem.eql(u8, raw, "json")) return .json;
        if (std.mem.eql(u8, raw, "toml")) return .toml;
        if (std.mem.eql(u8, raw, "yaml") or std.mem.eql(u8, raw, "yml")) return .yaml;
        if (std.mem.eql(u8, raw, "zon")) return .zon;
        if (std.mem.eql(u8, raw, "cbor")) return .cbor;
        if (std.mem.eql(u8, raw, "bson")) return .bson;
        if (std.mem.eql(u8, raw, "msgpack") or std.mem.eql(u8, raw, "mpk")) return .msgpack;
        return null;
    }
};

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        // Nothing is left to do when stderr fails too.
        var stderr_writer = std.Io.File.stderr().writer(init.io, &.{});
        stderr_writer.interface.print("error: {t}\n", .{err}) catch {};
        std.process.exit(1);
    };
}

fn run(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(io, &stderr_buffer);
    const stderr = &stderr_writer.interface;

    var from: ?WireFormat = null;
    var to: ?WireFormat = null;
    var input_path: ?[]const u8 = null;
    var canonical = false;
    var max_output: usize = std.math.maxInt(usize);

    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try usage(stdout);
            try stdout.flush();
            return;
        }

        if (std.mem.eql(u8, arg, "--canonical")) {
            canonical = true;
            continue;
        }

        const option = std.meta.stringToEnum(enum { @"--from", @"--to", @"--max-output" }, arg) orelse {
            if (std.mem.startsWith(u8, arg, "-")) return refuseArguments(stderr, "unknown flag: {s}\n\n", .{arg});
            if (input_path != null) return refuseArguments(stderr, "expected at most one input file path\n\n", .{});
            input_path = arg;
            continue;
        };
        index += 1;
        if (index >= args.len) return refuseArguments(stderr, "", .{});
        const text = args[index];
        switch (option) {
            .@"--from" => from = WireFormat.parse(text) orelse return refuseArguments(stderr, "unknown input format: {s}\n\n", .{text}),
            .@"--to" => to = WireFormat.parse(text) orelse return refuseArguments(stderr, "unknown output format: {s}\n\n", .{text}),
            .@"--max-output" => max_output = std.fmt.parseInt(usize, text, 10) catch return refuseArguments(stderr, "not a number of bytes: {s}\n\n", .{text}),
        }
    }

    if (from == null or to == null) return refuseArguments(stderr, "", .{});
    if (canonical and to.? != .json) return refuseArguments(stderr, "--canonical applies to JSON output only\n\n", .{});

    const input = if (input_path) |path|
        try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_input_bytes))
    else blk: {
        var stdin_buffer: [4096]u8 = undefined;
        var stdin_reader = std.Io.File.stdin().reader(io, &stdin_buffer);
        break :blk stdin_reader.interface.allocRemaining(arena, .limited(max_input_bytes)) catch |err|
            return if (err == error.ReadFailed) stdin_reader.err.? else err;
    };

    // The output is held until it is whole: a value that the format cannot hold leaves nothing on stdout.
    var output: Output = .{ .limit = max_output };
    transcode(init.gpa, arena, from.?, to.?, canonical, input, &output.writer) catch |err|
        return if (err == error.WriteFailed) output.err.? else err;
    stdout.writeAll(output.writer.buffered()) catch return stdout_writer.err.?;
    stdout.flush() catch return stdout_writer.err.?;
}

/// Holds the output, which it refuses past `limit` bytes. Its memory grows with the output, so a large limit costs nothing.
const Output = struct {
    limit: usize,
    writer: std.Io.Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain, .flush = std.Io.Writer.noopFlush, .rebase = rebase } },
    /// Why the writer failed (`error.WriteFailed`).
    err: ?error{ OutputTooLarge, OutOfMemory } = null,

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const len = std.Io.Writer.countSplat(data, splat);
        try rebase(writer, writer.end, len);
        for (data[0 .. data.len - 1]) |bytes| writer.writeAll(bytes) catch unreachable; // there is room
        for (0..splat) |_| writer.writeAll(data[data.len - 1]) catch unreachable;
        return len;
    }

    /// Makes room for `len` more bytes.
    fn rebase(writer: *std.Io.Writer, _: usize, len: usize) std.Io.Writer.Error!void {
        const self: *Output = @fieldParentPtr("writer", writer);
        if (len > self.limit - writer.end) return self.fail(error.OutputTooLarge);
        const capacity = @min(self.limit, std.ArrayList(u8).growCapacity(writer.end + len));
        if (capacity <= writer.buffer.len) return;
        writer.buffer = std.heap.page_allocator.realloc(writer.buffer, capacity) catch |err| return self.fail(err);
    }

    fn fail(self: *Output, err: error{ OutputTooLarge, OutOfMemory }) std.Io.Writer.Error {
        self.err = err;
        return error.WriteFailed;
    }
};

fn refuseArguments(stderr: *std.Io.Writer, comptime reason: []const u8, args: anytype) !void {
    try stderr.print(reason, args);
    try usage(stderr);
    try stderr.flush();
    std.process.exit(1);
}

/// `gpa` takes back the buffers of a canonical write, which hold each object once more at every level around it.
fn transcode(gpa: std.mem.Allocator, arena: std.mem.Allocator, from: WireFormat, to: WireFormat, canonical: bool, input: []const u8, writer: *std.Io.Writer) !void {
    const value = try parseValue(arena, from, input);
    if (canonical) return zerde.value.serializeJsonCanonical(gpa, writer, value);
    try writeValue(writer, to, value);
}

fn parseValue(allocator: std.mem.Allocator, format: WireFormat, input: []const u8) !zerde.Value {
    return switch (format) {
        .json => try zerde.value.parseSlice(zerde.json, allocator, input),
        .toml => try zerde.value.parseSlice(zerde.toml, allocator, input),
        .yaml => try zerde.value.parseSlice(zerde.yaml, allocator, input),
        .zon => try zerde.value.parseSlice(zerde.zon, allocator, input),
        .cbor => try zerde.value.parseSlice(zerde.cbor, allocator, input),
        .bson => try zerde.value.parseSlice(zerde.bson, allocator, input),
        .msgpack => try zerde.value.parseSlice(zerde.msgpack, allocator, input),
    };
}

fn writeValue(writer: *std.Io.Writer, format: WireFormat, value: zerde.Value) !void {
    switch (format) {
        .json => try zerde.value.serialize(zerde.json, writer, value),
        .toml => try zerde.value.serialize(zerde.toml, writer, value),
        .yaml => try zerde.value.serialize(zerde.yaml, writer, value),
        .zon => try zerde.value.serialize(zerde.zon, writer, value),
        .cbor => try zerde.value.serialize(zerde.cbor, writer, value),
        .bson => try zerde.value.serialize(zerde.bson, writer, value),
        .msgpack => try zerde.value.serialize(zerde.msgpack, writer, value),
    }
}

fn usage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Usage: zerde-transcode --from <format> --to <format> [--canonical] [--max-output <bytes>] [path]
        \\
        \\Self-describing formats:
        \\  json
        \\  toml
        \\  yaml
        \\  zon
        \\  cbor
        \\  bson
        \\  msgpack
        \\
        \\--canonical writes JSON as RFC 8785 (JCS) text and needs --to json. Every number
        \\keeps its exact value or the write fails with InexactNumber: an integer is written
        \\only when an f64 holds it exactly and its canonical text names it. The input goes
        \\through a Value, so an integer token beyond i128 (InvalidNumber) or one that an f64
        \\does not hold, such as 1152921504606847000 (InexactNumber), is refused, where
        \\zerde.json.canonicalize accepts any number whose canonical text has its value.
        \\
        \\--max-output bounds the output: a longer one fails with OutputTooLarge. Set it for
        \\input that is not trusted, because a format can need many times the bytes of another.
        \\
        \\If [path] is omitted, input is read from stdin and written to stdout.
        \\Binary blobs from BSON or MessagePack become integer arrays when you
        \\transcode them into text formats.
        \\
    );
}
