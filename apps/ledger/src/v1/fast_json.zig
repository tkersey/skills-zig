const std = @import("std");
const definition_core = @import("definition_core");

pub const ParseOptions = struct {
    parse_numbers: bool = true,
    copy_strings: bool = false,
};

pub const ParseMeta = struct {
    has_fallback_float: bool = false,
    has_number_string: bool = false,
};

pub const ParsedValue = struct {
    value: std.json.Value,
    meta: ParseMeta = .{},
};

const max_fast_depth: usize = 256;
const max_canonical_depth: usize = 256;
const Vec16 = @Vector(16, u8);

const ObjectFrame = struct {
    map: std.json.ObjectMap,
    pending_key: []const u8,
};

const ParseFrame = union(enum) {
    array: std.json.Array,
    object: ObjectFrame,
};

const Parser = struct {
    allocator: std.mem.Allocator,
    input: []const u8,
    pos: usize = 0,
    options: ParseOptions,
    meta: ParseMeta = .{},

    fn skipWs(self: *Parser) void {
        while (self.pos < self.input.len) : (self.pos += 1) {
            switch (self.input[self.pos]) {
                ' ', '\t', '\r', '\n' => {},
                else => return,
            }
        }
    }

    fn parse(self: *Parser) !std.json.Value {
        const value = try self.parseOne();
        if (self.pos != self.input.len) return error.SyntaxError;
        return value;
    }

    fn parseOne(self: *Parser) !std.json.Value {
        var frames: [max_fast_depth]ParseFrame = undefined;
        var depth: usize = 0;
        self.skipWs();
        var steps: usize = 0;
        const max_steps = self.input.len + 1;
        while (steps <= max_steps) : (steps += 1) {
            const produced = try self.parseValueOrPush(&frames, &depth);
            var value = produced orelse continue;
            while (depth > 0) {
                const done = try self.finishFrame(&frames[depth - 1], &value);
                if (!done) break;
                depth -= 1;
            }
            if (depth == 0) {
                self.skipWs();
                return value;
            }
        }
        return error.SyntaxError;
    }

    fn parseValueOrPush(
        self: *Parser,
        frames: *[max_fast_depth]ParseFrame,
        depth: *usize,
    ) !?std.json.Value {
        if (self.pos >= self.input.len) return error.UnexpectedEndOfInput;
        return switch (self.input[self.pos]) {
            '{' => try self.beginObject(frames, depth),
            '[' => try self.beginArray(frames, depth),
            '"' => .{ .string = try self.parseString() },
            't' => try self.parseLiteral("true", .{ .bool = true }),
            'f' => try self.parseLiteral("false", .{ .bool = false }),
            'n' => try self.parseLiteral("null", .null),
            '-', '0'...'9' => try self.parseNumber(),
            else => error.SyntaxError,
        };
    }

    fn beginObject(
        self: *Parser,
        frames: *[max_fast_depth]ParseFrame,
        depth: *usize,
    ) !?std.json.Value {
        self.pos += 1;
        self.skipWs();
        if (self.pos >= self.input.len) return error.UnexpectedEndOfInput;
        if (self.input[self.pos] == '}') {
            self.pos += 1;
            return .{ .object = .empty };
        }
        if (depth.* >= max_fast_depth) return error.FastDepthExceeded;
        const key = try self.parseObjectKey();
        frames[depth.*] = .{
            .object = .{
                .map = .empty,
                .pending_key = key,
            },
        };
        depth.* += 1;
        return null;
    }

    fn beginArray(
        self: *Parser,
        frames: *[max_fast_depth]ParseFrame,
        depth: *usize,
    ) !?std.json.Value {
        self.pos += 1;
        self.skipWs();
        if (self.pos >= self.input.len) return error.UnexpectedEndOfInput;
        if (self.input[self.pos] == ']') {
            self.pos += 1;
            return .{ .array = std.json.Array.init(self.allocator) };
        }
        if (depth.* >= max_fast_depth) return error.FastDepthExceeded;
        frames[depth.*] = .{ .array = std.json.Array.init(self.allocator) };
        depth.* += 1;
        return null;
    }

    fn finishFrame(
        self: *Parser,
        frame: *ParseFrame,
        value: *std.json.Value,
    ) !bool {
        switch (frame.*) {
            .array => |*array| {
                try array.append(value.*);
                self.skipWs();
                if (self.pos >= self.input.len) return error.UnexpectedEndOfInput;
                if (self.input[self.pos] == ',') {
                    self.pos += 1;
                    self.skipWs();
                    return false;
                }
                if (self.input[self.pos] == ']') {
                    self.pos += 1;
                    value.* = .{ .array = array.* };
                    return true;
                }
                return error.SyntaxError;
            },
            .object => |*obj| {
                const gop = try obj.map.getOrPut(self.allocator, obj.pending_key);
                if (gop.found_existing) return error.DuplicateField;
                gop.value_ptr.* = value.*;
                self.skipWs();
                if (self.pos >= self.input.len) return error.UnexpectedEndOfInput;
                if (self.input[self.pos] == ',') {
                    self.pos += 1;
                    self.skipWs();
                    obj.pending_key = try self.parseObjectKey();
                    return false;
                }
                if (self.input[self.pos] == '}') {
                    self.pos += 1;
                    value.* = .{ .object = obj.map };
                    return true;
                }
                return error.SyntaxError;
            },
        }
    }

    fn parseObjectKey(self: *Parser) ![]const u8 {
        if (self.pos >= self.input.len) return error.UnexpectedEndOfInput;
        if (self.input[self.pos] != '"') return error.SyntaxError;
        const key = try self.parseString();
        self.skipWs();
        if (self.pos >= self.input.len) return error.UnexpectedEndOfInput;
        if (self.input[self.pos] != ':') return error.SyntaxError;
        self.pos += 1;
        self.skipWs();
        return key;
    }

    fn parseLiteral(
        self: *Parser,
        comptime literal: []const u8,
        result: std.json.Value,
    ) !std.json.Value {
        for (literal) |expected| {
            if (self.pos >= self.input.len) return error.UnexpectedEndOfInput;
            if (self.input[self.pos] != expected) return error.SyntaxError;
            self.pos += 1;
        }
        return result;
    }

    fn parseString(self: *Parser) ![]const u8 {
        self.pos += 1;
        const start = self.pos;
        const stop = scanPlainAsciiString(self.input, self.pos) orelse
            return error.UnexpectedEndOfInput;
        self.pos = stop;
        const byte = self.input[stop];
        if (byte == '"') {
            self.pos += 1;
            const raw = self.input[start..stop];
            return if (self.options.copy_strings)
                try self.allocator.dupe(u8, raw)
            else
                raw;
        }
        if (byte < 0x20) return error.SyntaxError;
        if (byte == '\\') return self.parseEscapedString(start);
        return self.parseUtf8OrEscapedString(start);
    }

    fn parseUtf8OrEscapedString(self: *Parser, start: usize) ![]const u8 {
        const stop = scanStringSpecial(self.input, self.pos) orelse {
            try validateUtf8PrefixForEof(self.input[start..]);
            return error.UnexpectedEndOfInput;
        };
        self.pos = stop;
        const byte = self.input[stop];
        if (byte < 0x20) return error.SyntaxError;
        if (byte == '"') {
            const raw = self.input[start..stop];
            if (!std.unicode.utf8ValidateSlice(raw)) return error.SyntaxError;
            self.pos += 1;
            return if (self.options.copy_strings)
                try self.allocator.dupe(u8, raw)
            else
                raw;
        }
        const prefix = self.input[start..stop];
        if (!std.unicode.utf8ValidateSlice(prefix)) return error.SyntaxError;
        return self.parseEscapedString(start);
    }

    fn parseEscapedString(self: *Parser, start: usize) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(self.allocator, self.input[start..self.pos]);
        while (self.pos < self.input.len) {
            const byte = self.input[self.pos];
            if (byte == '"') {
                self.pos += 1;
                return out.items;
            }
            if (byte == '\\') {
                try self.decodeEscape(&out);
                continue;
            }
            const chunk_start = self.pos;
            const stop = scanStringSpecial(self.input, self.pos) orelse {
                try validateUtf8PrefixForEof(self.input[chunk_start..]);
                return error.UnexpectedEndOfInput;
            };
            if (self.input[stop] < 0x20) return error.SyntaxError;
            const chunk = self.input[chunk_start..stop];
            if (!std.unicode.utf8ValidateSlice(chunk)) return error.SyntaxError;
            try out.appendSlice(self.allocator, chunk);
            self.pos = stop;
        }
        return error.UnexpectedEndOfInput;
    }

    fn decodeEscape(self: *Parser, out: *std.ArrayList(u8)) !void {
        self.pos += 1;
        if (self.pos >= self.input.len) return error.UnexpectedEndOfInput;
        const esc = self.input[self.pos];
        self.pos += 1;
        switch (esc) {
            '"' => try out.append(self.allocator, '"'),
            '\\' => try out.append(self.allocator, '\\'),
            '/' => try out.append(self.allocator, '/'),
            'b' => try out.append(self.allocator, '\x08'),
            'f' => try out.append(self.allocator, '\x0c'),
            'n' => try out.append(self.allocator, '\n'),
            'r' => try out.append(self.allocator, '\r'),
            't' => try out.append(self.allocator, '\t'),
            'u' => try self.decodeUnicodeEscape(out),
            else => return error.SyntaxError,
        }
    }

    fn decodeUnicodeEscape(self: *Parser, out: *std.ArrayList(u8)) !void {
        const first = try self.readHex4();
        var codepoint: u21 = first;
        if (first >= 0xD800 and first <= 0xDBFF) {
            const low = try self.readLowSurrogateEscape();
            const high_bits: u21 = @as(u21, first - 0xD800) << 10;
            codepoint = 0x10000 + high_bits + @as(u21, low - 0xDC00);
        } else if (first >= 0xDC00 and first <= 0xDFFF) {
            return error.SyntaxError;
        }
        var utf8_buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(codepoint, &utf8_buf) catch
            return error.SyntaxError;
        try out.appendSlice(self.allocator, utf8_buf[0..len]);
    }

    fn readLowSurrogateEscape(self: *Parser) !u16 {
        if (self.pos >= self.input.len) return error.UnexpectedEndOfInput;
        if (self.input[self.pos] != '\\') return error.SyntaxError;
        self.pos += 1;
        if (self.pos >= self.input.len) return error.UnexpectedEndOfInput;
        if (self.input[self.pos] != 'u') return error.SyntaxError;
        self.pos += 1;
        if (self.pos >= self.input.len) return error.UnexpectedEndOfInput;
        switch (self.input[self.pos]) {
            'D', 'd' => self.pos += 1,
            else => return error.SyntaxError,
        }
        if (self.pos >= self.input.len) return error.UnexpectedEndOfInput;
        const second: u16 = switch (self.input[self.pos]) {
            'C'...'F' => @as(u16, self.input[self.pos] - 'A' + 10),
            'c'...'f' => @as(u16, self.input[self.pos] - 'a' + 10),
            else => return error.SyntaxError,
        };
        self.pos += 1;
        const third = try self.readHexDigit();
        const fourth = try self.readHexDigit();
        return (0xD << 12) | (second << 8) | (third << 4) | fourth;
    }

    fn readHex4(self: *Parser) !u16 {
        var value: u16 = 0;
        for (0..4) |_| {
            value = (value << 4) | try self.readHexDigit();
        }
        return value;
    }

    fn readHexDigit(self: *Parser) !u16 {
        if (self.pos >= self.input.len) return error.UnexpectedEndOfInput;
        const byte = self.input[self.pos];
        const digit: u16 = switch (byte) {
            '0'...'9' => byte - '0',
            'a'...'f' => byte - 'a' + 10,
            'A'...'F' => byte - 'A' + 10,
            else => return error.SyntaxError,
        };
        self.pos += 1;
        return digit;
    }

    fn parseNumber(self: *Parser) !std.json.Value {
        const start = self.pos;
        const is_float = try self.scanNumber();
        const raw = self.input[start..self.pos];
        if (!self.options.parse_numbers) {
            self.meta.has_number_string = true;
            return .{ .number_string = if (self.options.copy_strings)
                try self.allocator.dupe(u8, raw)
            else
                raw };
        }
        if (!is_float and !std.mem.eql(u8, raw, "-0")) {
            if (parseFastInt(raw)) |integer| return .{ .integer = integer };
        }
        const parsed = std.json.Value.parseFromNumberSlice(raw);
        switch (parsed) {
            .float => |num| {
                if (!std.math.isFinite(num) or @trunc(num) == num or @abs(num) < 1e-80) {
                    self.meta.has_fallback_float = true;
                }
                return parsed;
            },
            .number_string => |text| {
                self.meta.has_number_string = true;
                return .{ .number_string = if (self.options.copy_strings)
                    try self.allocator.dupe(u8, text)
                else
                    text };
            },
            else => return parsed,
        }
    }

    fn scanNumber(self: *Parser) !bool {
        if (self.input[self.pos] == '-') {
            self.pos += 1;
            if (self.pos >= self.input.len) return error.UnexpectedEndOfInput;
        }
        if (self.input[self.pos] == '0') {
            self.pos += 1;
        } else if (self.input[self.pos] >= '1' and self.input[self.pos] <= '9') {
            self.pos += 1;
            while (self.pos < self.input.len and isAsciiDigit(self.input[self.pos])) {
                self.pos += 1;
            }
        } else {
            return error.SyntaxError;
        }
        var is_float = false;
        if (self.pos < self.input.len and self.input[self.pos] == '.') {
            is_float = true;
            self.pos += 1;
            if (self.pos >= self.input.len) return error.UnexpectedEndOfInput;
            if (!isAsciiDigit(self.input[self.pos])) return error.SyntaxError;
            while (self.pos < self.input.len and isAsciiDigit(self.input[self.pos])) {
                self.pos += 1;
            }
        }
        if (self.pos < self.input.len and
            (self.input[self.pos] == 'e' or self.input[self.pos] == 'E'))
        {
            is_float = true;
            self.pos += 1;
            if (self.pos >= self.input.len) return error.UnexpectedEndOfInput;
            if (self.input[self.pos] == '+' or self.input[self.pos] == '-') {
                self.pos += 1;
                if (self.pos >= self.input.len) return error.UnexpectedEndOfInput;
            }
            if (!isAsciiDigit(self.input[self.pos])) return error.SyntaxError;
            while (self.pos < self.input.len and isAsciiDigit(self.input[self.pos])) {
                self.pos += 1;
            }
        }
        return is_float;
    }
};

