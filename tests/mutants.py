#!/usr/bin/env python3
"""Mutation check of the guards in the typed layer and the readers of each format.

Each mutant removes or weakens one guard, and a step of `zig build` must then fail. A crash, a run without an end and an error of the type
checker count: the guard is structural. A mutant that survives is a guard without a test. A mutant is a file and one or more edits, each a text and
its replacement. The edits after the first keep the file legal, such as a discard of a name that the first leaves unused, so that it is the guard
that a kill proves.

    python3 tests/mutants.py              # every mutant
    python3 tests/mutants.py 3 17         # by index
    python3 tests/mutants.py --missing    # those that no run has killed yet (indexes narrow it)
    python3 tests/mutants.py --jobs 1     # one at a time
    python3 tests/mutants.py --check      # every pattern is still in the source, and every mutant is legal Zig (run it after editing src/)

Each worker changes a copy of the checkout under tmp/, in a directory of the run's own, so the checkout can be edited during a run. A worker has one
compile or one test process at a time, which takes some 170 MB, and one whose mutant removed the bound of a read's memory up to MEMORY_LIMIT. So the
three workers that run by default take at most 6 GiB. This caps a run on a systemd host:

    systemd-run --user --pty --same-dir -q -p MemoryMax=8G -p MemorySwapMax=0 --setenv=PATH="$PATH" python3 tests/mutants.py

A kill is three runs of one part of the tests: the mutant fails, the source without it passes, and the mutant fails again. The run in the middle excludes
a test that fails anyway and a fault of the host, so only the exit statuses count. When it fails, the mutant has no verdict. A mutant survives when every
part passes. A test without an end is stopped at CPU_LIMIT seconds of processor time, which a loaded host does not use up, and one that only waits, as a
crash in the crash handler does, at TEST_TIMEOUT.

The exit status is 0 only when every mutant asked for was killed. The last lines name the others.

A hint (tests/mutant_kills.json) names the part and the test that killed the mutant in an earlier run. It only saves time: a mutant that it does not kill
goes through every part. A run writes the hints that it found.
"""
import argparse
import collections
import concurrent.futures
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
os.chdir(ROOT)

