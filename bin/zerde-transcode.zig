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

pub fn main(init: std.process.Init) !void {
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
    var max_output: ?usize = null;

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
        break :blk try stdin_reader.interface.allocRemaining(arena, .limited(max_input_bytes));
    };

    // The output is held until it is whole: a value that the format cannot hold leaves nothing on stdout.
    var growing: std.Io.Writer.Allocating = .init(arena);
    var fixed: std.Io.Writer = undefined;
    if (max_output) |limit| fixed = .fixed(outputBlock(limit) orelse return fail(stderr, error.OutOfMemory));
    const output = if (max_output == null) &growing.writer else &fixed;
    transcode(arena, from.?, to.?, canonical, input, output) catch |err| {
        // A fixed writer fails only when its block is full.
        return fail(stderr, if (max_output != null and err == error.WriteFailed) error.OutputTooLarge else err);
    };
    try stdout.writeAll(output.buffered());
    try stdout.flush();
}

/// Room for `limit` bytes of output. It is not filled as `alloc` does in a safe build, so the pages that no output reaches take no memory.
fn outputBlock(limit: usize) ?[]u8 {
    if (limit == 0) return &.{};
    const block = std.heap.page_allocator.rawAlloc(limit, .@"1", @returnAddress()) orelse return null;
    return block[0..limit];
}

fn fail(stderr: *std.Io.Writer, err: anyerror) !void {
    try stderr.print("error: {t}\n", .{err});
    try stderr.flush();
    std.process.exit(1);
}

fn refuseArguments(stderr: *std.Io.Writer, comptime reason: []const u8, args: anytype) !void {
    try stderr.print(reason, args);
    try usage(stderr);
    try stderr.flush();
    std.process.exit(1);
}

fn transcode(arena: std.mem.Allocator, from: WireFormat, to: WireFormat, canonical: bool, input: []const u8, writer: *std.Io.Writer) !void {
    const value = try parseValue(arena, from, input);
    if (canonical) return zerde.value.serializeJsonCanonical(arena, writer, value);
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