/// Decode one array element at a time. Each returned value borrows input and the
/// caller's scratch arena. As with Parser, deeper inputs require std.json fallback.
pub const ArrayIterator = struct {
    remaining: []const u8,

    pub fn init(input: []const u8) ?ArrayIterator {
        const bytes = std.mem.trim(u8, input, " \t\r\n");
        if (bytes.len < 2 or bytes[0] != '[' or bytes[bytes.len - 1] != ']') return null;
        return .{ .remaining = std.mem.trim(u8, bytes[1 .. bytes.len - 1], " \t\r\n") };
    }

    pub fn next(self: *ArrayIterator, scratch: std.mem.Allocator) !?std.json.Value {
        if (self.remaining.len == 0) return null;
        var parser = Parser{ .allocator = scratch, .input = self.remaining, .options = .{} };
        const value = try parser.parseOne();
        var rest = self.remaining[parser.pos..];
        if (rest.len != 0) {
            if (rest[0] != ',' or rest.len == 1) return error.SyntaxError;
            rest = rest[1..];
        }
        self.remaining = rest;
        return value;
    }
};

fn validateUtf8PrefixForEof(bytes: []const u8) !void {
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        if (b < 0x80) {
            i += 1;
            continue;
        }
        const need: usize = switch (b) {
            0xC2...0xDF => 2,
            0xE0...0xEF => 3,
            0xF0...0xF4 => 4,
            else => return error.SyntaxError,
        };
        if (i + 1 >= bytes.len) return;
        const b1 = bytes[i + 1];
        const valid_b1 = switch (b) {
            0xE0 => b1 >= 0xA0 and b1 <= 0xBF,
            0xED => b1 >= 0x80 and b1 <= 0x9F,
            0xF0 => b1 >= 0x90 and b1 <= 0xBF,
            0xF4 => b1 >= 0x80 and b1 <= 0x8F,
            else => b1 >= 0x80 and b1 <= 0xBF,
        };
        if (!valid_b1) return error.SyntaxError;
        if (need >= 3) {
            if (i + 2 >= bytes.len) return;
            if (bytes[i + 2] < 0x80 or bytes[i + 2] > 0xBF) return error.SyntaxError;
        }
        if (need == 4) {
            if (i + 3 >= bytes.len) return;
            if (bytes[i + 3] < 0x80 or bytes[i + 3] > 0xBF) return error.SyntaxError;
        }
        i += need;
    }
}