# (file, original, mutated)
MUTANTS = [
    ("cbor.zig", "if (header.major != 3) return error.UnexpectedType;\n            return self.finishString(allocator, header);", "return self.finishString(allocator, header);"),
    ("cbor.zig", "if (header.major != 2) return error.UnexpectedType;\n            return self.finishString(allocator, header);", "return self.finishString(allocator, header);"),
    ("cbor.zig", "if (chunk.major != header.major or chunk.indefinite) return error.InvalidStringChunk;", "if (chunk.indefinite) return error.InvalidStringChunk;"),
    ("cbor.zig", "if (chunk.major != header.major or chunk.indefinite) return error.InvalidStringChunk;", "if (chunk.major != header.major) return error.InvalidStringChunk;"),
    ("cbor.zig", "                const header = try self.nextHead();\n                if (header.major != 6) return header;\n                if (header.value != self_described_tag) return error.UnexpectedTag;", "                const header = try self.nextHead();\n                if (header.major != 6) return header;"),
    ("cbor.zig", "if (major == 7 and value < 32) return error.InvalidSimpleValue;", "if (false) return error.InvalidSimpleValue;"),
    ("cbor.zig", "if (count > available) return error.UnexpectedEndOfInput;", "if (count > available and false) return error.UnexpectedEndOfInput;"),
    ("cbor.zig", "4 => {\n                    if (depth >= self.max_depth) return error.CborNestingTooDeep;", "4 => {"),
    ("cbor.zig", "5 => {\n                    if (depth >= self.max_depth) return error.CborNestingTooDeep;", "5 => {"),
    ("cbor.zig", "if (self.stack_len >= self.max_depth) return error.CborNestingTooDeep;", "if (self.stack_len >= self.stack.len) @panic(\"x\");"),
    ("cbor.zig", "while (header.major == 6) header = try self.nextHead();", "if (header.major == 6) header = try self.nextHead();"),
    ("cbor.zig", "if (self.keyOrder(own[previous], record) == .eq) return error.DuplicateField;", "if (self.keyOrder(own[previous], record) == .eq and false) return error.DuplicateField;"),
    ("cbor.zig", "if (own.len >= 2) {", "if (own.len >= 3) {"),
    ("cbor.zig", "if (a.kind != b.kind) return std.math.order(@backingInt(a.kind), @backingInt(b.kind));", "if (false) return .lt;"),
    ("cbor.zig", ".{ .kind = kind, .pooled = true, .a = offset, .b = token.bytes.len }", ".{ .kind = kind, .pooled = false, .a = offset, .b = token.bytes.len }"),
    ("cbor.zig", "self.keys.items.len = keys_base;", "self.keys.items.len = self.keys.items.len;"),
    ("cbor.zig", "try self.recordText(token);\n                    return .unknown;", "return .unknown;"),
    ("cbor.zig", "try self.recordText(token);\n            return token;", "return token;"),
    ("cbor.zig", "if (!self.isStrict()) try self.keys.append(self.allocator, .{ .kind = if (header.major == 0) .uint else .nint, .a = header.value });\n                    return .unknown;", "return .unknown;"),
    ("cbor.zig", "const value: i128 = if (header.major == 0) header.value else -@as(i128, header.value) - 1;", "const value: i128 = if (header.major == 0) header.value else header.value;"),
    ("cbor.zig", "return if (wide == 0) 0 else @bitCast(wide);", "return @bitCast(wide);"),
    ("cbor.zig", "return (@as(u64, 0x7ff) << 52) | (significand << (52 - sig_bits));", "return 0x7ff8_0000_0000_0000;"),
    ("cbor.zig", "std.sort.pdq(CanonicalEntry, entries.items, Sort{ .bytes = keys }, Sort.less);", ""),
    ("cbor.zig", "if (header.indefinite) {\n                        while (try moreItems(self.input, &self.index)) : (count += 1) try self.canonicalItem();\n                    } else {", "if (false) {\n                    } else {"),
    ("cbor.zig", "if (header.value != self_described_tag) try self.appendHead(6, header.value);\n                header = try parseHeader", "header = try parseHeader"),
    ("cbor.zig", "while (header.major == 6) {\n                if (self.canon_det) return error.UnexpectedTag;", "if (header.major == 6) {\n                if (self.canon_det) return error.UnexpectedTag;"),
    ("cbor.zig", "try self.appendHead(header.major, token.bytes.len);", "_ = 0;"),
    ("cbor.zig", "len = writeHead(&buffer, 0, std.math.cast(u64, value)", "len = writeHead(&buffer, 1, std.math.cast(u64, value)"),
    ("cbor.zig", "if (effectiveDeterministic(cfg)) return .{ .default = .encoded_key, .required = true };", "if (effectiveDeterministic(cfg)) return .{ .default = .length_first, .required = true };"),
    ("typed.zig", ".float => error.UnexpectedType,\n    };\n}\n\nfn decodeFloatNumber", ".float => |n| std.math.cast(T, @as(i128, @intFromFloat(@round(n)))) orelse error.IntegerOverflow,\n    };\n}\n\nfn decodeFloatNumber"),
    ("typed.zig", "if (std.math.isInf(narrowed) and !std.math.isInf(wide)) return error.FloatOutOfRange;", "if (std.math.isInf(narrowed) and !std.math.isInf(wide) and false) return error.FloatOutOfRange;"),
    ("typed.zig", "            .bytes => try deserializer.readBytes(allocator),\n            else => error.UnexpectedType,", "            .bytes => try deserializer.readBytes(allocator),\n            .string => try deserializer.readString(allocator),\n            else => error.UnexpectedType,"),
    ("typed.zig", "const key = (try nextUnionKey(deserializer, allocator, cap, &buffer)) orelse return error.LengthMismatch;", "const key = (try nextUnionKey(deserializer, allocator, cap, &buffer)) orelse return error.InvalidEnumTag;"),
    ("typed.zig", "if (FieldType != void and matches) {", "if (matches) {"),
    ("typed.zig", ".nullable => false,\n        .absent => value == null,", ".nullable => value == null,\n        .absent => value == null,"),
    ("typed.zig", ".absent => value == null,\n    };\n}", ".absent => false,\n    };\n}"),
    ("typed.zig", "if (try deserializer.peekKind() == .null) return refuseNull(FieldType, cfg, field_name, deserializer, diagnostics, track_diagnostics);", "_ = 0;"),
    ("typed.zig", "meta.effectiveOptionalPolicy(T, field_name, cfg) == .nullable) {\n            return error.MissingField;", "meta.effectiveOptionalPolicy(T, field_name, cfg) == .nullable and false) {\n            return error.MissingField;"),
    ("typed.zig", "if (comptime isNestedOptional(FieldType)) return value == null;", "if (comptime isNestedOptional(FieldType)) return false;"),
    ("typed.zig", ".integer => |expected| if (expected == actual) return i,", ".integer => |expected| if (expected == actual and false) return i,"),
    ("typed.zig", ".bytewise, .encoded_key => std.mem.lessThan(u8, a, b),", ".bytewise, .encoded_key => std.mem.lessThan(u8, b, a),"),
    ("typed.zig", ".length_first => if (a.len != b.len) a.len < b.len else std.mem.lessThan(u8, a, b),", ".length_first => std.mem.lessThan(u8, a, b),"),
    ("meta.zig", "if (comptime fieldOverrideHas(cfg, field_name, \"key\")) return .{ .integer = fieldOverride(cfg, field_name, \"key\") };", "if (comptime fieldOverrideHas(cfg, field_name, \"key\") and false) return .{ .integer = fieldOverride(cfg, field_name, \"key\") };"),
    ("meta.zig", "if (comptime fieldOverrideHas(cfg, field_name, \"optional\")) return fieldOverride(cfg, field_name, \"optional\");", "if (comptime fieldOverrideHas(cfg, field_name, \"optional\") and false) return fieldOverride(cfg, field_name, \"optional\");"),
    ("json.zig", "    if (is_float) {\n        const negative = text[0] == '-';", "    if (false) {\n        const negative = text[0] == '-';", "fn intFromNumberText(comptime T: type, is_float: bool, text: []const u8) !T {", "fn intFromNumberText(comptime T: type, is_float: bool, text: []const u8) !T {\n    _ = is_float;"),
    ("json.zig", "if (std.math.isInf(value)) return error.FloatOutOfRange;", "_ = 0;"),
    ("json.zig", "if (!std.math.isFinite(value)) return error.NonFiniteFloat;", "_ = 0;"),
    ("json.zig", "if (!bulk.validUtf8(value)) return error.InvalidUtf8;\n            try writeQuoted(writer, value);", "try writeQuoted(writer, value);"),
    ("json.zig", "'\"' => return try self.validUtf8(self.input[start .. self.index - 1], high),", "'\"' => return self.input[start .. self.index - 1],"),
    ("json.zig", "try out.put(if (Out.checks) try self.validUtf8(run, high) else run);", "try out.put(if (Out.checks) run else run);"),
    ("json.zig", ".number => {\n                    try self.count();\n                    _ = try self.parser.parseNumberSlice();", ".number => {\n                    try self.count();\n                    _ = try self.readNumber();"),
    ("json.zig", "return .{ .float = try parseFiniteFloat(f64, parsed.slice) };", "return .{ .float = std.fmt.parseFloat(f64, parsed.slice) catch return error.InvalidNumber };"),
    ("msgpack.zig", ".integer => castIntValue(T, try self.decodeInteger(tag)),\n                else", ".integer => castIntValue(T, try self.decodeInteger(tag)),\n                .float => castIntValue(T, @as(i128, @intFromFloat(try self.decodeFloat(tag)))),\n                else"),
    ("msgpack.zig", ".float => try typed.narrowFloat(T, try self.decodeFloat(tag)),", ".float => @as(T, @floatCast(try self.decodeFloat(tag))),"),
    ("bson.zig", "self.pending_type orelse return if (self.stack_len == 0 and self.index == 0) .object else error.UnexpectedType;", "self.pending_type orelse return error.UnexpectedType;"),
    ("cbor.zig", "25 => (header.value >> 10) & 0x1f == 0x1f,", "25 => false,"),
    ("cbor.zig", "26 => (header.value >> 23) & 0xff == 0xff,", "26 => false,"),
    ("cbor.zig", "27 => (header.value >> 52) & 0x7ff == 0x7ff,", "27 => false,"),
    ("cbor.zig", "                7 => {\n                    try self.checkFloat(header);\n                    try self.checkSimple(header);\n                },", "                7 => try self.checkSimple(header),"),
    ("cbor.zig", "            try self.checkKeyKind(header);\n            try self.checkFloat(header);\n", "            try self.checkKeyKind(header);\n"),
    ("cbor.zig", "            const header = try self.readHeader();\n            try self.checkFloat(header);", "            const header = try self.readHeader();"),
    ("typed.zig", ".integer => |number| try serializer.emitInteger(number),", ".integer => try serializer.emitString(\"x\"),"),
    ("typed.zig", ".integer => |number| _ = try serializer.beginStructFieldInteger(T, number, Payload),", ".integer => |number| _ = try serializer.beginStructFieldInteger(T, number + 1, Payload),"),
    ("typed.zig", ".integer => |key| key == number,", ".integer => |key| key == number or true,"),
    ("typed.zig", "if (!integer_keys) return error.UnexpectedType;", "_ = 0;"),
    ("typed.zig", "if (comptime meta.effectiveEnumRepr(T, cfg) == .integer) return error.UnexpectedType;", "if (comptime meta.effectiveEnumRepr(T, cfg) == .integer and false) return error.UnexpectedType;"),
    ("typed.zig", "if (comptime meta.effectiveEnumRepr(T, cfg) == .integer) {\n                try serializer.emitInteger", "if (false) {\n                try serializer.emitInteger"),
    ("meta.zig", "if (comptime cfgHasField(cfg, name)) return @field(cfg, name);", "if (comptime cfgHasField(cfg, name) and false) return @field(cfg, name);"),
    ("cbor.zig", "                else => return error.UnexpectedType,\n            }\n        }\n\n        /// The next key of a struct's map", "                else => return null,\n            }\n        }\n\n        /// The next key of a struct's map"),
    ("cbor.zig", "try checkDeterministicHead(header);\n                if (isFloatZero(header)) self.zero_float", "if (!isShortestHead(header)) return error.NonDeterministicEncoding;\n                if (header.major == 7 and !isPreferredFloat(header)) return error.NonDeterministicEncoding;\n                if (isFloatZero(header)) self.zero_float"),
    ("cbor.zig", "try checkDeterministicHead(header);\n                if (isFloatZero(header)) self.zero_float", "if (header.indefinite) return error.NonDeterministicEncoding;\n                if (header.major == 7 and !isPreferredFloat(header)) return error.NonDeterministicEncoding;\n                if (isFloatZero(header)) self.zero_float"),
    ("cbor.zig", "if (header.major == 6) return error.UnexpectedTag;", "if (header.major == 6 and false) return error.UnexpectedTag;"),
    ("cbor.zig", "try checkDeterministicHead(header);\n                if (isFloatZero(header)) self.zero_float", "if (header.indefinite or !isShortestHead(header)) return error.NonDeterministicEncoding;\n                if (isFloatZero(header)) self.zero_float"),
    ("cbor.zig", "24 => header.value >= 24,", "24 => true,"),
    ("cbor.zig", "25 => header.value > 0xff,", "25 => true,"),
    ("cbor.zig", "26 => header.value > 0xffff,", "26 => true,"),
    ("cbor.zig", "27 => header.value > 0xffff_ffff,", "27 => true,"),
    ("cbor.zig", "return !std.math.isNan(half) or header.value == 0x7e00;", "_ = half;\n            return true;"),
    ("cbor.zig", "if (!std.math.isFinite(single)) return false;", "if (false) return false;"),
    ("cbor.zig", "return @as(f32, half) != single;", "_ = half;\n            return true;"),
    ("cbor.zig", "if (!std.math.isFinite(double)) return false;", "if (false) return false;"),
    ("cbor.zig", "return @as(f64, single) != double;", "_ = single;\n            return true;"),
    ("cbor.zig", "if (report_repeat and std.mem.eql(u8, before, key)) return error.DuplicateField;", "if (report_repeat and std.mem.eql(u8, before, key) and false) return error.DuplicateField;"),
    ("cbor.zig", "if (!std.mem.lessThan(u8, before, key)) return error.NonDeterministicEncoding;", "if (!std.mem.lessThan(u8, before, key) and false) return error.NonDeterministicEncoding;"),
    ("cbor.zig", "try self.checkKeyOrder(&frame.order, start);\n            return result;", "return result;", "            if (try self.beginObjectEntry()) return .end;\n\n            const frame = self.current();", "            if (try self.beginObjectEntry()) return .end;\n\n            const frame = self.current(); _ = &frame;"),
    ("cbor.zig", "try self.orderFrameKey(start);\n            return token;\n        }\n\n        /// A text string read into", "_ = start;\n            return token;\n        }\n\n        /// A text string read into"),
    ("cbor.zig", "0, 1 => {\n                    try self.checkKeyKind(header);\n                    try self.orderFrameKey(start);", "0, 1 => {\n                    try self.checkKeyKind(header);"),
    ("cbor.zig", "try self.checkKeyOrder(&order, key_start);\n                            try self.skipItem(depth + 1);\n                        }\n                    }\n", "_ = key_start;\n                            try self.skipItem(depth + 1);\n                        }\n                    }\n", "                    var order: KeyOrder = .{};", "                    var order: KeyOrder = .{}; _ = &order;"),
    ("cbor.zig", "if (self.items > self.max_items) return error.TooManyItems;", "if (self.items > self.max_items and false) return error.TooManyItems;"),
    ("cbor.zig", "if (header.value > self.max_string_len) return error.StringTooLong;\n            return self.takeBytes(header.value);", "return self.takeBytes(header.value);"),
    ("cbor.zig", "const raw = try self.takeSized(header);", "const raw = try self.takeBytes(header.value);"),
    ("cbor.zig", "if (chunk.value > self.max_string_len - total) return error.StringTooLong;", "if (chunk.value > self.max_string_len) return error.StringTooLong;"),
    ("cbor.zig", "self.uncountItem();\n                        try self.skipItem(depth);\n                    },\n                }\n                return;\n            }\n            const record", "try self.skipItem(depth);\n                    },\n                }\n                return;\n            }\n            const record"),
    ("cbor.zig", "self.uncountItem();\n                    try self.recordKeyItem(self.stack_len);", "try self.recordKeyItem(self.stack_len);"),
    ("cbor.zig", "if (self.stack_len >= self.max_depth) return error.CborNestingTooDeep;", "if (self.stack_len >= self.stack.len) return error.CborNestingTooDeep;"),
    ("cbor.zig", "if (depth >= self.max_depth) return error.CborNestingTooDeep;", "if (depth >= max_nesting) return error.CborNestingTooDeep;"),
    ("json.zig", "pub fn readInt(self: *Self, comptime T: type) !T {\n            try self.count();", "pub fn readInt(self: *Self, comptime T: type) !T {"),
    ("json.zig", "pub fn readString(self: *Self, allocator: Allocator) !StringToken {\n            try self.count();", "pub fn readString(self: *Self, allocator: Allocator) !StringToken {"),
    ("json.zig", "pub fn beginArray(self: *Self) !void {\n            try self.count();", "pub fn beginArray(self: *Self) !void {"),
    ("json.zig", "            if (self.parser.peek() != '\"') return error.UnexpectedToken;\n            try self.count();\n            return true;", "            if (self.parser.peek() != '\"') return error.UnexpectedToken;\n            return true;"),
    ("json.zig", ".number => {\n                    try self.count();", ".number => {"),
    ("json.zig", "if (self.items > self.max_items) return error.TooManyItems;", "if (self.items > self.max_items and false) return error.TooManyItems;"),
    ("json.zig", "if (self.stack_len >= self.max_depth) return error.JsonNestingTooDeep;", "if (self.stack_len >= self.stack.len) return error.JsonNestingTooDeep;"),
    ("json.zig", "if (token.bytes.len > self.max_string_len) {", "if (token.bytes.len > self.max_string_len and false) {"),
    ("cbor.zig", "            try self.skipItem(self.stack_len);\n            return .{ .bytes = self.input[start..self.index], .allocated = false };", "            if (self.index > self.input.len) try self.skipItem(self.stack_len);\n            return .{ .bytes = self.input[start..self.index], .allocated = false };"),
    ("cbor.zig", "return .{ .bytes = self.input[start..self.index], .allocated = false };", "return .{ .bytes = self.input[start..start], .allocated = false };"),
    ("json.zig", "            try self.skipValue(self.allocator);\n            return .{ .bytes = self.input[start..self.parser.index], .allocated = false };", "            if (start > self.input.len) try self.skipValue(self.allocator);\n            return .{ .bytes = self.input[start..self.parser.index], .allocated = false };"),
    ("json.zig", "            _ = allocator;\n            self.parser.skipWhitespace();\n            const start = self.parser.index;", "            _ = allocator;\n            const start = self.parser.index;"),
    ("typed.zig", "    return allocator.dupe(u8, token.bytes);\n}\n\n/// Runs the validator", "    return token.bytes;\n}\n\n/// Runs the validator"),
    ("typed.zig", "if (borrowsStrings(deserializer)) return token.bytes;\n    return allocator.dupe(u8, token.bytes);\n}\n\n/// Runs the validator", "if (borrowsStrings(deserializer) and false) return token.bytes;\n    return allocator.dupe(u8, token.bytes);\n}\n\n/// Runs the validator"),
    ("typed.zig", "if (len < bounds.min_len or len > bounds.max_len) return error.LengthOutOfBounds;", "if (len > bounds.max_len) return error.LengthOutOfBounds;"),
    ("typed.zig", "if (len < bounds.min_len or len > bounds.max_len) return error.LengthOutOfBounds;", "if (len < bounds.min_len) return error.LengthOutOfBounds;"),
    ("typed.zig", "if (bounds.min) |min| if (dest.* < min) return error.ValueOutOfRange;", "_ = bounds.min;"),
    ("typed.zig", "if (bounds.max) |max| if (dest.* > max) return error.ValueOutOfRange;", "_ = bounds.max;"),
    ("typed.zig", "if (try readNullIfPresent(deserializer)) {\n            try s.none(T, dest);", "if (false) {\n            try s.none(T, dest);"),
    ("typed.zig", "if (items.items.len >= bounds.max_len) return error.LengthOutOfBounds;", "_ = 0;"),
    ("typed.zig", "            try checkLength(bounds, items.items.len);\n", "            _ = 0;\n"),
    ("typed.zig", "                try checkLength(bounds, len);\n                // Where an item takes no input", "                // Where an item takes no input"),
    ("typed.zig", "                try checkLength(bounds, token.bytes.len);\n                // An aliased", "                // An aliased"),
    ("typed.zig", "    errdefer token.deinit(allocator);\n    try checkLength(bounds, token.bytes.len);\n", "    errdefer token.deinit(allocator);\n    \n"),
    ("typed.zig", "if (comptime @hasDecl(T, \"check\")) try result.check();", "_ = result;"),
    ("typed.zig", "        try s.check(T, allocator, dest);\n        return;\n    }\n\n    while (try deserializer.nextObjectField(allocator)) |object_field|", "        return;\n    }\n\n    while (try deserializer.nextObjectField(allocator)) |object_field|"),
    ("typed.zig", "        try s.check(T, allocator, dest);\n        return;\n    }\n\n    assertIntegerKeys(T, DeserializerType, comptime structHasIntegerKeys(T, info, cfg));", "        _ = 0;\n        return;\n    }\n\n    assertIntegerKeys(T, DeserializerType, comptime structHasIntegerKeys(T, info, cfg));"),
    ("meta.zig", "if (fieldOverrideHas(cfg, field_name, option)) break :blk fieldOverride(cfg, field_name, option);", "if (fieldOverrideHas(cfg, field_name, option) and false) break :blk fieldOverride(cfg, field_name, option);"),
    ("meta.zig", "if (@hasDecl(T, \"serde\") and fieldOverrideHas(T.serde, field_name, option)) break :blk fieldOverride(T.serde, field_name, option);", "if (@hasDecl(T, \"serde\") and fieldOverrideHas(T.serde, field_name, option) and false) break :blk fieldOverride(T.serde, field_name, option);"),
    ("typed.zig", "        if (comptime extras_name != null) try storeExtras(s, T, info, allocator, deserializer, extras_mark, dest, &seen);\n        try fillMissingFields(s, T, info, cfg, allocator, dest, &seen, diagnostics, track_diagnostics);\n        try s.check(T, allocator, dest);\n        return;", "        try fillMissingFields(s, T, info, cfg, allocator, dest, &seen, diagnostics, track_diagnostics);\n        try s.check(T, allocator, dest);\n        return;"),
    ("typed.zig", "        if (comptime meta.isExtrasField(T, field_name)) continue;\n        switch (comptime meta.effectiveFieldKey(T, field_name, cfg)) {\n            .text => |expected|", "        switch (comptime meta.effectiveFieldKey(T, field_name, cfg)) {\n            .text => |expected|"),
    ("typed.zig", "                            if (comptime meta.isExtrasField(T, field_name)) continue;\n                            if (SerializerType.includeStructField(T, field_type, pass)) {\n                                if (!omitField", "                            if (SerializerType.includeStructField(T, field_type, pass)) {\n                                if (!omitField"),
    ("typed.zig", "                    if (comptime meta.isExtrasField(T, field_name)) continue;\n                    if (SerializerType.includeStructField(T, field_type, pass)) {\n                        const field_value", "                    if (SerializerType.includeStructField(T, field_type, pass)) {\n                        const field_value"),
    ("typed.zig", "                                try serializer.emitExtrasBefore(&extras, comptime Format.encodeKey(key));", "                                _ = &extras;"),
    ('typed.zig', 'try serializer.emitExtrasBeforeName(&extras, comptime key.text);', '_ = &extras;'),
    ("typed.zig", "            if (comptime extras_name != null) try serializer.finishExtras(&extras, comptime declaredKeys(T, info, cfg));", "            _ = &extras;"),
    ("typed.zig", "var field_count: usize = if (comptime extras_name != null) try serializer.extrasCount(extras_bytes, merge_extras) else 0;", "var field_count: usize = 0;"),
    ("typed.zig", "                        const key = try deserializer.unknownKey(allocator);\n                        defer key.deinit(allocator);\n                        try deserializer.captureExtra(key.bytes);", "                        try deserializer.skipValue(allocator);"),
    ("cbor.zig", "                    .eq => return error.DuplicateField,", "                    .eq => {},"),
    ("cbor.zig", "                    .gt => return,", "                    .gt => {},"),
    ("cbor.zig", "if (std.mem.eql(u8, key, comptime encodeKey(member))) return error.DuplicateField;", "if (std.mem.eql(u8, key, comptime encodeKey(member)) and false) return error.DuplicateField;"),
    ("cbor.zig", "            if (x.len != y.len) return x.len < y.len;\n            return std.mem.lessThan(u8, x, y);", "            return std.mem.lessThan(u8, x, y);"),
    ("cbor.zig", "                self.extras.items.len = mark;", "                self.extras.items.len = self.extras.items.len;"),
    ("cbor.zig", "header = try parseKeyHead(self.input, &self.index);\n            if (header.major != 3) return error.UnexpectedType;\n            return self.finishString(allocator, header);", "header = try parseKeyHead(self.input, &self.index);\n            return self.finishString(allocator, header);"),
    ("cbor.zig", "            if (result == .unknown) self.last_key = .{ start, self.index };", "            _ = 0;"),
    ("cbor.zig", "if (header.major != 5 or header.indefinite) return error.UnexpectedType;\n    return .{ .bytes = bytes, .pos = index, .remaining = header.value };", "if (header.major != 5) return error.UnexpectedType;\n    return .{ .bytes = bytes, .pos = index, .remaining = header.value };"),
    ("cbor.zig", "if (header.major != 5 or header.indefinite) return error.UnexpectedType;\n    return .{ .bytes = bytes, .pos = index, .remaining = header.value };", "if (header.indefinite) return error.UnexpectedType;\n    return .{ .bytes = bytes, .pos = index, .remaining = header.value };"),
    ('json.zig', '.text => |name| if (rawKeyIs(member.key, name)) return error.DuplicateField,', '.text => |name| if (rawKeyIs(member.key, name) and false) return error.DuplicateField,'),
    ("json.zig", "if (!container.first) try self.writer.writeByte(',') else container.first = false;", "container.first = false;"),
    ("json.zig", "if (index != 0) try writer.writeByte(',');", "_ = index;"),
    ("json.zig", "try writeEscapedString(writer, self.extra_keys.items[entry.key_start..][0..entry.key_len]);", "try writer.writeAll(self.extra_keys.items[entry.key_start..][0..entry.key_len]);"),
    ("json.zig", "'u' => {\n                var scan: Parser", "'u' => {\n                if (self.raw.len >= 0) return null;\n                var scan: Parser"),
    ("json.zig", "if (decoded.next() != byte) return false;", "if (decoded.next() == null and byte == 0) return false;"),
    ("json.zig", "    return decoded.next() == null;\n}", "    return true;\n}"),
    ("json.zig", "if (bytes.len == 0) return .{ .bytes = bytes, .pos = 0 };", "_ = 0;"),
    ("cbor.zig", "if (!try d.nextArrayItem()) {\n                        self.done = d.stack_len == self.base;\n                        return .array_end;", "if (!try d.nextArrayItem()) {\n                        return .array_end;"),
    ("cbor.zig", "if (try d.beginObjectEntry()) {\n                        self.done = d.stack_len == self.base;\n                        return .map_end;", "if (try d.beginObjectEntry()) {\n                        return .map_end;"),
    ("cbor.zig", "const event = try self.valueEvent();\n                if (d.stack_len == self.base) self.done = true;\n                return event;", "const event = try self.valueEvent();\n                return event;"),
    ("cbor.zig", "                    self.want_value[depth] = true;\n                    return try self.keyEvent();", "                    return try self.keyEvent();"),
    ("cbor.zig", "if (kind == .array or kind == .object) return error.UnexpectedType;\n            const start = d.index;", "const start = d.index;"),
    ("cbor.zig", "            d.index = start;\n            d.items = counted;\n            const event", "            d.index = start;\n            _ = counted;\n            const event"),
    ("cbor.zig", "            std.debug.assert(d.index == end);\n            try d.orderFrameKey(start);", "            std.debug.assert(d.index == end);"),
    ("cbor.zig", "pub fn next(self: *Self) !?typed.Event {\n            self.release();\n            const d = self.d;", "pub fn next(self: *Self) !?typed.Event {\n            const d = self.d;"),
    ("cbor.zig", "            if (token.allocated) self.scratch = @constCast(token.bytes);\n            return token.bytes;", "            _ = self;\n            return token.bytes;"),
    ("cbor.zig", "            if (!self.done) return error.UnexpectedEndOfInput;\n            try self.d.finish();", "            try self.d.finish();"),
    ("cbor.zig", "return .{ .map_begin = if (frame.indefinite) null else frame.remaining };", "return .{ .map_begin = null };", "                    const frame = d.current();", "                    const frame = d.current(); _ = &frame;"),
    ("json.zig", "const key = (try d.nextObjectField(self.allocator)) orelse {\n                        self.done = d.stack_len == self.base;\n                        return .map_end;", "const key = (try d.nextObjectField(self.allocator)) orelse {\n                        return .map_end;"),
    ("json.zig", "                    self.want_value[depth] = true;\n                    return .{ .text = self.keep(key) };", "                    return .{ .text = self.keep(key) };"),
    ("json.zig", "const event = try self.valueEvent();\n                if (d.stack_len == self.base) self.done = true;\n                return event;", "const event = try self.valueEvent();\n                return event;"),
    ("json.zig", "if (!try d.nextArrayItem()) {\n                        self.done = d.stack_len == self.base;\n                        return .array_end;", "if (!try d.nextArrayItem()) {\n                        return .array_end;"),
    ("json.zig", "        pub fn next(self: *Self) !?typed.Event {\n            self.release();", "        pub fn next(self: *Self) !?typed.Event {"),
    ("json.zig", "            if (!self.done) return error.UnexpectedEndOfInput;\n            try self.d.finish();", "            try self.d.finish();"),
    ("cbor.zig", "            std.sort.pdq(Entry, entries, Order{ .body = body }, Order.less);\n", "            _ = Order;\n"),
    ("cbor.zig", "body[entry.key_start..entry.key_end])) return error.DuplicateField;", "body[entry.key_start..entry.key_end]) and false) return error.DuplicateField;"),
    ("cbor.zig", "        if (!frame.expect_key) return error.UnbalancedContainers;", "        _ = 0;"),
    ("cbor.zig", "    pub fn finish(self: *ValueWriter) !void {\n        if (self.depth != 0) return error.UnbalancedContainers;", "    pub fn finish(self: *ValueWriter) !void {\n        if (self.depth != 0 and false) return error.UnbalancedContainers;"),
    ("cbor.zig", "if (self.depth == 0 or self.frames[self.depth - 1].kind != kind) return error.UnbalancedContainers;", "if (self.depth == 0) return error.UnbalancedContainers;", "    fn close(self: *Encoder, kind: ContainerKind) !void {", "    fn close(self: *Encoder, kind: ContainerKind) !void {\n        _ = kind;"),
    ("cbor.zig", "const write = if (self.deterministic) writePreferredFloat(out, written) else encodeFloat(out, written);", "const write = encodeFloat(out, written);"),
    ("cbor.zig", "if (frame.kind == .object and frame.expect_key) frame.key_start = frame.buf.written().len;", "_ = frame;"),
    ("cbor.zig", "writeMajorValue(out, 5, frame.count) catch", "writeMajorValue(out, 5, frame.count + 1) catch"),
    ("cbor.zig", "        if (self.depth >= max_nesting) return error.CborNestingTooDeep;\n        self.frames[self.depth] =", "        self.frames[self.depth] ="),
    ("json.zig", "        std.sort.pdq(Entry, entries, Order{ .keys = keys, .canonical = self.canonical }, Order.less);\n", "        _ = Order.less;\n"),
    ("json.zig", "if (x.len != y.len) return x.len < y.len;\n", ""),
    ('json.zig', 'if (ctx.canonical) return meta.utf16Order(x, y) == .lt;', 'if (ctx.canonical) return std.mem.lessThan(u8, x, y);'),
    ("json.zig", "if (!self.sort_keys and !self.canonical) std.sort.pdq", "if (!self.sort_keys) std.sort.pdq"),
    ("json.zig", "keys[entry.key_start..][0..entry.key_len])) return error.DuplicateField;", "keys[entry.key_start..][0..entry.key_len]) and false) return error.DuplicateField;"),
    ("json.zig", "            if (index != 0) try out.writeByte(',');\n            try out.writeAll(body[entry.start..entry.end]);", "            try out.writeAll(body[entry.start..entry.end]);", "        try out.writeByte('{');\n        for (entries, 0..) |entry, index| {", "        try out.writeByte('{');\n        for (entries, 0..) |entry, index| {\n            _ = index;"),
    ("json.zig", "if (!frame.first) try self.put(\",\");", "_ = 0;"),
    ("json.zig", "            .object => if (frame.expect_key) return error.UnexpectedType,", "            .object => {},"),
    ("json.zig", "    pub fn writeFloat(self: *ValueWriter, value: f64) !void {\n        if (!std.math.isFinite(value)) return error.NonFiniteFloat;", "    pub fn writeFloat(self: *ValueWriter, value: f64) !void {"),
    ("json.zig", "    fn push(self: *ValueWriter, kind: ContainerKind) !void {\n        if (self.depth >= self.frames.len) return error.JsonNestingTooDeep;", "    fn push(self: *ValueWriter, kind: ContainerKind) !void {"),
    ("json.zig", "writeStringText(out, value, self.trusted_text) catch |err| return self.failed(out, err);\n                out.writeByte", "out.writeAll(value) catch |err| return self.failed(out, err);\n                out.writeByte"),
    ("json.zig", "    pub fn finish(self: *ValueWriter) !void {\n        if (self.depth != 0) return error.UnbalancedContainers;", "    pub fn finish(self: *ValueWriter) !void {\n        if (self.depth != 0 and false) return error.UnbalancedContainers;"),
    ("json.zig", "    pub fn writeFloat(self: *Encoder, value: f64) !void {\n        if (!std.math.isFinite(value)) return error.NonFiniteFloat;", "    pub fn writeFloat(self: *Encoder, value: f64) !void {"),
    ("typed.zig", "            return error.HookIncomplete;", "            dest.* = decoded;\n            return;"),
    ("typed.zig", "        var reader = deserializer.pullView(allocator);\n        defer reader.deinit();", "        var reader = deserializer.pullView(allocator);"),
    ("typed.zig", "        if (!borrowed_strings) value.zerdeFree(allocator);", "        "),
    ("cbor.zig", "            return .{ .d = d, .owns = false, .base = d.stack_len, .allocator = allocator };", "            return .{ .d = d, .owns = false, .base = 0, .allocator = allocator };"),
    ("cbor.zig", "            return .{ .d = d, .owns = false, .base = d.stack_len, .allocator = allocator };", "            return .{ .d = d, .owns = true, .base = d.stack_len, .allocator = allocator };"),
    ("json.zig", "            return .{ .d = d, .owns = false, .base = d.stack_len, .allocator = allocator };", "            return .{ .d = d, .owns = false, .base = 0, .allocator = allocator };"),
    ('json.zig', "                    if (!frame.first) try self.writer.writeByte(',');\n                    try writeStringText(self.writer, value, self.trusted_text);", '                    try writeStringText(self.writer, value, self.trusted_text);'),
    ('json.zig', 'if (self.canonical) try self.acceptKey(frame, value);', '_ = 0;'),
    ('json.zig', "                if (!frame.first and self.buffered == null) try self.writer.writeByte(',');\n                frame.first = false;\n            },", '                frame.first = false;\n            },'),
    ("json.zig", "        if (frame.kind == .object) frame.expect_key = true;\n    }\n\n    fn push(self: *Encoder", "        \n    }\n\n    fn push(self: *Encoder"),
    ("reflect.zig", "if (comptime hasAnyHook(T)) return .hook;", "if (comptime hasAnyHook(T) and false) return .hook;"),
    ("reflect.zig", "        .array => |info| if (info.child == u8) .byte_array else .array,", "        .array => .array,"),
    ("reflect.zig", "            .slice => if (info.child == u8) .text else .list,", "            .slice => .list,"),
    ("reflect.zig", "                .wire = meta.effectiveFieldKey(T, name, cfg),\n                .type = FieldType,", "                .wire = .{ .text = name },\n                .type = FieldType,"),
    ("reflect.zig", "                .bounds = meta.effectiveBounds(T, name, cfg),", "                .bounds = .{},"),
    ("reflect.zig", "                .optional = meta.effectiveOptionalPolicy(T, name, cfg),", "                .optional = .lenient,"),
    ("reflect.zig", "                .has_default = attrs.defaultValue(FieldType) != null,", "                .has_default = false,", "        for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FieldType, attrs, index| {", "        for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FieldType, attrs, index| {\n            _ = attrs;"),
    ("reflect.zig", "                .extras = meta.isExtrasField(T, name),", "                .extras = false,"),
    ("reflect.zig", "                .nested_optional = typed.isNestedOptional(FieldType),", "                .nested_optional = false,"),
    ("reflect.zig", "            if (meta.isExtrasField(T, info.field_names[index])) continue;", "            _ = 0;"),
    ("reflect.zig", "                .wire = meta.effectiveFieldKey(T, name, cfg),\n                .type = PayloadType,", "                .wire = .{ .text = name },\n                .type = PayloadType,"),
    ("reflect.zig", "return .{ .repr = meta.effectiveEnumRepr(T, cfg), .values = &final };", "return .{ .repr = .name, .values = &final };", "pub fn enumInfo(comptime T: type, comptime cfg: anytype) EnumInfo {", "pub fn enumInfo(comptime T: type, comptime cfg: anytype) EnumInfo {\n    _ = cfg;"),
    ("reflect.zig", "        const order = typed.structFieldOrder(T, Format, info, cfg, policy);", "        const order = typed.structFieldOrder(T, Format, info, cfg, meta.FieldOrderPolicy{});", "        const policy = if (@hasDecl(Format, \"fieldOrderPolicy\")) Format.fieldOrderPolicy(format_cfg) else meta.FieldOrderPolicy{};", "        const policy = if (@hasDecl(Format, \"fieldOrderPolicy\")) Format.fieldOrderPolicy(format_cfg) else meta.FieldOrderPolicy{}; _ = &policy;"),
    ("bulk.zig", "if (hasZero(word ^ (ones * '\"')) or hasZero(word ^ (ones * '\\\\')) or hasBelow(word, 0x20)) break;", "if (hasZero(word ^ (ones * '\\\\')) or hasBelow(word, 0x20)) break;"),
    ("bulk.zig", "if (hasZero(word ^ (ones * '\"')) or hasZero(word ^ (ones * '\\\\')) or hasBelow(word, 0x20)) break;", "if (hasZero(word ^ (ones * '\"')) or hasBelow(word, 0x20)) break;"),
    ("bulk.zig", "if (hasZero(word ^ (ones * '\"')) or hasZero(word ^ (ones * '\\\\')) or hasBelow(word, 0x20)) break;", "if (hasZero(word ^ (ones * '\"')) or hasZero(word ^ (ones * '\\\\'))) break;"),
    ("bulk.zig", "        if (c == '\"' or c == '\\\\' or c < 0x20) return i;\n    }\n    return bytes.len;", "        if (c == '\"' or c == '\\\\') return i;\n    }\n    return bytes.len;"),
    ("bulk.zig", "        if (end + 8 > bytes.len) end = bytes.len;\n", "        _ = 0;\n"),
    ("bulk.zig", "        if (!std.unicode.utf8ValidateSlice(bytes[i..end])) return false;\n        i = end;", "        i = end;"),
    ("bulk.zig", "        if (at > start) try writer.writeAll(bytes[start..at]);", "        _ = 0;"),
    ("bulk.zig", "        0x08 => out[1] = 'b',", "        0x08 => out[1] = 'c',"),
    ("bulk.zig", "            out[4] = hex[c >> 4];\n            out[5] = hex[c & 0xf];", "            out[4] = hex[c & 0xf];\n            out[5] = hex[c >> 4];"),
    ("bulk.zig", "        start = at + 1;\n    }\n}", "        start = at;\n    }\n}"),
    ("json.zig", "if (self.outer + self.depth >= self.frames.len) return error.JsonNestingTooDeep;\n        self.frames[self.depth] = .{ .kind = kind, .first = true", "self.frames[self.depth] = .{ .kind = kind, .first = true"),
    ("typed.zig", "            freeTypedPartial(T, allocator, decoded, borrowsStrings(deserializer));\n", "            _ = 0;\n"),
    ("typed.zig", "if (comptime hasMax(bounds) and @hasDecl(DeserializerType, \"readStringMax\"))", "if (comptime false and @hasDecl(DeserializerType, \"readStringMax\"))"),
    ("typed.zig", "if (comptime hasMax(bounds) and @hasDecl(DeserializerType, \"readByteTokenMax\"))", "if (comptime false and @hasDecl(DeserializerType, \"readByteTokenMax\"))"),
    ("cbor.zig", "if (max < saved) self.max_string_len = max;\n            return read(self, allocator)", "return read(self, allocator)"),
    ("cbor.zig", "if (err == error.StringTooLong and max < saved) error.LengthOutOfBounds else err;", "err;"),
    ("json.zig", "    if (!bulk.validUtf8(bytes)) return error.InvalidUtf8;\n    try writeQuoted(writer, bytes);", "    try writeQuoted(writer, bytes);"),
    ("cbor.zig", "    var deserializer = try sliceDeserializer(allocator, input, read_cfg);\n    defer deserializer.deinit(allocator);\n    // The caller's", "    var deserializer = try sliceDeserializer(allocator, input, .{ .max_input_bytes = effectiveMaxInputBytes(read_cfg) });\n    defer deserializer.deinit(allocator);\n    // The caller's"),
    ("json.zig", "    var deserializer = try sliceDeserializer(allocator, input, read_cfg);\n    defer deserializer.deinit(allocator);\n    // The caller's", "    var deserializer = try sliceDeserializer(allocator, input, .{ .max_input_bytes = effectiveMaxInputBytes(read_cfg) });\n    defer deserializer.deinit(allocator);\n    // The caller's"),
    ("cbor.zig", "            try verifyItem(value, deterministic, self.normalizesZero(), self.depth);\n            if (self.gather) |state| if (value.len >= state.min_len) return state.add(self.writer.end, value);\n            try self.writer.writeAll(value);", "            try self.writer.writeAll(value);"),
    ("cbor.zig", "            if (bytes.len != 0) try verifyItem(bytes, deterministic, self.normalizesZero(), self.depth);", "            _ = .{ self, deterministic };"),
    ("cbor.zig", "        if (deterministic) return error.UnexpectedTag;\n        header = try parseHeader(input, index);", "        header = try parseHeader(input, index);"),
    ("cbor.zig", "    if (deterministic) {\n        try checkDeterministicHead(header);", "    if (deterministic) {\n        if (header.indefinite) return error.NonDeterministicEncoding;\n        if (header.major == 7 and !isPreferredFloat(header)) return error.NonDeterministicEncoding;"),
    ("cbor.zig", "    if (deterministic) {\n        try checkDeterministicHead(header);", "    if (deterministic) {\n        if (header.indefinite or !isShortestHead(header)) return error.NonDeterministicEncoding;"),
    ("cbor.zig", "try requireAscending(self.input[order.start..order.end], key, true);", "try requireAscending(self.input[order.start..order.end], key, false);"),
    ("cbor.zig", "if (chunk.major != header.major or chunk.indefinite) return error.InvalidStringChunk;\n                try checkString", "try checkString"),
    ("cbor.zig", "if (check_text and header.major == 3 and !bulk.validUtf8(input[index.*..end])) return error.InvalidUtf8;", "", "fn checkString(input: []const u8, index: *usize, header: Header, check_text: bool) !void {", "fn checkString(input: []const u8, index: *usize, header: Header, check_text: bool) !void {\n    _ = check_text;"),
    ("cbor.zig", "            if (depth >= max_nesting) return error.CborNestingTooDeep;\n            const per: u64", "            const per: u64"),
    ("cbor.zig", "try checkItem(input, &index, depth, deterministic, refuse_zero, &zero, check);\n    if (index != input.len) return error.TrailingCharacters;\n}", "try checkItem(input, &index, depth, deterministic, refuse_zero, &zero, check);\n}"),
    ("cbor.zig", "    if (self.canon_det) return error.UnexpectedTag;", "    "),
    ("cbor.zig", "                    25, 26, 27 => if (self.canon_det) {", "                    25, 26, 27 => if (false) {"),
    ("cbor.zig", "if (std.mem.eql(u8, keys[a.start..a.key_end], keys[b.start..b.key_end])) return error.DuplicateField;", "", "            if (entries.items.len > 1) for (entries.items[0 .. entries.items.len - 1], entries.items[1..]) |a, b| {", "            if (entries.items.len > 1) for (entries.items[0 .. entries.items.len - 1], entries.items[1..]) |a, b| {\n                _ = b;", "            if (entries.items.len > 1) for (entries.items[0 .. entries.items.len - 1], entries.items[1..]) |a, b| {", "            if (entries.items.len > 1) for (entries.items[0 .. entries.items.len - 1], entries.items[1..]) |a, b| {\n                _ = a;"),
    ("cbor.zig", "        if (self.depth == 0) {\n            if (self.root_done) return error.LengthMismatch;\n            return;\n        }\n        if (self.frames[self.depth - 1].remaining == 0) return error.LengthMismatch;", "        if (self.depth == 0) return;"),
    ("cbor.zig", "        if (self.depth == 0) {\n            if (self.root_done) return error.LengthMismatch;\n            return;\n        }\n        if (self.frames", "        if (self.depth == 0) {\n            return;\n        }\n        if (self.frames"),
    ("cbor.zig", "        if (frame.remaining != 0) return error.LengthMismatch;\n        self.key_top = frame.keys;", "        self.key_top = frame.keys;"),
    ("cbor.zig", "        self.key_top = frame.keys;\n        self.depth -= 1;", "        self.depth -= 1;"),
    ("cbor.zig", "        if (self.depth != 0 or !self.root_done) return error.LengthMismatch;\n    }\n\n    /// Writes one scalar", "        if (self.depth != 0) return error.LengthMismatch;\n    }\n\n    /// Writes one scalar"),
    ("cbor.zig", "if (self.keyPosition()) return error.UnexpectedType;\n        if (self.outer", "if (self.outer"),
    ("cbor.zig", "if (self.outer + self.depth >= max_nesting) return error.CborNestingTooDeep;\n        try writeMajorValue", "try writeMajorValue"),
    ("cbor.zig", "requireAscending(self.key_buf[frame.keys..][0..frame.prev_len], key, true);", "requireAscending(self.key_buf[frame.keys..][0..frame.prev_len], key, false);"),
    ("cbor.zig", "catch |err| return if (err == error.WriteFailed) error.KeyTooLong else err;", "catch |err| return err;"),
    ("cbor.zig", "        return frame.kind == .object and frame.remaining % 2 == 0;", "        return frame.kind == .object and frame.remaining % 2 == 1;"),
    ("cbor.zig", "        if (!self.deterministic or self.depth == 0) return false;", "        if (self.depth == 0) return false;"),
    ("cbor.zig", "        const items = std.math.mul(u64, len, 2) catch return error.LengthMismatch;", "        const items: u64 = len;"),
    ("cbor.zig", "const canonical = try canonicalizeItem(self.allocator, bytes, self.normalize_zero, self.depth);\n            defer self.allocator.free(canonical);\n            try self.put(canonical);", "try self.put(bytes);"),
    ("cbor.zig", "try validateItem(self.allocator, bytes, self.normalize_zero, self.depth);\n            try self.put(bytes);", "try self.put(bytes);"),
    ("typed.zig", "        try encoder.finish();\n", "        _ = &encoder;\n"),
    ("json.zig", "if (comptime canonical) try verifyCanonicalAt(value, self.stack_len) else try verifyText(value, self.stack_len);\n            try self.writer.writeAll(value);", "if (comptime canonical) try verifyCanonicalAt(value, self.stack_len);\n            try self.writer.writeAll(value);"),
    ("json.zig", "if (comptime canonical) try verifyCanonicalAt(value, self.stack_len) else try verifyText(value, self.stack_len);\n            try self.writer.writeAll(value);", "if (comptime canonical) {} else try verifyText(value, self.stack_len);\n            try self.writer.writeAll(value);"),
    ("json.zig", "                const text = try canonicalizeItem(self.allocator, value, self.stack_len);\n                defer self.allocator.free(text);\n                try self.writer.writeAll(text);", "                try self.writer.writeAll(value);"),
    ("json.zig", "            } else {\n                try verifyText(bytes, outer);\n            }", "            } else {}"),
    ("json.zig", "            } else if (comptime canonical) {\n                try verifyCanonicalAt(bytes, outer);", "            } else if (comptime canonical) {"),
    ("json.zig", "                const owned = try canonicalizeItem(self.allocator, bytes, outer);", "                const owned = try self.allocator.dupe(u8, bytes);"),
    ("json.zig", "    if (parser.index != text.len) return error.TrailingCharacters;", "    "),
    ("json.zig", "    var parser: Parser = .{ .input = text, .checked = true };", "    var parser: Parser = .{ .input = text };"),
    ("json.zig", "                    else => return error.InvalidStringEscape,\n                },\n                0...31 => return error.InvalidStringCharacter,\n                else => {},\n            }\n        }\n    }\n\n    /// Steps over a value", "                    else => {},\n                },\n                0...31 => return error.InvalidStringCharacter,\n                else => {},\n            }\n        }\n    }\n\n    /// Steps over a value"),
    ("json.zig", "        } else if (std.unicode.utf16IsLowSurrogate(first)) {\n            return error.InvalidUnicodeSurrogate;\n        }\n\n        return codepoint;", "        }\n\n        return codepoint;"),
    ("json.zig", "utf16DecodeSurrogatePair(&[_]u16{ first, second }) catch return error.InvalidUnicodeSurrogate;", "utf16DecodeSurrogatePair(&[_]u16{ first, second }) catch unreachable;"),
    ("json.zig", "                0...31 => return error.InvalidStringCharacter,\n                else => {},\n            }\n        }\n    }\n\n    /// Steps over a value", "                else => {},\n            }\n        }\n    }\n\n    /// Steps over a value"),
    ("json.zig", "        if (self.depth == 0) {\n            if (self.root_done) return error.LengthMismatch;\n            return;\n        }\n        const frame = &self.frames[self.depth - 1];\n        if (frame.remaining == 0) return error.LengthMismatch;", "        if (self.depth == 0) return;\n        const frame = &self.frames[self.depth - 1];"),
    ('json.zig', "        if (self.frames[self.depth - 1].remaining != 0) return error.LengthMismatch;\n        if (self.buffered) |values| try values.endArray() else try self.writer.writeByte(']');", "        if (self.buffered) |values| try values.endArray() else try self.writer.writeByte(']');"),
    ('json.zig', "        if (self.frames[self.depth - 1].remaining != 0) return error.LengthMismatch;\n        if (self.buffered) |values| try values.endMap() else try self.writer.writeByte('}');", "        if (self.buffered) |values| try values.endMap() else try self.writer.writeByte('}');"),
    ("json.zig", "        if (self.depth != 0 or !self.root_done) return error.LengthMismatch;", "        if (self.depth != 0) return error.LengthMismatch;"),
    ("json.zig", "if (self.canonical) try verifyCanonicalAt(text, depth) else try verifyText(text, depth);", "if (self.canonical) try verifyCanonicalAt(text, depth);"),
    ("json.zig", "if (self.canonical) try verifyCanonicalAt(text, depth) else try verifyText(text, depth);", "try verifyText(text, depth);"),
    ("json.zig", "try verifyText(text, self.outer + self.depth);\n        try self.beforeValue();", "try self.beforeValue();"),
    ("cbor.zig", "if (header.major == 3 and !self.trusted_text and !bulk.validUtf8(raw)) return error.InvalidUtf8;\n            return raw;", "if (header.major == 3 and !bulk.validUtf8(raw)) return error.InvalidUtf8;\n            return raw;"),
    ("cbor.zig", "                if (major == 3 and !self.trusted_text and !bulk.validUtf8(raw)) return error.InvalidUtf8;\n                total += raw.len;", "                if (major == 3 and !bulk.validUtf8(raw)) return error.InvalidUtf8;\n                total += raw.len;"),
    ("cbor.zig", "if (!self.trusted_text and !bulk.validUtf8(raw)) return error.InvalidUtf8;\n", "if (!bulk.validUtf8(raw)) return error.InvalidUtf8;\n"),
    ("cbor.zig", "                .trusted_text = readOption(cfg, \"trusted_text\", false),\n                .max_depth = limit(cfg, \"max_depth\", max_nesting),", "                .max_depth = limit(cfg, \"max_depth\", max_nesting),"),
    ("cbor.zig", "                .trusted_text = readOption(cfg, \"trusted_text\", false),\n                .max_depth", "                .trusted_text = !owns_input and readOption(cfg, \"trusted_text\", false),\n                .max_depth"),
    ("cbor.zig", "    if (!trusted and !bulk.validUtf8(value)) return error.InvalidUtf8;", "    if (!bulk.validUtf8(value)) return error.InvalidUtf8;", "pub fn encodeText(writer: *std.Io.Writer, value: []const u8, trusted: bool) !void {", "pub fn encodeText(writer: *std.Io.Writer, value: []const u8, trusted: bool) !void {\n    _ = trusted;"),
    ("cbor.zig", "try encodeText(self.writer, value, readOption(self.cfg, \"trusted_text\", false));", "try encodeText(self.writer, value, false);"),
    ("cbor.zig", ", .trusted_text = readOption(self.cfg, \"trusted_text\", false)", ", .trusted_text = false"),
    ("cbor.zig", "readOption(cfg, \"trusted_text\", false));\n    result.max_container_bytes", "false);\n    result.max_container_bytes"),
    ("json.zig", "if (high and !self.trusted_text and !bulk.validUtf8(bytes)) return error.InvalidUtf8;", "if (high and !(self.trusted_text and false) and !bulk.validUtf8(bytes)) return error.InvalidUtf8;"),
    ("json.zig", "if (high and !self.trusted_text and !bulk.validUtf8(bytes)) return error.InvalidUtf8;", "if (high == !high and !self.trusted_text and !bulk.validUtf8(bytes)) return error.InvalidUtf8;"),
    ("json.zig", ".trusted_text = readLimitFlag(cfg, \"trusted_text\", false) },", ".trusted_text = false },"),
    ("json.zig", "    if (trusted) try writeQuoted(writer, value) else try writeEscapedString(writer, value);", "    _ = trusted;\n    try writeEscapedString(writer, value);"),
    ("json.zig", "try writeStringText(self.writer, value, readLimitFlag(self.cfg, \"trusted_text\", false));", "try writeStringText(self.writer, value, false);"),
    ("json.zig", ".trusted_text = readLimitFlag(self.cfg, \"trusted_text\", false), .canonical = canonical, .outer", ".trusted_text = false, .canonical = canonical, .outer"),
    ("json.zig", "    result.trusted_text = readLimitFlag(cfg, \"trusted_text\", false);", "    result.trusted_text = false;"),
    ("json.zig", "if (high and !bulk.validUtf8(self.input[start .. self.index - 1])) return error.InvalidUtf8;\n                    return;", "if (false and !bulk.validUtf8(self.input[start .. self.index - 1])) return error.InvalidUtf8;\n                    return;"),
    ("meta.zig", " and self.elem == null and self.validate == null;", " and self.validate == null;"),
    ("meta.zig", "    if (comptime fieldOverrideHas(cfg, field_name, \"elem\")) {", "    if (comptime false) {"),
    ("meta.zig", "    } else if (comptime @hasDecl(T, \"serde\") and fieldOverrideHas(T.serde, field_name, \"elem\")) {", "    } else if (comptime false) {"),
    ("meta.zig", "    if (comptime hasField(@TypeOf(attrs), \"elem\")) {\n        const elem = comptime boundsOf(@field(attrs, \"elem\"));\n        bounds.elem = &elem;\n    }\n    return bounds;", "    return bounds;"),
    ("meta.zig", "        if (comptime hasField(@TypeOf(attrs), option)) @field(bounds, option) = @field(attrs, option);", "        if (comptime hasField(@TypeOf(attrs), option) and !std.mem.eql(u8, option, \"min_len\")) @field(bounds, option) = @field(attrs, option);"),
    ("typed.zig", "    if (comptime bounds.elem == null) return deserializeIndexedValue(", "    if (comptime true) return deserializeIndexedValue("),
    ("typed.zig", "    deserializeBounded(s, T, elem.*, dest, allocator, deserializer, cfg, diagnostics, track_diagnostics, rc) catch |err| {", "    deserializeValue(s, T, dest, allocator, deserializer, cfg, diagnostics, track_diagnostics, rc) catch |err| {"),
    ("typed.zig", "                        if (!try deserializer.nextArrayItem()) return error.LengthMismatch;\n                        try growList(Out(info.child), allocator, &items, index, len);\n                        try deserializeElement(s, info.child, &items[index], allocator, deserializer, cfg, diagnostics, track_diagnostics, index, bounds, rc);", "                        if (!try deserializer.nextArrayItem()) return error.LengthMismatch;\n                        try growList(Out(info.child), allocator, &items, index, len);\n                        try deserializeIndexedValue(s, info.child, &items[index], allocator, deserializer, cfg, diagnostics, track_diagnostics, index, rc);"),
    ("typed.zig", "                    for (0..len) |index| {\n                        try growList(Out(info.child), allocator, &items, index, len);\n                        try deserializeElement(s, info.child, &items[index], allocator, deserializer, cfg, diagnostics, track_diagnostics, index, bounds, rc);", "                    for (0..len) |index| {\n                        try growList(Out(info.child), allocator, &items, index, len);\n                        try deserializeIndexedValue(s, info.child, &items[index], allocator, deserializer, cfg, diagnostics, track_diagnostics, index, rc);"),
    ("typed.zig", "try deserializeElement(s, info.child, slot, allocator, deserializer, cfg, diagnostics, track_diagnostics, items.items.len, bounds, rc);", "try deserializeIndexedValue(s, info.child, slot, allocator, deserializer, cfg, diagnostics, track_diagnostics, items.items.len, rc);"),
    ("cbor.zig", "                if (self.done) return error.UnexpectedEndOfInput;\n                const token = try d.readRaw(self.allocator);", "                const token = try d.readRaw(self.allocator);"),
    ("cbor.zig", "                const token = try d.readRaw(self.allocator);\n                self.done = d.stack_len == self.base;", "                const token = try d.readRaw(self.allocator);"),
    ("cbor.zig", "                    if (!try d.nextArrayItem()) {\n                        self.done = d.stack_len == self.base;\n                        return error.UnexpectedType;\n                    }", "                    if (!try d.nextArrayItem()) {\n                        return error.UnexpectedType;\n                    }"),
    ("cbor.zig", "                    if (!self.want_value[depth]) return error.UnexpectedType;\n                    self.want_value[depth] = false;", "                    self.want_value[depth] = false;"),
    ("cbor.zig", "                    if (!self.want_value[depth]) return error.UnexpectedType;\n                    self.want_value[depth] = false;\n                },\n            }\n            return (try d.readRaw(self.allocator)).bytes;", "                    if (!self.want_value[depth]) return error.UnexpectedType;\n                },\n            }\n            return (try d.readRaw(self.allocator)).bytes;"),
    ("json.zig", "                if (self.done) return error.UnexpectedEndOfInput;\n                const token = try d.readRaw(self.allocator);", "                const token = try d.readRaw(self.allocator);"),
    ("json.zig", "                const token = try d.readRaw(self.allocator);\n                self.done = d.stack_len == self.base;", "                const token = try d.readRaw(self.allocator);"),
    ("json.zig", "                    if (!try d.nextArrayItem()) {\n                        self.done = d.stack_len == self.base;\n                        return error.UnexpectedType;\n                    }", "                    if (!try d.nextArrayItem()) {\n                        return error.UnexpectedType;\n                    }"),
    ("json.zig", "                    if (!self.want_value[depth]) return error.UnexpectedType;\n                    self.want_value[depth] = false;", "                    self.want_value[depth] = false;"),
    ("json.zig", "                    if (!self.want_value[depth]) return error.UnexpectedType;\n                    self.want_value[depth] = false;\n                },\n            }\n            return (try d.readRaw(self.allocator)).bytes;", "                    if (!self.want_value[depth]) return error.UnexpectedType;\n                },\n            }\n            return (try d.readRaw(self.allocator)).bytes;"),
    ("typed.zig", "    if (comptime bounds.validate != null) try runValidate(Sink, bounds, if (comptime @hasDecl(Sink, \"fixed_regions\")) deserializer.allocator else allocator, token.bytes);\n", "    _ = bounds.validate;\n"),
    ("meta.zig", " and self.elem == null and self.validate == null;", " and self.elem == null;"),
    ("meta.zig", "const bound_options = .{ \"min_len\", \"max_len\", \"min\", \"max\", \"validate\", \"validate_bytes\" };", "const bound_options = .{ \"min_len\", \"max_len\", \"min\", \"max\" };"),
    ("wire.zig", "    if (address < base) return error.OffsetOutOfRange;\n", "    if (false) return error.OffsetOutOfRange;\n"),
    ("wire.zig", "    if (end > std.math.maxInt(u32)) return error.OffsetOutOfRange;\n", "    \n", "    const end = std.math.add(usize, offset, bytes.len) catch return error.OffsetOutOfRange;", "    const end = std.math.add(usize, offset, bytes.len) catch return error.OffsetOutOfRange; _ = &end;"),
    ("wire.zig", "    if (bytes.len == 0) return .{ .offset = 0, .len = 0 };\n    const address", "    const address"),
    ("wire.zig", "    if (span.len == 0) return &.{};\n", "    if (false) return &.{};\n"),
    ("wire.zig", "    return .{ .offset = bytes.offset, .len = @intCast(items.len) };", "    return bytes;"),
    ("wire.zig", "            dest.present = 1;\n            try toWireInto", "            dest.present = 2;\n            try toWireInto"),
    ("wire.zig", "                dest.tag = variantIndex(T, @tagName(tag));", "                dest.tag = 0;"),
    ("wire.zig", "        const tag = std.math.cast(@typeInfo(T).@\"enum\".tag_type, wire) orelse break :blk error.InvalidTag;", "        const tag: @typeInfo(T).@\"enum\".tag_type = @truncate(wire);"),
    ("wire.zig", "            break :blk error.InvalidTag;\n        },", "            break :blk @unionInit(T, @typeInfo(T).@\"union\".field_names[0], if (@typeInfo(T).@\"union\".field_types[0] == void) {} else undefined);\n        },"),
    ("wire.zig", "    deserializer.can_borrow_strings = true;\n    const value = try typed.deserializeInto(sink, T, arena.allocator(), &deserializer, serde_cfg);\n    try deserializer.finish();\n    return value;", "    const value = try typed.deserializeInto(sink, T, arena.allocator(), &deserializer, serde_cfg);\n    try deserializer.finish();\n    return value;"),
    ("wire.zig", "    const value = try typed.deserializeInto(sink, T, arena.allocator(), &deserializer, serde_cfg);\n    try deserializer.finish();\n    return value;", "    const value = try typed.deserializeInto(sink, T, arena.allocator(), &deserializer, serde_cfg);\n    return value;"),
    ("wire.zig", "                1 => try rebuild(Child, limited, bounds, counts, allocator, memory, wire.value),\n                else => error.InvalidTag,\n            };", "                else => try rebuild(Child, limited, bounds, counts, allocator, memory, wire.value),\n            };"),
    ("typed.zig", "    if (comptime hasHook(T, \"zerdeDecode\") or hasHook(T, \"zerdeEncode\")) return;\n", "    if (comptime false) return;\n"),
    ("cbor.zig", "            if (self.done or self.d.stack_len != self.base) return error.InvalidCborState;\n", "            _ = self.done;\n"),
    ("cbor.zig", "            const value = try typed.deserialize(T, allocator, self.d, serde_cfg);\n            self.done = self.d.stack_len == self.base;", "            const value = try typed.deserialize(T, allocator, self.d, serde_cfg);\n            _ = &self.done;"),
    ("json.zig", "            if (self.done or self.d.stack_len != self.base) return error.InvalidJsonState;\n", "            _ = self.done;\n"),
    ("json.zig", "            const value = try typed.deserialize(T, allocator, self.d, serde_cfg);\n            self.done = self.d.stack_len == self.base;", "            const value = try typed.deserialize(T, allocator, self.d, serde_cfg);\n            _ = &self.done;"),
    ("wire.zig", "        if (start & (alignment - 1) != 0) return error.OffsetOutOfRange;\n", "        if (start & (alignment - 1) != 0 and false) return error.OffsetOutOfRange;\n"),
    ("wire.zig", "            if (start >= low and end <= low + region.len) {", "            if (start >= low) {", "        const end = std.math.add(usize, start, length) catch return error.OffsetOutOfRange;", "        const end = std.math.add(usize, start, length) catch return error.OffsetOutOfRange; _ = &end;"),
    ("wire.zig", "            if (start >= low and end <= low + region.len) {", "            if (end <= low + region.len) {"),
    ("wire.zig", "            if (comptime isScalarList(Elem)) {\n                dest.*", "            if (comptime false) {\n                dest.*"),
    ("wire.zig", "    if (comptime isScalarList(Elem)) return source;", "    if (comptime false) return source;"),
    ("wire.zig", "    errdefer arena.end_index = mark;\n", "    _ = mark;\n"),
    ("wire.zig", "    defer arena.end_index = mark;\n    const value = try fromWire", "    _ = mark;\n    const value = try fromWire"),
    ("wire.zig", "        .@\"enum\" => dest.* = @intCast(@backingInt(value)),", "        .@\"enum\" => dest.* = @intCast(@as(i64, @intCast(@backingInt(value))) & 0x7f),"),
    ("wire.zig", "        for ([_]u16{ 8, 16, 32, 64 }) |bits| {", "        for ([_]u16{ 16, 32, 64 }) |bits| {"),
    ("wire.zig", "        const signed = low < 0;", "        const signed = false;"),
    ("wire.zig", "            break :blk .{ .scratch = @max(cbor.itemScratch(n, levels), json.itemScratch(n)), .validate = validate };", "            _ = levels;\n            break :blk .{ .scratch = cbor.itemScratch(n, 1), .validate = validate };"),
    ("bulk.zig", "    const special = (chunk == @as(Vector, @splat('\"'))) | (chunk == @as(Vector, @splat('\\\\'))) | (chunk < @as(Vector, @splat(0x20)));", "    const special = (chunk == @as(Vector, @splat('\"'))) | (chunk < @as(Vector, @splat(0x20)));"),
    ("bulk.zig", "    const special = (chunk == @as(Vector, @splat('\"'))) | (chunk == @as(Vector, @splat('\\\\'))) | (chunk < @as(Vector, @splat(0x20)));", "    const special = (chunk == @as(Vector, @splat('\"'))) | (chunk == @as(Vector, @splat('\\\\'))) | (chunk < @as(Vector, @splat(0x1f)));"),
    ("bulk.zig", "        if (mask != 0) return i + @ctz(mask);", "        if (mask != 0) return i + @ctz(mask) + 1;"),
    ("bulk.zig", "    if (note_high and @reduce(.Or, chunk >= @as(Vector, @splat(0x80)))) high.* = true;", "    if (note_high and @reduce(.Or, chunk >= @as(Vector, @splat(0x80))) and false) high.* = true;"),
    ("bulk.zig", "        if (i + short_width > bytes.len) return findSpecialBytes(note_high, bytes, i, high);", "        if (false) return findSpecialBytes(note_high, bytes, i, high);"),
    ("bulk.zig", "        if (vectorStep(short_width, note_high, bytes, i, high)) |at| return at;", "        _ = vectorStep(short_width, note_high, bytes, i, high);"),
    ("bulk.zig", "        i += short_width;\n    }\n    return @call(", "        i += short_width + 1;\n    }\n    return @call("),
    ("bulk.zig", "        if (note_high and word & highs != 0) high.* = true;", "        _ = 0;"),
    ("bulk.zig", "        if (note_high and c >= 0x80) high.* = true;", "        if (note_high and c == 0xff) high.* = true;"),
    ("bulk.zig", "        const spare = writer.buffer.len - writer.end;\n        if (spare >= escape.len) {", "        const spare = writer.buffer.len - writer.end;\n        if (spare > 0) {"),
    ("bulk.zig", "            writer.end += length;", "            writer.end += escape.len;"),
    ("bulk.zig", "            @memcpy(writer.buffer[writer.end..][0..escape.len], &escape);\n", "            _ = &escape;\n"),
    ("bulk.zig", "            return 6;\n        },\n    }\n    return 2;", "            return 5;\n        },\n    }\n    return 2;"),
    ("bulk.zig", "        if (spare >= escape.len) {", "        if (spare >= length) {"),
    ("json.zig", "            if (self.len > self.max) return error.StringTooLong;\n", ""),
    ("json.zig", "            if (max < saved) self.parser.max_string_len = max;\n            return read(self, allocator) catch |err| if (err == error.StringTooLong and max < saved) error.LengthOutOfBounds else err;", "            return read(self, allocator);", "        fn readWithin(self: *Self, allocator: Allocator, max: usize, comptime read: anytype) !StringToken {", "        fn readWithin(self: *Self, allocator: Allocator, max: usize, comptime read: anytype) !StringToken {\n            _ = max;"),
    ("json.zig", "                .base64, .base64url => std.math.add(usize, max / 3 * 4, 8) catch std.math.maxInt(usize),", "                .base64, .base64url => max,"),
    ("wire.zig", "            1 => true,\n            else => error.InvalidTag,\n        },", "            1 => true,\n            else => true,\n        },"),
    ("wire.zig", "        .bool => @intFromBool(value),", "        .bool => 1,"),
    ("wire.zig", "        .int, .float, .byte_array => true,\n        else => false,", "        .bool, .int, .float, .byte_array => true,\n        else => false,"),
    ("wire.zig", "        return .{ .fixed = a.fixed + b.fixed, .pool = @max(a.pool, b.pool) };", "        return .{ .fixed = a.fixed + b.fixed, .pool = a.pool + b.pool };"),
    ("wire.zig", "            own.lists.pool = listPerItem(items, @sizeOf(Wire(Elem)), @alignOf(Wire(Elem)), limits.strict) + element.lists.fixed;", "            own.lists.pool = listPerItem(items, @sizeOf(Wire(Elem)), @alignOf(Wire(Elem)), limits.strict);"),
    ("wire.zig", "                break :blk own.plus(element.times(n));", "                break :blk own.plus(element);"),
    ("wire.zig", "            const levels = @min(limits.max_depth -| (depth + 1), n / 4 + 1);", "            const levels: usize = 1;"),
    ("sizing.zig", "        total += capacity * size + alignment - 1;\n    }\n    return total + n * size + alignment - 1;", "        total += capacity * size + alignment - 1;\n    }\n    return total;"),
    ("wire.zig", "        text = @min(text, input);", "        text = @min(text, 2 * input);"),
    ("wire.zig", "        lists = @min(lists, per_item * budget);", "        _ = per_item;", "    var lists = if (cost.lists.pool == 0) cost.lists.fixed else cost.lists.total(bound(\"max_items\", limits.max_items, \"the items of the input\"));", "    const lists = if (cost.lists.pool == 0) cost.lists.fixed else cost.lists.total(bound(\"max_items\", limits.max_items, \"the items of the input\"));"),
    ("wire.zig", "        if (input.len > format_cfg.max_input_bytes) return error.InputTooLarge;", "        "),
    ("wire.zig", "fieldLimit(bounds, limits.max_string_len), what);", "fieldLimit(.{}, limits.max_string_len), what);"),
    ("wire.zig", "            break :blk .{ .text = .{ .fixed = n } };\n        },\n        .raw", "            break :blk .{ .text = .{ .fixed = n / 2 } };\n        },\n        .raw"),
    ("wire.zig", "        return .{ .fixed = a.fixed * n, .pool = a.pool };", "        return .{ .fixed = a.fixed, .pool = a.pool };", "    fn times(a: Amount, n: u64) Amount {", "    fn times(a: Amount, n: u64) Amount {\n        _ = n;"),
    ("wire.zig", "    const output = lists + text + defaults + check + (if (limits.copy) cost.validate else 0) + slack;", "    const output = lists + text + defaults + check + (if (limits.copy) cost.validate else 0) + slack * 0;"),
    ("wire.zig", "        .strict = has_mode and @field(format_cfg, \"mode\") == cbor.Mode.strict,", "        .strict = false,"),
    ("wire.zig", "    if (!strict) return growth(n, size, alignment);", "    if (!strict or strict) return growth(n, size, alignment);"),
    ("wire.zig", "    if (!strict) return growthPerItem(budget, size, alignment);", "    if (!strict or strict) return growthPerItem(budget, size, alignment);"),
    ("wire.zig", "        .text, .byte_string => blk: {\n            // A strict read has only definite strings, which it never rewrites: they are spans of the input.\n            if (limits.strict and (!limits.copy or limits.in_stream)) break :blk .{};", "        .text, .byte_string => blk: {"),
    ("wire.zig", "            if (limits.strict and (!limits.copy or limits.in_stream)) break :blk .{};\n            // A string with", "            if (limits.strict and (limits.copy or limits.in_stream)) break :blk .{};\n            // A string with"),
    ("wire.zig", "most.most(typedOwned(variant.type, variant.bounds, cfg, limits, depth + untagged.unionDepth(T)))", "most.most(typedOwned(variant.type, .{}, cfg, limits, depth + untagged.unionDepth(T)))"),
    ("typed.zig", "try deserializeFieldValue(s, FieldType, s.unionDest(T, name, dest, true), allocator, deserializer, cfg, diagnostics, track_diagnostics, name, meta.effectiveBounds(T, name, cfg), rc);", "try deserializeFieldValue(s, FieldType, s.unionDest(T, name, dest, true), allocator, deserializer, cfg, diagnostics, track_diagnostics, name, .{}, rc);"),
    ("reflect.zig", "                .bounds = meta.effectiveBounds(T, name, cfg),\n            };\n        }\n        const final = out;\n        return &final;\n    }\n}\n\n/// One value of an enum.", "                .bounds = .{},\n            };\n        }\n        const final = out;\n        return &final;\n    }\n}\n\n/// One value of an enum."),
    ("wire.zig", "    if (depth > limits.max_depth) return .{};\n    return switch (comptime reflect.kindOf(T)) {\n        .bool, .int, .float, .byte_array, .@\"enum\", .@\"packed\", .hook, .none => .{},", "    return switch (comptime reflect.kindOf(T)) {\n        .bool, .int, .float, .byte_array, .@\"enum\", .@\"packed\", .hook, .none => .{},"),
    ("wire.zig", "    return tighter(ownBound(bounds), limit);", "    return limit;", "fn fieldLimit(comptime bounds: meta.Bounds, limit: ?u64) ?u64 {", "fn fieldLimit(comptime bounds: meta.Bounds, limit: ?u64) ?u64 {\n    _ = bounds;"),
    ("wire.zig", "    if (a) |x| return if (b) |y| @min(x, y) else x;", "    if (a) |x| return x;"),
    ("cbor.zig", "                if (chunk.major != 3 or chunk.indefinite) return error.InvalidStringChunk;\n                if (chunk.value > self.max_string_len - total) return error.StringTooLong;\n                const raw = try self.takeBytes(chunk.value);\n                if (!self.trusted_text and !bulk.validUtf8(raw)) return error.InvalidUtf8;\n                total += raw.len;", "                if (chunk.indefinite) return error.InvalidStringChunk;\n                if (chunk.value > self.max_string_len - total) return error.StringTooLong;\n                const raw = try self.takeBytes(chunk.value);\n                if (!self.trusted_text and !bulk.validUtf8(raw)) return error.InvalidUtf8;\n                total += raw.len;"),
    ("cbor.zig", "                if (!long and length + raw.len <= cap) {", "                if (!long and length + raw.len < cap) {"),
    ("cbor.zig", "            return if (long) .long else .{ .text = buffer[0..length] };\n        }\n\n        /// The next key of a union's map", "            return .{ .text = buffer[0..length] };\n        }\n\n        /// The next key of a union's map"),
    ("cbor.zig", "if (header.major == 3 and !self.trusted_text and !bulk.validUtf8(raw)) return error.InvalidUtf8;\n            return raw;", "if (!self.trusted_text and !bulk.validUtf8(raw)) return error.InvalidUtf8;\n            return raw;"),
    ("cbor.zig", "                    self.index = resume_at;\n                    const token", "                    const token", "                    const resume_at = self.index;", "                    const resume_at = self.index; _ = &resume_at;"),
    ("json.zig", "                        if (total > self.max_string_len) return error.StringTooLong;\n                        return .{ .text = run };", "                        return .{ .text = run };"),
    ("json.zig", "                if (!self.long and self.length + bytes.len <= cap) {", "                if (!self.long and self.length + bytes.len < cap) {"),
    ("json.zig", "                    total += count;\n                    if (total > self.max_string_len) return error.StringTooLong;", "                    if (total > self.max_string_len) return error.StringTooLong;"),
    ("json.zig", "                } else self.long = true;", "                }"),
    ("json.zig", "            self.last_key = start;\n            return .unknown;", "            return .unknown;"),
    ("json.zig", "            parser.index = self.last_key;", "            parser.index = 0;"),
    ("typed.zig", "        .integer => |number| variantHasInteger(T, name, cfg, number),\n        else => false,\n    };", "        .integer => |number| variantHasInteger(T, name, cfg, number),\n        else => true,\n    };"),
    ("typed.zig", "            if (try nextUnionKey(deserializer, allocator, cap, &extra_buffer)) |extra| {\n                extra.deinit(allocator);\n                return error.LengthMismatch;\n            }", "            _ = &extra_buffer;"),
    ("cbor.zig", "            const refused = comptime meta.effectiveDenyUnknownFields(T, cfg) and meta.extrasField(T) == null;", "            const refused = false;"),
    ("cbor.zig", "                        if (refused) return .unknown;\n                        if (!self.trusted_text", "                        if (!self.trusted_text"),
    ("cbor.zig", "                    if (refused) return .unknown;\n                    self.index = resume_at;", "                    self.index = resume_at;"),
    ("cbor.zig", "                    if (refused) return .unknown;\n                    if (!self.isStrict()) try self.keys.append", "                    if (!self.isStrict()) try self.keys.append"),
    ("json.zig", "                    if (c == '\"') {\n                        if (total > self.max_string_len) return error.StringTooLong;\n                        return short.result();", "                    if (c == '\"') {\n                        return short.result();"),
    ("json.zig", "                        return short.result();", "                        return .{ .text = buffer[0..short.length] };"),
    ("wire.zig", "        try view.check();\n", "        _ = view;\n"),
    ("wire.zig", "        defer self.arena.end_index = mark;\n        const view", "        _ = mark;\n        const view"),
    ("wire.zig", "try toWireInto(T, true, allocator, self.base, value, dest);", "_ = self;\n        _ = allocator;\n        _ = value;\n        @memset(std.mem.asBytes(dest), 0);"),
    ("wire.zig", "            @memset(std.mem.asBytes(dest), 0);\n            dest.present = 1;", "            @memset(std.mem.asBytes(dest), 0);"),
    ("cbor.zig", "            // A strict read compares neighbours and keeps no record.\n            if (self.isStrict()) return;\n", ""),
    ("cbor.zig", "if (!self.isStrict()) try self.keys.append(self.allocator, .{ .kind = if (header.major == 0) .uint else .nint, .a = header.value });", "try self.keys.append(self.allocator, .{ .kind = if (header.major == 0) .uint else .nint, .a = header.value });"),
    ("cbor.zig", "        const may_be_strict = meta.hasField(Config, \"mode\");", "        const may_be_strict = false;"),
    ("cbor.zig", "        const counts_items = meta.hasField(Config, \"max_items\");", "        const counts_items = false;"),
    ("cbor.zig", "                if (isFloatZero(header)) self.zero_float = true;\n", ""),
    ("cbor.zig", "                        if (self.zero_float) return error.NonDeterministicEncoding;\n                        self.zero_float = outer;", "                        self.zero_float = outer;"),
    ("cbor.zig", "                        self.zero_float = outer;\n", "", "                        const outer = self.zero_float;", "                        const outer = self.zero_float; _ = &outer;"),
    ("cbor.zig", "            if (key.len == 3 and key[0] == 0xf9 and std.mem.readInt(u16, key[1..3], .big) & 0x7fff == 0) try noteZeroKey(&order.zeros, key);", ""),
    ("cbor.zig", "    if (zeros.* == 3) return error.DuplicateField;", "    if (zeros.* == 3 and false) return error.DuplicateField;"),
    ("cbor.zig", "    if (key.len != 3 or key[0] != 0xf9) return error.NonDeterministicEncoding;\n", ""),
    ("cbor.zig", "        if (isFloatZero(header)) zero.* = true;\n", ""),
    ("cbor.zig", "                    zero.* = zero.* or key_zero;\n", ""),
    ("cbor.zig", "                            if (key_zero) try noteZeroKey(&order.zeros, key);\n", ""),
    ("wire.zig", "            if (limits.strict) {\n                // A resumable read copies it, whole, into the output.\n                if (!limits.copy) break :blk .{ .validate = validate };", "            if (false) {\n                // A resumable read copies it, whole, into the output.\n                if (!limits.copy) break :blk .{ .validate = validate };"),
    ("wire.zig", "    var deserializer = try Format.sliceDeserializer(work.allocator(), input, format_cfg);\n    defer deserializer.deinit(work.allocator());", "    var deserializer = try Format.sliceDeserializer(arena.allocator(), input, format_cfg);\n    defer deserializer.deinit(arena.allocator());", "    work: *std.heap.FixedBufferAllocator,\n    base: usize,\n    input: []const u8,\n    comptime serde_cfg: anytype,\n    comptime format_cfg: anytype,\n) !Wire(T) {", "    work: *std.heap.FixedBufferAllocator,\n    base: usize,\n    input: []const u8,\n    comptime serde_cfg: anytype,\n    comptime format_cfg: anytype,\n) !Wire(T) {\n    _ = work;"),
    ("wire.zig", "    return .{ .value = value, .used = out.end_index };", "    return .{ .value = value, .used = 0 };"),
    ("wire.zig", ".scratch = @intCast(scratch) };", ".scratch = 0 };"),
    ("json.zig", "            if (measure.len >= 1 and measure.tail[1] == pad) length -= 1;\n", ""),
    ("json.zig", "            if (measure.len >= 2 and measure.tail[0] == pad) length -= 1;\n", ""),
    ("json.zig", "            if (self.at != self.dest.len) return error.InvalidBytes;\n", ""),
    ("json.zig", "                if (self.filled == self.chunk.len) try self.flush();", "                if (self.filled == self.chunk.len + 1) try self.flush();"),
    ("json.zig", "            if (plain.len > self.max_string_len) return error.StringTooLong;\n", ""),
    ("cbor.zig", "if (header.indefinite) _ = try self.measureChunks(header.major) else _ = try self.takeString(header);", "if (header.indefinite) _ = try self.measureChunks(header.major) else _ = try self.takeBytes(header.value);"),
    ("cbor.zig", "            while (self.index < end - 1) {", "            while (self.index < end) {"),
    ("cbor.zig", "                if (chunk.major != major or chunk.indefinite) return error.InvalidStringChunk;", "                if (chunk.indefinite) return error.InvalidStringChunk;"),
    ("cbor.zig", "        if (bytes.len > self.dst.len - self.out) return error.NoSpaceLeft;\n        @memcpy(self.dst[self.out..][0..bytes.len], bytes);", "        @memcpy(self.dst[self.out..][0..bytes.len], bytes);"),
    ("cbor.zig", "                    if (length - 1 > self.dst.len - self.out) return error.NoSpaceLeft;\n", ""),
    ("cbor.zig", "                if (length > 1) {\n                    if (length - 1", "                if (false) {\n                    if (length - 1"),
    ("cbor.zig", "            if (self.top == self.entries.len) return error.OutOfMemory;\n", ""),
    ("cbor.zig", "            if (try self.keyOrder(mine[at], entry) == .eq) return error.DuplicateField;", "            if (try self.keyOrder(mine[at], entry) == .eq and false) return error.DuplicateField;"),
    ("cbor.zig", "                    if (signs == 3) return error.DuplicateField;\n                },\n                else => {},", "                },\n                else => {},"),
    ("cbor.zig", "                4, 5 => return error.UnexpectedType,\n                6 => return error.UnexpectedTag,\n                // 0.0", "                // 0.0"),
    ("cbor.zig", "            6 => return error.UnexpectedTag,\n            else => switch (header.ai) {", "            6 => try self.item(index, depth),\n            else => switch (header.ai) {"),
    ("cbor.zig", "        if (depth >= max_nesting) return error.CborNestingTooDeep;\n        const base = self.top;", "        const base = self.top;"),
    ("cbor.zig", "                if (depth >= max_nesting) return error.CborNestingTooDeep;\n                if (!header.indefinite) {\n                    try self.putHead(4,", "                if (!header.indefinite) {\n                    try self.putHead(4,"),
    ("cbor.zig", "        std.sort.pdq(MapEntry, mine, self, entryLess);\n", ""),
    ("cbor.zig", "        return std.mem.order(u8, x.content, y.content);", "        return .eq;"),
    ("cbor.zig", "    if (index != bytes.len) return error.TrailingCharacters;\n    return dst[0..writer.out];", "    return dst[0..writer.out];"),
    ("cbor.zig", "    if (count > (input.len - index) / per_item) return error.UnexpectedEndOfInput;\n    return count;", "    _ = .{ input, index, per_item };\n    return count;"),
    ("cbor.zig", "            if (chunk.major != header.major or chunk.indefinite) return error.InvalidStringChunk;\n            if (chunk.value > self.input.len - cursor)", "            if (chunk.indefinite) return error.InvalidStringChunk;\n            if (chunk.value > self.input.len - cursor)"),
    ("cbor.zig", "            if (header.major == 3 and !bulk.validUtf8(raw)) return error.InvalidUtf8;\n            try self.put(raw);\n            index.* += raw.len;\n            return;", "            try self.put(raw);\n            index.* += raw.len;\n            return;"),
    ("cbor.zig", "            const chunk = try parseHeader(self.input, index);\n            const raw = self.input[index.*..][0..@intCast(chunk.value)];\n            if (header.major == 3 and !bulk.validUtf8(raw)) return error.InvalidUtf8;", "            const chunk = try parseHeader(self.input, index);\n            const raw = self.input[index.*..][0..@intCast(chunk.value)];"),
    ("cbor.zig", "                    try writePreferredFloat(&fixed, self.float(header));\n                    try self.put(fixed.buffered());", "                    try writePreferredFloat(&fixed, self.float(header));\n                    try self.put(&.{ 0xf9, 0, 0 });"),
    ("cbor.zig", "                joined_len = try self.joinKey(key, joined_len);", "                _ = try self.joinKey(key, joined_len);", "        var joined_len: usize = 0;", "        const joined_len: usize = 0;"),
    ("cbor.zig", "    if (bytes.len > std.math.maxInt(u32)) return error.InputTooLarge;\n    const skip", "    const skip"),
    ("typed.zig", "        if (self.depth == self.levels.len) return error.ResumeTooDeep;\n", ""),
    ("typed.zig", "        if (w.buffer.len - w.end < n) return error.WindowFull;", "        if (w.buffer.len - w.end < n / 2) return error.WindowFull;"),
    ("typed.zig", "    if (at.* < bytes.len) return error.WindowFull;\n}", "}"),
    ("typed.zig", "        if (level.phase == 1) {\n            try serializeValue(serializer, items[index]", "        if (true) {\n            try serializeValue(serializer, items[index]"),
    ("typed.zig", "                                if (level.phase == 1) {\n                                    if (level.flag) {", "                                if (true) {\n                                    if (level.flag) {"),
    ("typed.zig", "                        if (level.phase == 1) {\n                            try serializeValue(serializer, payload,", "                        if (true) {\n                            try serializeValue(serializer, payload,"),
    ("typed.zig", "                            if (!resumable or mine >= level.index) {", "                            if (true) {"),
    ("typed.zig", "    var index: usize = level.index;\n    while (index < items.len)", "    var index: usize = 0;\n    while (index < items.len)"),
    ("typed.zig", "    if (!level.entered) {\n        try reserveRoom(rc, atomic_room);\n        try serializer.beginArray(Child, items.len);", "    if (true) {\n        try reserveRoom(rc, atomic_room);\n        try serializer.beginArray(Child, items.len);"),
    ("typed.zig", "            if (!level.entered) {\n                try reserveRoom(rc, atomic_room);\n                if (@hasDecl(SerializerType, \"beginStructSized\"))", "            if (true) {\n                try reserveRoom(rc, atomic_room);\n                if (@hasDecl(SerializerType, \"beginStructSized\"))"),
    ("typed.zig", "                        if (level.phase == 0) {\n                            try reserveRoom(rc, keyRoom(key));", "                        if (true) {\n                            try reserveRoom(rc, keyRoom(key));"),
    ("typed.zig", "                                if (level.phase == 0) {\n                                    try reserveRoom(rc, keyRoom(", "                                if (true) {\n                                    try reserveRoom(rc, keyRoom("),
    ("typed.zig", "        if (level.phase == 0) {\n            try reserveRoom(rc, atomic_room);\n            try serializer.beginArrayItem(Child, index);", "        if (true) {\n            try reserveRoom(rc, atomic_room);\n            try serializer.beginArrayItem(Child, index);"),
    ("typed.zig", "    try serializer.endArray(Child, items.len);\n    level.* = .{};", "    try serializer.endArray(Child, items.len);"),
    ("typed.zig", "            try serializer.endStruct(T);\n            level.* = .{};", "            try serializer.endStruct(T);"),
    ("typed.zig", "                        try serializer.endStruct(T);\n                        level.* = .{};", "                        try serializer.endStruct(T);"),
    ("typed.zig", "    try @field(SerializerType, part)(serializer, bytes, &rc.leaf);\n    rc.leaf = .{};", "    try @field(SerializerType, part)(serializer, bytes, &rc.leaf);"),
    ("json.zig", "        if (room < 6) return error.WindowFull;", "        if (room < 5) return error.WindowFull;"),
    ("json.zig", "        if (!trusted and !bulk.validUtf8(value)) return error.InvalidUtf8;\n        if (w.buffer.len == w.end) return error.WindowFull;", "        if (w.buffer.len == w.end) return error.WindowFull;", "pub fn writeEscapedPart(w: *std.Io.Writer, value: []const u8, state: *typed.TextState, trusted: bool) !void {", "pub fn writeEscapedPart(w: *std.Io.Writer, value: []const u8, state: *typed.TextState, trusted: bool) !void {\n    _ = trusted;"),
    ("json.zig", "    if (w.buffer.len == w.end) return error.WindowFull;\n    w.buffer[w.end] = '\"';\n    w.end += 1;\n}\n\n/// Bytes as a JSON string", "    w.buffer[w.end] = '\"';\n    w.end += 1;\n}\n\n/// Bytes as a JSON string"),
    ("json.zig", "        const groups = @min(remaining / 3, room / 4);", "        const groups = @min(remaining / 3, room / 3);"),
    ("json.zig", "        } else if (remaining < 3 and room >= encoder.calcSize(remaining)) {", "        } else if (remaining < 3) {"),
    ("json.zig", "if (comptime canonical) try verifyCanonicalAt(value, self.stack_len) else try verifyText(value, self.stack_len);\n                state.started = true;", "if (comptime canonical) try verifyCanonicalAt(value, self.stack_len);\n                state.started = true;"),
    ("json.zig", "if (comptime canonical) try verifyCanonicalAt(value, self.stack_len) else try verifyText(value, self.stack_len);\n                state.started = true;", "try verifyText(value, self.stack_len);\n                state.started = true;"),
    ("cbor.zig", "            if (self.writer.buffer.len - self.writer.end < 9) return error.WindowFull;\n", ""),
    ("cbor.zig", "            if (!state.started) {\n                if (!readOption(self.cfg, \"trusted_text\", false) and !bulk.validUtf8(value)) return error.InvalidUtf8;", "            if (!state.started) {\n                if (false) return error.InvalidUtf8;"),
    ("cbor.zig", "            if (!state.started) {\n                try verifyItem(value, deterministic, self.normalizesZero(), self.depth);\n                state.started = true;\n            }\n            try typed.copyPart", "            if (!state.started) {\n                state.started = true;\n            }\n            try typed.copyPart"),
    ("resumable.zig", "            if (window.len < min_window) return error.WindowTooSmall;\n", ""),
    ("resumable.zig", "            if (self.finished) return .{ .len = 0, .done = true };\n", ""),
    ("resumable.zig", "            self.finished = true;\n", ""),
    ("resumable.zig", "                error.WindowFull => return .{ .len = writer.end, .done = false },", "                error.WindowFull => return .{ .len = writer.end, .done = true },"),
    ("cbor.zig", "        if (add > self.max_container_bytes -| used) return error.ContainerTooLarge;\n    }\n\n    pub fn writeNull", "    }\n\n    pub fn writeNull", "        const used = self.frames[self.depth - 1].buf.written().len;", "        const used = self.frames[self.depth - 1].buf.written().len; _ = &used;", "    fn room(self: *ValueWriter, add: usize) !void {", "    fn room(self: *ValueWriter, add: usize) !void {\n        _ = add;"),
    ("cbor.zig", "        if (self.depth == 0) return;\n        const used = self.frames[self.depth - 1].buf.written().len;", "        const used = self.frames[self.depth - 1].buf.written().len;"),
    ("cbor.zig", "try self.room(9 + value.len);\n        const out = self.sink();\n        encodeText", "const out = self.sink();\n        encodeText"),
    ("cbor.zig", "try self.parentRoom(9 + frame.buf.written().len);\n        const out = self.parentSink();\n        writeMajorValue(out, 4", "const out = self.parentSink();\n        writeMajorValue(out, 4"),
    ("cbor.zig", "        try self.parentRoom(9 + frame.buf.written().len);\n        const out = self.parentSink();\n        const body", "        const out = self.parentSink();\n        const body"),
    ("cbor.zig", "        if (self.depth <= 1) return;\n        const used = self.frames[self.depth - 2].buf.written().len;\n        if (add > self.max_container_bytes -| used) return error.ContainerTooLarge;", "        if (self.depth <= 1) return;", "    fn parentRoom(self: *ValueWriter, add: usize) !void {", "    fn parentRoom(self: *ValueWriter, add: usize) !void {\n        _ = add;"),
    ("cbor.zig", "    result.max_container_bytes = readOption(cfg, \"max_container_bytes\", std.math.maxInt(usize));\n", ""),
    ("json.zig", "            if (add > self.max_container_bytes -| used) return error.ContainerTooLarge;\n            return;", "            _ = used;\n            return;", "    fn roomAt(self: *ValueWriter, level: usize, add: usize) !void {", "    fn roomAt(self: *ValueWriter, level: usize, add: usize) !void {\n        _ = add;"),
    ("json.zig", "            if (self.frames[at - 1].kind != .object) continue;\n", ""),
    ("json.zig", "                try self.roomText(value, 3 + 1);\n", ""),
    ("json.zig", "try self.roomText(value, 1);\n        const out = self.sink();\n        writeStringText", "const out = self.sink();\n        writeStringText"),
    ("json.zig", "        try self.roomAt(self.depth - 1, body.len + entries.len + 2);\n", ""),
    ("json.zig", "    if (comptime meta.hasField(@TypeOf(cfg), \"max_container_bytes\")) result.max_container_bytes = @field(cfg, \"max_container_bytes\");\n", ""),
    ("json.zig", "        total += bulk.escapeInto(&escape, value[at]) - 1;", "        total += 0 * bulk.escapeInto(&escape, value[at]);"),
    ("json.zig", "            inline .base64, .base64url => |encoding| try self.room(base64Encoder(encoding).calcSize(value.len) + 3),", "            inline .base64, .base64url => |encoding| try self.room(0 * @intFromEnum(encoding)),"),
    ("cbor.zig", "        if (self.count == self.refs.len) return error.NoSpaceLeft;\n", ""),
    ("cbor.zig", "        if (address < self.base) return error.OffsetOutOfRange;\n", ""),
    ("cbor.zig", "        if (at > std.math.maxInt(u32) or offset > std.math.maxInt(u32) or bytes.len > std.math.maxInt(u32) - offset) return error.OffsetOutOfRange;\n", ""),
    ("cbor.zig", "            if (self.gather) |state| if (value.len >= state.min_len) return state.add(self.writer.end, value);\n            try self.writer.writeAll(value);\n        }\n\n        /// A byte string whose", "            if (self.gather) |state| if (value.len >= 0) return state.add(self.writer.end, value);\n            try self.writer.writeAll(value);\n        }\n\n        /// A byte string whose"),
    ("cbor.zig", "            if (self.gather) |state| if (value.len >= state.min_len) return state.add(self.writer.end, value);\n            try self.writer.writeAll(value);\n        }\n\n        /// `emitRaw` in pieces", "            try self.writer.writeAll(value);\n        }\n\n        /// `emitRaw` in pieces"),
    ("typed.zig", "                try emitText(serializer, rc, .bytes_inline, value[0..]);", "                try emitText(serializer, rc, .bytes, value[0..]);"),
    ("gather.zig", "        error.WriteFailed => return error.NoSpaceLeft,\n", "        error.WriteFailed => return err,\n"),
    ("gather.zig", "    if (gathered.len() > dst.len) return error.NoSpaceLeft;\n", ""),
    ("gather.zig", "        const bytes = try memory.bytesOf(.{ .offset = ref.offset, .len = ref.len });", "        const bytes = @as([*]const u8, @ptrFromInt(memory.base + ref.offset))[0..ref.len];"),
    ("number_text.zig", "            if (count != 0) pending_zeros += 1;", "            if (count != 0) pending_zeros += 0;"),
    ("number_text.zig", "        if (in_fraction) fraction_digits += 1;\n", "", "    var fraction_digits: i64 = 0;", "    const fraction_digits: i64 = 0;"),
    ("number_text.zig", "    if (count == 0) return 0;\n", ""),
    ("number_text.zig", "        value = @min(value * 10 + (text[at] - '0'), cap);", "        value = value * 10 + (text[at] - '0');", "    const cap = 1 << 50;", "    const cap = 1 << 50; _ = &cap;"),
    ("number_text.zig", "    return if (negative) -value else value;", "    return value;"),
    ("number_text.zig", "    if (scale < 0) return error.UnexpectedType;\n", ""),
    ("number_text.zig", "    if (@as(i64, @intCast(count)) + scale > max_digits - 1) return error.IntegerOverflow;\n", ""),
    ("number_text.zig", "        negative = text[at] == '-';", "        negative = false;"),
    ("number_text.zig", "    const scale = exponent - fraction_digits + @as(i64, @intCast(pending_zeros));", "    const scale = exponent - fraction_digits;"),
    ("typed.zig", "        if (deserializer.keysAscend()) return mergeStruct(", "        if (false) return mergeStruct("),
    ("typed.zig", "                            if (absent >= cursor) {", "                            if (true) {"),
    ("typed.zig", "        if (i < cursor) s.free(field_type, allocator, @field(dest.*, field_name), borrowed_strings);", "        if (false) s.free(field_type, allocator, @field(dest.*, field_name), borrowed_strings);", "    errdefer inline for (info.field_names, info.field_types, 0..) |field_name, field_type, i| {", "    errdefer inline for (info.field_names, info.field_types, 0..) |field_name, field_type, i| {\n        _ = i;"),
    ("typed.zig", "        if (i >= cursor) {\n            try fillField", "        if (false) {\n            try fillField"),
    ("typed.zig", "                if (meta.effectiveDenyUnknownFields(T, cfg)) return unknownField(allocator, deserializer, null, diagnostics, track_diagnostics);\n                try deserializer.skipValue(allocator);\n            },\n            .field_index => |field_index| {\n                inline for (info.field_names, info.field_types, 0..) |field_name, field_type, i| {\n                    if (field_index == i) {\n                        inline for (0..i)", "                try deserializer.skipValue(allocator);\n            },\n            .field_index => |field_index| {\n                inline for (info.field_names, info.field_types, 0..) |field_name, field_type, i| {\n                    if (field_index == i) {\n                        inline for (0..i)"),
    ("typed.zig", "if (!std.mem.lessThan(u8, before, key)) return .{ .field = name, .previous = previous_name };", "if (std.mem.lessThan(u8, key, before)) return .{ .field = name, .previous = previous_name };"),
    ("cbor.zig", "        pub fn keysAscend(self: *Self) bool {\n            return self.isStrict();", "        pub fn keysAscend(self: *Self) bool {\n            _ = self;\n            return true;"),
    ("meta.zig", "    if (comptime serdeHasField(T, name)) return @field(T.serde, name);\n", "", "fn callSiteFirst(comptime Option: type, comptime T: type, comptime cfg: anytype, comptime name: []const u8, comptime default: Option) Option {", "fn callSiteFirst(comptime Option: type, comptime T: type, comptime cfg: anytype, comptime name: []const u8, comptime default: Option) Option {\n    _ = T;"),
    ("typed.zig", "            try checkLength(bounds, count);\n            try items.ensureTotal", "            try items.ensureTotal"),
    ("typed.zig", "            .eq => return error.DuplicateField,\n            // A strict CBOR read refuses", "            .eq => {},\n            // A strict CBOR read refuses"),
    ("typed.zig", "    if (unsorted) try sortEntries(s, Out(Entry), items.items);\n", ""),
    ("typed.zig", "s.textOf(item.key)) == .eq) return error.DuplicateField;", "s.textOf(item.key)) == .eq and false) return error.DuplicateField;"),
    ("typed.zig", "        var owned = !borrowed_strings and !token.allocated;", "        var owned = false;"),
    ("sorted.zig", "    if (a.len != b.len) return std.math.order(a.len, b.len);\n", ""),
    ("sorted.zig", "                    .lt => low = middle + 1,\n                    .gt => high = middle,", "                    .lt => low = middle + 1,\n                    .gt => high = middle + 1,"),
    ("cbor.zig", "            return if (frame.indefinite) null else frame.remaining;", "            return null;", "        pub fn objectLen(self: *Self) ?usize {\n            const frame = self.current();", "        pub fn objectLen(self: *Self) ?usize {\n            const frame = self.current(); _ = &frame;"),
    ("typed.zig", "        if (items.items.len >= bounds.max_len) return error.LengthOutOfBounds;\n        const key: []const u8", "        const key: []const u8"),
    ("typed.zig", "    if (comptime @hasDecl(@TypeOf(deserializer.*), \"nextSortedKey\")) return deserializer.nextSortedKey(allocator);\n", ""),
    ("number_text.zig", "    const cap = 1 << 50;", "    const cap = 1_000_000;"),
    ("json.zig", "if (k <= point and point <= 21) {", "if (k <= point and point <= 22) {"),
    ("json.zig", "} else if (-6 < point and point <= 0) {", "} else if (-7 < point and point <= 0) {"),
    ("json.zig", "        if (exponent > 0) {\n            buffer[length] = '+';", "        if (exponent > 1000) {\n            buffer[length] = '+';"),
    ("chunk.zig", "if (total > self.maxInputBytes()) return error.InputTooLarge;", ""),
    ("chunk.zig", "if (items > self.maxItems()) return error.TooManyItems;", "_ = 0;", "        fn refuseHead(self: *const Self, header: Header, items: usize) !void {", "        fn refuseHead(self: *const Self, header: Header, items: usize) !void {\n            _ = items;", "        fn refuseHead(self: *const Self, header: Header, items: usize) !void {", "        fn refuseHead(self: *const Self, header: Header, items: usize) !void {\n            _ = self;"),
    ("chunk.zig", "if (header.major == 6) return error.UnexpectedTag;", "_ = 0;"),
    ("chunk.zig", "try cbor.checkDeterministicHead(header);", "if (header.indefinite) return error.NonDeterministicEncoding;\n            if (header.major == 7 and !cbor.isPreferredFloat(header)) return error.NonDeterministicEncoding;"),
    ("chunk.zig", "try cbor.checkDeterministicHead(header);", "if (header.indefinite or !cbor.isShortestHead(header)) return error.NonDeterministicEncoding;"),
    ("chunk.zig", "            self.index += from_chunk;\n            self.pending_len = 0;", "            self.index += from_chunk;"),
    ("chunk.zig", "                self.pending_len += rest.len;\n                self.index = self.chunk.len;\n                return error.NeedMore;", "                self.pending_len += rest.len;\n                return error.NeedMore;"),
    ("chunk.zig", "if (count > left / per) return error.UnexpectedEndOfInput;", "_ = left;"),
    ("chunk.zig", "if (count * per > self.maxItems() - self.items) return error.TooManyItems;", "_ = 0;"),
    ("chunk.zig", "            if (self.open >= self.maxDepth()) return error.CborNestingTooDeep;\n            self.open += 1;\n            return count;", "            self.open += 1;\n            return count;"),
    ("chunk.zig", "return if (own_max < configured) error.LengthOutOfBounds else error.StringTooLong;", "return error.StringTooLong;"),
    ("chunk.zig", "if (header.value > @min(own_max, configured)) return", "if (header.value > configured) return"),
    ("chunk.zig", "if (header.value > self.maxInputBytes() - @min(self.position, self.maxInputBytes())) return error.UnexpectedEndOfInput;", "_ = 0;"),
    ("chunk.zig", "                        if (self.open >= self.maxDepth()) return error.CborNestingTooDeep;\n                        if (count > 0) {", "                        if (count > 0) {"),
    ("chunk.zig", "                scan.open -= 1;\n                self.open -= 1;", "                scan.open -= 1;", "        fn itemDone(self: *Self, scan: anytype) bool {", "        fn itemDone(self: *Self, scan: anytype) bool {\n            _ = self;"),
    ("chunk.zig", "if (needed > self.cap) return error.LengthOutOfBounds;", "_ = 0;"),
    ("chunk.zig", "                    if (scan.body > 0) return error.NeedMore;\n                    if (self.itemDone(scan)) return;", "                    if (self.itemDone(scan)) return;"),
    ("chunk.zig", "                21 => true,", "                21 => false,"),
    ("cbor.zig", "1 => .{ .integer = -@as(i128, @intCast(header.value)) - 1 },", "1 => .{ .integer = -@as(i128, @intCast(header.value)) },"),
    ("chunk.zig", "            if (header.major != major) return error.UnexpectedType;\n            const count", "            const count", "        fn beginContainer(self: *Self, comptime major: u8, comptime per: usize) !usize {", "        fn beginContainer(self: *Self, comptime major: u8, comptime per: usize) !usize {\n            _ = major;"),
    ("chunk.zig", "            if (header.major != major) return error.UnexpectedType;\n            return self.stringLen(header, own_max);", "            return self.stringLen(header, own_max);", "        pub fn beginString(self: *Self, comptime major: u8, own_max: usize) !usize {", "        pub fn beginString(self: *Self, comptime major: u8, own_max: usize) !usize {\n            _ = major;"),
    ("chunk.zig", "if (header.major == 6) return error.UnexpectedTag;\n            return cbor.headerKind(header);", "return cbor.headerKind(header);"),
    ("cbor.zig", "if (cfg.refuse_non_finite and exponent_all_ones) return error.NonFiniteFloat;", "if (exponent_all_ones) return error.NonFiniteFloat;"),
    ("typed_resume.zig", "    if (major == 3 and !deserializer.trustedText() and !bulk.validUtf8(bytes)) return error.InvalidUtf8;\n    try typed.checkLength(bounds, bytes.len);", "    try typed.checkLength(bounds, bytes.len);"),
    ("typed_resume.zig", "    try typed.checkLength(bounds, bytes.len);\n    return bytes;", "    return bytes;"),
    ("typed_resume.zig", "if (len != N) return error.LengthMismatch;", "_ = len;"),
    ("typed_resume.zig", "    try cbor.verifyStrict(rc.scan.buf[0..rc.scan.filled], !deserializer.trustedText());\n", ""),
    ("typed_resume.zig", "    try typed.checkLength(bounds, rc.scan.filled);\n", ""),
    ("typed_resume.zig", ".cap = @min(bounds.max_len, deserializer.maxStringLen(), deserializer.inputLeft())", ".cap = @min(deserializer.maxStringLen(), deserializer.inputLeft())"),
    ("typed_resume.zig", ".cap = @min(bounds.max_len, deserializer.maxStringLen(), deserializer.inputLeft())", ".cap = @min(bounds.max_len, deserializer.maxStringLen())"),
    ("typed_resume.zig", "    if (check_text and !deserializer.trustedText() and !bulk.validUtf8(bytes)) return error.InvalidUtf8;", "    "),
    ("typed_resume.zig", "if (check_text and !deserializer.trustedText() and !leaf.utf8.feed(piece)) return error.InvalidUtf8;", ""),
    ("typed_resume.zig", "if (check_text and !deserializer.trustedText() and unfinished) return error.InvalidUtf8;", "_ = unfinished;"),
    ("typed_resume.zig", ".string => if (comptime meta.effectiveEnumRepr(T, cfg) == .integer) return error.UnexpectedType,", ".string => {},"),
    ("typed.zig", "orelse return error.InvalidEnumTag;\n    const value = std.enums.fromInt(T, cast_tag) orelse return error.InvalidEnumTag;", "orelse unreachable;\n    const value = std.enums.fromInt(T, cast_tag) orelse return error.InvalidEnumTag;"),
    ("typed_resume.zig", "if (count == 0) return error.LengthMismatch;", ""),
    ("typed_resume.zig", "if (!integer_keys) return error.UnexpectedType;\n                level.phase = 4;", "level.phase = 4;", "    const integer_keys = comptime typed.unionHasIntegerKeys(T, info, cfg);", "    const integer_keys = comptime typed.unionHasIntegerKeys(T, info, cfg); _ = &integer_keys;"),
    ("typed_resume.zig", "if (key == .other) return error.UnexpectedType;", "_ = 0;"),
    ("typed_resume.zig", "if (!matched) return error.InvalidEnumTag;\n        level.phase = 2;", "level.phase = 2;"),
    ("typed_resume.zig", "if (level.count != 1) return error.LengthMismatch;", "_ = 0;"),
    ("typed_resume.zig", "if (FieldType != void and matches) {\n                matched = true;\n                level.pick = index;", "if (matches) {\n                matched = true;\n                level.pick = index;", "        inline for (info.field_names, info.field_types, 0..) |name, FieldType, index| {", "        inline for (info.field_names, info.field_types, 0..) |name, FieldType, index| {\n            _ = FieldType;"),
    ("typed_resume.zig", "if (level.index > 0 and rank < level.cursor) return if (rank + 1 == level.cursor) error.DuplicateField else error.NonDeterministicEncoding;", "if (level.index > 0 and rank < level.cursor) return error.NonDeterministicEncoding;"),
    ("typed_resume.zig", "if (level.index > 0 and rank < level.cursor) return", "if (false) return"),
    ("typed_resume.zig", "if (level.missing) return error.MissingField;", "_ = 0;"),
    ("typed_resume.zig", "        error.MissingField => level.missing = true,\n        else => return err,", "        error.MissingField => return err,\n        else => return err,"),
    ("typed_resume.zig", "if (level.index == 0) return error.UnknownField;", ""),
    ("typed_resume.zig", "        .lt => error.UnknownField,", "        .lt => error.NonDeterministicEncoding,"),
    ("typed_resume.zig", ".other => |major| return if (major > prior[0] >> 5) error.UnknownField else error.NonDeterministicEncoding,", ".other => return error.UnknownField,"),
    ("typed_resume.zig", "        const len = try deserializer.beginArrayLen();\n        try typed.checkLength(bounds, len);", "        const len = try deserializer.beginArrayLen();"),
    ("typed_resume.zig", "if (try deserializer.beginArrayLen() != info.len) return error.LengthMismatch;", "_ = try deserializer.beginArrayLen();"),
    ("typed_resume.zig", "        const count = try deserializer.beginMapLen();\n        try typed.checkLength(bounds, count);", "        const count = try deserializer.beginMapLen();"),
    ("sorted.zig", "        .eq => return error.DuplicateField,\n        .gt => return error.NonDeterministicEncoding,", "        .eq => {},\n        .gt => return error.NonDeterministicEncoding,"),
    ("sorted.zig", "        .eq => return error.DuplicateField,\n        .gt => return error.NonDeterministicEncoding,", "        .eq => return error.DuplicateField,\n        .gt => {},"),
    ("typed_resume.zig", "if (level.index > 0) try sorted.checkNext(level.prev, key);", "if (false) try sorted.checkNext(level.prev, key);"),
    ("resumable.zig", ".done => return if (bytes.len != 0) self.fail(error.TrailingCharacters) else true,", ".done => return true,"),
    ("resumable.zig", "if (!self.reader.atEnd()) return self.fail(error.TrailingCharacters);", "_ = 0;"),
    ("resumable.zig", "return wrapFrames(T) + depth * mostFrames(T, cfg, &.{});", "return wrapFrames(T) + depth;", "fn frameCount(comptime T: type, comptime cfg: anytype, comptime depth: usize) usize {", "fn frameCount(comptime T: type, comptime cfg: anytype, comptime depth: usize) usize {\n    _ = cfg;"),
    ("resumable.zig", "const own: usize = if (nested or absent) 1 else 0;", "const own: usize = 0;", "                    const absent = @typeInfo(FieldType) == .optional and meta.effectiveOptionalPolicy(T, name, cfg) == .absent;", "                    const absent = @typeInfo(FieldType) == .optional and meta.effectiveOptionalPolicy(T, name, cfg) == .absent; _ = &absent;", "                    const nested = typed.isNestedOptional(FieldType);", "                    const nested = typed.isNestedOptional(FieldType); _ = &nested;"),
    ("resumable.zig", "comptime path: []const type) usize {\n    @setEvalBranchQuota(1_000_000);\n    inline for (path) |Seen| if (Seen == T) return 0;\n    const inner = path ++ &[_]type{T};\n    return comptime blk: {\n        var longest", "comptime path: []const type) usize {\n    @setEvalBranchQuota(1_000_000);\n    inline for (path) |Seen| if (Seen == T and false) return 0;\n    const inner = path ++ &[_]type{T};\n    return comptime blk: {\n        var longest"),
    ("resumable.zig", "comptime path: []const type) usize {\n    @setEvalBranchQuota(1_000_000);\n    inline for (path) |Seen| if (Seen == T) return 0;\n    const inner = path ++ &[_]type{T};\n    return comptime blk: {\n        var most", "comptime path: []const type) usize {\n    @setEvalBranchQuota(1_000_000);\n    inline for (path) |Seen| if (Seen == T and false) return 0;\n    const inner = path ++ &[_]type{T};\n    return comptime blk: {\n        var most"),
    ("bulk.zig", "            if (self.len < need) return true;", "            if (false) return true;"),
    ("bulk.zig", "            if (need > back + 1) end = rest.len - 1 - back;", "            _ = need;", "        var end = rest.len;", "        const end = rest.len;"),
    ("bulk.zig", "            if (!std.unicode.utf8ValidateSlice(self.tail[0..need])) return false;\n", ""),
    ("bulk.zig", "        return self.len == 0;", "        return true;", "    pub fn done(self: Utf8Stream) bool {", "    pub fn done(self: Utf8Stream) bool {\n        _ = self;"),
    ("cbor.zig", "try requireAscending(input[order.start..order.end], key, check != .write);", "try requireAscending(input[order.start..order.end], key, false);"),
    ("cbor.zig", "try checkString(input, index, header, check != .read_trusted),", "try checkString(input, index, header, true),"),
    ("wire.zig", "            dest.tag = variantIndex(T, name);\n        }\n        return &@field(dest.payload, name);", "        }\n        return &@field(dest.payload, name);"),
    ("wire.zig", "                if (!limits.copy) break :blk .{ .validate = validate };\n                break :blk .{ .text", "                break :blk .{ .text"),
    ("wire.zig", "break :blk .{ .text = .{ .fixed = bound(@typeName(T), fieldLimit(bounds, limits.max_string_len), \"a raw item\") }, .validate = validate };", "break :blk .{ .validate = validate };"),
    ("wire.zig", "            if (limits.strict and (!limits.copy or limits.in_stream)) break :blk .{};\n            // A string with an escape", "            if (limits.strict and !limits.copy) break :blk .{};\n            // A string with an escape"),
    ("wire.zig", "            if (limits.strict and (!limits.copy or limits.in_stream)) break :blk .{};\n            // A string with", "            if (!limits.copy or limits.in_stream) break :blk .{};\n            // A string with"),
    ("wire.zig", "std.mem.eql(u8, field.name, \"key\")) adjusted.in_stream = false;", "std.mem.eql(u8, field.name, \"key\")) adjusted.in_stream = true;"),
    ("wire.zig", "        if (end > std.math.maxInt(u32)) return error.OffsetOutOfRange;\n        return .{ .offset = @intCast(start)", "        _ = end;\n        return .{ .offset = @intCast(start)"),
    ("typed_resume.zig", "if (major == 3 and !deserializer.trustedText() and !leaf.utf8.feed(piece)) return error.InvalidUtf8;\n        leaf.at += piece.len;\n    }\n    const start", "leaf.at += piece.len;\n    }\n    const start"),
    ("typed_resume.zig", "    if (unfinished) return error.InvalidUtf8;\n    try typed.checkLength(bounds, len);\n    dest.* = try s.span", "    _ = unfinished;\n    try typed.checkLength(bounds, len);\n    dest.* = try s.span"),
    ("typed_resume.zig", "    try typed.checkLength(bounds, len);\n    dest.* = try s.span", "    dest.* = try s.span"),
    ("typed_resume.zig", "leaf.start = deserializer.streamPosition();", "leaf.start = 0;"),
    ("typed_resume.zig", "    if (comptime !@TypeOf(rc.*).positions) {", "    if (comptime true) {"),
    ("wire.zig", "return .{ .value = value, .used = self.arena.end_index };", "return .{ .value = value, .used = 0 };"),
    ("typed.zig", "    const first = level.phase == 0;\n    if (first) {", "    const first = true;\n    if (first) {"),
    ("typed.zig", "        if (level.phase == 0) {\n            if (try deserializer.peekKind() == .null) return refuseNull(FieldType, cfg, field_name, deserializer, diagnostics, track_diagnostics);", "        if (true) {\n            if (try deserializer.peekKind() == .null) return refuseNull(FieldType, cfg, field_name, deserializer, diagnostics, track_diagnostics);"),
    ("typed.zig", "        const inner = s.someDest(FieldType, dest, level.phase == 0);", "        const inner = s.someDest(FieldType, dest, true);"),
    ("typed.zig", "errdefer for (dest[0..initialized]) |item| s.free(info.child, allocator, item, borrowed_strings);", "errdefer for (dest[0..0]) |item| s.free(info.child, allocator, item, borrowed_strings);"),
    ("resumable.zig", "if (depth > 0 and map[depth - 1] and key[depth - 1] and header.major != 3) return error.UnexpectedType;", "_ = 0;"),
    ("resumable.zig", "if (!std.math.isFinite(cbor.floatValue(header))) return error.NonFiniteFloat;", "if (false) return error.NonFiniteFloat;"),
    ("resumable.zig", "if (text_bytes and header.major == 2 and", "if (text_bytes and header.major == 3 and"),
    ("resumable.zig", "        key[top] = false;\n        return;", "        key[top] = false;"),
    ("resumable.zig", "                try cbor.verifyStrict(stored, true);\n                try checkRenderable", "                try checkRenderable"),
    ("resumable.zig", "if (window.len < min_window) return error.WindowTooSmall;\n            if (!self.checked)", "if (!self.checked)"),
    ("resumable.zig", "                        try serializer.endMapKey();\n                        top.phase = 3;", "                        top.phase = 3;"),
    ("resumable.zig", "if (kind == .key) self.levels[self.depth - 1].phase = 2 else self.valueDone();", "_ = kind;\n                    self.valueDone();"),
    ("json.zig", "pub fn endMapKey(self: *Self) !void {\n            try self.writer.writeByte(':');", "pub fn endMapKey(self: *Self) !void {\n            _ = self;"),
    ("typed.zig", "                    if (level.phase == 1) {\n                        try emitText(serializer, rc, .string, entry.key);\n                        level.phase = 2;\n                    }", "                    if (level.phase == 1) {\n                        level.phase = 2;\n                    }"),
    ("typed.zig", "if (index > 0) try sorted.checkNext(value.entries[index - 1].key, entry.key);", "if (false) try sorted.checkNext(value.entries[index - 1].key, entry.key);"),
    ("typed.zig", "                    level.index = @intCast(index + 1);\n                }\n                try reserveRoom(rc, atomic_room);\n                try serializer.endStruct(T);", "                }\n                try reserveRoom(rc, atomic_room);\n                try serializer.endStruct(T);"),
    ("typed.zig", "    if (index != info.len) return error.LengthMismatch;\n}", "}"),
    ('bson.zig', 'pub fn nextSortedKey(self: *Self, allocator: Allocator) !?StringToken {\n            _ = allocator;', 'pub fn nextSortedKey(self: *Self, allocator: Allocator) !?StringToken {\n            _ = try allocator.dupe(u8, "k");'),
    ('bson.zig', 'pub fn readString(self: *Self, allocator: Allocator) !StringToken {\n            _ = allocator;', 'pub fn readString(self: *Self, allocator: Allocator) !StringToken {\n            _ = try allocator.dupe(u8, "k");'),
    ('document.zig', 'pub fn nextObjectField(self: *Self, allocator: Allocator) !?StringToken {\n            _ = allocator;', 'pub fn nextObjectField(self: *Self, allocator: Allocator) !?StringToken {\n            _ = try allocator.dupe(u8, "k");'),
    ("document.zig", "if (token.allocated and self.borrowStrings()) return", "if (token.allocated and self.borrowStrings() and false) return"),
    ("document.zig", "const key = (try self.nextKey()) orelse return null;\n            return try self.handOut(allocator, key);", "const key = (try self.nextKey()) orelse return null;\n            _ = allocator;\n            return .{ .bytes = key.bytes, .allocated = false };"),
    ("document.zig", "if (token.bytes.len > cap) .long else", "if (token.bytes.len > cap) .{ .text = token.bytes[0..cap] } else"),
    ('zon_read.zig', 'try self.checkLiteral(ast, ast_node, ZonGen.parseStrLit(&ast, ast_node, &discard.writer) catch unreachable);\n                return .long;', '_ = ZonGen.parseStrLit(&ast, ast_node, &discard.writer) catch unreachable;\n                return .long;'),
    ('zon_read.zig', 'var fixed: std.Io.Writer = .fixed(buffer);', 'var fixed: std.Io.Writer = .fixed(buffer[0..cap -| 1]);'),
    ('zon_read.zig', 'switch (try self.readStringShort(cap, &buffer)) {', 'switch (blk2: {\n                        _ = &buffer;\n                        break :blk2 typed.ShortText{ .text = (try self.readString(self.allocator)).bytes };\n                    }) {'),
    ('msgpack.zig', 'fn readStringLike(self: *Self, allocator: Allocator, len: usize) !StringToken {\n            _ = allocator;', 'fn readStringLike(self: *Self, allocator: Allocator, len: usize) !StringToken {\n            _ = try allocator.dupe(u8, "k");'),
    ('zon_read.zig', 'pub fn nextObjectField(self: *Self, allocator: Allocator) !?StringToken {\n            _ = allocator;', 'pub fn nextObjectField(self: *Self, allocator: Allocator) !?StringToken {\n            _ = try allocator.dupe(u8, "k");'),
    ("json.zig", "        if (self.max_container_bytes == std.math.maxInt(usize)) return;\n        try self.room(escapedLen(value) + extra);", "        try self.room(escapedLen(value) + extra);"),
    ("json.zig", ".string => try self.roomText(value, 1),", ".string => try self.room(escapedLen(value) + 1),"),
    ("json.zig", "try self.roomText(value, 3 + 1);", "try self.room(escapedLen(value) + 3 + 1);"),
    ("json.zig", "try self.roomText(value, 1);\n        const out = self.sink();\n        writeStringText", "try self.room(escapedLen(value) + 1);\n        const out = self.sink();\n        writeStringText"),
    ("json.zig", "            try self.repeats.add(self.allocator, .{ .literal = self.input[start..self.parser.index], .escaped = key.allocated });\n", "            _ = start;\n"),
    ("json.zig", ".escaped = key.allocated });", ".escaped = false });"),
    ("json.zig", "    if (!a.escaped and !b.escaped) return", "    if (!a.escaped or !b.escaped) return"),
    ("json.zig", "                if (std.unicode.utf16IsHighSurrogate(first)) {\n                    scan.index += 2; // the `\\u` of the low half", "                if (false) {\n                    scan.index += 2; // the `\\u` of the low half"),
    ("repeat.zig", "            defer self.keys.items.len = first;\n", ""),
    ("repeat.zig", "            std.sort.pdq(Key, names, {}, struct {", "            if (false) std.sort.pdq(Key, names, {}, struct {"),
    ("repeat.zig", "if (order(names[before], name) == .eq) return error.DuplicateField;", "if (order(names[before], name) == .gt) return error.DuplicateField;"),
    ("cbor.zig", "if (cfg.refuse_negative_zero and isNegativeZero(header)) return error.NegativeZero;", "if (false) return error.NegativeZero;"),
    ("cbor.zig", "        25 => header.value == 0x8000,\n", "        25 => false,\n"),
    ("cbor.zig", "        26 => header.value == 0x8000_0000,\n", "        26 => false,\n"),
    ("cbor.zig", "        27 => header.value == 0x8000_0000_0000_0000,\n", "        27 => false,\n"),
    ("chunk.zig", "try cbor.checkFloatHeader(Config, self.cfg, header);", "_ = .{ self, header };"),
    ("cbor.zig", "            const written = if (self.normalizesZero()) unsignedZero(value) else value;\n", "            const written = value;\n"),
    ("cbor.zig", "            return readOption(self.cfg, \"normalize_negative_zero\", false);", "            _ = self;\n            return false;"),
    ("cbor.zig", "try verifyItem(value, deterministic, self.normalizesZero(), self.depth);\n            if (self.gather", "try verifyItem(value, deterministic, false, self.depth);\n            if (self.gather"),
    ("cbor.zig", "try verifyItem(value, deterministic, self.normalizesZero(), self.depth);\n                state.started = true;", "try verifyItem(value, deterministic, false, self.depth);\n                state.started = true;"),
    ("cbor.zig", "if (bytes.len != 0) try verifyItem(bytes, deterministic, self.normalizesZero(), self.depth);", "if (bytes.len != 0) try verifyItem(bytes, deterministic, false, self.depth);"),
    ("cbor.zig", ".normalize_zero = self.normalizesZero(), .outer = self.depth };", ".normalize_zero = false, .outer = self.depth };"),
    ("cbor.zig", "        const written = if (self.normalize_zero) unsignedZero(value) else value;\n        if (self.deterministic) try self.put(", "        const written = value;\n        if (self.deterministic) try self.put("),
    ("cbor.zig", "try verifyItem(bytes, self.deterministic, self.normalize_zero, self.outer + self.depth);", "try verifyItem(bytes, self.deterministic, false, self.outer + self.depth);"),
    ("cbor.zig", "    result.normalize_zero = readOption(cfg, \"normalize_negative_zero\", false);\n", ""),
    ("cbor.zig", "const written = if (self.normalize_zero) unsignedZero(value) else value;\n        const out = self.sink();", "const written = value;\n        const out = self.sink();"),
    ("cbor.zig", "canonicalizeItem(self.allocator, bytes, self.normalize_zero, self.depth)", "canonicalizeItem(self.allocator, bytes, false, self.depth)"),
    ("cbor.zig", "try validateItem(self.allocator, bytes, self.normalize_zero, self.depth);", "try validateItem(self.allocator, bytes, false, self.depth);"),
    ("cbor.zig", ".{ .refuse_negative_zero = refuse_zero });", ".{});\n    _ = refuse_zero;"),
    ("cbor.zig", "return canonicalizeItem(allocator, bytes, readOption(cfg, \"normalize_negative_zero\", false), 0);", "\n    return canonicalizeItem(allocator, bytes, false, 0);"),
    ("cbor.zig", ".unsigned_zero = readOption(cfg, \"normalize_negative_zero\", false) };", ".unsigned_zero = false };\n    "),
    ("cbor.zig", "if (self.canon_zero) unsignedZero(floatValue(header)) else floatValue(header)", "floatValue(header)"),
    ("cbor.zig", "try writePreferredFloat(&fixed, self.float(header));\n                    try self.put(fixed.buffered());", "try writePreferredFloat(&fixed, floatValue(header));\n                    try self.put(fixed.buffered());"),
    ("cbor.zig", "try writePreferredFloat(&fixed, self.float(header));\n                    image.head_len = fixed.end;", "try writePreferredFloat(&fixed, floatValue(header));\n                    image.head_len = fixed.end;"),
    ("cbor.zig", "    if (refuse_zero and isNegativeZero(header)) return error.NegativeZero;\n    switch (header.major) {", "    switch (header.major) {"),
    ("cbor.zig", "    return if (value == 0) 0 else value;", "    return value;"),
    ("typed.zig", "if (readsStrict(deserializer)) return error.NonDeterministicEncoding;", "if (readsStrict(deserializer) and false) return error.NonDeterministicEncoding;"),
    ("json.zig", "                    '}' => {\n                        try self.repeats.close(frame.keys);\n", "                    '}' => {\n"),
    ("json.zig", "                try self.repeats.add(self.allocator, recordedKey(literal));\n", "                _ = literal;\n"),
    ("msgpack.zig", "            try self.repeats.add(self.allocator, .{ .text = token.bytes });\n", ""),
    ("msgpack.zig", "                try self.repeats.close(frame.keys);\n                _ = self.pop();\n                return false;", "                _ = self.pop();\n                return false;"),
    ("msgpack.zig", "            frame.remaining -= 1;\n            return true;", "            return true;"),
    ("msgpack.zig", "                try self.repeats.add(self.allocator, .{ .text = key });\n", ""),
    ("msgpack.zig", "try self.repeats.add(self.allocator, key);", "_ = key;"),
    ("msgpack.zig", "try self.skipOne(depth);\n                    return .{ .other = self.input[start..self.index] };", "try self.skipOne(depth);\n                    _ = start;\n                    return .{ .other = &.{} };"),
    ("msgpack.zig", "                    try self.repeats.close(first);\n", "                    _ = first;\n"),
    ("msgpack.zig", ".array => {\n                    if (depth >= self.stack.len) return error.MsgpackNestingTooDeep;", ".array => {"),
    ("msgpack.zig", ".map => {\n                    if (depth >= self.stack.len) return error.MsgpackNestingTooDeep;", ".map => {"),
    ("bson.zig", "            try self.repeats.add(self.allocator, token.bytes);\n", ""),
    ("bson.zig", "                try self.repeats.close(frame.keys);\n", ""),
    ("bson.zig", "                try self.repeats.add(self.allocator, key);\n            }\n            return .unknown;", "            }\n            return .unknown;"),
    ("bson.zig", "try self.checkText(key);\n                            try self.repeats.add(self.allocator, key);", "try self.checkText(key);"),
    ("bson.zig", "if (document) try self.repeats.close(first);", "_ = first;"),
    ("bson.zig", "if (self.index + 1 != end or self.input[self.index] != 0x00) return error.InvalidDocumentTerminator;", "if (false) return error.InvalidDocumentTerminator;"),
    ("bson.zig", "                    if (depth >= self.stack.len) return error.BsonNestingTooDeep;\n", ""),
    ("bson.zig", "if (self.index != end) return error.InvalidDocumentLength;", "if (self.index != end and false) return error.InvalidDocumentLength;"),
    ("bson.zig", "                else => return error.UnsupportedBsonType,\n            }\n        }\n\n        fn skipBytes", "                else => {},\n            }\n        }\n\n        fn skipBytes"),
    # a packed struct is one integer
    ("meta.zig", "if (field_bits != 0) return false;", "if (false) return false;"),
    ("meta.zig", "if (std.enums.fromInt(FieldType, @as(enum_info.tag_type, @bitCast(field_bits))) == null) return false;", "if (false) return false;"),
    ("meta.zig", "if (!bitsDefined(FieldType, field_bits)) return false;", "if (false) return false;"),
    ("meta.zig", ".@\"struct\" => if (isPacked(FieldType)) checkPacked(FieldType),", ".@\"struct\" => {},"),
    ("meta.zig", ".@\"union\" => @compileError(\"a packed union has no checked form", ".@\"union\" => if (false) @compileError(\"a packed union has no checked form"),
    ("meta.zig", ".int => if (isTargetSized(FieldType)) {", ".int => if (false) {"),
    ("meta.zig", "if (comptime serdeHasField(T, option)) {", "if (false) {"),
    ("typed.zig", "    if (comptime meta.isPacked(T)) {\n        try reserveRoom(rc, atomic_room);", "    if (false) {\n        try reserveRoom(rc, atomic_room);"),
    ("typed.zig", "    if (comptime meta.isPacked(T)) {\n        dest.* = try s.scalar(T, try meta.packedFromInt(", "    if (false) {\n        dest.* = try s.scalar(T, try meta.packedFromInt("),
    ("typed.zig", "meta.PackedInt(T), deserializer)));\n        try s.check(T, allocator, dest);", "meta.PackedInt(T), deserializer)));"),
    ("typed.zig", "if (comptime meta.isPacked(T)) @compileError(\"bounds do not apply to a packed struct", "if (false) @compileError(\"bounds do not apply to a packed struct"),
    ("reflect.zig", "else if (meta.isPacked(T)) .@\"packed\" else .@\"struct\",", "else .@\"struct\","),
    ("wire.zig", "if (backing.bits <= bits) return @Int(backing.signedness, bits);", "if (true) return @Int(backing.signedness, bits);"),
    ("wire.zig", "const bits = std.math.cast(meta.PackedInt(T), wire) orelse break :blk error.InvalidValue;", "const bits: meta.PackedInt(T) = @truncate(wire);"),
    ("wire.zig", "            .@\"packed\" => @intCast(meta.packedToInt(T, value)),\n            else => value,", "            else => value,"),
    ("wire.zig", ".int, .float, .byte_array => true,", ".int, .float, .byte_array, .@\"packed\" => true,"),
    ("toml.zig", "info.layout != .@\"packed\",", "true,"),
    ("yaml.zig", ".@\"struct\" => meta.isPacked(T),", ".@\"struct\" => false,"),
    ("msgpack.zig", "if (comptime !meta.isPacked(T)) return false;", "if (comptime meta.isPacked(T)) return false;"),
    ("resumable.zig", "if (typed.isRaw(T) or T == typed.ByteString or meta.isPacked(T)) break :blk 0;\n                for (info.field_types) |FieldType| longest", "if (typed.isRaw(T) or T == typed.ByteString) break :blk 0;\n                for (info.field_types) |FieldType| longest"),
    ("resumable.zig", ".@\"struct\" => if (typed.isRaw(T) or T == typed.ByteString or meta.isPacked(T)) 0 else 1,", ".@\"struct\" => if (typed.isRaw(T) or T == typed.ByteString) 0 else 1,"),
    # the arena a check needs
    ("wire.zig", "const output = lists + text + defaults + check + (if (limits.copy) cost.validate else 0) + slack;", "const output = lists + text + defaults + check * 0 + (if (limits.copy) cost.validate else 0) + slack;"),
    ("wire.zig", "most = listsOf(cost, limits, true) + defaultsOf(cost, limits);", "most = 0;\n                _ = cost;"),
    ("wire.zig", "if (comptime @hasDecl(T, \"check\") and holdsStreamText(T, cfg, limits, depth)) {", "if (false) {"),
    ("wire.zig", ".text, .byte_string => true,\n        .list => holdsStreamText(", ".text, .byte_string => false,\n        .list => holdsStreamText("),
    ("wire.zig", "                if (@hasDecl(T, \"zerde_sorted_entry\") and std.mem.eql(u8, field.name, \"key\")) continue;\n", ""),
    ("wire.zig", ".list => holdsStreamText(@typeInfo(T).pointer.child, cfg, limits, depth + 1),", ".list => false,"),
    ("wire.zig", ".array => holdsStreamText(@typeInfo(T).array.child, cfg, limits, depth + 1),", ".array => false,"),
    ("wire.zig", ".optional => holdsStreamText(@typeInfo(T).optional.child, cfg, limits, depth),", ".optional => false,"),
    ("wire.zig", "if (holdsStreamText(field.type, cfg, limits, depth + 1)) break :blk true;", "if (false) break :blk true;"),
    ("wire.zig", "if (variant.type != void and holdsStreamText(variant.type, cfg, limits, depth + untagged.unionDepth(T))) break :blk true;", "if (false) break :blk true;", "        .@\"union\" => blk: {\n            for (reflect.variants(T, cfg)) |variant| {", "        .@\"union\" => blk: {\n            for (reflect.variants(T, cfg)) |variant| {\n                _ = variant;"),
    ("wire.zig", ".list => checkBytes(@typeInfo(T).pointer.child, cfg, limits, depth + 1),", ".list => 0,"),
    ("wire.zig", ".array => checkBytes(@typeInfo(T).array.child, cfg, limits, depth + 1),", ".array => 0,"),
    ("wire.zig", ".optional => checkBytes(@typeInfo(T).optional.child, cfg, limits, depth),", ".optional => 0,"),
    ("wire.zig", "if (!field.extras) most = @max(most, checkBytes(field.type, cfg, limits, depth + 1));", "_ = field;"),
    ("wire.zig", "if (variant.type != void) most = @max(most, checkBytes(variant.type, cfg, limits, depth + untagged.unionDepth(T)));", "_ = variant;", "        .@\"union\" => blk: {\n            var most: u64 = 0;", "        .@\"union\" => blk: {\n            const most: u64 = 0;"),
    ("wire.zig", "    if (depth > limits.max_depth) return 0;\n    return switch (comptime reflect.kindOf(T)) {\n        .list => checkBytes(", "    return switch (comptime reflect.kindOf(T)) {\n        .list => checkBytes("),
    ("wire.zig", "    if (depth > limits.max_depth) return .{};\n    return switch (comptime reflect.kindOf(T)) {\n        .bool, .int, .float, .byte_array, .@\"enum\", .@\"packed\", .text,", "    return switch (comptime reflect.kindOf(T)) {\n        .bool, .int, .float, .byte_array, .@\"enum\", .@\"packed\", .text,"),
    ("wire.zig", "            if (comptime isScalarList(Elem)) break :blk .{};\n            const elem_bounds: meta.Bounds = if (bounds.elem) |elem| elem.* else .{};\n            const element = rebuildOwned(", "            const elem_bounds: meta.Bounds = if (bounds.elem) |elem| elem.* else .{};\n            const element = rebuildOwned("),
    ("wire.zig", ".array => rebuildOwned(@typeInfo(T).array.child, .{}, cfg, limits, depth + 1).times(@typeInfo(T).array.len),", ".array => rebuildOwned(@typeInfo(T).array.child, .{}, cfg, limits, depth + 1),"),
    ("wire.zig", ".optional => rebuildOwned(@typeInfo(T).optional.child, bounds, cfg, limits, depth),", ".optional => .{},"),
    ("wire.zig", "            if (comptime typed.isSortedMap(T)) break :blk rebuildOwned([]const T.Entry, bounds, cfg, limits, depth -| 1);\n", ""),
    ("wire.zig", "total = total.plus(rebuildOwned(field.type, field_bounds, cfg, limits, depth + 1));", "total = total.most(rebuildOwned(field.type, field_bounds, cfg, limits, depth + 1));"),
    ("wire.zig", "if (variant.type != void) most = most.most(rebuildOwned(variant.type, variant.bounds, cfg, limits, depth + untagged.unionDepth(T)));", "if (variant.type != void) most = most.plus(rebuildOwned(variant.type, variant.bounds, cfg, limits, depth + untagged.unionDepth(T)));"),
    # the arena of encode
    ("wire.zig", "if (source.len > bounds.max_len) return error.LengthOutOfBounds;", "if (false) return error.LengthOutOfBounds;"),
    ("wire.zig", "if (counts.items > budget) return error.TooManyItems;", "if (counts.items > budget + 1) return error.TooManyItems;"),
    ("wire.zig", "            counts.items += source.len;", "            counts.items += 0;"),
    ("wire.zig", "        if (comptime !isScalarList(Elem)) {\n            counts.items", "        if (comptime true) {\n            counts.items"),
    ("wire.zig", "if (counts.depth > L.limits.max_depth) return", "if (counts.depth > L.limits.max_depth + 1) return"),
    ("wire.zig", "if (comptime L.format == cbor) error.CborNestingTooDeep else error.JsonNestingTooDeep;", "if (comptime L.format != cbor) error.CborNestingTooDeep else error.JsonNestingTooDeep;"),
    ("wire.zig", "    counts.depth -= 1;\n}", "    _ = counts;\n}"),
    ("wire.zig", "            try enter(limited, counts);\n            defer leave(counts);\n            break :blk try rebuildList(", "            break :blk try rebuildList("),
    ("wire.zig", "            try enter(limited, counts);\n            defer leave(counts);\n            var out: T = undefined;\n            typed.setSentinel", "            var out: T = undefined;\n            typed.setSentinel"),
    ("wire.zig", "                try enter(limited, counts);\n                defer leave(counts);\n                break :blk .{ .entries", "                break :blk .{ .entries"),
    ("wire.zig", "const counted = comptime !isSortedEntry(T);", "const counted = true;"),
    ("wire.zig", "            if (counted) try enter(limited, counts);\n            defer if (counted) leave(counts);", "            defer if (counted) leave(counts);"),
    ("wire.zig", "(if (std.mem.eql(u8, name, \"value\")) bounds else .{})", "(if (std.mem.eql(u8, name, \"value\")) meta.Bounds{} else .{})"),
    ("wire.zig", "else if (limited) |L| meta.effectiveBounds(T, name, L.serde) else .{};", "else .{};"),
    ("wire.zig", "                    if (counted) try enter(limited, counts);\n                    defer if (counted) leave(counts);\n                    const payload_bounds", "                    _ = counted;\n                    const payload_bounds"),
    ("wire.zig", "const payload_bounds: meta.Bounds = comptime if (limited) |L| meta.effectiveBounds(T, name, L.serde) else .{};", "const payload_bounds: meta.Bounds = .{};"),
    ("wire.zig", "    _ = comptime encodeArenaSize(Format, T, serde_cfg, read_cfg);\n    const mark", "    const mark"),
    ("wire.zig", "try fromWire(T, Limited(Format, serde_cfg, read_cfg), arena.allocator(), memory, wire);", "try fromWire(T, null, arena.allocator(), memory, wire);"),
    ("wire.zig", "break :blk rebuildOwned([]const T.Entry, bounds, cfg, limits, depth -| 1);", "break :blk rebuildOwned([]const T.Entry, bounds, cfg, limits, depth);"),
    ("wire.zig", "break :blk checkBytes([]const T.Entry, cfg, limits, depth -| 1);", "break :blk checkBytes([]const T.Entry, cfg, limits, depth);"),
    ("wire.zig", "break :blk holdsStreamText([]const T.Entry, cfg, limits, depth -| 1);", "break :blk holdsStreamText([]const T.Entry, cfg, limits, depth);"),
    ("wire.zig", "const field_bounds = if (comptime isSortedEntry(T) and std.mem.eql(u8, field.name, \"value\")) bounds else field.bounds;", "const field_bounds = field.bounds;"),
    # a Raw validator under a wire read
    ("typed.zig", "        if (comptime @hasDecl(Sink, \"fixed_regions\")) {\n            @compileError(\"a validator under a wire read", "        if (false) {\n            @compileError(\"a validator under a wire read", "pub fn runValidate(comptime Sink: type, comptime bounds: meta.Bounds, allocator: Allocator, bytes: []const u8) anyerror!void {", "pub fn runValidate(comptime Sink: type, comptime bounds: meta.Bounds, allocator: Allocator, bytes: []const u8) anyerror!void {\n    _ = Sink;"),
    ("typed.zig", "    defer allocator.free(block);\n    var fixed", "    var fixed"),
    ("typed.zig", "    try validate(fixed.allocator(), bytes);", "    _ = &fixed;\n    try validate(allocator, bytes);"),
    ("typed.zig", "const block = try allocator.alloc(u8, size);", "const block = try allocator.alloc(u8, size + 1);"),
    ("typed.zig", "if (comptime @hasDecl(Sink, \"fixed_regions\")) deserializer.allocator else allocator, token.bytes);", "allocator, token.bytes);"),
    ("typed_resume.zig", "    if (comptime bounds.validate != null) try typed.runValidate(Sink, bounds, allocator, bytes);\n", "", "pub fn raw(comptime Sink: type, comptime T: type, allocator: Allocator, deserializer: anytype, comptime bounds: meta.Bounds, rc: anytype) anyerror![]const u8 {", "pub fn raw(comptime Sink: type, comptime T: type, allocator: Allocator, deserializer: anytype, comptime bounds: meta.Bounds, rc: anytype) anyerror![]const u8 {\n    _ = Sink;"),
    ("wire.zig", "    pub const fixed_regions = true;\n", ""),
    ("wire.zig", "const validate: u64 = if (bounds.validate != null) bounds.validate_bytes orelse 0 else 0;", "const validate: u64 = 0;"),
    ("wire.zig", "const scratch = cost.scratch + if (limits.copy) 0 else cost.validate;", "const scratch = cost.scratch;"),
    ("wire.zig", "        var out = a.most(b);", "        var out = a;"),
    ("wire.zig", "            .validate = @max(a.validate, b.validate),\n            .list_size = @max(a.list_size, b.list_size),\n            .list_align = @max(a.list_align, b.list_align),\n        };\n    }\n};", "            .validate = a.validate,\n            .list_size = @max(a.list_size, b.list_size),\n            .list_align = @max(a.list_align, b.list_align),\n        };\n    }\n};"),
    ("json.zig", "            _ = allocator;\n            self.parser.skipWhitespace();\n            const start = self.parser.index;\n            try self.skipValue(self.allocator);", "            self.parser.skipWhitespace();\n            const start = self.parser.index;\n            try self.skipValue(allocator);"),
    ("json.zig", "return sizing.growth(n / 4 + 1, @sizeOf(RecordedKey), @alignOf(RecordedKey)) + n;", "return sizing.growth(n / 4 + 1, @sizeOf(RecordedKey), @alignOf(RecordedKey));"),
    ("json.zig", "    return object + itemScratch(n);", "    _ = n;\n    return object;"),
    ("cbor.zig", "return itemScratch(n, @min(max_nesting, n / 4 + 1));", "return itemScratch(n, 1);"),
    ("cbor.zig", "return object + itemScratch(n, @min(limit(cfg, \"max_depth\", max_nesting), n / 4 + 1)) + n;", "return object + itemScratch(n, @min(limit(cfg, \"max_depth\", max_nesting), n / 4 + 1));"),
    ("cbor.zig", "    if (readOption(cfg, \"mode\", Mode.lenient) == .strict) return object;", "    if (false) return object;"),
    ("cbor.zig", "return @max(sizing.growth(n / 2 + 8, @sizeOf(KeyRecord), @alignOf(KeyRecord)), sizing.growth(n * levels, 1, 1));", "_ = levels;\n    return sizing.growth(n / 2 + 8, @sizeOf(KeyRecord), @alignOf(KeyRecord));"),
    ("meta.zig", ".@\"enum\" => |enum_info| if (isTargetSized(enum_info.tag_type)) {", ".@\"enum\" => |enum_info| if (false and isTargetSized(enum_info.tag_type)) {"),
    ("wire.zig", "    if (in_stream) comptime assertStreamChecks(T, serde_cfg, limits, 0);\n", ""),
    ("wire.zig", "    if (in_stream) comptime assertStreamChecks(T, serde_cfg, limitsOf(cbor, cbor_cfg), 0);\n", ""),
    ("wire.zig", ".list => assertStreamChecks(@typeInfo(T).pointer.child, cfg, limits, depth + 1),", ".list => {},"),
    ("wire.zig", ".array => assertStreamChecks(@typeInfo(T).array.child, cfg, limits, depth + 1),", ".array => {},"),
    ("wire.zig", ".optional => assertStreamChecks(@typeInfo(T).optional.child, cfg, limits, depth),", ".optional => {},"),
    ("wire.zig", "return assertStreamChecks([]const T.Entry, cfg, limits, depth -| 1);", "return assertStreamChecks([]const T.Entry, cfg, limits, depth);"),
    ("wire.zig", "                assertStreamChecks(field.type, cfg, limits, depth + 1);\n", ""),
    ("wire.zig", "if (variant.type != void) assertStreamChecks(variant.type, cfg, limits, depth + untagged.unionDepth(T));", "_ = variant;"),
    ("wire.zig", "    if (depth > limits.max_depth) return;\n    switch (comptime reflect.kindOf(T)) {\n        .list => assertStreamChecks", "    switch (comptime reflect.kindOf(T)) {\n        .list => assertStreamChecks"),
    ("wire.zig", "break :blk own.plus(.{ .lists = .{ .pool = element.lists.pool }, .list_size = element.list_size, .list_align = element.list_align });", "break :blk own.plus(.{ .lists = .{ .pool = element.lists.pool } });"),
    ("wire.zig", "                .validate = element.validate,\n                .list_size = element.list_size,\n                .list_align = element.list_align,\n", ""),
    ("wire.zig", "                .validate = element.validate,\n                .list_size = element.list_size,", "                .list_size = element.list_size,"),
    ("wire.zig", "                .list_size = element.list_size,\n                .list_align = element.list_align,\n            });", "                .list_size = element.list_size,\n            });"),
    ("typed.zig", "if (d.detail != .none or d.location.offset != null) return;", "if (false) return;"),
    ("typed.zig", "if (expected.contains(kind)) return;", "_ = expected.contains(kind);"),
    ("typed.zig", "        diagnostics.?.unwindField(field_name);\n    }\n    return error.UnexpectedType;", "        _ = field_name;\n    }\n    return error.UnexpectedType;"),
    ("diagnostic.zig", "if (self.path_len == self.path.len) {", "if (false) {"),
    ("diagnostic.zig", "if (self.location.offset) |offset| {\n            // The typed layer", "if (@as(?usize, null)) |offset| {\n            // The typed layer"),
    ("json.zig", "    if (number.is_float) return .float;", "    _ = number.is_float;"),
    ("json.zig", "    parser.consumeLiteral(text) catch return null;", "    parser.consumeLiteral(text) catch {};"),
    ("cbor.zig", ".number => if (header.major == 7) .float else .integer,", ".number => .integer,"),
    ("typed.zig", "    d.location.offset = at;", "    d.location.offset = null;"),
    ("typed.zig", "if (!deserializer.valueAt(at).tagged) return;", "_ = deserializer.valueAt(at).tagged;"),
    ("typed.zig", "if (array.sentinel()) |end| end == 0 else false", "true"),
    ("cbor.zig", "const tagged = first.major == 6;", "const tagged = first.major == 5;"),
    ("cbor.zig", "        /// A string literal (a pointer to a `u8` array ending in a 0 sentinel) is text, as a `[]const u8` is.\n        pub const writes_literals_as_text = true;\n", ""),
    # allowed_tags, allowed_key_kinds, allowed_simple_values
    ("cbor.zig", "if (restricts_tags and header.major == 6) try checkTagHeader(Config, self.cfg, header);", "_ = restricts_tags;"),
    ("cbor.zig", "for (list) |allowed| if (allowed == tag) return;", "for (list) |allowed| if (allowed != tag) return;"),
    ("cbor.zig", "inline for (list) |allowed| if (@as(u64, allowed) == tag) return;", "inline for (list) |allowed| if (@as(u64, allowed) != tag) return;"),
    ("cbor.zig", "    return error.UnexpectedTag;\n}\n\n/// What a read refuses in the simple value", "    return;\n}\n\n/// What a read refuses in the simple value"),
    ("cbor.zig", ".optional => if (list) |some| return tagListed(some, header.value) else return,", ".optional => if (list) |some| return tagListed(some, header.value) else return error.UnexpectedTag,"),
    ("cbor.zig", ".optional => return if (list) |some| kindsOf(Kind, some) else all_kinds,", ".optional => return if (list) |some| kindsOf(Kind, some) else 0,"),
    ("cbor.zig", "for (list) |kind| mask |= @as(u16, 1) << @backingInt(@as(Kind, kind));", "for (list) |kind| mask = @as(u16, 1) << @backingInt(@as(Kind, kind));"),
    ("cbor.zig", "inline for (list) |kind| mask |= @as(u16, 1) << @backingInt(@as(Kind, kind));", "inline for (list) |kind| mask = @as(u16, 1) << @backingInt(@as(Kind, kind));"),
    ("cbor.zig", "return (mask >> @backingInt(kind)) & 1 != 0;", "_ = .{ mask, kind };\n    return true;"),
    ("cbor.zig", "        0 => .unsigned,\n        1 => .negative,", "        0 => .negative,\n        1 => .unsigned,"),
    ("cbor.zig", "        2 => .bytes,\n        3 => .text,", "        2 => .text,\n        3 => .bytes,"),
    ("cbor.zig", "        4 => .array,\n        5 => .map,", "        4 => .map,\n        5 => .array,"),
    ("cbor.zig", "            25, 26, 27 => .float,\n            else => .simple,", "            25, 26, 27 => .simple,\n            else => .float,"),
    ("cbor.zig", "        6 => .tagged,", "        6 => .simple,"),
    ("cbor.zig", "while (header.major == 6 and header.value == self_described_tag) header = try parseHeader(input, cursor);", "if (header.major == 6 and header.value == self_described_tag) header = try parseHeader(input, cursor);"),
    ("cbor.zig", "if (restricts_keys) try checkKeyKindHeader(self.key_kinds, header);", "_ = .{ self, header };"),
    ("cbor.zig", "                3 => {\n                    try self.checkKeyKind(header);\n                    if (!header.indefinite) {", "                3 => {\n                    if (!header.indefinite) {"),
    ("cbor.zig", "                    try self.checkKeyKind(header);\n                    const value: i128", "                    const value: i128"),
    ("cbor.zig", "                3 => {\n                    try self.checkKeyKind(header);\n                    const key = try self.shortAfter", "                3 => {\n                    const key = try self.shortAfter"),
    ("cbor.zig", "                    try self.checkKeyKind(header);\n                    try self.orderFrameKey(start);\n                    return .{ .integer", "                    try self.orderFrameKey(start);\n                    return .{ .integer"),
    ("cbor.zig", "            try self.checkKeyKind(header);\n            const token = try self.finishString(allocator, header);", "            const token = try self.finishString(allocator, header);"),
    ("cbor.zig", "try self.checkSimple(header);\n            if (header.major != 7 or header.ai != 22)", "if (header.major != 7 or header.ai != 22)"),
    ("cbor.zig", "try self.checkSimple(header);\n            if (header.major != 7) return error.UnexpectedType;\n            return switch", "if (header.major != 7) return error.UnexpectedType;\n            return switch"),
    ("cbor.zig", "if (header.major == 7) try self.checkSimple(header);", ""),
    ("cbor.zig", "if (restricts_simple) try checkSimpleHeader(self.simple_kinds, header);", "_ = .{ self, header };"),
    ("cbor.zig", "if (header.major != 7) return;\n    const kind: SimpleKind", "const kind: SimpleKind"),
    ("cbor.zig", "        25, 26, 27 => return,\n        20, 21 => .boolean,", "        25, 26, 27 => .unassigned,\n        20, 21 => .boolean,"),
    ("cbor.zig", "        20, 21 => .boolean,\n        22 => .null_value,", "        20 => .boolean,\n        21 => .undefined_value,\n        22 => .null_value,"),
    ("cbor.zig", "        22 => .null_value,\n        23 => .undefined_value,", "        22 => .boolean,\n        23 => .undefined_value,"),
    ("cbor.zig", "        23 => .undefined_value,\n        else => .unassigned,", "        23 => .unassigned,\n        else => .unassigned,"),
    ("cbor.zig", "        else => .unassigned,\n    };\n    if (!kindAllowed(mask, kind)) return error.UnexpectedToken;", "        else => .undefined_value,\n    };\n    if (!kindAllowed(mask, kind)) return error.UnexpectedToken;"),
    ("cbor.zig", "if (!kindAllowed(mask, kind)) return error.UnexpectedToken;", "_ = .{ mask, kind };"),
    ("cbor.zig", ".strict = readOption(cfg, \"mode\", Mode.lenient) == .strict,\n                .key_kinds = allowedKinds(Config, cfg, \"allowed_key_kinds\", MapKeyKind),\n                .simple_kinds = allowedKinds(Config, cfg, \"allowed_simple_values\", SimpleKind),\n                .trusted_text", ".strict = readOption(cfg, \"mode\", Mode.lenient) == .strict,\n                .simple_kinds = allowedKinds(Config, cfg, \"allowed_simple_values\", SimpleKind),\n                .trusted_text"),
    ("cbor.zig", ".strict = readOption(cfg, \"mode\", Mode.lenient) == .strict,\n                .key_kinds = allowedKinds(Config, cfg, \"allowed_key_kinds\", MapKeyKind),\n                .simple_kinds = allowedKinds(Config, cfg, \"allowed_simple_values\", SimpleKind),\n                .trusted_text", ".strict = readOption(cfg, \"mode\", Mode.lenient) == .strict,\n                .key_kinds = allowedKinds(Config, cfg, \"allowed_key_kinds\", MapKeyKind),\n                .trusted_text"),
    ("chunk.zig", "try self.checkSimple(try self.takeHead());", "_ = try self.takeHead();"),
    ("chunk.zig", "try self.checkSimple(header);\n            if (header.major != 7) return error.UnexpectedType;", "if (header.major != 7) return error.UnexpectedType;"),
    ("chunk.zig", "if (restricts_keys and scan.atKey()) try cbor.checkKeyKindHeader(self.key_kinds, header);", "_ = restricts_keys;"),
    ("chunk.zig", "return self.open > 0 and self.maps[self.open - 1] and self.remaining[self.open - 1] % 2 == 0;", "return self.open > 0 and self.remaining[self.open - 1] % 2 == 0;"),
    ("chunk.zig", "self.remaining[self.open - 1] % 2 == 0;", "self.remaining[self.open - 1] % 2 == 1;"),
    ("chunk.zig", "scan.maps[scan.open] = header.major == 5;", "scan.maps[scan.open] = header.major != 5;"),
    ("chunk.zig", "try self.checkFloat(header);\n                        try self.checkSimple(header);\n                    },", "try self.checkFloat(header);\n                    },"),
    ("chunk.zig", "if (restricts_simple) try cbor.checkSimpleHeader(self.simple_kinds, header);", "_ = .{ self, header };"),
    ("chunk.zig", "            try self.refuseHead(header, self.items + 1);\n            try cbor.checkKeyKindHeader(self.key_kinds, header);", "            try self.refuseHead(header, self.items + 1);"),
    ("chunk.zig", "            try self.refuseHead(header, self.items + 1);\n            try cbor.checkKeyKindHeader(self.key_kinds, header);", "            try cbor.checkKeyKindHeader(self.key_kinds, header);"),
    ("chunk.zig", ".key_kinds = cbor.allowedKinds(Config, cfg, \"allowed_key_kinds\", cbor.MapKeyKind),", ".key_kinds = cbor.all_kinds,"),
    ("chunk.zig", ".simple_kinds = cbor.allowedKinds(Config, cfg, \"allowed_simple_values\", cbor.SimpleKind),", ".simple_kinds = cbor.all_kinds,"),
    ("typed_resume.zig", "        try deserializer.checkKey();\n        // A simple value", "        // A simple value"),
    ("typed_resume.zig", "if (!rc.leaf.started) try deserializer.checkKey();", "_ = 0;"),
    ("cbor.zig", "while (header.major == 6 and header.value == self_described_tag) {\n                start.* = self.index;", "if (header.major == 6 and header.value == self_described_tag) {\n                start.* = self.index;"),
    ("cbor.zig", "while (header.major == 6 and header.value == self_described_tag) {\n                start.* = self.index;", "while (header.major == 6 and header.value == 0) {\n                start.* = self.index;"),
    ("cbor.zig", "                start.* = self.index;\n", "                _ = start;\n"),
    ("cbor.zig", "while (header.major == 6 and header.value == self_described_tag) header = try parseHeader(input, cursor);", "while (header.major == 6 and header.value == 0) header = try parseHeader(input, cursor);"),
    ("cbor.zig", "var start = self.index;\n            const header = try self.nextKeyHead(&start);", "const start = self.index;\n            const header = try self.nextHead();"),
    ("cbor.zig", "var key_start = start;\n            const header = try self.nextKeyHead(&key_start);", "const key_start = start;\n            const header = try self.nextHead();"),
    ("cbor.zig", "if (header.value != self_described_tag) try self.appendHead(6, header.value);", "try self.appendHead(6, header.value);"),
    ("typed_resume.zig", "return if (err == error.UnexpectedToken) .{ .other = 7 } else err;", "return err;"),
    ("cbor.zig", "            d.items = counted;", "            _ = counted;\n            d.uncountItem();"),
    ("cbor.zig", "if (comptime @typeInfo(@TypeOf(list)) != .pointer) @compileError(\"a list of allowed kinds", "if (comptime false) @compileError(\"a list of allowed kinds"),
    ("cbor.zig", "if (comptime @typeInfo(@TypeOf(list)) != .pointer) @compileError(\"a list of allowed tags", "if (comptime false) @compileError(\"a list of allowed tags"),
    # ZON integer fields from the text of a float literal; float fields refuse an overflow.
    ("zon_read.zig", ".float => |literal| integerFromFloatLiteral(T, literal) catch |err| self.failCurrent(err),", ".float => self.failCurrent(error.UnexpectedType),"),
    ("zon_read.zig", "break :blk numberOf(true, ", "break :blk numberOf(false, "),
    ("zon_read.zig", "return number_text.integerFromDecimal(T, literal.negative, text);", "return number_text.integerFromDecimal(T, false, text);"),
    ("zon_read.zig", "if (text.len > 1 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X')) {", "if (false) {"),
    ("zon_read.zig", "            if (std.math.isInf(value)) return self.failCurrent(error.FloatOutOfRange);\n            return value;", "            return value;"),
    ("zon_read.zig", ".inf => |negative| return if (negative) -std.math.inf(T) else std.math.inf(T),", ".inf => return std.math.inf(T),"),
    ("zon_read.zig", "            return if (literal.negative) -magnitude else magnitude;\n        }", "            return magnitude;\n        }"),
    ("zon_read.zig", "break :blk if (literal.negative) -magnitude else magnitude;", "break :blk magnitude;"),
    ("number_text.zig", "return @as(comptime_int, @typeInfo(T).int.bits) * 30103 / 100000 + 2;", "return 40;", "fn digitCap(comptime T: type) comptime_int {", "fn digitCap(comptime T: type) comptime_int {\n    _ = T;"),
    ("number_text.zig", "        if (c == '_') continue;\n        if (c == '.') {\n            in_fraction = true;\n            continue;\n        }\n        if (in_fraction) fraction_digits += 1;\n        if (c == '0') {", "        if (c == '.') {\n            in_fraction = true;\n            continue;\n        }\n        if (in_fraction) fraction_digits += 1;\n        if (c == '0') {"),
    ("number_text.zig", "        if (text[at] == '_') continue;\n        value =", "        value ="),
    ("number_text.zig", "    if (shift < 0) return error.UnexpectedType;", "    "),
    ("number_text.zig", "if (odd_bits + shift > bits + 1) return error.IntegerOverflow;", "_ = odd_bits;"),
    ("number_text.zig", "    if (digits_seen == 0) return 0;\n    var exponent: i64 = 0;\n    if (at < text.len) exponent = saturatingExponent(text[at + 1 ..]);", "    var exponent: i64 = 0;\n    if (at < text.len) exponent = saturatingExponent(text[at + 1 ..]);"),
    ("number_text.zig", "const Wide = @Int(.unsigned, @max(bits + 4, 8));", "const Wide = @Int(.unsigned, @max(bits + 3, 8));"),
    ("number_text.zig", "last_zero_bits = @ctz(digit);", "last_zero_bits = 0;"),
    ("number_text.zig", "        if (in_fraction) fraction_digits += 1;\n        const digit = std.fmt.charToDigit(c, 16)", "        const digit = std.fmt.charToDigit(c, 16)", "    var last_zero_bits: usize = 0;\n    var fraction_digits: i64 = 0;", "    var last_zero_bits: usize = 0;\n    const fraction_digits: i64 = 0;"),
    ("number_text.zig", "const magnitude: Wide = (mantissa >> @intCast(last_zero_bits)) << @intCast(shift);", "const magnitude: Wide = mantissa << @intCast(shift);"),
    ("number_text.zig", "const signed: Signed = if (negative) -@as(Signed, @intCast(magnitude)) else @as(Signed, @intCast(magnitude));", "const signed: Signed = @as(Signed, @intCast(magnitude));", "pub fn integerFromHexFloat(comptime T: type, negative: bool, text: []const u8) !T {", "pub fn integerFromHexFloat(comptime T: type, negative: bool, text: []const u8) !T {\n    _ = negative;"),
    ("number_text.zig", "4 * (digits_seen - 1 - last_index) + last_zero_bits", "last_zero_bits"),
    ("number_text.zig", "return std.math.cast(T, signed) orelse error.IntegerOverflow;", "return @bitCast(@as(@Int(.unsigned, @typeInfo(T).int.bits), @truncate(@as(@Int(.unsigned, @typeInfo(@TypeOf(signed)).int.bits), @bitCast(signed)))));"),
    # YAML and TOML numbers, and floats written so that they read back.
    ("yaml_read.zig", "const hex = hasHexPrefix(text);", "const hex = false;"),
    ("yaml_read.zig", "if (specialFloat(text)) |value| return .{ .float = .{ .value = value } };", "if (specialFloat(text)) |value| if (false) return .{ .float = .{ .value = value } };"),
    ("yaml_read.zig", "{ \".inf\", \".Inf\", \".INF\" }", "{ \".inf\", \".Inf\" }"),
    ("yaml_read.zig", "{ \".nan\", \".NaN\", \".NAN\" }", "{ \".nan\", \".NaN\" }"),
    ("yaml_read.zig", "return if (negative) -std.math.inf(f64) else std.math.inf(f64);", "return std.math.inf(f64);", "    const negative = text.len > 0 and text[0] == '-';", "    const negative = text.len > 0 and text[0] == '-'; _ = &negative;"),
    ("yaml_read.zig", "for (not_a_number) |name| if (std.mem.eql(u8, text, name)) return std.math.nan(f64);", "for (not_a_number) |name| if (std.mem.eql(u8, withoutSign(text), name)) return std.math.nan(f64);"),
    ("document.zig", "return std.math.isInf(self.value) and self.text.len != 0;", "return false;", "    pub fn outOfRange(self: Float) bool {", "    pub fn outOfRange(self: Float) bool {\n        _ = self;"),
    ("yaml.zig", "if (read_impl.classifyScalar(text) != .string) return false;", "_ = read_impl;"),
    ("yaml.zig", "try writer.writeAll(\".nan\");", "try writer.writeAll(\"nan\");"),
    ("yaml.zig", "try writer.writeAll(if (value < 0) \"-.inf\" else \".inf\");", "try writer.writeAll(if (value < 0) \"-inf\" else \"inf\");"),
    ("yaml.zig", "try writer.writeAll(json_format.floatTextPointed(&buffer, value));", "try writer.writeAll(json_format.floatText(buffer[0..json_format.float_text_max], value));"),
    ("toml.zig", "try writer.writeAll(if (value < 0) \"-inf\" else \"inf\");", "try writer.writeAll(\"inf\");"),
    ("toml.zig", "try writer.writeAll(json_format.floatTextPointed(&buffer, value));", "try writer.writeAll(json_format.floatText(buffer[0..json_format.float_text_max], value));"),
    ("value.zig", ".float => |n| try yaml_format.writeFloat(writer, n),", ".float => |n| try writer.print(\"{}\", .{n}),"),
    ("value.zig", ".float => |n| try toml_format.writeFloat(writer, n),", ".float => |n| try writer.print(\"{}\", .{n}),"),
    ("json.zig", "if (std.mem.indexOfAny(u8, text, \".e\") != null) return text;", ""),
    ("toml_read.zig", "if (first == 'i' or first == 'n') return self.parseSpecialFloat(negative);", "if (false) return self.parseSpecialFloat(negative);"),
    ("toml_read.zig", "if (signed) return error.InvalidNumber;", ""),
    ("toml_read.zig", "'o' => 8,", "'o' => 10,"),
    ("toml_read.zig", "'b' => 2,", "'b' => 10,"),
    ("toml_read.zig", "'x' => 16,", "'x' => 10,"),
    ("toml_read.zig", "if (!isDigitOf(self.peek() orelse return error.InvalidNumber, base)) return error.InvalidNumber;\n        _ = self.consume();\n        while", "_ = self.consume();\n        while"),
    ("toml_read.zig", "if (!isDigitOf(self.peek() orelse return error.InvalidNumber, base)) return error.InvalidNumber;\n                _ = self.consume();\n            } else break;", "_ = self.consume();\n            } else break;"),
    ("toml_read.zig", "'1'...'9' => try self.scanDigits(10),", "'1'...'9' => {\n                _ = self.consume();\n                while (self.peek()) |c| {\n                    if (!std.ascii.isDigit(c)) break;\n                    _ = self.consume();\n                }\n            },"),
    ("toml_read.zig", "return .{ .value = value, .text = text };", "return .{ .value = value };"),
    ("toml_read.zig", "if (negative) -std.math.nan(f64) else std.math.nan(f64)", "std.math.nan(f64)"),
    ("toml_read.zig", "if (negative) -std.math.inf(f64) else std.math.inf(f64)", "std.math.inf(f64)"),
    # Untagged unions.
    ("untagged.zig", "if (owner[@backingInt(kind)]) |first| {", "if (owner[@backingInt(kind)]) |first| { if (first == 9999)"),
    ("untagged.zig", "const bytes_kind: Kind = if (bytes) .bytes else .string;", "const bytes_kind: Kind = .bytes;"),
    ("untagged.zig", ".optional => refuse(Union, variant, \"an optional would take null a second time; a variant without payload takes null\"),", ".optional => KindSet.initOne(.null),"),
    ("untagged.zig", "if (typed.isRaw(Payload)) refuse(Union, variant, \"a Raw item may be of any kind\");", "if (typed.isRaw(Payload) and false) refuse(Union, variant, \"a Raw item may be of any kind\");"),
    ("untagged.zig", "else => refuse(Union, variant, \"a pointer to one value is not followed, so a recursive union goes through a slice or a SortedMap\"),", "else => KindSet.initOne(.object),"),
    ("untagged.zig", "if (typed.hasHook(Payload, \"zerdeDecode\") or typed.hasHook(Payload, \"zerdeEncode\")) refuse(", "if (false) refuse("),
    ("untagged.zig", "if (meta.unionRepr(Payload) == .untagged) break :blk plan(Payload, cfg, bytes).taken;", "if (false) break :blk plan(Payload, cfg, bytes).taken;"),
    ("untagged.zig", ".text => set.insert(.string),", ".text => set.insert(.object),"),
    ("untagged.zig", "if (Payload == void or takesNull(Payload)) return true;", "if (false) return true;", "        for (@typeInfo(T).@\"union\".field_types) |Payload| {", "        for (@typeInfo(T).@\"union\".field_types) |Payload| {\n            _ = Payload;"),
    ("untagged.zig", "return if (comptime meta.unionRepr(T) == .untagged) 0 else 1;", "return 1;", "pub fn unionDepth(comptime T: type) usize {", "pub fn unionDepth(comptime T: type) usize {\n    _ = T;"),
    ("untagged.zig", "if (self.float != null) set.insert(.integer);", "if (self.float != null and false) set.insert(.integer);"),
    ("meta.zig", "if (cfgHasField(cfg, \"union_repr\")) @compileError(", "if (cfgHasField(cfg, \"union_repr\") and false) @compileError("),
    ("meta.zig", "if (serdeHasField(T, \"rename_all\")) @compileError(\"an untagged union", "if (serdeHasField(T, \"rename_all\") and false) @compileError(\"an untagged union"),
    ("meta.zig", "for ([_][]const u8{ \"rename\", \"key\" }) |option| {", "for ([_][]const u8{\"rename\"}) |option| {"),
    ("meta.zig", "if (fieldOverrideHas(T.serde, name, option)) @compileError(\"an untagged union", "if (fieldOverrideHas(T.serde, name, option) and false) @compileError(\"an untagged union"),
    ("typed.zig", "untagged.assertOptionalChild(info.child);\n            if (@hasDecl(SerializerType, \"beginOptional\")) {", "if (@hasDecl(SerializerType, \"beginOptional\")) {"),
    ("typed.zig", "untagged.assertOptionalChild(info.child);\n    var local: ReadLevel = .{};", "var local: ReadLevel = .{};"),
    ("typed.zig", "comptime meta.checkUnionRepr(T, cfg);\n            if (comptime meta.unionRepr(T) == .untagged) return serializeUntagged(", "if (comptime meta.unionRepr(T) == .untagged) return serializeUntagged("),
    ("typed.zig", "comptime meta.checkUnionRepr(T, cfg);\n    if (comptime meta.unionRepr(T) == .untagged) return deserializeUntagged(", "if (comptime meta.unionRepr(T) == .untagged) return deserializeUntagged("),
    ("untagged.zig", "if (meta.isTargetSized(integer_type.?)) {", "if (false) {"),
    ("untagged.zig", "if (integer != null and float != null and integer.? != float.?) {", "if (false) {"),
    ("untagged.zig", "if (meta.isPacked(Payload)) return meta.PackedInt(Payload);\n    return switch", "return switch"),
    ("untagged.zig", ".@\"enum\" => |info| info.tag_type,", ".@\"enum\" => i128,"),
    ("untagged.zig", ".int => Payload,\n        .@\"enum\"", ".int => i128,\n        .@\"enum\""),
    ("untagged.zig", "plan(Payload, cfg, bytes).integer_type orelse i128 else i128,", "i128 else i128,", "fn integerCarrier(comptime Payload: type, comptime cfg: anytype, comptime bytes: bool) type {", "fn integerCarrier(comptime Payload: type, comptime cfg: anytype, comptime bytes: bool) type {\n    _ = bytes;", "fn integerCarrier(comptime Payload: type, comptime cfg: anytype, comptime bytes: bool) type {", "fn integerCarrier(comptime Payload: type, comptime cfg: anytype, comptime bytes: bool) type {\n    _ = cfg;"),
    ("typed.zig", "return readIntOf(i128, deserializer);", "return decodeIntNumber(i128, try deserializer.readNumber());"),
    ("typed.zig", "return if (try deserializer.peekIntegerFits(plan.integer_type.?)) plan.integer else plan.float;", "return if (try deserializer.peekIntegerFits(plan.integer_type.?)) plan.float else plan.integer;"),
    ("typed.zig", "return plan.integer orelse plan.float;", "return plan.integer;"),
    ("typed.zig", "if (comptime plan.integer != null and plan.float != null and plan.integer.? != plan.float.?) {", "if (comptime false) {"),
    ("typed.zig", "try serializer.emitNull();\n            } else if (comptime @typeInfo(Payload) == .float", "_ = 0;\n            } else if (comptime @typeInfo(Payload) == .float"),
    ("typed.zig", "} else if (comptime @typeInfo(Payload) == .float and @hasDecl(SerializerType, \"emitFloatAsFloat\")) {", "} else if (comptime false) {"),
    ("typed.zig", "s.unionDest(T, name, dest, first)", "s.unionDest(T, name, dest, true)"),
    ("typed.zig", "level.pick = index;\n        level.phase = 1;", "level.phase = 1;"),
    ("typed.zig", "error.UnexpectedType, error.UnexpectedToken, error.InvalidNumber, error.UnexpectedTag => {},", "error.InvalidNumber, error.UnexpectedTag => {},"),
    ("typed.zig", "else => noteFailure(T, cfg, bounds, deserializer, diagnostics.?, at, err),\n        };", "else => {},\n        };", "    comptime track_diagnostics: bool,\n    comptime bounds: meta.Bounds,\n    rc: anytype,\n) anyerror!void {\n    const at = startOf(deserializer, track_diagnostics);", "    comptime track_diagnostics: bool,\n    comptime bounds: meta.Bounds,\n    rc: anytype,\n) anyerror!void {\n    const at = startOf(deserializer, track_diagnostics); _ = &at;"),
    ("json.zig", "    buffer[text.len] = '.';\n    buffer[text.len + 1] = '0';\n    return buffer[0 .. text.len + 2];", "    return text;"),
    ('json.zig', '            if (comptime canonical) return self.emitFloat(value);\n            if (!std.math.isFinite(value)) return error.NonFiniteFloat;', '            if (comptime canonical) return self.emitFloat(value);'),
    ('json.zig', '            if (comptime canonical) return self.emitFloat(value);\n            if (!std.math.isFinite(value)) return error.NonFiniteFloat;', '            if (!std.math.isFinite(value)) return error.NonFiniteFloat;'),
    ("json.zig", "_ = std.fmt.parseInt(T, parsed.slice, 10) catch return false;\n            return true;", "_ = std.fmt.parseInt(T, parsed.slice, 10) catch return true;\n            return true;"),
    ("cbor.zig", "if (header.major > 1) return false;", ""),
    ("cbor.zig", "return std.math.cast(T, number.integer) != null;", "return true;", "    const number = headerNumber(header) catch return false;", "    const number = headerNumber(header) catch return false; _ = &number;", "pub fn headerIntegerFits(comptime T: type, header: Header) bool {", "pub fn headerIntegerFits(comptime T: type, header: Header) bool {\n    _ = T;"),
    ("chunk.zig", "return cbor.headerIntegerFits(T, (try self.peekHead()).header);", "return false;", "        pub fn peekIntegerFits(self: *Self, comptime T: type) !bool {", "        pub fn peekIntegerFits(self: *Self, comptime T: type) !bool {\n            _ = T;", "        pub fn peekIntegerFits(self: *Self, comptime T: type) !bool {", "        pub fn peekIntegerFits(self: *Self, comptime T: type) !bool {\n            _ = self;"),
    ("cbor.zig", "pub const supports_unions = true;\n        pub const has_byte_strings = true;\n        pub const supports_integer_keys = true;\n        /// The encoded form", "pub const supports_unions = true;\n        pub const supports_integer_keys = true;\n        /// The encoded form"),
    ("chunk.zig", "pub const has_byte_strings = true;\n        pub const supports_integer_keys = true;", "pub const supports_integer_keys = true;"),
    ("resumable.zig", "if (meta.unionRepr(T) != .untagged) longest = @max", "if (true) longest = @max"),
    ("resumable.zig", "break :blk 1 + most;", "break :blk 1;"),
    ("resumable.zig", "const step = if (meta.unionRepr(T) == .untagged) 0 else wrapFrames(PayloadType);", "const step = wrapFrames(PayloadType);"),
    ("wire.zig", "most.most(typedOwned(variant.type, variant.bounds, cfg, limits, depth + untagged.unionDepth(T)))", "most.most(typedOwned(variant.type, variant.bounds, cfg, limits, depth + 1))"),
    ("wire.zig", "most.most(rebuildOwned(variant.type, variant.bounds, cfg, limits, depth + untagged.unionDepth(T)))", "most.most(rebuildOwned(variant.type, variant.bounds, cfg, limits, depth + 1))"),
    ("wire.zig", "checkBytes(variant.type, cfg, limits, depth + untagged.unionDepth(T))", "checkBytes(variant.type, cfg, limits, depth + 1)"),
    ("wire.zig", "assertStreamChecks(variant.type, cfg, limits, depth + untagged.unionDepth(T))", "assertStreamChecks(variant.type, cfg, limits, depth + 1)"),
    ("wire.zig", "holdsStreamText(variant.type, cfg, limits, depth + untagged.unionDepth(T))", "holdsStreamText(variant.type, cfg, limits, depth + 1)"),
    ("wire.zig", "const counted = comptime untagged.unionDepth(T) == 1;", "const counted = true;"),
    ("meta.zig", "return @as(u16, 0xED * 16 + 1) + (byte - 0xF0);", "return @as(u16, byte) * 16;"),
    ("json.zig", "    if (value == 0) {\n        buffer[0] = '0';", "    if (false) {\n        buffer[0] = '0';"),
    ("json.zig", "if (magnitude <= 1 << 53) return null;", "if (magnitude <= 1 << 60) return null;"),
    ("json.zig", "if (rounded >= 0x1p128 or @as(u128, @intFromFloat(rounded)) != magnitude) return error.InexactNumber;", "if (rounded >= 0x1p128) return error.InexactNumber;"),
    ("json.zig", "if (!number_text.sameDecimalValue(canonicalNumberText(buffer, rounded), written)) return error.InexactNumber;", "_ = written;"),
    ("json.zig", "return canonicalNumberText(buffer, if (negative) -rounded else rounded);", "return canonicalNumberText(buffer, rounded);", "    const negative = signed and value < 0;", "    const negative = signed and value < 0; _ = &negative;"),
    ("json.zig", "if (value > std.math.maxInt(u128) or value < std.math.minInt(i128)) return error.InexactNumber;", "if (value > std.math.maxInt(u128)) return error.InexactNumber;"),
    ("json.zig", "if (back != value) return error.InexactNumber;", "_ = 0;", "        const back = float_text.parse(T, text) catch return error.InexactNumber;", "        const back = float_text.parse(T, text) catch return error.InexactNumber; _ = &back;"),
    ("json.zig", "if (@as(T, wide) != value) return error.InexactNumber;", "_ = 0;"),
    ("json.zig", "'/' => return error.NonCanonicalJson,", "'/' => {},"),
    ("json.zig", "if (self.index != digits + 4 or code >= 0x20) return error.NonCanonicalJson;", "if (self.index != digits + 4 or code > 0x20) return error.NonCanonicalJson;"),
    ("json.zig", "0x08, 0x09, 0x0a, 0x0c, 0x0d => return error.NonCanonicalJson,", "0x08, 0x09, 0x0a, 0x0c => return error.NonCanonicalJson,"),
    ("json.zig", "if (digit >= 'A' and digit <= 'F') return error.NonCanonicalJson;", "if (digit >= 'G' and digit <= 'F') return error.NonCanonicalJson;"),
    ("json.zig", "if (!parsed.is_float and text.len <= 15 and !std.mem.eql(u8, text, \"-0\")) return;", "if (!parsed.is_float and text.len <= 16 and !std.mem.eql(u8, text, \"-0\")) return;"),
    ("json.zig", "if (!parsed.is_float and text.len <= 15 and !std.mem.eql(u8, text, \"-0\")) return;", "if (!parsed.is_float and text.len <= 15) return;"),
    ("json.zig", "if (!std.math.isFinite(value)) return error.InexactNumber;\n        var buffer: [float_text_max]u8 = undefined;\n        if (!std.mem.eql", "var buffer: [float_text_max]u8 = undefined;\n        if (!std.mem.eql"),
    ("json.zig", "if (!std.mem.eql(u8, text, canonicalNumberText(&buffer, value))) return error.NonCanonicalJson;", "_ = 0;", "        if (!std.math.isFinite(value)) return error.InexactNumber;\n        var buffer: [float_text_max]u8 = undefined;", "        if (!std.math.isFinite(value)) return error.InexactNumber;\n        var buffer: [float_text_max]u8 = undefined; _ = &buffer;"),
    ("json.zig", "            .gt => return error.NonCanonicalJson,\n        };\n        frame.first = false;", "            .gt => {},\n        };\n        frame.first = false;"),
    ("json.zig", "            .lt => {},\n            .eq => return error.DuplicateField,\n            .gt => return error.NonCanonicalJson,\n        };\n        frame.first = false;", "            .lt => {},\n            .eq => {},\n            .gt => return error.NonCanonicalJson,\n        };\n        frame.first = false;"),
    ("json.zig", "if (depth + outer >= stack.len) return error.JsonNestingTooDeep;\n                if (parser.peek()", "_ = &outer;\n                if (parser.peek()"),
    ("json.zig", "if (std.mem.indexOfScalar(u8, a, '\\\\') == null and std.mem.indexOfScalar(u8, b, '\\\\') == null) return meta.utf16Order(a[1 .. a.len - 1], b[1 .. b.len - 1]);", "if (std.mem.indexOfScalar(u8, a, '\\\\') == null and std.mem.indexOfScalar(u8, b, '\\\\') == null) return std.mem.order(u8, a[1 .. a.len - 1], b[1 .. b.len - 1]);"),
    ("json.zig", "if (p != q) return std.math.order(meta.utf16Rank(p), meta.utf16Rank(q));", "if (p != q) return std.math.order(p, q);"),
    ("number_text.zig", "if (x.negative != y.negative or p.scale != q.scale or p.end - p.start != q.end - q.start) return false;", "if (x.negative != y.negative or p.end - p.start != q.end - q.start) return false;"),
    ("number_text.zig", "if (x.negative != y.negative or p.scale != q.scale or p.end - p.start != q.end - q.start) return false;", "if (p.scale != q.scale or p.end - p.start != q.end - q.start) return false;"),
    ("number_text.zig", "const p = x.significant() orelse return y.significant() == null;", "const p = x.significant() orelse return true;"),
    ("number_text.zig", "if (x.digit(p.start + offset) != y.digit(q.start + offset)) return false;", "_ = offset;"),
    ('json.zig', 'if (key.len > key_capacity - start) return error.KeyTooLong;', '_ = start;'),
    ('json.zig', '            .eq => return error.DuplicateField,\n            .gt => return error.NonCanonicalJson,\n        };\n        std.mem.copyForwards', '            .eq => {},\n            .gt => return error.NonCanonicalJson,\n        };\n        std.mem.copyForwards'),
    ('json.zig', '            .eq => return error.DuplicateField,\n            .gt => return error.NonCanonicalJson,\n        };\n        std.mem.copyForwards', '            .eq => return error.DuplicateField,\n            .gt => {},\n        };\n        std.mem.copyForwards'),
    ('json.zig', '                    .eq => return error.DuplicateField,\n                    .gt => return,', '                    .eq => {},\n                    .gt => return,'),
    ('json.zig', '                    .eq => return error.DuplicateField,\n                    .gt => return,', '                    .eq => return error.DuplicateField,\n                    .gt => {},'),
    ("json.zig", "if (std.mem.eql(u8, entries[order[before]].key, entries[at].key)) return error.DuplicateField;", "_ = at;", "            for (order[@min(1, order.len)..], 0..) |at, before| {", "            for (order[@min(1, order.len)..], 0..) |at, before| {\n                _ = before;"),
    ('json.zig', 'return meta.utf16Order(ctx.entries[a].key, ctx.entries[b].key) == .lt;', 'return std.mem.lessThan(u8, ctx.entries[a].key, ctx.entries[b].key);'),
    ("json.zig", "        if (self.canonical) {\n            const canonical_text = try canonicalizeItem(self.allocator, text, self.outer + self.depth);", "        if (false) {\n            const canonical_text = try canonicalizeItem(self.allocator, text, self.outer + self.depth);"),
    ('json.zig', 'const text = if (self.canonical) try canonicalIntegerText(&buffer, value) else null;', 'const text: ?[]const u8 = null;\n        _ = &buffer;'),
    ('json.zig', 'const text = if (self.canonical) canonicalNumberText(&buffer, value) else floatText(&buffer, value);', 'const text = floatText(&buffer, value);'),
    ('json.zig', '        } else if (self.canonical) {\n            try self.writer.writeAll(canonicalNumberText(&buffer, value));', '        } else if (false) {\n            try self.writer.writeAll(canonicalNumberText(&buffer, value));'),
    ('json.zig', '        } else if (self.canonical) {\n            try writeCanonicalInteger(self.writer, value);', '        } else if (false) {\n            try writeCanonicalInteger(self.writer, value);'),
    ('json.zig', 'if (comptime canonical) return writeCanonicalInteger(self.writer, value);', '_ = 0;'),
    ('json.zig', 'if (comptime canonical) return self.writer.writeAll(try canonicalFloatText(&buffer, value));', '_ = 0;'),
    ('json.zig', 'if (readLimitFlag(cfg, "canonical", false)) return .{ .default = .utf16, .required = true };', 'if (readLimitFlag(cfg, "canonical", false)) return .{ .default = .bytewise, .required = true };'),
    ('json.zig', '.canonical_buffered => .indexed,', '.canonical_buffered => .stored,'),
    ("json.zig", "result.buffered = &self.values;", "_ = 0;", "            var result: Encoder = .{ .writer = self.writer, .encoding = bytesEncoding(Config, self.cfg), .trusted_text = readLimitFlag(self.cfg, \"trusted_text\", false), .canonical = canonical, .outer = self.stack_len };", "            const result: Encoder = .{ .writer = self.writer, .encoding = bytesEncoding(Config, self.cfg), .trusted_text = readLimitFlag(self.cfg, \"trusted_text\", false), .canonical = canonical, .outer = self.stack_len };"),
    ('typed.zig', 'const entry = value.entries[if (comptime sorted_maps == .indexed) order[index] else index];', 'const entry = value.entries[index];'),
    ('typed.zig', '(extras_order == .encoded_key or extras_order == .utf16)', '(extras_order == .encoded_key)'),
    ('typed.zig', '.utf16 => meta.utf16Order(a, b) == .lt,', '.utf16 => std.mem.lessThan(u8, a, b),'),
    ('typed.zig', 'if (comptime sorted_maps == .refused) {', 'if (comptime false) {'),
    ('value.zig', 'var out = json_format.valueWriter(allocator, writer, .{ .canonical = true });', 'var out = json_format.valueWriter(allocator, writer, .{});'),
    ('resumable.zig', 'if (comptime meta.hasField(@TypeOf(json_cfg), "canonical") and json_cfg.canonical) {', 'if (comptime false) {'),
    ("json.zig", "if (bytes.len > effectiveMaxInputBytes(read_cfg)) return error.StreamTooLong;", ""),
    ('json.zig', 'if (is_integer and text.len <= 15 and !std.mem.eql(u8, text, "-0")) return text;', 'if (is_integer and text.len <= 16 and !std.mem.eql(u8, text, "-0")) return text;'),
    ('json.zig', 'if (is_integer and text.len <= 15 and !std.mem.eql(u8, text, "-0")) return text;', 'if (is_integer and text.len <= 15) return text;'),
    ('json.zig', 'const is_integer = std.mem.indexOfAny(u8, text, ".eE") == null;', 'const is_integer = true;'),
    ('json.zig', 'if (!number_text.sameDecimalValue(text, canonical_text)) return error.InexactNumber;', '_ = 0;'),
    ('json.zig', '    try reader.finish();\n    try writer.finish();', '    try writer.finish();'),
    ('json.zig', 'var writer = valueWriter(allocator, &out.writer, .{ .canonical = true, .trusted_text = true });', 'var writer = valueWriter(allocator, &out.writer, .{ .trusted_text = true });'),
    ("json.zig", "std.math.cast(u128, value) orelse return error.InexactNumber", "std.math.cast(u128, value) orelse 0"),
    ("typed.zig", "const value = try deserialize(T, allocator, deserializer, cfg);\n    errdefer freeTypedPartial(T, allocator, value, borrowsStrings(deserializer));", "const value = try deserialize(T, allocator, deserializer, cfg);"),
    ("typed.zig", "diagnostic);\n    errdefer freeTypedPartial(T, allocator, value, borrowsStrings(deserializer));", "diagnostic);"),
    ("typed.zig", "dest.* = try copyDefault(T, allocator, value);", "_ = allocator;\n        dest.* = value;"),
    ("typed.zig", "errdefer for (items[0..done]) |item| freeTypedPartial(info.child, allocator, item, false);", ""),
    ("typed.zig", "errdefer for (result[0..done]) |item| freeTypedPartial(info.child, allocator, item, false);", ""),
    ("typed.zig", "if (!attrs.@\"comptime\" and i < done) freeTypedPartial", "if (!attrs.@\"comptime\" and i < done and false) freeTypedPartial"),
    ("typed.zig", "            seen[i] = true;\n        }\n    }\n}\n\n/// The value of field `i` when", "        }\n    }\n}\n\n/// The value of field `i` when"),
    ("typed.zig", "|end| dest[info.len] = end;", "|end| _ = .{ dest, end };"),
    ("typed.zig", "if ((borrowed_strings and aliases) or token.allocated) {", "_ = aliases;\n                if (borrowed_strings or token.allocated) {"),
    ("typed.zig", "const aliases = comptime info.attrs.@\"const\" or Out(T) != T;", "const aliases = info.attrs.@\"const\";"),
    ("typed.zig", "return std.enums.tagName(T, value) == null;", "return false;", "pub fn isUnnamed(comptime T: type, value: T) bool {", "pub fn isUnnamed(comptime T: type, value: T) bool {\n    _ = value;"),
    ("typed.zig", "if (comptime strict) if (readsStrict(deserializer) and !isUnnamed(T, value)) return error.NonDeterministicEncoding;", ""),
    ("typed.zig", "if (try deserializer.peekKind() != .number) return error.UnexpectedType;\n            return enumFromNumber", "if (try deserializer.peekKind() != .number) return deserializer.readEnumTag(T);\n            return enumFromNumber"),
    ("typed_resume.zig", "if (comptime @TypeOf(s).Of(T) == T) typed.setSentinel(T, dest);", ""),
    ("value.zig", "errdefer value.deinit(allocator);\n    if (@hasDecl", "if (@hasDecl", "    var value = try parseFromDeserializer(allocator, deserializer);", "    const value = try parseFromDeserializer(allocator, deserializer);"),
    ("value.zig", "        errdefer item.deinit(allocator);\n        try items.append(allocator, item);", "        _ = &item;\n        try items.append(allocator, item);"),
    ("untagged.zig", "KindSet.initMany(&.{ .string, .integer })", "KindSet.initOne(.string)"),
    ("toml_read.zig", "cfg)));\n    errdefer allocator.free(input);", "cfg)));"),
    ("yaml_read.zig", "cfg)));\n    errdefer allocator.free(input);", "cfg)));"),
    ("sizing.zig", "const budget = @max(64 * 1024, 4 *| (left orelse 0) / @max(1, depth));", "_ = .{ left, depth };\n    const budget = ~@as(usize, 0);"),
    ("sizing.zig", "4 *| (left orelse 0) / @max(1, depth)", "1024 *| (left orelse 0) / @max(1, depth)"),
    ("typed.zig", "try deserializer.claimFreeItems(len, @max(1, @sizeOf(Out(info.child)) + sizeBehind(info.child)));", ""),
    ("typed.zig", "items.* = try allocator.realloc(items.*, @min(len, items.len *| 2));", "items.* = try allocator.realloc(items.*, items.len *| 2 + 0 * len);"),
    ("typed_resume.zig", "level.cap = if (comptime @hasDecl(@TypeOf(s), \"fixed_regions\")) count else sizing.firstItems(count, @sizeOf(Item), null, 1);", "level.cap = count;"),
    ("typed_resume.zig", "level.cap = if (comptime @hasDecl(@TypeOf(s), \"fixed_regions\")) count else", "level.cap ="),
    ("typed.zig", "if (comptime @hasDecl(Sink, \"fixed_regions\") or !@hasDecl", "if (comptime !@hasDecl", "pub fn firstItems(comptime Sink: type, comptime Item: type, deserializer: anytype, len: usize) usize {", "pub fn firstItems(comptime Sink: type, comptime Item: type, deserializer: anytype, len: usize) usize {\n    _ = Sink;"),
    ("msgpack.zig", "if (len > self.bytesLeft() / per_item) return error.UnexpectedEndOfInput;", "_ = per_item;"),
    ("resumable.zig", "longest = @max(longest, typed.longestVariantName(T, info, cfg));", "for (info.field_names) |name| {\n                    longest = @max(longest, name.len);\n                };"),
    ("resumable.zig", "                else => return error.UnexpectedToken,\n            },\n            else => {},", "                else => {},\n            },\n            else => {},"),
    ("chunk.zig", "\"max_items\", @as(usize, std.math.maxInt(usize))", "\"max_items\", std.math.maxInt(usize)"),
    ("zon_read.zig", "            try self.checkTokens();\n", ""),
    ("zon_read.zig", "braces > max_nesting or foreign", "braces > max_nesting + 1 or foreign"),
    ("zon_read.zig", ".r_brace => braces -|= 1,", ".r_brace => {},"),
    ("zon_read.zig", "                    else => foreign += 1,", "                    else => {},"),
    ("zon_read.zig", "if (previous == .minus) {", "if (previous == .eof) {"),
    ("zon_read.zig", "if (!bulk.validUtf8(self.input)) return error.InvalidUtf8;", ""),
    ("zon_read.zig", "if (!bulk.validUtf8(token.bytes)) return self.failCurrent(error.InvalidUtf8);", ""),
    ("zon_read.zig", "            if (!bulk.validUtf8(name)) return self.failCurrent(error.InvalidUtf8);\n            return .{", "            return .{"),
    ("zon_read.zig", "            if (!bulk.validUtf8(name)) return self.failCurrent(error.InvalidUtf8);\n            return .unknown", "            return .unknown"),
    ("zon_read.zig", "            if (self.ast != null) return error.ParseZon;\n", ""),
    ("zon.zig", "if (!bulk.validUtf8(value)) return error.InvalidUtf8;", ""),
    ("zon.zig", "            try self.low.string(value, .{});\n        }\n\n        pub fn emitEnum", "            try writeText(&self.low, value);\n        }\n\n        pub fn emitEnum"),
    ("chunk.zig", "\"max_depth\", @as(usize, cbor.max_nesting)", "\"max_depth\", cbor.max_nesting"),
    ("bin.zig", "if (shift == 63 and byte > 1) return error.IntegerOverflow;", "if (shift == 63 and byte > 127) return error.IntegerOverflow;"),
    ("bin.zig", "return @bitCast((zigzag >> 1) ^ (0 -% (zigzag & 1)));", "return if (zigzag & 1 == 0) @intCast(zigzag >> 1) else -@as(i64, @intCast((zigzag >> 1) + 1));"),
    ("bin.zig", "if (self.openDepth() >= self.array_stack.len) return error.BinaryNestingTooDeep;", "if (self.array_stack_len >= self.array_stack.len) return error.BinaryNestingTooDeep;"),
    ("bin.zig", "return self.array_stack_len + self.pointer_depth;", "return self.array_stack_len;"),
    ("bin.zig", "self.pointer_depth -= 1;", "_ = self;"),
    ("typed.zig", "if (@hasDecl(DeserializerType, \"enterPointer\")) try deserializer.enterPointer();\n            defer if (@hasDecl(DeserializerType, \"leavePointer\")) deserializer.leavePointer();\n", ""),
    ("msgpack.zig", "try self.skipBytes(1);\n                    try self.skipBytes(len);", "try self.skipBytes(len);"),
    ("msgpack.zig", "else => @as(usize, 1) << @intCast(tag - 0xd4),", "else => @as(usize, 1),"),
    ("msgpack.zig", "0xc1 => .invalid,", "0xc1 => .extension,"),
    ("msgpack.zig", "return .{ .text = text };", "return .{ .other = self.input[start..self.index] };"),
    ("msgpack.zig", "return .{ .integer = try self.decodeInteger(tag) };", "_ = try self.decodeInteger(tag);\n                    return .{ .other = self.input[start..self.index] };"),
    ("msgpack.zig", "return .{ .float = @bitCast(try self.decodeFloat(tag)) };", "_ = try self.decodeFloat(tag);\n                    return .{ .other = self.input[start..self.index] };"),
    ("msgpack.zig", "return .{ .bytes = self.input[self.index - len .. self.index] };", "return .{ .other = self.input[start..self.index] };"),
    ("msgpack.zig", "if (kinds != .eq) return kinds;", "if (kinds != .eq and a != .text and b != .text) return kinds;"),
    ("bson.zig", "if (bytes.len < 4 or std.mem.readInt(i32, bytes[0..4], .little) != bytes.len - 4) return error.InvalidBinaryLength;", "if (bytes.len < 4) return error.InvalidBinaryLength;"),
    ("bson.zig", "return bytes[4..];", "return bytes;"),
    ("bson.zig", "0x08 => if (try self.readByte() > 0x01) return error.InvalidBooleanValue,", "0x08 => _ = try self.readByte(),"),
    ("bson.zig", "if (@as(usize, @intCast(len)) > self.input.len - start) return error.UnexpectedEndOfInput;\n", ""),
    ("bson.zig", "if (comptime std.mem.indexOfScalar(u8, name, 0) != null) @compileError(\"a BSON key cannot hold a NUL byte: \" ++ @typeName(Parent));", ""),
    ("bson.zig", "const len = std.math.cast(i32, value) orelse return error.LengthMismatch;\n    appendLittleEndian", "const len: i32 = @truncate(@as(i64, @intCast(value)));\n    appendLittleEndian"),
    ("bin.zig", "if (!effectiveTrustedText(self.cfg) and !bulk.validUtf8(value)) return error.InvalidUtf8;", ""),
    ("bin.zig", "if (!effectiveTrustedText(self.cfg) and !bulk.validUtf8(token.bytes)) return error.InvalidUtf8;", ""),
    ("bin.zig", "pub fn emitBytes(self: *Self, value: []const u8) !void {\n", "pub fn emitBytes(self: *Self, value: []const u8) !void {\n            if (!bulk.validUtf8(value)) return error.InvalidUtf8;\n"),
    ("bin.zig", "if (comptime meta.hasField(@TypeOf(cfg), \"trusted_text\")) return cfg.trusted_text;", "_ = cfg;"),
    ("msgpack.zig", "if (!trusted and !bulk.validUtf8(value)) return error.InvalidUtf8;", "_ = trusted;"),
    ("msgpack.zig", "if (!effectiveTrustedText(self.cfg) and !bulk.validUtf8(text)) return error.InvalidUtf8;", "_ = .{ self, text };"),
    ("msgpack.zig", "const token = try self.readStringLike(allocator, len);\n            try self.checkText(token.bytes);", "const token = try self.readStringLike(allocator, len);"),
    ("msgpack.zig", "return .{ .field_index = index };\n            try self.checkText(key);", "return .{ .field_index = index };"),
    ("msgpack.zig", ".string => try self.checkText(try self.readBorrowedStringTagged(tag)),", ".string => _ = try self.readBorrowedStringTagged(tag),"),
    ("msgpack.zig", "try self.checkText(text);\n                    return .{ .text = text };", "return .{ .text = text };"),
    ("msgpack.zig", "if (comptime meta.hasField(@TypeOf(cfg), \"trusted_text\")) return cfg.trusted_text;", "_ = cfg;"),
    ("msgpack.zig", "var deserializer = try sliceDeserializer(allocator, input, read_cfg);\n    deserializer.can_borrow_strings = true;", "var deserializer = try sliceDeserializer(allocator, input, .{});\n    deserializer.can_borrow_strings = true;\n    _ = read_cfg;"),
    ("bin.zig", "var deserializer = try sliceDeserializer(allocator, input, read_cfg);\n    deserializer.can_borrow_strings = true;", "var deserializer = try sliceDeserializer(allocator, input, .{});\n    deserializer.can_borrow_strings = true;\n    _ = read_cfg;"),
    ("bson.zig", "var deserializer = try sliceDeserializer(allocator, input, read_cfg);\n    deserializer.can_borrow_strings = true;", "var deserializer = try sliceDeserializer(allocator, input, .{});\n    deserializer.can_borrow_strings = true;\n    _ = read_cfg;"),
    ("bson.zig", "if (!trusted and !bulk.validUtf8(value)) return error.InvalidUtf8;", "_ = trusted;"),
    ("bson.zig", "if (!effectiveTrustedText(self.cfg) and !bulk.validUtf8(text)) return error.InvalidUtf8;", "_ = .{ self, text };"),
    ("bson.zig", "const key = try self.readKey();\n            try self.checkText(key);", "const key = try self.readKey();"),
    ("bson.zig", "return .{ .field_index = index };\n            try self.checkText(key);", "return .{ .field_index = index };"),
    ("bson.zig", "try self.checkText(bytes);", ""),
    ("bson.zig", "try self.checkText(try self.readCString());\n                    try self.checkText(try self.readCString());", "_ = try self.readCString();\n                    try self.checkText(try self.readCString());"),
    ("bson.zig", "try self.checkText(try self.readCString());\n                    try self.checkText(try self.readCString());", "try self.checkText(try self.readCString());\n                    _ = try self.readCString();"),
    ("bson.zig", "try self.checkText(key);\n                            try self.repeats.add(self.allocator, key);", "try self.repeats.add(self.allocator, key);"),
    ("bson.zig", "if (comptime meta.hasField(@TypeOf(cfg), \"trusted_text\")) return cfg.trusted_text;", "_ = cfg;"),
    ("typed.zig", "@max(1, @sizeOf(Out(info.child)) + sizeBehind(info.child))", "@max(1, @sizeOf(Out(info.child)))"),
    ("typed.zig", ".pointer => |info| return info.size == .one and takesNoInputSeen(info.child, seen ++ .{T}),", ".pointer => return false,"),
    ("typed.zig", "inline for (info.field_types) |Field| if (!takesNoInputSeen(Field, seen ++ .{T})) return false;", "if (info.field_types.len != 0) return false;"),
    ("bin.zig", "self.claimed += count * weight;", "_ = .{ count, weight };"),
    ("bson.zig", ".float => |info| if (info.bits > 64) return error.UnsupportedType else @as(f64, @floatCast(value)),", ".float => @as(f64, @floatCast(value)),"),
    ("msgpack.zig", "comptime meta.requireUtf8Name(Parent, name);", "_ = Parent;"),
    ("bson.zig", "comptime meta.requireUtf8Name(Parent, name);", ""),
    ("msgpack.zig", "typed.requireUtf8FieldNames(T, cfg);\n", ""),
    ("bson.zig", "typed.requireUtf8FieldNames(T, cfg);\n", ""),
    ("wire.zig", "try toWireInto(T, true, allocator, self.base, value, dest);", "try toWireInto(T, false, allocator, self.base, value, dest);"),
    ("wire.zig", "lists + text + defaults + check", "lists + text + defaults * 0 + check"),
    ("wire.zig", "            own.text.pool = element.text.fixed;\n            own.defaults.pool = element.defaults.fixed + element.defaults.pool;\n", "            own.text.pool = element.text.fixed;\n"),
    ("wire.zig", "total.defaults.fixed += placedBytes(field.type, value, false);", "_ = value;"),
    ("wire.zig", "total.defaults.fixed += placedBytes(field.type, value, true);", "_ = value;"),
    ("wire.zig", "most = listsOf(cost, limits, true) + defaultsOf(cost, limits);", "most = listsOf(cost, limits, true);"),
    ("wire.zig", "element.lists.fixed;\n            own.defaults.pool = element.defaults.fixed + element.defaults.pool;\n            break :blk own.plus(.{ .lists", "element.lists.fixed;\n            break :blk own.plus(.{ .lists"),
    ("wire.zig", "if (holdsDefaultText(field.type, value)) @compileError(", "if (holdsDefaultText(field.type, value) and false) @compileError("),
    ("wire.zig", "        if (counts.depth > max_open_containers) return error.WireNestingTooDeep;\n", ""),
    ("wire.zig", "    @setEvalBranchQuota(1_000_000);\n    @memset(std.mem.asBytes(dest), 0);\n    switch", "    @setEvalBranchQuota(1_000_000);\n    switch"),
    ("wire.zig", "            @memset(std.mem.asBytes(dest), 0);\n            dest.present = 1;", "            dest.present = 1;"),
    ("wire.zig", "    pub fn none(_: WireSink, comptime T: type, dest: *Wire(T)) !void {\n        @memset(std.mem.asBytes(dest), 0);", "    pub fn none(_: WireSink, comptime T: type, dest: *Wire(T)) !void {\n        _ = dest;"),
    ("wire.zig", "            @memset(std.mem.asBytes(dest), 0);\n            dest.tag = variantIndex(T, name);", "            dest.tag = variantIndex(T, name);"),
    ("wire.zig", "dest: *Wire(T)) !void {\n        @memset(std.mem.asBytes(dest), 0);\n        dest.tag = variantIndex(T, name);", "dest: *Wire(T)) !void {\n        dest.tag = variantIndex(T, name);"),
    ("wire.zig", "        @memset(std.mem.sliceAsBytes(items), 0);\n", "        _ = items;\n"),
    ("typed.zig", "    sink.fresh(@as(*[1]@TypeOf(sink).Of(T), &result));\n", ""),
    ("typed.zig", "                errdefer allocator.free(items);\n                s.fresh(items);\n", "                errdefer allocator.free(items);\n"),
    ("typed.zig", "        s.fresh(items.unusedCapacitySlice());\n    }\n    return", "        s.fresh(items.unusedCapacitySlice()[0..0]);\n    }\n    return"),
    ("typed.zig", "count));\n            s.fresh(items.unusedCapacitySlice());\n", "count));\n"),
    ("typed_resume.zig", "    s.fresh(items);\n", "    s.fresh(items[0..0]);\n"),
    ("resumable.zig", "            var self: Self = .{ .reader = ReaderType.init(cbor_cfg), .sink = sink, .allocator = allocator };\n            sink.fresh(@as(*[1]Sink.Of(T), &self.dest));\n            return self;\n", "            return .{ .reader = ReaderType.init(cbor_cfg), .sink = sink, .allocator = allocator };\n"),
    ("wasm.zig", "    if (value.len == 0) return \"\";\n", ""),
    ("wasm.zig", " catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;", " catch |err| return err;"),
    ("wasm.zig", "    if (value.ptr == 0) return error.NullPointer;\n", ""),
    ("wire.zig", "        .list => if (isSizeless(@typeInfo(T).pointer.child))\n", "        .list => if (false)\n"),
    ("wire.zig", "            // The layout refuses a list it cannot hold, before its size divides anything.\n            _ = Wire(T);\n", ""),
    ("json.zig", ".array_end, .map_end => {\n                        if (depth == 0) return error.UnexpectedType;\n", ".array_end, .map_end => {\n"),
    ("cbor.zig", ".array_end, .map_end => {\n                        if (depth == 0) return error.UnexpectedType;\n", ".array_end, .map_end => {\n"),
    ("json.zig", "if (depth >= 128) return error.JsonNestingTooDeep;\n                const object", "if (depth > 128) return error.JsonNestingTooDeep;\n                const object"),
    ("json.zig", "try verifyCanonicalAt(value, self.stack_len) else try verifyText(value, self.stack_len);\n            try self.writer.writeAll(value);", "try verifyCanonicalAt(value, 0) else try verifyText(value, 0);\n            try self.writer.writeAll(value);"),
    ("json.zig", "try verifyCanonicalAt(value, self.stack_len) else try verifyText(value, self.stack_len);\n                state.started", "try verifyCanonicalAt(value, 0) else try verifyText(value, 0);\n                state.started"),
    ("json.zig", "if (depth + outer >= stack.len) return error.JsonNestingTooDeep;", "if (depth >= stack.len or outer > stack.len) return error.JsonNestingTooDeep;"),
    ("json.zig", "const outer = self.stack_len - 1;", "const outer = self.stack_len * 0;"),
    ("json.zig", "const text = try canonicalizeItem(self.allocator, value, self.stack_len);", "const text = try canonicalizeItem(self.allocator, value, 0);"),
    ("json.zig", "reader.max_depth -= outer;", "reader.max_depth -= outer * 0;"),
    ("json.zig", ".canonical = canonical, .outer = self.stack_len };", ".canonical = canonical };"),
    ("json.zig", "self.values.outer = self.stack_len;", "self.values.outer = 0;"),
    ("json.zig", "if (self.outer + self.depth >= self.frames.len) return error.JsonNestingTooDeep;", "if (self.depth >= self.frames.len) return error.JsonNestingTooDeep;"),
    ("json.zig", "const depth = self.outer + self.depth;", "const depth = self.depth;"),
    ("json.zig", "try verifyText(text, self.outer + self.depth);", "try verifyText(text, self.outer);"),
    ("json.zig", "canonicalizeItem(self.allocator, text, self.outer + self.depth);", "canonicalizeItem(self.allocator, text, self.outer);"),
    ("json.zig", "return error.DuplicateField;\n        }\n        // An unsorted writer", "if (self.sort_keys) return error.DuplicateField;\n        }\n        // An unsorted writer"),
    ("json.zig", "if (!self.sort_keys and !self.canonical) std.sort.pdq(Entry, entries, {}, Order.written);", ""),
    ("json.zig", "canonicalizeValue(reader, &writer, allocator) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;", "try canonicalizeValue(reader, &writer, allocator);"),
    ("json.zig", "self.writeExtras(&out.writer, entries) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;", "try self.writeExtras(&out.writer, entries);"),
    ("cbor.zig", "if (self.depth >= max_nesting) return error.CborNestingTooDeep;\n            if (deterministic)", "if (deterministic)"),
    ("cbor.zig", "if (self.depth >= max_nesting) return error.CborNestingTooDeep;\n            try writeMajorValue(self.writer, 4, len);", "try writeMajorValue(self.writer, 4, len);"),
    ("cbor.zig", "if (bytes.len != 0) try verifyItem(bytes, deterministic, self.normalizesZero(), self.depth);", "if (bytes.len != 0) try verifyItem(bytes, deterministic, self.normalizesZero(), 0);"),
    ("cbor.zig", "try verifyItem(value, deterministic, self.normalizesZero(), self.depth);\n            if (self.gather)", "try verifyItem(value, deterministic, self.normalizesZero(), 0);\n            if (self.gather)"),
    ("cbor.zig", "try verifyItem(value, deterministic, self.normalizesZero(), self.depth);\n                state.started", "try verifyItem(value, deterministic, self.normalizesZero(), 0);\n                state.started"),
    ("cbor.zig", ".normalize_zero = self.normalizesZero(), .outer = self.depth };", ".normalize_zero = self.normalizesZero() };"),
    ("cbor.zig", "try verifyItem(bytes, self.deterministic, self.normalize_zero, self.outer + self.depth);", "try verifyItem(bytes, self.deterministic, self.normalize_zero, self.depth);"),
    ("cbor.zig", "if (self.outer + self.depth >= max_nesting) return error.CborNestingTooDeep;", "if (self.depth >= max_nesting) return error.CborNestingTooDeep;"),
    ("cbor.zig", "canonicalizeItem(self.allocator, bytes, self.normalize_zero, self.depth);", "canonicalizeItem(self.allocator, bytes, self.normalize_zero, 0);"),
    ("cbor.zig", "try validateItem(self.allocator, bytes, self.normalize_zero, self.depth);", "try validateItem(self.allocator, bytes, self.normalize_zero, 0);"),
    ("cbor.zig", "try verifyStrict(d.key_bytes.items, false);", ""),
    ("cbor.zig", "try checkKeyZero(&frame.zeros, key);", ""),
    ("cbor.zig", "for (entries) |entry| try checkKeyZero(&zeros, body[entry.key_start..entry.key_end]);", "_ = &zeros;"),
    ("cbor.zig", "if (skip < scratch.len) {\n        const aligned = scratch[skip..];", "if (true) {\n        const aligned = scratch[@min(skip, scratch.len)..];"),
    ("cbor.zig", "const magnitude = if (@TypeOf(value) == comptime_int) -value - 1 else ~value;", "const magnitude = -value - 1;"),
    ("json.zig", "if (next == close) return;", "if (next == '}' or next == ']') return;"),
    ("json.zig", "return if (err == error.WriteFailed and out != self.out) error.OutOfMemory else err;", "_ = .{ self, out };\n        return err;"),
    ("cbor.zig", "return if (err == error.WriteFailed and out != self.out) error.OutOfMemory else err;", "_ = .{ self, out };\n        return err;"),
    ("cbor.zig", "if (!self.deterministic) try self.checkDistinctKeys(body, frame.entries.items);", ""),
    ("cbor.zig", "if (head.major != 3) return error.UnexpectedType;\n                if (head.indefinite", "if (head.indefinite"),
    ("cbor.zig", "if (head.indefinite or !isShortestHead(head)) return error.NonDeterministicEncoding;\n                const entry", "const entry"),
    ("cbor.zig", "                if (merged) switch (std.mem.order(u8, previous, key)) {", "                if (false) switch (std.mem.order(u8, previous, key)) {", "        pub fn extrasCount(self: *Self, bytes: []const u8, comptime merged: bool) !usize {", "        pub fn extrasCount(self: *Self, bytes: []const u8, comptime merged: bool) !usize {\n            _ = merged;"),
    ("cbor.zig", ".lt => previous = key,\n                    .eq => return error.DuplicateField,", ".lt, .eq => previous = key,"),
    ("document.zig", ".float => |float| if (float.outOfRange()) error.FloatOutOfRange else .{ .float = float.value },", ".float => |float| .{ .float = float.value },"),
    ("document.zig", "if (!bulk.validUtf8(input)) {", "if (false) {"),
    ("document.zig", "if (self.find(key.bytes) != null) return error.DuplicateField;", ""),
    ("document.zig", "if (entries.len < index_threshold) {", "if (true) {"),
    ("document.zig", "count - (count & (~count +% 1)) ..]", "count - 1 ..]"),
    ("toml_read.zig", "if (depth == document.max_nesting) return error.TomlNestingTooDeep;", ""),
    ("toml_read.zig", "                0...8, 11, 12, 14...31, 127 => return error.InvalidStringCharacter,\n                else => {},\n            }\n        }\n    }\n\n    /// The newline", "                else => {},\n            }\n        }\n    }\n\n    /// The newline"),
    ("toml_read.zig", "                0...8, 11, 12, 14...31, 127 => return error.InvalidStringCharacter,\n                else => {},\n            }\n            _ = self.consume();", "                else => {},\n            }\n            _ = self.consume();"),
    ("toml_read.zig", "if (self.consume() == '\\r' and self.consume() != '\\n') return error.UnexpectedToken;", "_ = self.consume();"),
    ("document.zig", "            .implicit => .explicit,\n            .dotted, .explicit, .inlined => error.DuplicateField,", "            .implicit, .dotted => .explicit,\n            .explicit, .inlined => error.DuplicateField,"),
    ("toml_read.zig", "child.state = try child.state.named();", "_ = try child.state.named();"),
    ("document.zig", "            .implicit, .dotted => .dotted,\n            .explicit, .inlined => error.DuplicateField,", "            .implicit, .dotted, .explicit => .dotted,\n            .inlined => error.DuplicateField,"),
    ("yaml_read.zig", "return error.InvalidYamlCharacter;", ""),
    ("yaml_read.zig", "low | (chunk == @as(@Vector(len, u8), @splat(127)))", "low"),
    ("yaml_read.zig", " and bytes[index] != 127) index += 1;", ") index += 1;"),
    ("yaml_read.zig", "if (self.line_index < self.lines.items.len) return error.InvalidYamlIndentation;", ""),
    ("yaml_read.zig", "if (self.depth == document.max_nesting) return error.YamlNestingTooDeep;", ""),
    ("yaml_read.zig", " or (next.indent == indent and isSequenceLine(next.content))", ""),
    ("yaml_read.zig", "if (state != .before or !isComment(content[3..]))", "if (!isComment(content[3..]))"),
    ("yaml_read.zig", "if (state != .before or !isComment(content[3..]))", "if (state != .before)"),
    ("yaml_read.zig", "if (!isComment(content[3..])) return error.UnsupportedYamlFeature;", ""),
    ("yaml_read.zig", "if (state == .ended) return error.UnsupportedYamlFeature;", ""),
    ("yaml_read.zig", "if (content[0] == '%') return error.UnsupportedYamlFeature;", ""),
    ("yaml_read.zig", "'&', '*', '!', '|', '>', '%', '@', '`' => return error.UnsupportedYamlFeature,", ""),
    ("yaml_read.zig", "'?' => if (endsIndicator(text, 1, context)) return error.UnsupportedYamlFeature,", "'?' => {},"),
    ("yaml_read.zig", "'?' => if (endsIndicator(text, 1, context))", "'?' => if (endsToken(text, 1))"),
    ("yaml_read.zig", "'{' => if (text.len < 2 or text[1] != '}') return error.UnsupportedYamlFeature,", "'{' => {},"),
    ("yaml_read.zig", "',', ']', '}' => return error.UnexpectedToken,", ""),
    ("yaml_read.zig", "'-' => if (endsIndicator(text, 1, context)) return error.UnexpectedToken,", "'-' => {},"),
    ("yaml_read.zig", "'-' => if (endsIndicator(text, 1, context))", "'-' => if (endsToken(text, 1))"),
    ("yaml_read.zig", "if (after.len == scanned.rest.len or after[0] != '#') return error.UnexpectedToken;", "_ = after;"),
    ("yaml_read.zig", "if (endsToken(text, end + 1)) return error.UnexpectedToken;", ""),
    ("yaml_read.zig", "':' => return error.UnsupportedYamlFeature,", "':' => rest = trimStart(rest[1..]),"),
    ("yaml_read.zig", "if (rest[0] == ',') return error.InvalidYamlFlowSequence;", ""),
    ("yaml_read.zig", "if (key.len == 0) return error.ExpectedMappingKey;", ""),
    ("yaml_read.zig", "if (char == '#' and end != 0 and isSpace(text[end - 1])) break;", ""),
    ("yaml_read.zig", "std.math.cast(u21, codepoint) orelse return error.InvalidYamlEscape;", "@as(u21, @truncate(codepoint));"),
    ("yaml_read.zig", "\"\\xef\\xbb\\xbf\")) 3 else 0;", "\"\\xef\\xbb\\xbf\")) 0 else 0;"),
    ("yaml_read.zig", ".bool_word => |value| .{ .bool_word = .{ .text = plain, .value = value } },", ".bool_word => |value| .{ .bool = value },"),
    ("yaml.zig", "return @max(2, ", "return @max(0, "),
    ("yaml.zig", "try self.writer.writeAll(\"{}\");", ""),
    ("yaml.zig", "' ', '-', '?', ':', '#', '[', ']', '\\'', '\"', '!', '&', '*', '|', '>', '%', '@', '=', '`' => return false,", "'-' => return false,"),
    ("yaml.zig", "if (std.mem.startsWith(u8, value, \"...\") and (value.len == 3 or value[3] == ' ')) return false;", ""),
    ("yaml.zig", "if (std.mem.eql(u8, value, \"<<\")) return false;", ""),
    ("yaml.zig", "else => if (escapeAt(value, index) != null) return false,", "else => {},", "    for (value, 0..) |char, index| {", "    for (value, 0..) |char, index| {\n        _ = index;"),
    ("yaml.zig", "0...31, 127 => .{ .codepoint = rest[0] },", "0...31 => .{ .codepoint = rest[0] },"),
    ("yaml.zig", "0xc2 => if (rest.len > 1 and rest[1] >= 0x80 and rest[1] <= 0x9f)", "0xc2 => if (false)"),
    ("yaml.zig", "0xe2 => if (std.mem.startsWith(u8, rest, \"\\u{2028}\"))", "0xe2 => if (false)"),
    ("yaml.zig", "else if (std.mem.startsWith(u8, rest, \"\\u{2029}\"))", "else if (false)"),
    ("yaml.zig", "0xef => if (std.mem.startsWith(u8, rest, \"\\u{feff}\"))", "0xef => if (false)"),
    ("yaml.zig", "return readsAsString(key);", "return true;"),
    ("toml.zig", "0x00...0x1f, '\"', '\\\\', 0x7f => {", "0x00...0x1f, '\"', '\\\\' => {"),
    ("toml.zig", "T != typed.ByteString and ", ""),
    ("toml.zig", ".optional => |info| isArrayOfStructs(info.child),", ""),
    ("toml.zig", "if (!bulk.validUtf8(bytes)) return error.InvalidUtf8;", ""),
    ("yaml.zig", "if (!bulk.validUtf8(value)) return error.InvalidUtf8;", ""),
    ("yaml.zig", "value.len == 0 or !bulk.validUtf8(value)", "value.len == 0"),
    ("document.zig", ".float => |float| if (float.text.len != 0)", ".float => |float| if (false)"),
    ("document.zig", "finiteFloat(T, if (@bitSizeOf(T) == 64)", "@as(T, if (@bitSizeOf(T) == 64)"),
    ("document.zig", "if (@bitSizeOf(T) == 64) @floatCast(float.value) else", "if (@bitSizeOf(T) <= 64) @floatCast(float.value) else"),
    ("document.zig", "finiteFloat(T, @floatFromInt(value)),", "typed.narrowFloat(T, @floatFromInt(value)),"),
    ("document.zig", "fn finiteFloat(comptime T: type, value: T) !T {\n    if (std.math.isInf(value)) return error.FloatOutOfRange;", "fn finiteFloat(comptime T: type, value: T) !T {"),
    ("yaml_read.zig", ".integer_overflow => return error.InvalidNumber,", ".integer_overflow => .null,"),
    ("yaml_read.zig", "err == error.Overflow and isDigits(text)", "err == error.Overflow"),
    ("yaml_read.zig", "self.line_index = key_line;", "_ = key_line;"),
    ("toml_read.zig", "        const array_of_tables = self.take('[');\n        self.skipInlineSpace();\n", "        const array_of_tables = self.take('[');\n"),
    ("document.zig", "return if (depth == max_nesting) too_deep else depth + 1;", "return if (depth == max_nesting + 1) too_deep else depth + 1;"),
    ("toml.zig", "_ = std.math.cast(i128, value) orelse return error.IntegerOverflow;", ""),
    ("yaml.zig", "_ = std.math.cast(i128, value) orelse return error.IntegerOverflow;", ""),
    ("value.zig", "            if (!std.math.isFinite(n)) return error.NonFiniteFloat;", ""),
    ("value.zig", "try writer.writeAll(json_format.floatTextPointed(&buffer, n));", "try writer.writeAll(json_format.floatText(buffer[0..json_format.float_text_max], n));"),
    ("value.zig", "try serializer.writer.writeAll(json_format.floatTextPointed(&buffer, float_value));", "try serializer.writer.writeAll(json_format.floatText(buffer[0..json_format.float_text_max], float_value));"),
    ("value.zig", "            if (try TomlPath.of(path, entry) != null) continue;", "            if (try TomlPath.of(path, entry) != null or entry.value == .array or entry.value == .null) continue;"),
    ("value.zig", "        .null => return error.TomlNullUnsupported,", "        .null => {},"),
    ("value.zig", "return error.InvalidBsonKey;", "{}"),
    ("value.zig", "            if (!bulk.validUtf8(entry.key.bytes)) return error.InvalidUtf8;\n            try appendBsonElement", "            try appendBsonElement"),
    ("value.zig", "if (entry.key.bytes.len == 0 or ", "if ("),
    ("value.zig", " or std.mem.indexOfScalar(u8, entry.key.bytes, 0) != null) return error.InvalidZonKey;", ") return error.InvalidZonKey;"),
    ("value.zig", "                if (!bulk.validUtf8(entry.key.bytes)) return error.InvalidUtf8;\n                try object", "                try object"),
    ("value.zig", "cbor_format.encodeText(writer, s.bytes, false)", "cbor_format.encodeText(writer, s.bytes, true)"),
    ("value.zig", "msgpack_format.writeText(writer, s.bytes, false)", "msgpack_format.writeText(writer, s.bytes, true)"),
    ("value.zig", "bson_format.appendText(buffer, text.bytes, false)", "bson_format.appendText(buffer, text.bytes, true)"),
    ("msgpack.zig", ".comptime_int, .int => if (value >= 0) {", ".comptime_int, .int => if (@typeInfo(@TypeOf(value)) == .comptime_int or @typeInfo(@TypeOf(value)).int.signedness == .unsigned) {"),
    ("zon_read.zig", "token.loc.end - token.loc.start > max_number_len", "token.loc.end - token.loc.start > max_number_len + 1"),
    ("value.zig", "return if (len > toml_path_max) null else", "return if (len > toml_path_max + 1) null else"),
    ("meta.zig", "if (typed.hasHook(Reached, hook)) continue;", "if (typed.hasHook(Reached, \"zerdeDecode\") or typed.hasHook(Reached, \"zerdeEncode\")) continue;", "fn reachable(comptime T: type, comptime hook: []const u8) []const type {", "fn reachable(comptime T: type, comptime hook: []const u8) []const type {\n    _ = hook;"),
    ("bulk.zig", "seen |= std.mem.readInt(u64, bytes[bytes.len - 8 ..][0..8], .little);", ""),
    ("bulk.zig", "while (i + 8 < bytes.len) : (i += 8) seen |=", "while (i + 16 < bytes.len) : (i += 8) seen |="),
    ("bulk.zig", "std.mem.readInt(u32, bytes[0..4], .little) | std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .little)", "std.mem.readInt(u32, bytes[0..4], .little)"),
    ("bulk.zig", "for (bytes) |byte| seen |= byte;", ""),
    ("bson.zig", "return if (std.enums.tagName(BsonType, tag) == null) error.UnsupportedBsonType else error.UnexpectedType;", "return if (tag == .null) error.UnsupportedBsonType else error.UnexpectedType;"),
    ("yaml_read.zig", "if (text.len > \"false\".len and std.ascii", "if (text.len > \"null\".len and std.ascii"),
    ("yaml.zig", "'.', 'i', 'I', 'n', 'N' => if", "'.', 'I', 'n', 'N' => if"),
    ("bson.zig", "_ => error.UnsupportedBsonType,\n            };", "_ => .null,\n            };"),
    ("wire.zig", "        if (info.mode == .nonexhaustive) {", "        if (false) {"),
    ("wire.zig", "            typed.setSentinel(T, &out);\n", ""),
    ("diagnostic.zig", "    if (min == null and max == null) return writer.writeAll(what ++ \" is out of range\");\n", ""),
    ("json.zig", "if (!frame.first) switch (meta.utf16Order(", "if (frame.prev_len != 0) switch (meta.utf16Order("),
    ("wire.zig", "const bits = if (meta.isTargetSized(info.tag_type)) 64 else tag.bits;", "const bits = tag.bits;"),
    ("float_text.zig", "    if (decimal.count > digits_max or", "    if (decimal.count > digits_max + 1 or"),
    ("typed.zig", "                        if (comptime merge_extras) {\n                            const key", "                        if (comptime !merge_extras) {} else if (!omitted) {\n                            const key"),
    ("cbor.zig", "                    self.in_key = true;\n                    defer self.in_key = false;\n", ""),
    ("cbor.zig", "                    defer self.in_key = false;\n", ""),
    ("cbor.zig", "            const in_order = std.sort.isSorted(CanonicalEntry, entries.items, Sort{ .bytes = keys }, Sort.less);", "            const in_order = true;"),
    ("cbor.zig", "        const joined = entry.joined != not_joined;", "        const joined = false;"),
    ("cbor.zig", "        self.out += offset;\n        var cursor = at;", "        var cursor = at;", "    fn joinKey(self: *CanonicalWriter, at: usize, offset: usize) !usize {", "    fn joinKey(self: *CanonicalWriter, at: usize, offset: usize) !usize {\n        _ = offset;"),
    ("typed_resume.zig", "len else sizing.firstItems(len, 1, null, 1));", "len else len);"),
    ("typed_resume.zig", "        try typed.growList(u8, allocator, &leaf.buf, leaf.at, leaf.len);", "        leaf.buf = try allocator.realloc(leaf.buf, leaf.len + 1);"),
    ("document.zig", "            try storage.count(1); // the root\n", ""),
    ("document.zig", "        try self.count(2);\n", ""),
    ("document.zig", "        try self.count(1);\n", ""),
    ("document.zig", "        if (table.entries.capacity == 0) try table.entries.ensureTotalCapacityPrecise(self.allocator, 1);\n", ""),
    ("zon_read.zig", ", .recover = false }", " }"),
    ("zon_read.zig", "            if (ast.errors.len != 0) return self.refuse(ast.errors[0].token, ast.errorOffset(ast.errors[0]));\n", ""),
    ("zon_read.zig", "                    .failure => |err| return self.refuse(token, 1 + err.offset()),", "                    .failure => {},"),
    ("zon_read.zig", "                if (text.len == 0 or std.mem.findScalar(u8, text, 0) != null) return self.refuse(token, 0);", "                if (text.len == 0) return self.refuse(token, 0);"),
    ("zon_read.zig", "                if (text.len == 0 or std.mem.findScalar(u8, text, 0) != null) return self.refuse(token, 0);", "                if (std.mem.findScalar(u8, text, 0) != null) return self.refuse(token, 0);"),
    ("zon_read.zig", ".identifier => if (word(ast.tokenSlice(token)) == null) return self.refuse(token, 0),", ".identifier => {},"),
    ("zon_read.zig", "if (!std.mem.eql(u8, ast.tokenSlice(operand_token), \"inf\")) return self.refuse(token, 0),", "{},"),
    ("zon_read.zig", "if (negative and value == 0) return self.refuse(token, 0),", "{ _ = value; },", "        fn checkNumber(self: *Self, token: Ast.TokenIndex, negative: bool) error{ParseZon}!void {", "        fn checkNumber(self: *Self, token: Ast.TokenIndex, negative: bool) error{ParseZon}!void {\n            _ = negative;"),
    ("zon_read.zig", "for (names.items) |earlier| if (std.mem.eql(u8, earlier.text, name.text)) return self.refuse(earlier.token, 0);", ""),
    ("zon_read.zig", "                if (std.mem.eql(u8, a.text, b.text)) return self.refuse(@min(a.token, b.token), 0);", "                _ = .{ a, b };"),
    ("zon_read.zig", "            try self.validate(ast.rootDecls()[0], &field_names);\n", ""),
    ("zon_read.zig", "if (base == .decimal) return number_text.integerFromDecimal(T, literal.negative, literal.text);", "if (base == .decimal) return number_text.integerFromDecimal(T, false, literal.text);"),
    ("float_text.zig", "return if (std.mem.indexOfScalar(u8, text, '_') == null) parsePlain(T, text) else nearest(T, text);", "return parsePlain(T, text);"),
    ("yaml_read.zig", "'_' => separator = true,", "'_' => separator = false,"),
    ("float_text.zig", "return if (F == f32 or F == f64)", "return if (F == f16 or F == f32 or F == f64)"),
    ("float_text.zig", "return at != 0 and at + 1 != text.len and isDigitOf(text[at - 1], base) and", "return at + 1 != text.len and"),
    ("float_text.zig", "if (text[at] == '.' and base == 16) {", "if (text[at] == '.') {"),
    ("float_text.zig", "if (!separates(text, at, base)) return error.InvalidCharacter;", ""),
    ("float_text.zig", "return decimalExponent(std.math.floatExponentMax(T) + 1) + 1;", "return decimalExponent(std.math.floatExponentMax(T) + 1);"),
    ("float_text.zig", "std.math.floatFractionalBits(T) - 1);", "std.math.floatFractionalBits(T) - 1) + 2;"),
    ("float_text.zig", "inexact = inexact or digit != 0;", "", "    var inexact = false;", "    const inexact = false;"),
    ("float_text.zig", "    inexact = inexact or !rest.toConst().eqlZero();\n", ""),
    ("float_text.zig", "        inexact = trailingZeros(digits) < -shift;\n", ""),
    ("float_text.zig", "        const inexact = trailingZeros(value.toConst()) < cut;", "        const inexact = false;"),
    ("float_text.zig", "const up = half and (below or kept & 1 == 1);", "const up = half;", "    const below = inexact or @ctz(mantissa) < cut - 1;", "    const below = inexact or @ctz(mantissa) < cut - 1; _ = &below;"),
    ("float_text.zig", "const up = half and (below or kept & 1 == 1);", "const up = half and below;"),
    ("float_text.zig", "const digit: Limb = if (taken == count) 1 else digit: {", "const digit: Limb = if (taken == count) 0 else digit: {"),
    ("float_text.zig", "@max(exponent + bits - 1, std.math.floatExponentMin(T))", "(exponent + bits - 1)"),
    ("float_text.zig", "or @abs(decimal.exponent) >= powers.len) return null;", ") return null;"),
    ("float_text.zig", "        while (five < 1 << std.math.floatFractionalBits(T) + 1) : (five *= 5) {", "        while (five < 1 << std.math.floatFractionalBits(T) + 4) : (five *= 5) {"),
    ("typed.zig", "orelse return .{ .min = null, .max = null };", "orelse return .{ .min = std.math.cast(i128, std.math.minInt(I)), .max = null };"),
    ("document.zig", "            .dotted, .explicit, .inlined => error.DuplicateField,\n", "            .dotted, .inlined => error.DuplicateField,\n            .explicit => .explicit,\n"),
    ("document.zig", "            .dotted, .explicit, .inlined => error.DuplicateField,\n", "            .dotted, .explicit => error.DuplicateField,\n            .inlined => .inlined,\n"),
    ("document.zig", "            .explicit, .inlined => error.DuplicateField,\n", "            .explicit => error.DuplicateField,\n            .inlined => .inlined,\n"),
    ("document.zig", "            .inlined => error.DuplicateField,\n        };\n    }\n};", "            .inlined => state,\n        };\n    }\n};"),
    ("document.zig", "            .implicit, .dotted => .dotted,\n", "            .implicit, .dotted => state,\n"),
    ("toml_read.zig", "                _ = try (try lastTable(array)).state.passed();\n", "                _ = try lastTable(array);\n"),
    ("toml_read.zig", "        const table = try self.newTable(.inlined);", "        const table = try self.newTable(.dotted);"),
    ("toml_read.zig", "if (by == .header) .implicit else .dotted", "if (by == .header) .explicit else .dotted"),
    ("toml_read.zig", "return depth + 1;", "return depth;"),
    ("toml_read.zig", "        if (self.peek() != close) return error.UnexpectedToken;\n", "", "    fn endItem(self: *Parser, close: u8) Error!void {", "    fn endItem(self: *Parser, close: u8) Error!void {\n        _ = close;"),
    ("toml_read.zig", "        if (self.eof()) return error.UnexpectedEndOfInput;\n        if (self.peek() != close)", "        if (self.peek() != close)"),
    ("toml_read.zig", "        if (multiline) self.skipFirstNewline();\n", ""),
    ("toml_read.zig", "        if (std.mem.startsWith(u8, rest, \"\\r\\n\")) self.index += 2;\n", ""),
    ("toml_read.zig", "self.index < first + 5", "self.index < first + 3"),
    ("toml_read.zig", "self.peek() == quote and self.index < first + 5", "self.peek() == quote"),
    ("toml_read.zig", "if (self.index - first < 3) null", "if (self.index - first < 2) null"),
    ("toml_read.zig", "'\\n' => if (!multiline) return error.InvalidStringCharacter,", "'\\n' => {},"),
    ("toml_read.zig", "'\\r' => if (!multiline or self.peek() != '\\n') return", "'\\r' => if (!multiline) return"),
    ("toml_read.zig", "'\\\\' => if (quote == '\"') {", "'\\\\' => if (true) {"),
    ("toml_read.zig", "if (!multiline or !try self.skipLineEnd())", "if (!try self.skipLineEnd())"),
    ("toml_read.zig", "            self.index = start;\n            return false;", "            return true;", "    fn skipLineEnd(self: *Parser) Error!bool {\n        const start = self.index;", "    fn skipLineEnd(self: *Parser) Error!bool {\n        const start = self.index; _ = &start;"),
    ("toml_read.zig", "        if (std.mem.startsWith(u8, self.input, \"\\u{feff}\")) self.index = \"\\u{feff}\".len;\n", ""),
    ("toml.zig", "std.meta.Elem(Sequence) == u8 or isArrayOfStructs(Sequence)", "std.meta.Elem(Sequence) == u8"),
    ("toml.zig", ".depth = self.depth };", ".depth = 0 };"),
    ("toml.zig", "        self.first_member = false;\n    }\n\n    pub fn endStruct", "    }\n\n    pub fn endStruct", "        try self.writer.writeAll(if (self.first_member) \" \" else \", \");\n        try writeKey(self.writer, name);\n        try self.writer.writeAll(\" = \");\n        return true;\n    }\n\n    pub fn endStructField(self: *Self, comptime Parent: type, comptime name: []const u8, comptime FieldType: type) !void {", "        try self.writer.writeAll(if (self.first_member) \" \" else \", \");\n        try writeKey(self.writer, name);\n        try self.writer.writeAll(\" = \");\n        return true;\n    }\n\n    pub fn endStructField(self: *Self, comptime Parent: type, comptime name: []const u8, comptime FieldType: type) !void {\n        _ = self;"),
    ("value.zig", "path.len + 1 else 0", "path.len else 0"),
    ("value.zig", "            _ = try document.deeper(depth, error.JsonNestingTooDeep);\n", ""),
    ("value.zig", "            _ = try document.deeper(depth, error.YamlNestingTooDeep);\n", ""),
    ("value.zig", "            _ = try document.deeper(depth, error.TomlNestingTooDeep);\n", ""),
    ("value.zig", "            _ = try document.deeper(depth, error.ZonNestingTooDeep);\n", ""),
    ("value.zig", "const inner = try document.deeper(depth, error.CborNestingTooDeep);", "const inner = depth;"),
    ("value.zig", "const inner = try document.deeper(depth, error.CborNestingTooDeep);\n            try cbor_format.writeMajorValue(writer, 5, entries.len);", "const inner = depth;\n            try cbor_format.writeMajorValue(writer, 5, entries.len);"),
    ("value.zig", "const inner = try document.deeper(depth, error.MsgpackNestingTooDeep);", "const inner = depth;"),
    ("value.zig", "const inner = try document.deeper(depth, error.MsgpackNestingTooDeep);\n            try msgpack_format.writeMapHeader(writer, entries.len);", "const inner = depth;\n            try msgpack_format.writeMapHeader(writer, entries.len);"),
    ("value.zig", "const inner = try document.deeper(depth, error.BsonNestingTooDeep);", "const inner = depth;"),
    ("value.zig", "try self.write(&child, item.object, try document.deeper(inner, error.TomlNestingTooDeep));", "try self.write(&child, item.object, inner);"),
    ("toml.zig", "try typed.serializeWithin(&inner, value, cfg, Format, .{});", "_ = cfg;\n        try typed.serializeWithin(&inner, value, .{}, Format, .{});"),
    ("yaml.zig", "try typed.serializeWithin(&inner, value, cfg, Format, .{});", "_ = cfg;\n                try typed.serializeWithin(&inner, value, .{}, Format, .{});"),
    ("yaml.zig", "try self.writer.writeAll(if (len == 0) \"[\" else \"[ \");", "try self.writer.writeAll(\"[ \");", "\n    pub fn beginArray(self: *Self, comptime Child: type, len: usize) !void {", "\n    pub fn beginArray(self: *Self, comptime Child: type, len: usize) !void {\n        _ = len;"),
    ("yaml.zig", "self.depth = try document.deeper(self.depth, error.YamlNestingTooDeep);\n        try self.writer.writeAll(if", "self.depth += 1;\n        try self.writer.writeAll(if"),
    ("yaml.zig", "if (index != 0) try self.writer.writeAll(\", \");", "if (index != 0) try self.writer.writeAll(\" \");"),
    ("yaml.zig", "!maybeNumber(text)", "true", "fn maybeNumber(", "pub fn maybeNumber("),
    ("yaml.zig", "return points < 2;", "return true;", "'.' => points += 1,", "'.' => {},", "    var points: usize = 0;\n", ""),
    ("yaml.zig", "return points < 2;", "return points < 1;"),
    ("yaml.zig", "'a'...'f', 'A'...'F', 'x', 'X', 'o', 'O', '_', '+', '-' => {},", "'a'...'f', 'x', 'o', '_', '+', '-' => {},"),
    ("yaml.zig", "'a'...'f', 'A'...'F', 'x', 'X', 'o', 'O', '_', '+', '-' => {},", "'A'...'F', 'X', 'O', '_', '+', '-' => {},"),
    ("yaml.zig", "'O', '_', '+', '-' => {},", "'O', '+', '-' => {},"),
    ("yaml.zig", "'O', '_', '+', '-' => {},", "'O', '_', '-' => {},"),
    ("yaml.zig", "'O', '_', '+', '-' => {},", "'O', '_', '+' => {},"),
    ("yaml.zig", "        else => return false,\n    };\n    return points < 2;", "        else => {},\n    };\n    return points < 2;"),
]
# Not reproducible by a source mutation (equivalent or structural): the BSON `readBytes` text arm
# (covered by typed.readByteToken), the `supports_unions` and `supports_integer_keys` compile gates,
# the unreachable else branch of JSON parseStringToken, the compile-time UTF-8 check of a name
# (`writeName` in cbor.zig, `quotedName` in json.zig), the reset of `high` after an escape in the
# JSON reader (without it a run is checked that needed no check), the big-endian branch of the
# vector scan in bulk.zig, which a little-endian host does not compile, and `findSpecial`'s choice
# of the two-stage scan, which changes only speed (the two-stage scan is tested directly), and the
# finite check of `canonicalizeNumber` in json.zig (the text of an infinite `f64` is `inf`, which
# `sameDecimalValue` refuses with the same `error.InexactNumber`).