fn isAsciiDigit(byte: u8) bool {
    return byte >= '0' and byte <= '9';
}

fn parseFastInt(raw: []const u8) ?i64 {
    const negative = raw[0] == '-';
    const digits = if (negative) raw[1..] else raw;
    if (digits.len == 0 or digits.len > 18) return null;
    var acc: i64 = 0;
    for (digits) |byte| {
        acc = acc * 10 + @as(i64, byte - '0');
    }
    return if (negative) -acc else acc;
}

fn scanPlainAsciiString(input: []const u8, start: usize) ?usize {
    var pos = start;
    const quote: Vec16 = @splat('"');
    const slash: Vec16 = @splat('\\');
    const low: Vec16 = @splat(0x20);
    const high: Vec16 = @splat(0x80);
    while (input.len - pos >= 16) : (pos += 16) {
        const chunk: Vec16 = input[pos..][0..16].*;
        const mask = (chunk == quote) | (chunk == slash) | (chunk < low) | (chunk >= high);
        if (std.simd.firstTrue(mask)) |offset| return pos + offset;
    }
    while (pos < input.len) : (pos += 1) {
        const byte = input[pos];
        if (byte == '"' or byte == '\\' or byte < 0x20 or byte >= 0x80) return pos;
    }
    return null;
}

fn scanStringSpecial(input: []const u8, start: usize) ?usize {
    var pos = start;
    const quote: Vec16 = @splat('"');
    const slash: Vec16 = @splat('\\');
    const low: Vec16 = @splat(0x20);
    while (input.len - pos >= 16) : (pos += 16) {
        const chunk: Vec16 = input[pos..][0..16].*;
        const mask = (chunk == quote) | (chunk == slash) | (chunk < low);
        if (std.simd.firstTrue(mask)) |offset| return pos + offset;
    }
    while (pos < input.len) : (pos += 1) {
        const byte = input[pos];
        if (byte == '"' or byte == '\\' or byte < 0x20) return pos;
    }
    return null;
}

pub fn parseValueLeaky(
    allocator: std.mem.Allocator,
    input: []const u8,
    options: ParseOptions,
) !std.json.Value {
    const parsed = try parseValueWithMetaLeaky(allocator, input, options);
    return parsed.value;
}

pub fn parseValueWithMetaLeaky(
    allocator: std.mem.Allocator,
    input: []const u8,
    options: ParseOptions,
) !ParsedValue {
    var parser: Parser = .{
        .allocator = allocator,
        .input = input,
        .options = options,
    };
    const value = parser.parse() catch |err| switch (err) {
        error.FastDepthExceeded => {
            const fallback = try std.json.parseFromSliceLeaky(
                std.json.Value,
                allocator,
                input,
                .{
                    .allocate = if (options.copy_strings) .alloc_always else .alloc_if_needed,
                    .duplicate_field_behavior = .@"error",
                    .parse_numbers = options.parse_numbers,
                },
            );
            return .{
                .value = fallback,
                .meta = .{ .has_fallback_float = true, .has_number_string = true },
            };
        },
        else => return err,
    };
    return .{ .value = value, .meta = parser.meta };
}