# The most address space that a process of a mutant's run may take. A mutant can remove the bound that keeps a read's memory small, and its test
# would then take all the memory of the host. The compiler does not run in 1 GiB.
MEMORY_LIMIT = 2 * 1024**3
# The most processor time of a process. The longest that passes takes some 13 seconds.
CPU_LIMIT = 30
# Of one test, in wall time.
TEST_TIMEOUT = "3m"
# A worker deletes its caches after so many mutants, which bounds the disk that a run takes.
CACHE_MUTANTS = 25
HINTS = os.path.join("tests", "mutant_kills.json")


def limit_process():
    import resource  # Unix only, and `--check` runs anywhere

    resource.setrlimit(resource.RLIMIT_AS, (MEMORY_LIMIT, MEMORY_LIMIT))
    resource.setrlimit(resource.RLIMIT_CPU, (CPU_LIMIT, CPU_LIMIT + 5))


def mutate(text, mutant):
    """The source of a file with the edits of the mutant, or None when a pattern is gone."""
    for old, new in zip(mutant[1::2], mutant[2::2]):
        if old not in text:
            return None
        text = text.replace(old, new, 1)
    return text


def hint_key(mutant):
    return hashlib.sha256("\0".join(mutant).encode()).hexdigest()[:16]


def named_test(output, parts):
    """The part and the filter of the failed test that the output names, or None."""
    test = re.search(r"^error: '([\w.]+)\.test\.(.+?)' (?:failed|leaked|crashed|terminated|timed out)", output, re.M)
    if not test:
        return None
    part = "test-" + test[1].removesuffix("_generated")
    return part if part in parts else "test-root", test[2]


class Stopped(Exception):
    pass


class Run:
    """The state that the workers share."""

    def __init__(self, indexes, work):
        self.work = work
        self.lock = threading.Lock()
        self.stopped = False
        self.processes = set()
        self.total = len(indexes)
        self.indexes = iter(indexes)
        self.hints = read_hints()
        self.found = {}
        # How many mutants each part kills: of one source file, and of all.
        self.kills = collections.defaultdict(collections.Counter)
        for mutant in MUTANTS:
            if hint := self.hints.get(hint_key(mutant)):
                self.kills[mutant[0]][hint[0]] += 1
                self.kills[None][hint[0]] += 1
        self.verdicts = 0
        self.killed = set()
        self.failure = None
        listed = subprocess.run(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"], check=True, capture_output=True, text=True)
        self.files = [f for f in listed.stdout.split("\0") if os.path.isfile(f)]

    def next_index(self):
        with self.lock:
            return next(self.indexes, None)

    def report(self, index, verdict, hint):
        """`hint` is the part and the filter that killed the mutant, or None."""
        mutant = MUTANTS[index]
        with self.lock:
            self.verdicts += 1
            print(f"[{self.verdicts}/{self.total}] {index} {mutant[0]}: {verdict} | {mutant[1][:56]!r}", flush=True)
            if hint:
                self.killed.add(index)
                self.found[hint_key(mutant)] = hint

    def stop(self, failure=None):
        with self.lock:
            self.failure = self.failure or failure
            self.stopped = True
            for process in self.processes:
                kill(process)


def kill(process):
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


class Worker(threading.Thread):
    def __init__(self, shared, number):
        super().__init__()
        self.shared = shared
        self.dir = os.path.join(shared.work, str(number))
        self.controls = 0

    def run(self):
        try:
            self.work()
        except Stopped:
            pass
        except Exception as err:
            self.shared.stop(f"{type(err).__name__}: {err}")

    def work(self):
        self.copy_checkout()
        status, listing = self.zig("cache", "-l")
        if status != 0:
            raise RuntimeError(listing)
        self.parts = set(re.findall(r"^  (test-\S+)", listing, re.M))
        done = 0
        while (index := self.shared.next_index()) is not None:
            self.shared.report(index, *self.judge(index))
            done += 1
            if done % CACHE_MUTANTS == 0:
                for cache in ("cache", "control-cache"):
                    shutil.rmtree(os.path.join(self.dir, cache), ignore_errors=True)

    def copy_checkout(self):
        for file in self.shared.files:
            target = os.path.join(self.dir, file)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            shutil.copy(file, target)
        if os.path.isdir("zig-pkg"):
            os.symlink(os.path.join(ROOT, "zig-pkg"), os.path.join(self.dir, "zig-pkg"))

    def zig(self, cache, *args):
        """The exit status and the output of a `zig build`, which runs one process at a time."""
        shared = self.shared
        command = ["nice", "-n", "19", "zig", "build", *args, "-j1", "-Dstrip", "--test-timeout", TEST_TIMEOUT, "--cache-dir", cache]
        with shared.lock:
            if shared.stopped:
                raise Stopped
            # A process group of its own, so that a stop ends the test binaries too.
            process = subprocess.Popen(command, cwd=self.dir, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", start_new_session=True, preexec_fn=limit_process)
            shared.processes.add(process)
        output, _ = process.communicate()
        with shared.lock:
            shared.processes.discard(process)
            if shared.stopped:
                raise Stopped
        return process.returncode, output

    def order(self, name, hint):
        """The parts and filters to try for a mutant of the file `name`: what killed it last time, its part, and then every part, those first that
        kill mutants of the same file, then the short `compile-fail` ones."""
        if hint:
            yield hint
            if hint[1]:
                yield hint[0], None
        same_file, all_files = self.shared.kills[name], self.shared.kills[None]
        for part in sorted(self.parts, key=lambda part: (-same_file[part], not part.startswith("test-compile-fail-"), -all_files[part], part)):
            yield part, None

    def judge(self, index):
        """The verdict on a mutant, and the part and the filter that killed it, or None."""
        mutant = MUTANTS[index]
        path = os.path.join(self.dir, "src", mutant[0])
        with open(path) as file:
            text = file.read()
        mutated = mutate(text, mutant)

        def fails(source, cache, part, test):
            with open(path, "w") as file:
                file.write(source)
            status, output = self.zig(cache, part, *([f"-Dtest-filter={test}"] if test else []))
            return output if status != 0 else None

        try:
            for part, test in self.order(mutant[0], self.shared.hints.get(hint_key(mutant))):
                if part not in self.parts or (output := fails(mutated, "cache", part, test)) is None:
                    continue
                for hint in dict.fromkeys(filter(None, (named_test(output, self.parts), (part, None)))):
                    # Zig does not run a source again that has passed, and the comment makes it a new one.
                    self.controls += 1
                    if (control := fails(f"{text}\n// {self.controls}\n", "control-cache", *hint)) is not None:
                        return f"NO VERDICT: {hint[0]} fails without the mutant too: {first_error(control)}", None
                    # A broken cache names no failed test. So a failure without a name has to come from the cache that the control just used,
                    # and one with a name comes from the compile that the first run left.
                    if fails(mutated, "cache" if hint[1] else "control-cache", *hint) is not None:
                        return f"KILLED by {hint[0]} {hint[1] and repr(hint[1]) or first_error(output)}", hint
            return "SURVIVED", None
        finally:
            with open(path, "w") as file:
                file.write(text)


def first_error(output):
    error = re.search(r"error: \S.*", output)
    if not error:
        return "[the expected compile error is gone]" if "but not found:" in output else "[no error line]"
    return f"[{error[0][:160]}]"


def check():
    """Every pattern must still be in the source, and be the code it was written for, and every mutant legal Zig: lists the others."""

    def fault(mutant):
        with open(os.path.join("src", mutant[0])) as file:
            text = mutate(file.read(), mutant)
        if text is None:
            return "PATTERN NOT FOUND"
        # An unused name or a syntax error is a kill that no guard has earned.
        checked = subprocess.run(["zig", "ast-check"], input=text, capture_output=True, text=True)
        return checked.returncode and "NOT LEGAL ZIG: " + checked.stderr.partition("\n")[0]

    with concurrent.futures.ThreadPoolExecutor() as pool:
        faults = [(index, found) for index, found in enumerate(pool.map(fault, MUTANTS)) if found]
    for index, found in faults:
        print(f"{index} {MUTANTS[index][0]}: {found} | {MUTANTS[index][1][:60]!r}")
    print(f"{len(MUTANTS)} mutants, {len(faults)} with a fault")
    return 1 if faults else 0


def read_hints():
    if not os.path.exists(HINTS):
        return {}
    with open(HINTS) as file:
        return {key: tuple(hint) for key, hint in json.load(file).items()}


def write_hints(run):
    """The hints of the mutants that exist, one on each line."""
    known = {**run.hints, **run.found}
    lines = [f"  {json.dumps(key)}: {json.dumps(known[key])}" for key in sorted({hint_key(m) for m in MUTANTS} & known.keys())]
    with open(HINTS, "w") as file:
        file.write("{\n" + ",\n".join(lines) + "\n}\n")
    print(f"wrote {HINTS}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("indexes", nargs="*", type=int)
    parser.add_argument("--jobs", type=int, default=3)
    parser.add_argument("--missing", action="store_true", help="only the mutants without a hint")
    parser.add_argument("--check", action="store_true")
    options = parser.parse_args()
    if options.jobs < 1:
        parser.error("--jobs must be at least 1")
    # No verdict on a mutant that is stale or illegal.
    status = check()
    if status or options.check:
        return status
    indexes = options.indexes or range(len(MUTANTS))
    if options.missing:
        hints = read_hints()
        indexes = [index for index in indexes if hint_key(MUTANTS[index]) not in hints]
    os.makedirs("tmp", exist_ok=True)
    run = Run(indexes, tempfile.mkdtemp(prefix="mutants-", dir=os.path.join(ROOT, "tmp")))
    workers = [Worker(run, number) for number in range(min(options.jobs, len(indexes)))]
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    try:
        for worker in workers:
            worker.start()
        for worker in workers:
            worker.join()
    except KeyboardInterrupt:
        run.stop("interrupted")
        for worker in workers:
            worker.join()
    shutil.rmtree(run.work, ignore_errors=True)
    if run.failure:
        print(run.failure)
    others = sorted(set(indexes) - run.killed)
    print(f"{len(run.killed)} of {len(set(indexes))} mutants were killed")
    if others:
        print("not killed, see their lines (no line is no verdict):", *others)
    write_hints(run)
    return 1 if others else 0


if __name__ == "__main__":
    sys.exit(main())