pub fn writeEventJsonStringSimd(
    writer: *std.Io.Writer,
    text: []const u8,
    escape_non_ascii: bool,
) !void {
    if (!escape_non_ascii) {
        return definition_core.canonical_json.writeCanonicalString(writer, text);
    }
    try writer.writeByte('"');
    var start: usize = 0;
    while (scanPlainAsciiString(text, start)) |index| {
        if (index > start) try writer.writeAll(text[start..index]);
        start = try writeEscapedEventUnit(writer, text, index);
    }
    if (start < text.len) try writer.writeAll(text[start..]);
    try writer.writeByte('"');
}

fn writeEscapedEventUnit(
    writer: *std.Io.Writer,
    text: []const u8,
    index: usize,
) !usize {
    const byte = text[index];
    if (byte < 0x80) {
        try writeEscapedAsciiUpper(writer, byte);
        return index + 1;
    }
    const seq_len = std.unicode.utf8ByteSequenceLength(byte) catch {
        try writeHexEscapeUpper(writer, byte);
        return index + 1;
    };
    if (index + seq_len > text.len) {
        try writeHexEscapeUpper(writer, byte);
        return index + 1;
    }
    const codepoint = std.unicode.utf8Decode(text[index .. index + seq_len]) catch {
        try writeHexEscapeUpper(writer, byte);
        return index + 1;
    };
    if (codepoint <= 0xFFFF) {
        try writeHexEscapeUpper(writer, @intCast(codepoint));
    } else {
        const scalar = codepoint - 0x1_0000;
        const high: u16 = 0xD800 + @as(u16, @intCast(scalar >> 10));
        const low: u16 = 0xDC00 + @as(u16, @intCast(scalar & 0x3FF));
        try writeHexEscapeUpper(writer, high);
        try writeHexEscapeUpper(writer, low);
    }
    return index + seq_len;
}

fn writeEscapedAsciiUpper(writer: *std.Io.Writer, byte: u8) !void {
    switch (byte) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\x08' => try writer.writeAll("\\b"),
        '\x0c' => try writer.writeAll("\\f"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        else => try writeHexEscapeUpper(writer, byte),
    }
}

fn writeHexEscapeUpper(writer: *std.Io.Writer, code: u16) !void {
    const hex = "0123456789ABCDEF";
    const buf = [_]u8{
        '\\',
        'u',
        hex[(code >> 12) & 0x0F],
        hex[(code >> 8) & 0x0F],
        hex[(code >> 4) & 0x0F],
        hex[code & 0x0F],
    };
    try writer.writeAll(&buf);
}

pub const ComparingWriter = struct {
    expected: []const u8,
    offset: usize = 0,
    mismatched: bool = false,
    writer: std.Io.Writer,

    pub fn init(expected: []const u8, buffer: []u8) ComparingWriter {
        return .{
            .expected = expected,
            .writer = .{ .vtable = &.{ .drain = drain }, .buffer = buffer },
        };
    }

    pub fn matches(self: *ComparingWriter) !bool {
        try self.writer.flush();
        return !self.mismatched and self.offset == self.expected.len;
    }

    fn observe(self: *ComparingWriter, bytes: []const u8) void {
        if (self.mismatched or bytes.len == 0) return;
        const remaining = self.expected.len - self.offset;
        if (bytes.len > remaining or
            !std.mem.eql(u8, self.expected[self.offset .. self.offset + bytes.len], bytes))
        {
            self.mismatched = true;
            return;
        }
        self.offset += bytes.len;
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) !usize {
        const self: *ComparingWriter = @alignCast(@fieldParentPtr("writer", writer));
        self.observe(writer.buffered());
        writer.end = 0;
        const slices = data[0 .. data.len - 1];
        const pattern = data[slices.len];
        var written = pattern.len * splat;
        for (slices) |bytes| {
            self.observe(bytes);
            written += bytes.len;
        }
        if (splat != 0 and pattern.len != 0) {
            var count: usize = 0;
            while (count < splat and !self.mismatched) : (count += 1) {
                self.observe(pattern);
            }
        }
        return written;
    }
};

const CanonicalFrame = struct {
    value: *const std.json.Value,
    sorted_keys: ?[][]const u8 = null,
    inline_keys: [16][]const u8 = undefined,
    inline_sorted: bool = false,
    index: usize = 0,
    started: bool = false,

    fn deinit(self: *CanonicalFrame, allocator: std.mem.Allocator) void {
        if (self.sorted_keys) |keys| allocator.free(keys);
        self.* = undefined;
    }
};

pub fn writeCanonicalJsonFast(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    value: std.json.Value,
) !void {
    var frames: [max_canonical_depth + 1]CanonicalFrame = undefined;
    frames[0] = .{ .value = &value };
    var count: usize = 1;
    defer for (frames[0..count]) |*frame| frame.deinit(allocator);
    while (count != 0) {
        const frame = &frames[count - 1];
        if (!frame.started) {
            if (!try startCanonicalFrame(allocator, writer, frame)) {
                frame.deinit(allocator);
                count -= 1;
                continue;
            }
        }
        const child = try nextCanonicalChild(writer, frame) orelse {
            frame.deinit(allocator);
            count -= 1;
            continue;
        };
        if (count == frames.len) return error.JsonNestingExceeded;
        frames[count] = .{ .value = child };
        count += 1;
    }
}

fn startCanonicalFrame(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    frame: *CanonicalFrame,
) !bool {
    frame.started = true;
    switch (frame.value.*) {
        .null => try writer.writeAll("null"),
        .bool => |flag| try writer.writeAll(if (flag) "true" else "false"),
        .integer => |num| try writer.print("{d}", .{num}),
        .float => |num| try definition_core.canonical_json.writeCanonicalFloat(writer, num),
        .number_string => |text| try definition_core.exact_number.writeCanonical(writer, text),
        .string => |text| try definition_core.canonical_json.writeCanonicalString(writer, text),
        .array => {
            try writer.writeByte('[');
            return true;
        },
        .object => |map| {
            const keys = map.keys();
            if (!keysAreSorted(keys)) {
                if (keys.len <= frame.inline_keys.len) {
                    @memcpy(frame.inline_keys[0..keys.len], keys);
                    insertionSortKeys(frame.inline_keys[0..keys.len]);
                    frame.inline_sorted = true;
                } else {
                    const copy = try allocator.dupe([]const u8, keys);
                    std.sort.heap([]const u8, copy, {}, lessThanKey);
                    frame.sorted_keys = copy;
                }
            }
            try writer.writeByte('{');
            return true;
        },
    }
    return false;
}

fn nextCanonicalChild(
    writer: *std.Io.Writer,
    frame: *CanonicalFrame,
) !?*const std.json.Value {
    switch (frame.value.*) {
        .array => |items| {
            if (frame.index == items.items.len) {
                try writer.writeByte(']');
                return null;
            }
            if (frame.index != 0) try writer.writeByte(',');
            const item = &items.items[frame.index];
            frame.index += 1;
            return item;
        },
        .object => |map| {
            const raw_keys = map.keys();
            const len = raw_keys.len;
            if (frame.index == len) {
                try writer.writeByte('}');
                return null;
            }
            if (frame.index != 0) try writer.writeByte(',');
            const idx = frame.index;
            frame.index += 1;
            if (frame.inline_sorted) {
                const key = frame.inline_keys[idx];
                try definition_core.canonical_json.writeCanonicalString(writer, key);
                try writer.writeByte(':');
                return map.getPtr(key).?;
            }
            if (frame.sorted_keys) |sorted| {
                const key = sorted[idx];
                try definition_core.canonical_json.writeCanonicalString(writer, key);
                try writer.writeByte(':');
                return map.getPtr(key).?;
            }
            try definition_core.canonical_json.writeCanonicalString(writer, raw_keys[idx]);
            try writer.writeByte(':');
            return &map.values()[idx];
        },
        else => unreachable,
    }
}

fn insertionSortKeys(keys: [][]const u8) void {
    for (1..keys.len) |i| {
        const key = keys[i];
        var j = i;
        while (j > 0 and std.mem.lessThan(u8, key, keys[j - 1])) : (j -= 1) {
            keys[j] = keys[j - 1];
        }
        keys[j] = key;
    }
}

pub fn keysAreSorted(keys: []const []const u8) bool {
    if (keys.len <= 1) return true;
    for (keys[1..], 0..) |key, i| {
        if (std.mem.order(u8, keys[i], key) != .lt) return false;
    }
    return true;
}

fn lessThanKey(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

test "array cursor consumes complete elements and rejects invalid separators" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var rows = ArrayIterator.init(" [ [1,2] , {\"key\":\"x,y\"}, -3 ] ").?;
    try std.testing.expectEqual(2, (try rows.next(allocator)).?.array.items.len);
    const object = (try rows.next(allocator)).?.object;
    try std.testing.expectEqualStrings("x,y", object.get("key").?.string);
    try std.testing.expectEqual(-3, (try rows.next(allocator)).?.integer);
    try std.testing.expect(try rows.next(allocator) == null);
    try std.testing.expect(ArrayIterator.init("[1] trailing") == null);
    for ([_][]const u8{ "[1 2]", "[1, ]", "[,1]", "[truefalse]", "[01]" }) |malformed| {
        var invalid = ArrayIterator.init(malformed).?;
        try std.testing.expectError(error.SyntaxError, invalid.next(allocator));
    }
    try std.testing.expectError(error.SyntaxError, parseValueLeaky(allocator, "1,2", .{}));
}

test "fast_json matches std.json on valid fixtures and edge cases" {
    const cases = [_][]const u8{
        "null",
        "true",
        "false",
        "0",
        "-0",
        "42",
        "-9223372036854775808",
        "9223372036854775807",
        "9223372036854775808",
        "1.0",
        "0.85",
        "-1.25e-10",
        "\"plain ascii string longer than sixteen bytes for simd\"",
        "\"escaped\\n\\t\\r\\b\\f\\\\\\/\\\"\\u0041\\uD83D\\uDE00caf\\u00e9\"",
        "\"utf8 emoji \xf0\x9f\x98\x80 and text\"",
        "{}",
        "[]",
        "{\"b\":[1,true,null,\"x\"],\"a\":{\"nested\":-0,\"k\":\"v\"}}",
    };
    for (cases) |input| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const fast_val = try parseValueLeaky(arena.allocator(), input, .{});
        var std_val = try std.json.parseFromSlice(
            std.json.Value,
            std.testing.allocator,
            input,
            .{ .duplicate_field_behavior = .@"error" },
        );
        defer std_val.deinit();
        const fast_canon = try definition_core.canonical_json.canonicalJsonAlloc(
            std.testing.allocator,
            fast_val,
        );
        defer std.testing.allocator.free(fast_canon);
        const std_canon = try definition_core.canonical_json.canonicalJsonAlloc(
            std.testing.allocator,
            std_val.value,
        );
        defer std.testing.allocator.free(std_canon);
        try std.testing.expectEqualStrings(std_canon, fast_canon);
    }
}

test "fast_json rejects invalid json and duplicate keys" {
    const invalid_cases = [_][]const u8{
        "",
        "{",
        "{\"a\":1,}",
        "[1,]",
        "{\"a\":1,\"a\":2}",
        "{\"a\":1,\"a\":01}",
        "{\"a\":1,\"a\":-01}",
        "{\"a\":1,\"a\":00}",
        "{\"a\":1,\"a\":01.5}",
        "{\"a\":1,\"a\":01e2}",
        "01",
        "-01",
        "-",
        "1.",
        "1.x",
        "1e",
        "1e+",
        "1e-",
        "1ex",
        "t",
        "tr",
        "tx",
        "fa",
        "fx",
        "nu",
        "nx",
        "\"unterminated",
        "\"raw\nnewline\"",
        "\"\\x41\"",
        "\"\\u0",
        "\"\\u0Z",
        "\"\\uD800",
        "\"\\uD800\\",
        "\"\\uD800\\u",
        "\"\\uD800\\uD",
        "\"\\uD800\\uDC",
        "\"\\uD800\\u00",
        "\"\\uD800\\uD0",
        "\"\\uD800\"",
        "\"\\uDC00\"",
        "\"\\uD800\\u0041\"",
        "\"\xff\"",
        "\"\xff",
        "\"a\\n\xff",
        "\"\xc2",
        "\"\xe0\x80",
        "\"\xe0\xa0",
        "\"\xed\xa0",
        "\"\xf0\x80",
        "\"\xf4\x90",
        "true false",
    };
    for (invalid_cases) |input| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const std_err: anyerror = if (std.json.parseFromSlice(
            std.json.Value,
            std.testing.allocator,
            input,
            .{ .duplicate_field_behavior = .@"error" },
        )) |parsed| {
            parsed.deinit();
            return error.TestUnexpectedResult;
        } else |err| err;
        try std.testing.expectError(std_err, parseValueLeaky(arena.allocator(), input, .{}));
    }
}

test "ComparingWriter and writeCanonicalJsonFast match canonicalJsonAlloc" {
    const sample = "{\"z\":1,\"a\":[true,\"hello\\nworld\",{\"b\":2,\"a\":3}]}";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const val = try parseValueLeaky(arena.allocator(), sample, .{});
    const expected = try definition_core.canonical_json.canonicalJsonAlloc(
        std.testing.allocator,
        val,
    );
    defer std.testing.allocator.free(expected);
    var buf: [256]u8 = undefined;
    var cmp = ComparingWriter.init(expected, &buf);
    try writeCanonicalJsonFast(arena.allocator(), &cmp.writer, val);
    try std.testing.expect(try cmp.matches());
    var cmp_bad = ComparingWriter.init(sample, &buf);
    try writeCanonicalJsonFast(arena.allocator(), &cmp_bad.writer, val);
    try std.testing.expect(!try cmp_bad.matches());
}

test "writeEventJsonStringSimd escapes ascii controls and non-ascii with uppercase hex" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const input = "0123456789abcdef\n\t\"\\\x01caf\xc3\xa9\xf0\x9f\x98\x80tail";
    try writeEventJsonStringSimd(&out.writer, input, true);
    try std.testing.expectEqualStrings(
        "\"0123456789abcdef\\n\\t\\\"\\\\\\u0001caf\\u00E9\\uD83D\\uDE00tail\"",
        out.written(),
    );
}

test "writeCanonicalJsonFast handles objects larger than inline key buffer" {
    const sample =
        "{\"k20\":20,\"k19\":19,\"k18\":18,\"k17\":17,\"k16\":16,\"k15\":15," ++
        "\"k14\":14,\"k13\":13,\"k12\":12,\"k11\":11,\"k10\":10,\"k09\":9," ++
        "\"k08\":8,\"k07\":7,\"k06\":6,\"k05\":5,\"k04\":4,\"k03\":3,\"k02\":2,\"k01\":1}";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const val = try parseValueLeaky(arena.allocator(), sample, .{});
    const expected = try definition_core.canonical_json.canonicalJsonAlloc(
        std.testing.allocator,
        val,
    );
    defer std.testing.allocator.free(expected);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeCanonicalJsonFast(std.testing.allocator, &out.writer, val);
    try std.testing.expectEqualStrings(expected, out.written());
}
