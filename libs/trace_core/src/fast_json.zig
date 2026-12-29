const std = @import("std");

pub const Error = error{
    SyntaxError,
    UnexpectedEndOfInput,
    DuplicateField,
    OutOfMemory,
};

const max_depth: usize = 256;
const linear_keys_max: usize = 8;
const Vec = @Vector(16, u8);
const v_space: Vec = @splat(0x20);
const v_ascii: Vec = @splat(0x80);
const v_quote: Vec = @splat('"');
const v_slash: Vec = @splat('\\');

const ParseErrorInternal = Error || error{DepthFallback};

pub fn parseValueLeaky(allocator: std.mem.Allocator, input: []const u8) Error!std.json.Value {
    return parseCursorLeaky(allocator, .{ .input = input, .pos = 0 });
}

/// Keeps every number as its source text, as `std.json` does without `parse_numbers`.
pub fn parseRawNumbersLeaky(allocator: std.mem.Allocator, input: []const u8) Error!std.json.Value {
    return parseCursorLeaky(allocator, .{ .input = input, .pos = 0, .parse_numbers = false });
}

fn parseCursorLeaky(allocator: std.mem.Allocator, start: Cursor) Error!std.json.Value {
    var cursor = start;
    return parseRoot(&cursor, allocator) catch |err| switch (err) {
        error.DepthFallback => fallbackParse(allocator, start.input, start.parse_numbers),
        else => |e| return e,
    };
}

fn fallbackParse(
    allocator: std.mem.Allocator,
    input: []const u8,
    parse_numbers: bool,
) Error!std.json.Value {
    const options = std.json.ParseOptions{ .parse_numbers = parse_numbers };
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, input, options) catch |err|
        switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.DuplicateField => error.DuplicateField,
            error.UnexpectedEndOfInput => error.UnexpectedEndOfInput,
            else => error.SyntaxError,
        };
}

const Cursor = struct {
    input: []const u8,
    pos: usize,
    parse_numbers: bool = true,

    inline fn skipWs(self: *Cursor) void {
        const s = self.input;
        var p = self.pos;
        if (p < s.len and s[p] > ' ') return;
        while (p < s.len) : (p += 1) {
            switch (s[p]) {
                ' ', '\t', '\r', '\n' => {},
                else => break,
            }
        }
        self.pos = p;
    }

    inline fn peek(self: *const Cursor) ?u8 {
        return if (self.pos < self.input.len) self.input[self.pos] else null;
    }
};

const Frame = union(enum) {
    array: std.json.Array,
    object: struct {
        map: std.json.ObjectMap,
        key: []const u8,
    },
};

fn parseRoot(cursor: *Cursor, allocator: std.mem.Allocator) ParseErrorInternal!std.json.Value {
    var stack: [max_depth]Frame = undefined;
    var depth: usize = 0;
    const max_steps = cursor.input.len + 1;
    for (0..max_steps) |_| {
        cursor.skipWs();
        const byte = cursor.peek() orelse return error.UnexpectedEndOfInput;
        var val: std.json.Value = undefined;
        switch (byte) {
            '{' => {
                if (try beginObject(cursor, allocator, &stack, &depth)) continue;
                val = .{ .object = .empty };
            },
            '[' => {
                if (try beginArray(cursor, allocator, &stack, &depth)) continue;
                val = .{ .array = std.json.Array.init(allocator) };
            },
            '"' => val = .{ .string = try parseString(cursor, allocator) },
            't' => val = try parseTrue(cursor),
            'f' => val = try parseFalse(cursor),
            'n' => val = try parseNull(cursor),
            '-', '0'...'9' => val = try parseNumber(cursor),
            else => return error.SyntaxError,
        }
        if (try completeValue(cursor, allocator, &stack, &depth, val)) |done| {
            cursor.skipWs();
            if (cursor.pos != cursor.input.len) return error.SyntaxError;
            return done;
        }
    }
    return error.SyntaxError;
}

fn beginObject(
    cursor: *Cursor,
    allocator: std.mem.Allocator,
    stack: *[max_depth]Frame,
    depth: *usize,
) ParseErrorInternal!bool {
    cursor.pos += 1;
    cursor.skipWs();
    const next_b = cursor.peek() orelse return error.UnexpectedEndOfInput;
    if (next_b == '}') {
        cursor.pos += 1;
        return false;
    }
    if (next_b != '"') return error.SyntaxError;
    if (depth.* >= max_depth) return error.DepthFallback;
    const key = try parseString(cursor, allocator);
    try expectColon(cursor);
    stack[depth.*] = .{ .object = .{ .map = .empty, .key = key } };
    depth.* += 1;
    return true;
}

fn beginArray(
    cursor: *Cursor,
    allocator: std.mem.Allocator,
    stack: *[max_depth]Frame,
    depth: *usize,
) ParseErrorInternal!bool {
    cursor.pos += 1;
    cursor.skipWs();
    const next_b = cursor.peek() orelse return error.UnexpectedEndOfInput;
    if (next_b == ']') {
        cursor.pos += 1;
        return false;
    }
    if (depth.* >= max_depth) return error.DepthFallback;
    stack[depth.*] = .{ .array = std.json.Array.init(allocator) };
    depth.* += 1;
    return true;
}

fn completeValue(
    cursor: *Cursor,
    allocator: std.mem.Allocator,
    stack: *[max_depth]Frame,
    depth: *usize,
    initial: std.json.Value,
) ParseErrorInternal!?std.json.Value {
    var val = initial;
    while (depth.* > 0) {
        switch (stack[depth.* - 1]) {
            .array => |*arr| {
                try arr.append(val);
                cursor.skipWs();
                const sep = cursor.peek() orelse return error.UnexpectedEndOfInput;
                if (sep == ',') {
                    cursor.pos += 1;
                    return null;
                }
                if (sep != ']') return error.SyntaxError;
                cursor.pos += 1;
                val = .{ .array = arr.* };
                depth.* -= 1;
            },
            .object => |*obj| {
                const gop = try obj.map.getOrPut(allocator, obj.key);
                if (gop.found_existing) return error.DuplicateField;
                gop.value_ptr.* = val;
                cursor.skipWs();
                const sep = cursor.peek() orelse return error.UnexpectedEndOfInput;
                if (sep == ',') {
                    cursor.pos += 1;
                    cursor.skipWs();
                    if ((cursor.peek() orelse return error.UnexpectedEndOfInput) != '"') {
                        return error.SyntaxError;
                    }
                    obj.key = try parseString(cursor, allocator);
                    try expectColon(cursor);
                    return null;
                }
                if (sep != '}') return error.SyntaxError;
                cursor.pos += 1;
                val = .{ .object = obj.map };
                depth.* -= 1;
            },
        }
    }
    return val;
}

inline fn expectColon(cursor: *Cursor) Error!void {
    cursor.skipWs();
    if (cursor.pos >= cursor.input.len) return error.UnexpectedEndOfInput;
    if (cursor.input[cursor.pos] != ':') return error.SyntaxError;
    cursor.pos += 1;
}

inline fn parseLiteral(
    cursor: *Cursor,
    comptime lit: []const u8,
    val: std.json.Value,
) Error!std.json.Value {
    const s = cursor.input;
    const p = cursor.pos;
    inline for (0..lit.len) |i| {
        if (p + i >= s.len) return error.UnexpectedEndOfInput;
        if (s[p + i] != lit[i]) return error.SyntaxError;
    }
    cursor.pos = p + lit.len;
    return val;
}

inline fn parseTrue(cursor: *Cursor) Error!std.json.Value {
    return parseLiteral(cursor, "true", .{ .bool = true });
}

inline fn parseFalse(cursor: *Cursor) Error!std.json.Value {
    return parseLiteral(cursor, "false", .{ .bool = false });
}

inline fn parseNull(cursor: *Cursor) Error!std.json.Value {
    return parseLiteral(cursor, "null", .null);
}

inline fn scanPlainAscii(s: []const u8, start: usize) usize {
    var p = start;
    while (p + 16 <= s.len) {
        const chunk: Vec = s[p..][0..16].*;
        const plain = (chunk >= v_space) & (chunk < v_ascii) &
            (chunk != v_quote) & (chunk != v_slash);
        const mask: u16 = @bitCast(plain);
        if (mask == 0xFFFF) {
            p += 16;
            continue;
        }
        return p + @ctz(~mask);
    }
    while (p < s.len) : (p += 1) {
        const c = s[p];
        if (c < 0x20 or c >= 0x80 or c == '"' or c == '\\') break;
    }
    return p;
}

fn validateUtf8Char(s: []const u8, pos: usize) Error!usize {
    const b0 = s[pos];
    if (b0 >= 0xC2 and b0 <= 0xDF) {
        if (pos + 1 >= s.len) return error.UnexpectedEndOfInput;
        if ((s[pos + 1] & 0xC0) != 0x80) return error.SyntaxError;
        return 2;
    }
    if (b0 >= 0xE0 and b0 <= 0xEF) {
        if (pos + 1 >= s.len) return error.UnexpectedEndOfInput;
        const b1 = s[pos + 1];
        if ((b1 & 0xC0) != 0x80) return error.SyntaxError;
        if (b0 == 0xE0 and b1 < 0xA0) return error.SyntaxError;
        if (b0 == 0xED and b1 >= 0xA0) return error.SyntaxError;
        if (pos + 2 >= s.len) return error.UnexpectedEndOfInput;
        if ((s[pos + 2] & 0xC0) != 0x80) return error.SyntaxError;
        return 3;
    }
    if (b0 >= 0xF0 and b0 <= 0xF4) {
        if (pos + 1 >= s.len) return error.UnexpectedEndOfInput;
        const b1 = s[pos + 1];
        if ((b1 & 0xC0) != 0x80) return error.SyntaxError;
        if (b0 == 0xF0 and b1 < 0x90) return error.SyntaxError;
        if (b0 == 0xF4 and b1 >= 0x90) return error.SyntaxError;
        if (pos + 2 >= s.len) return error.UnexpectedEndOfInput;
        if ((s[pos + 2] & 0xC0) != 0x80) return error.SyntaxError;
        if (pos + 3 >= s.len) return error.UnexpectedEndOfInput;
        if ((s[pos + 3] & 0xC0) != 0x80) return error.SyntaxError;
        return 4;
    }
    return error.SyntaxError;
}

fn parseString(cursor: *Cursor, allocator: std.mem.Allocator) Error![]const u8 {
    std.debug.assert(cursor.input[cursor.pos] == '"');
    const start = cursor.pos + 1;
    var p = start;
    const s = cursor.input;
    while (p < s.len) {
        p = scanPlainAscii(s, p);
        if (p >= s.len) return error.UnexpectedEndOfInput;
        const c = s[p];
        if (c == '"') {
            cursor.pos = p + 1;
            return s[start..p];
        }
        if (c == '\\') {
            return parseEscapedString(cursor, allocator, start, p);
        }
        if (c >= 0x80) {
            p += try validateUtf8Char(s, p);
            continue;
        }
        return error.SyntaxError;
    }
    return error.UnexpectedEndOfInput;
}

fn parseEscapedString(
    cursor: *Cursor,
    allocator: std.mem.Allocator,
    start: usize,
    first_slash: usize,
) Error![]const u8 {
    const s = cursor.input;
    // No escape decodes to more bytes than it spans, so the rest of the input bounds the text.
    const buffer = try allocator.alloc(u8, s.len - start + copy_slack);
    @memcpy(buffer[0 .. first_slash - start], s[start..first_slash]);
    var out: usize = first_slash - start;
    var p = first_slash;
    while (p < s.len) {
        const c = s[p];
        if (c == '"') {
            cursor.pos = p + 1;
            _ = allocator.resize(buffer, out);
            return buffer[0..out];
        }
        if (c == '\\') {
            p = try decodeEscape(buffer, &out, s, p);
        } else if (c >= 0x80) {
            const length = try validateUtf8Char(s, p);
            @memcpy(buffer[out..][0..length], s[p..][0..length]);
            out += length;
            p += length;
        } else if (c < 0x20) {
            return error.SyntaxError;
        }
        const run = copyPlainAscii(buffer[out..], s[p..]);
        out += run;
        p += run;
    }
    return error.UnexpectedEndOfInput;
}

const copy_slack = 16;

/// Copies the leading plain bytes of `source`, writing up to `copy_slack` bytes past them.
inline fn copyPlainAscii(target: []u8, source: []const u8) usize {
    var p: usize = 0;
    while (p + 16 <= source.len) {
        const chunk: Vec = source[p..][0..16].*;
        target[p..][0..16].* = chunk;
        const plain = (chunk >= v_space) & (chunk < v_ascii) &
            (chunk != v_quote) & (chunk != v_slash);
        const mask: u16 = @bitCast(plain);
        if (mask != 0xFFFF) return p + @ctz(~mask);
        p += 16;
    }
    while (p < source.len) : (p += 1) {
        const c = source[p];
        if (c < 0x20 or c >= 0x80 or c == '"' or c == '\\') break;
        target[p] = c;
    }
    return p;
}

fn decodeEscape(target: []u8, out: *usize, s: []const u8, slash_pos: usize) Error!usize {
    if (slash_pos + 1 >= s.len) return error.UnexpectedEndOfInput;
    target[out.*] = switch (s[slash_pos + 1]) {
        '"', '\\', '/' => |plain| plain,
        'b' => 0x08,
        'f' => 0x0c,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'u' => return decodeUnicodeEscape(target, out, s, slash_pos + 2),
        else => return error.SyntaxError,
    };
    out.* += 1;
    return slash_pos + 2;
}

fn decodeUnicodeEscape(target: []u8, out: *usize, s: []const u8, hex_pos: usize) Error!usize {
    const cu1 = try parseHex4(s, hex_pos);
    var next_pos = hex_pos + 4;
    var codepoint: u21 = cu1;
    if (cu1 >= 0xD800 and cu1 <= 0xDBFF) {
        if (next_pos >= s.len) return error.UnexpectedEndOfInput;
        if (s[next_pos] != '\\') return error.SyntaxError;
        if (next_pos + 1 >= s.len) return error.UnexpectedEndOfInput;
        if (s[next_pos + 1] != 'u') return error.SyntaxError;
        const cu2 = try parseLowSurrogateHex4(s, next_pos + 2);
        codepoint = 0x10000 +
            (@as(u21, cu1 - 0xD800) << 10) +
            @as(u21, cu2 - 0xDC00);
        next_pos += 6;
    } else if (cu1 >= 0xDC00 and cu1 <= 0xDFFF) {
        return error.SyntaxError;
    }
    const length = std.unicode.utf8Encode(codepoint, target[out.*..]) catch
        return error.SyntaxError;
    out.* += length;
    return next_pos;
}

fn parseLowSurrogateHex4(s: []const u8, pos: usize) Error!u16 {
    if (pos >= s.len) return error.UnexpectedEndOfInput;
    if (s[pos] != 'D' and s[pos] != 'd') return error.SyntaxError;
    if (pos + 1 >= s.len) return error.UnexpectedEndOfInput;
    const d1: u16 = switch (s[pos + 1]) {
        'C'...'F' => s[pos + 1] - 'A' + 10,
        'c'...'f' => s[pos + 1] - 'a' + 10,
        else => return error.SyntaxError,
    };
    var value: u16 = (0xD << 12) | (d1 << 8);
    inline for (2..4) |i| {
        if (pos + i >= s.len) return error.UnexpectedEndOfInput;
        const c = s[pos + i];
        const digit: u16 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return error.SyntaxError,
        };
        value |= digit << @intCast((3 - i) * 4);
    }
    return value;
}

fn parseHex4(s: []const u8, pos: usize) Error!u16 {
    var value: u16 = 0;
    inline for (0..4) |i| {
        if (pos + i >= s.len) return error.UnexpectedEndOfInput;
        const c = s[pos + i];
        const digit: u16 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return error.SyntaxError,
        };
        value = (value << 4) | digit;
    }
    return value;
}

fn parseNumber(cursor: *Cursor) Error!std.json.Value {
    const s = cursor.input;
    const start = cursor.pos;
    var p = start;
    var neg = false;
    if (s[p] == '-') {
        neg = true;
        p += 1;
        if (p >= s.len) return error.UnexpectedEndOfInput;
    }
    var acc: u64 = 0;
    var overflow = false;
    if (s[p] == '0') {
        p += 1;
    } else if (s[p] >= '1' and s[p] <= '9') {
        while (p < s.len and s[p] >= '0' and s[p] <= '9') : (p += 1) {
            const d: u64 = s[p] - '0';
            const mul = @mulWithOverflow(acc, 10);
            const add = @addWithOverflow(mul[0], d);
            if (mul[1] != 0 or add[1] != 0) overflow = true;
            acc = add[0];
        }
    } else return error.SyntaxError;
    var is_float = false;
    if (p < s.len and s[p] == '.') {
        is_float = true;
        p += 1;
        if (p >= s.len) return error.UnexpectedEndOfInput;
        if (s[p] < '0' or s[p] > '9') return error.SyntaxError;
        while (p < s.len and s[p] >= '0' and s[p] <= '9') : (p += 1) {}
    }
    if (p < s.len and (s[p] == 'e' or s[p] == 'E')) {
        is_float = true;
        p += 1;
        if (p < s.len and (s[p] == '+' or s[p] == '-')) p += 1;
        if (p >= s.len) return error.UnexpectedEndOfInput;
        if (s[p] < '0' or s[p] > '9') return error.SyntaxError;
        while (p < s.len and s[p] >= '0' and s[p] <= '9') : (p += 1) {}
    }
    cursor.pos = p;
    const slice = s[start..p];
    if (!cursor.parse_numbers) return .{ .number_string = slice };
    if (is_float or (neg and acc == 0)) return std.json.Value.parseFromNumberSlice(slice);
    if (!overflow) {
        if (!neg and acc <= std.math.maxInt(i64)) return .{ .integer = @intCast(acc) };
        if (neg) {
            const min_mag: u64 = @as(u64, std.math.maxInt(i64)) + 1;
            if (acc < min_mag) return .{ .integer = -@as(i64, @intCast(acc)) };
            if (acc == min_mag) return .{ .integer = std.math.minInt(i64) };
        }
    }
    return .{ .number_string = slice };
}

fn skipAsciiRuns(s: []const u8, start: usize) usize {
    var p = start;
    var prior: Vec = @splat(0);
    while (p + 16 <= s.len) : (p += 16) {
        const chunk: Vec = s[p..][0..16].*;
        const previous = @shuffle(u8, prior, chunk, @Vector(16, i32){
            15, -1, -2, -3, -4, -5, -6, -7, -8, -9, -10, -11, -12, -13, -14, -15,
        });
        const before_previous = @shuffle(u8, prior, chunk, @Vector(16, i32){
            14, 15, -1, -2, -3, -4, -5, -6, -7, -8, -9, -10, -11, -12, -13, -14,
        });
        const follows_pair = (previous == v_slash) & (before_previous == v_slash);
        const escaped = (previous == v_slash) & ~follows_pair;
        const short_escape = (chunk == @as(Vec, @splat('n'))) |
            (chunk == @as(Vec, @splat('r'))) | (chunk == @as(Vec, @splat('t'))) |
            (chunk == v_slash);
        const exceptional = (chunk < v_space) | (chunk >= v_ascii) |
            (follows_pair & (chunk == v_slash)) | ((chunk == v_quote) ^ (escaped & ~short_escape));
        if (@reduce(.Or, exceptional)) break;
        prior = chunk;
    }
    return p - @intFromBool(prior[15] == '\\' and prior[14] != '\\');
}

fn skipStringStrict(cursor: *Cursor) Error!void {
    std.debug.assert(cursor.input[cursor.pos] == '"');
    const s = cursor.input;
    var p = scanPlainAscii(s, cursor.pos + 1);
    if (p < s.len and s[p] == '\\') p = skipAsciiRuns(s, p);
    while (p < s.len) {
        const c = s[p];
        if (c == '"') {
            cursor.pos = p + 1;
            return;
        }
        if (c == '\\') {
            p = try skipEscapeStrict(s, p);
        } else if (c >= 0x80) {
            p += try validateUtf8Char(s, p);
        } else if (c < 0x20) {
            return error.SyntaxError;
        } else {
            p = scanPlainAscii(s, p);
        }
    }
    return error.UnexpectedEndOfInput;
}

fn skipEscapeStrict(s: []const u8, slash_pos: usize) Error!usize {
    if (slash_pos + 1 >= s.len) return error.UnexpectedEndOfInput;
    switch (s[slash_pos + 1]) {
        '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => return slash_pos + 2,
        'u' => {
            const cu1 = try parseHex4(s, slash_pos + 2);
            var next_pos = slash_pos + 6;
            if (cu1 >= 0xD800 and cu1 <= 0xDBFF) {
                if (next_pos >= s.len) return error.UnexpectedEndOfInput;
                if (s[next_pos] != '\\') return error.SyntaxError;
                if (next_pos + 1 >= s.len) return error.UnexpectedEndOfInput;
                if (s[next_pos + 1] != 'u') return error.SyntaxError;
                _ = try parseLowSurrogateHex4(s, next_pos + 2);
                next_pos += 6;
            } else if (cu1 >= 0xDC00 and cu1 <= 0xDFFF) {
                return error.SyntaxError;
            }
            return next_pos;
        },
        else => return error.SyntaxError,
    }
}

fn skipNumberStrict(cursor: *Cursor) Error!void {
    const s = cursor.input;
    var p = cursor.pos;
    if (s[p] == '-') {
        p += 1;
        if (p >= s.len) return error.UnexpectedEndOfInput;
    }
    if (s[p] == '0') {
        p += 1;
    } else if (s[p] >= '1' and s[p] <= '9') {
        while (p < s.len and s[p] >= '0' and s[p] <= '9') : (p += 1) {}
    } else return error.SyntaxError;
    if (p < s.len and s[p] == '.') {
        p += 1;
        if (p >= s.len) return error.UnexpectedEndOfInput;
        if (s[p] < '0' or s[p] > '9') return error.SyntaxError;
        while (p < s.len and s[p] >= '0' and s[p] <= '9') : (p += 1) {}
    }
    if (p < s.len and (s[p] == 'e' or s[p] == 'E')) {
        p += 1;
        if (p < s.len and (s[p] == '+' or s[p] == '-')) p += 1;
        if (p >= s.len) return error.UnexpectedEndOfInput;
        if (s[p] < '0' or s[p] > '9') return error.SyntaxError;
        while (p < s.len and s[p] >= '0' and s[p] <= '9') : (p += 1) {}
    }
    cursor.pos = p;
}

const KeySet = struct {
    inline_keys: [linear_keys_max][]const u8 = undefined,
    inline_len: u8 = 0,
    overflow: std.StringHashMapUnmanaged(void) = .empty,

    fn insert(self: *KeySet, allocator: std.mem.Allocator, key: []const u8) Error!void {
        if (self.overflow.count() == 0) {
            for (self.inline_keys[0..self.inline_len]) |existing| {
                if (std.mem.eql(u8, existing, key)) return error.DuplicateField;
            }
            if (self.inline_len < linear_keys_max) {
                self.inline_keys[self.inline_len] = key;
                self.inline_len += 1;
                return;
            }
            try self.overflow.ensureTotalCapacity(allocator, linear_keys_max * 2);
            for (self.inline_keys[0..self.inline_len]) |existing| {
                self.overflow.putAssumeCapacity(existing, {});
            }
        }
        const gop = try self.overflow.getOrPut(allocator, key);
        if (gop.found_existing) return error.DuplicateField;
    }
};

const SkipKind = enum { array, object };

const SkipFrame = struct {
    kind: SkipKind,
    keys: KeySet = .{},
};

const skip_depth_max: usize = 64;

fn skipValueStrict(cursor: *Cursor, allocator: std.mem.Allocator) ParseErrorInternal!void {
    var stack: [skip_depth_max]SkipFrame = undefined;
    var depth: usize = 0;
    const max_steps = cursor.input.len + 1;
    for (0..max_steps) |_| {
        cursor.skipWs();
        const byte = cursor.peek() orelse return error.UnexpectedEndOfInput;
        switch (byte) {
            '{' => {
                cursor.pos += 1;
                cursor.skipWs();
                const next_b = cursor.peek() orelse return error.UnexpectedEndOfInput;
                if (next_b == '}') {
                    cursor.pos += 1;
                } else if (next_b == '"') {
                    if (depth >= skip_depth_max) return error.DepthFallback;
                    stack[depth] = .{ .kind = .object };
                    const key = try parseString(cursor, allocator);
                    try stack[depth].keys.insert(allocator, key);
                    try expectColon(cursor);
                    depth += 1;
                    continue;
                } else return error.SyntaxError;
            },
            '[' => {
                cursor.pos += 1;
                cursor.skipWs();
                const next_b = cursor.peek() orelse return error.UnexpectedEndOfInput;
                if (next_b == ']') {
                    cursor.pos += 1;
                } else {
                    if (depth >= skip_depth_max) return error.DepthFallback;
                    stack[depth] = .{ .kind = .array };
                    depth += 1;
                    continue;
                }
            },
            '"' => try skipStringStrict(cursor),
            't' => _ = try parseTrue(cursor),
            'f' => _ = try parseFalse(cursor),
            'n' => _ = try parseNull(cursor),
            '-', '0'...'9' => try skipNumberStrict(cursor),
            else => return error.SyntaxError,
        }
        if (try finishSkipFrame(cursor, allocator, &stack, &depth)) return;
    }
    return error.SyntaxError;
}

fn finishSkipFrame(
    cursor: *Cursor,
    allocator: std.mem.Allocator,
    stack: *[skip_depth_max]SkipFrame,
    depth: *usize,
) Error!bool {
    while (depth.* > 0) {
        cursor.skipWs();
        const sep = cursor.peek() orelse return error.UnexpectedEndOfInput;
        switch (stack[depth.* - 1].kind) {
            .array => {
                if (sep == ',') {
                    cursor.pos += 1;
                    return false;
                }
                if (sep != ']') return error.SyntaxError;
                cursor.pos += 1;
                depth.* -= 1;
            },
            .object => {
                if (sep == ',') {
                    cursor.pos += 1;
                    cursor.skipWs();
                    if ((cursor.peek() orelse return error.UnexpectedEndOfInput) != '"') {
                        return error.SyntaxError;
                    }
                    const key = try parseString(cursor, allocator);
                    try stack[depth.* - 1].keys.insert(allocator, key);
                    try expectColon(cursor);
                    return false;
                }
                if (sep != '}') return error.SyntaxError;
                cursor.pos += 1;
                depth.* -= 1;
            },
        }
    }
    return true;
}

pub const SummaryScanFilter = enum {
    codex_summary,
    codex_summary_need_item,
    codex_trace_no_occ,
    codex_trace_no_occ_need_item,
    codex_trace_tool_prefix,
};

pub const SummaryPayload = struct {
    kind: ?[]const u8 = null,
    call_id: ?[]const u8 = null,
    id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    role: ?[]const u8 = null,
    timestamp: ?[]const u8 = null,
    turn_id: ?[]const u8 = null,
};

pub const SummaryLine = struct {
    root_type: ?[]const u8 = null,
    timestamp: ?[]const u8 = null,
    ordinal: ?u64 = null,
    payload: SummaryPayload = .{},
};

fn isSkippableRootType(root_type: ?[]const u8, filter: SummaryScanFilter) bool {
    const t = root_type orelse return false;
    if (std.mem.eql(u8, t, "event_msg")) return true;
    if (!std.mem.eql(u8, t, "response_item")) return false;
    return switch (filter) {
        .codex_summary, .codex_trace_no_occ, .codex_trace_tool_prefix => true,
        .codex_summary_need_item, .codex_trace_no_occ_need_item => false,
    };
}

fn isNonSkippableSummaryEvent(kind: []const u8) bool {
    const blocked = [_][]const u8{
        "task_started",
        "user_message",
        "task_complete",
        "turn_aborted",
        "error",
        "token_count",
        "thread_settings_applied",
        "thread_name_updated",
        "collab_agent_spawn_end",
        "sub_agent_activity",
    };
    for (blocked) |name| {
        if (std.mem.eql(u8, kind, name)) return true;
    }
    return false;
}

fn payloadKindCanSkip(
    root_type: ?[]const u8,
    kind: ?[]const u8,
    filter: SummaryScanFilter,
) bool {
    const rt = root_type orelse return true;
    const k = kind orelse return false;
    switch (filter) {
        .codex_summary, .codex_summary_need_item => {
            if (std.mem.eql(u8, rt, "event_msg")) {
                return !isNonSkippableSummaryEvent(k);
            }
            return true;
        },
        .codex_trace_no_occ, .codex_trace_no_occ_need_item, .codex_trace_tool_prefix => {
            if (std.mem.eql(u8, rt, "event_msg")) {
                return std.mem.eql(u8, k, "item_completed");
            }
            if (std.mem.eql(u8, rt, "response_item")) {
                if (filter == .codex_trace_tool_prefix) {
                    if (std.mem.eql(u8, k, "function_call") or
                        std.mem.eql(u8, k, "custom_tool_call") or
                        std.mem.eql(u8, k, "function_call_output") or
                        std.mem.eql(u8, k, "custom_tool_call_output")) return true;
                }
                return std.mem.eql(u8, k, "reasoning");
            }
            return false;
        },
    }
}

pub fn scanSummaryObjectLeaky(
    allocator: std.mem.Allocator,
    line: []const u8,
    filter: SummaryScanFilter,
) Error!?SummaryLine {
    return scanSummaryWithToolsLeaky(allocator, line, filter, null);
}

pub fn scanSummaryWithToolsLeaky(
    allocator: std.mem.Allocator,
    line: []const u8,
    filter: SummaryScanFilter,
    tools: anytype,
) Error!?SummaryLine {
    return scanSummaryObjectInternal(allocator, line, filter, tools) catch |err| switch (err) {
        error.DepthFallback => null,
        else => |e| return e,
    };
}

fn scanSummaryObjectInternal(
    allocator: std.mem.Allocator,
    line: []const u8,
    filter: SummaryScanFilter,
    tools: anytype,
) ParseErrorInternal!?SummaryLine {
    var cursor = Cursor{ .input = line, .pos = 0 };
    cursor.skipWs();
    if ((cursor.peek() orelse return error.UnexpectedEndOfInput) != '{') return null;
    cursor.pos += 1;
    var out = SummaryLine{};
    var seen = KeySet{};
    cursor.skipWs();
    if ((cursor.peek() orelse return error.UnexpectedEndOfInput) != '}') {
        for (0..line.len + 1) |_| {
            if ((cursor.peek() orelse return error.UnexpectedEndOfInput) != '"') {
                return error.SyntaxError;
            }
            const key = try parseString(&cursor, allocator);
            try seen.insert(allocator, key);
            try expectColon(&cursor);
            if (std.mem.eql(u8, key, "type")) {
                out.root_type = try scanOptionalString(&cursor, allocator);
                if (!isSkippableRootType(out.root_type, filter)) return null;
            } else if (std.mem.eql(u8, key, "timestamp")) {
                out.timestamp = try scanOptionalString(&cursor, allocator);
            } else if (std.mem.eql(u8, key, "ordinal")) {
                out.ordinal = try scanOptionalOrdinal(&cursor, allocator);
            } else if (std.mem.eql(u8, key, "payload")) {
                out.payload = (try scanSummaryPayload(
                    &cursor,
                    allocator,
                    out.root_type,
                    filter,
                    tools,
                )) orelse return null;
            } else {
                if (std.mem.eql(u8, key, "step_index") or
                    std.mem.eql(u8, key, "record_type")) return null;
                try skipValueStrict(&cursor, allocator);
            }
            cursor.skipWs();
            const sep = cursor.peek() orelse return error.UnexpectedEndOfInput;
            if (sep == ',') {
                cursor.pos += 1;
                cursor.skipWs();
                continue;
            }
            if (sep == '}') break;
            return error.SyntaxError;
        }
    }
    cursor.pos += 1;
    cursor.skipWs();
    if (cursor.pos != cursor.input.len) return error.SyntaxError;
    if (!isSkippableRootType(out.root_type, filter)) return null;
    if (!payloadKindCanSkip(out.root_type, out.payload.kind, filter)) return null;
    if (out.payload.role) |role| {
        if (std.mem.eql(u8, role, "user") and
            std.mem.eql(u8, out.payload.kind orelse "", "message")) return null;
    }
    return out;
}

fn scanSummaryPayload(
    cursor: *Cursor,
    allocator: std.mem.Allocator,
    root_type: ?[]const u8,
    filter: SummaryScanFilter,
    tools: anytype,
) ParseErrorInternal!?SummaryPayload {
    cursor.skipWs();
    if ((cursor.peek() orelse return error.UnexpectedEndOfInput) != '{') {
        try skipValueStrict(cursor, allocator);
        return null;
    }
    cursor.pos += 1;
    var out = SummaryPayload{};
    var check_body = filter == .codex_trace_tool_prefix;
    var seen = KeySet{};
    cursor.skipWs();
    if ((cursor.peek() orelse return error.UnexpectedEndOfInput) != '}') {
        for (0..cursor.input.len + 1) |_| {
            if ((cursor.peek() orelse return error.UnexpectedEndOfInput) != '"') {
                return error.SyntaxError;
            }
            const key = try parseString(cursor, allocator);
            try seen.insert(allocator, key);
            try expectColon(cursor);
            if (std.mem.eql(u8, key, "type")) {
                out.kind = try scanOptionalString(cursor, allocator);
                if (!payloadKindCanSkip(root_type, out.kind, filter)) return null;
            } else if (std.mem.eql(u8, key, "name")) {
                out.name = try scanOptionalString(cursor, allocator);
            } else if (std.mem.eql(u8, key, "role")) {
                out.role = try scanOptionalString(cursor, allocator);
                if (out.role) |role| {
                    if (std.mem.eql(u8, role, "user") and
                        std.mem.eql(u8, out.kind orelse "", "message")) return null;
                }
            } else if (std.mem.eql(u8, key, "timestamp")) {
                out.timestamp = try scanOptionalString(cursor, allocator);
            } else if (std.mem.eql(u8, key, "turn_id")) {
                out.turn_id = try scanOptionalString(cursor, allocator);
            } else if (filter == .codex_trace_tool_prefix and std.mem.eql(u8, key, "call_id")) {
                out.call_id = try scanOptionalString(cursor, allocator);
            } else if (filter == .codex_trace_tool_prefix and std.mem.eql(u8, key, "id")) {
                out.id = try scanOptionalString(cursor, allocator);
            } else {
                if (@TypeOf(tools) != @TypeOf(null) and check_body) {
                    if (!tools.canSkipBody(out)) return null;
                    check_body = false;
                }
                try skipValueStrict(cursor, allocator);
            }
            cursor.skipWs();
            const sep = cursor.peek() orelse return error.UnexpectedEndOfInput;
            if (sep == ',') {
                cursor.pos += 1;
                cursor.skipWs();
                continue;
            }
            if (sep == '}') break;
            return error.SyntaxError;
        }
    }
    cursor.pos += 1;
    return out;
}

pub fn appendJsonString(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    text: []const u8,
) error{OutOfMemory}!void {
    try out.ensureUnusedCapacity(allocator, text.len + 2);
    out.appendAssumeCapacity('"');
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        while (i + 16 <= text.len) {
            const chunk: Vec = text[i..][0..16].*;
            const needs = (chunk < v_space) | (chunk == v_quote) | (chunk == v_slash);
            const mask: u16 = @bitCast(needs);
            if (mask == 0) {
                i += 16;
                continue;
            }
            i += @ctz(mask);
            break;
        }
        if (i < text.len and i + 16 > text.len) {
            while (i < text.len) : (i += 1) {
                const b = text[i];
                if (b < 0x20 or b == '"' or b == '\\') break;
            }
        }
        if (i > start) try out.appendSlice(allocator, text[start..i]);
        if (i >= text.len) break;
        const b = text[i];
        switch (b) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '"' => try out.appendSlice(allocator, "\\\""),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0C => try out.appendSlice(allocator, "\\f"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => {
                const hex = "0123456789abcdef";
                const esc = [6]u8{ '\\', 'u', '0', '0', hex[b >> 4], hex[b & 0x0f] };
                try out.appendSlice(allocator, &esc);
            },
        }
        i += 1;
        start = i;
    }
    try out.append(allocator, '"');
}

const StringifyFrame = union(enum) {
    array: struct {
        items: []const std.json.Value,
        idx: usize,
    },
    object: struct {
        keys: []const []const u8,
        values: []const std.json.Value,
        idx: usize,
    },
};

const StringifyStack = struct {
    inline_frames: [max_depth]StringifyFrame = undefined,
    overflow: std.ArrayList(StringifyFrame) = .empty,
    len: usize = 0,

    fn deinit(self: *StringifyStack, allocator: std.mem.Allocator) void {
        self.overflow.deinit(allocator);
    }

    fn push(
        self: *StringifyStack,
        allocator: std.mem.Allocator,
        frame: StringifyFrame,
    ) error{OutOfMemory}!void {
        if (self.len < max_depth) {
            self.inline_frames[self.len] = frame;
        } else {
            try self.overflow.append(allocator, frame);
        }
        self.len += 1;
    }

    fn top(self: *StringifyStack) *StringifyFrame {
        std.debug.assert(self.len > 0);
        const idx = self.len - 1;
        return if (idx < max_depth)
            &self.inline_frames[idx]
        else
            &self.overflow.items[idx - max_depth];
    }

    fn pop(self: *StringifyStack) void {
        std.debug.assert(self.len > 0);
        if (self.len > max_depth) _ = self.overflow.pop();
        self.len -= 1;
    }
};

pub fn stringifyValueAlloc(
    allocator: std.mem.Allocator,
    value: std.json.Value,
) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try stringifyValueInto(&out, allocator, value);
    return out.toOwnedSlice(allocator);
}

pub const OutputPartFields = struct {
    source_event_id: ?[]const u8,
    line_number: usize,
    timestamp: ?[]const u8,
    payload_pointer: []const u8,
    text: []const u8,
    is_error: ?bool = null,
};

/// Encodes one tool output part that carries no nested process results.
pub fn stringifyOutputPartAlloc(
    allocator: std.mem.Allocator,
    part: OutputPartFields,
) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, part.text.len + part.text.len / 16 + 256);
    try out.appendSlice(allocator, "{\"source_event_id\":");
    try stringifyValueInto(&out, allocator, optionalStringValue(part.source_event_id));
    try out.appendSlice(allocator, ",\"line_number\":");
    try appendDecimalInt(&out, allocator, part.line_number);
    try out.appendSlice(allocator, ",\"timestamp\":");
    try stringifyValueInto(&out, allocator, optionalStringValue(part.timestamp));
    try out.appendSlice(allocator, ",\"payload_pointer\":");
    try stringifyValueInto(&out, allocator, .{ .string = part.payload_pointer });
    try out.appendSlice(allocator, ",\"text\":");
    try stringifyValueInto(&out, allocator, .{ .string = part.text });
    try out.appendSlice(allocator, ",\"process_results\":[]");
    if (part.is_error) |is_error| {
        try out.appendSlice(allocator, ",\"is_error\":");
        try out.appendSlice(allocator, if (is_error) "true" else "false");
    }
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

fn optionalStringValue(text: ?[]const u8) std.json.Value {
    return if (text) |value| .{ .string = value } else .null;
}

fn stringifyValueInto(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    root: std.json.Value,
) error{OutOfMemory}!void {
    var stack = StringifyStack{};
    defer stack.deinit(allocator);
    var cur_opt: ?std.json.Value = root;
    while (cur_opt) |cur| {
        if (try emitOrPushValue(out, allocator, cur, &stack)) |next_val| {
            cur_opt = next_val;
            continue;
        }
        cur_opt = try advanceStringifyStack(out, allocator, &stack);
    }
}

pub fn appendDecimalInt(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    value: anytype,
) error{OutOfMemory}!void {
    comptime std.debug.assert(@bitSizeOf(@TypeOf(value)) <= 128);
    var buf: [40]u8 = undefined;
    var pos: usize = buf.len;
    const is_neg = value < 0;
    var mag: u128 = @abs(value);
    if (mag == 0) {
        pos -= 1;
        buf[pos] = '0';
    } else {
        while (mag > 0) {
            pos -= 1;
            buf[pos] = @intCast('0' + (mag % 10));
            mag /= 10;
        }
    }
    if (is_neg) {
        pos -= 1;
        buf[pos] = '-';
    }
    try out.appendSlice(allocator, buf[pos..]);
}

fn appendByteArray(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    bytes: []const u8,
) error{OutOfMemory}!void {
    std.debug.assert(bytes.len > 0);
    for (bytes, 0..) |byte, index| {
        try out.append(allocator, if (index == 0) '[' else ',');
        try appendDecimalInt(out, allocator, byte);
    }
    try out.append(allocator, ']');
}

fn appendJsonFloat(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    f: f64,
) error{OutOfMemory}!void {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    if (std.json.Stringify.value(f, .{}, &w)) |_| {
        try out.appendSlice(allocator, w.buffered());
        return;
    } else |_| {}
    const fallback = try std.json.Stringify.valueAlloc(allocator, f, .{});
    defer allocator.free(fallback);
    try out.appendSlice(allocator, fallback);
}

fn emitOrPushValue(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    val: std.json.Value,
    stack: *StringifyStack,
) error{OutOfMemory}!?std.json.Value {
    switch (val) {
        .null => try out.appendSlice(allocator, "null"),
        .bool => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .integer => |n| try appendDecimalInt(out, allocator, n),
        .float => |f| try appendJsonFloat(out, allocator, f),
        .number_string => |s| try out.appendSlice(allocator, s),
        .string => |s| if (std.unicode.utf8ValidateSlice(s))
            try appendJsonString(out, allocator, s)
        else
            try appendByteArray(out, allocator, s),
        .array => |arr| {
            if (arr.items.len == 0) {
                try out.appendSlice(allocator, "[]");
                return null;
            }
            try out.append(allocator, '[');
            try stack.push(allocator, .{ .array = .{ .items = arr.items, .idx = 1 } });
            return arr.items[0];
        },
        .object => |obj| {
            const count = obj.count();
            if (count == 0) {
                try out.appendSlice(allocator, "{}");
                return null;
            }
            try out.append(allocator, '{');
            const keys = obj.keys();
            const vals = obj.values();
            try appendJsonString(out, allocator, keys[0]);
            try out.append(allocator, ':');
            try stack.push(allocator, .{ .object = .{ .keys = keys, .values = vals, .idx = 1 } });
            return vals[0];
        },
    }
    return null;
}

fn advanceStringifyStack(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    stack: *StringifyStack,
) error{OutOfMemory}!?std.json.Value {
    while (stack.len > 0) {
        switch (stack.top().*) {
            .array => |*arr| {
                if (arr.idx < arr.items.len) {
                    try out.append(allocator, ',');
                    const next_val = arr.items[arr.idx];
                    arr.idx += 1;
                    return next_val;
                }
                try out.append(allocator, ']');
                stack.pop();
            },
            .object => |*obj| {
                if (obj.idx < obj.keys.len) {
                    try out.append(allocator, ',');
                    try appendJsonString(out, allocator, obj.keys[obj.idx]);
                    try out.append(allocator, ':');
                    const next_val = obj.values[obj.idx];
                    obj.idx += 1;
                    return next_val;
                }
                try out.append(allocator, '}');
                stack.pop();
            },
        }
    }
    return null;
}

fn scanOptionalOrdinal(
    cursor: *Cursor,
    allocator: std.mem.Allocator,
) ParseErrorInternal!?u64 {
    cursor.skipWs();
    const start = cursor.pos;
    const ch = cursor.peek() orelse return error.UnexpectedEndOfInput;
    if (ch < '0' or ch > '9') {
        try skipValueStrict(cursor, allocator);
        return null;
    }
    try skipNumberStrict(cursor);
    const parsed = std.fmt.parseInt(i64, cursor.input[start..cursor.pos], 10) catch return null;
    return if (parsed >= 0) @intCast(parsed) else null;
}

fn scanOptionalString(
    cursor: *Cursor,
    allocator: std.mem.Allocator,
) ParseErrorInternal!?[]const u8 {
    cursor.skipWs();
    if ((cursor.peek() orelse return error.UnexpectedEndOfInput) == '"') {
        return try parseString(cursor, allocator);
    }
    try skipValueStrict(cursor, allocator);
    return null;
}

fn expectSameJson(allocator: std.mem.Allocator, input: []const u8) !void {
    var ref_arena = std.heap.ArenaAllocator.init(allocator);
    defer ref_arena.deinit();
    var fast_arena = std.heap.ArenaAllocator.init(allocator);
    defer fast_arena.deinit();
    const ref_res = std.json.parseFromSliceLeaky(std.json.Value, ref_arena.allocator(), input, .{});
    const fast_res = parseValueLeaky(fast_arena.allocator(), input);
    if (ref_res) |ref_val| {
        const fast_val = try fast_res;
        const ref_json = try std.json.Stringify.valueAlloc(ref_arena.allocator(), ref_val, .{});
        const fast_json = try std.json.Stringify.valueAlloc(fast_arena.allocator(), fast_val, .{});
        try std.testing.expectEqualStrings(ref_json, fast_json);
    } else |_| {
        try std.testing.expect(std.meta.isError(fast_res));
    }
    const raw_options = std.json.ParseOptions{ .parse_numbers = false };
    const ref_raw =
        std.json.parseFromSliceLeaky(std.json.Value, ref_arena.allocator(), input, raw_options);
    const fast_raw = parseRawNumbersLeaky(fast_arena.allocator(), input);
    if (ref_raw) |ref_val| {
        const ref_json = try std.json.Stringify.valueAlloc(ref_arena.allocator(), ref_val, .{});
        const fast_json =
            try std.json.Stringify.valueAlloc(fast_arena.allocator(), try fast_raw, .{});
        try std.testing.expectEqualStrings(ref_json, fast_json);
    } else |err| {
        try std.testing.expectError(mapStdJsonError(err), fast_raw);
    }
}

test "fast_json matches std.json across valid edge cases and invalid inputs" {
    const valid = [_][]const u8{
        "{}",
        "[]",
        "null",
        "true",
        "false",
        "0",
        "-0",
        "9223372036854775807",
        "-9223372036854775808",
        "9223372036854775808",
        "1.5e10",
        "1e500",
        "{\"a\":\"plain ascii string longer than sixteen bytes!\"," ++
            "\"b\":\"esc\\n\\t\\\"\\\\\\/\\b\\f\\r\\u0041\\uD83D\\uDE00\"}",
        "{\"utf8\":\"héllo 日本語 🚀 end\",\"arr\":[1,2,{\"x\":true,\"y\":null,\"z\":[]}]}",
    };
    for (valid) |sample| try expectSameJson(std.testing.allocator, sample);

    const invalid = [_][]const u8{
        "",
        "{",
        "{\"a\":1,\"a\":2}",
        "{\"a\":1} trailing",
        "{\"bad\":\"\x01\"}",
        "{\"bad\":\"\\x\"}",
        "{\"bad\":\"\\uD800\"}",
        "{\"bad\":\"\\uDC00\"}",
        "{\"bad\":\"\\uD800\\u0041\"}",
        "{\"bad\":\"\xC0\xAF\"}",
        "{\"bad\":\"\xED\xA0\x80\"}",
        "{\"bad\":\"\xF4\x90\x80\x80\"}",
        "01",
        "-01",
        "1.",
        "1e",
        "[1,]",
        "{\"a\":1,}",
    };
    for (invalid) |sample| try expectSameJson(std.testing.allocator, sample);
}

test "tool output part encoding matches std.json.Stringify" {
    const allocator = std.testing.allocator;
    const no_results: []const struct {} = &.{};
    const texts = [_][]const u8{
        "",
        "plain",
        "quote \" slash \\ tab \t nul \x00 del \x7f \u{e9}\u{1f600}",
        "\xff\xfe",
        "\xff",
    };
    const ids = [_]?[]const u8{ null, "id-1" };
    for (texts) |text| for (ids) |id| for ([_]bool{ true, false }) |bad| {
        const want = try std.json.Stringify.valueAlloc(allocator, .{
            .source_event_id = id,
            .line_number = text.len,
            .timestamp = id,
            .payload_pointer = text,
            .text = text,
            .process_results = no_results,
            .is_error = bad,
        }, .{});
        defer allocator.free(want);
        const got = try stringifyOutputPartAlloc(allocator, .{
            .source_event_id = id,
            .line_number = text.len,
            .timestamp = id,
            .payload_pointer = text,
            .text = text,
            .is_error = bad,
        });
        defer allocator.free(got);
        try std.testing.expectEqualStrings(want, got);
    };
}

test "fast_json stringifyValueAlloc matches std.json.Stringify across values" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const samples = [_][]const u8{
        "{}",
        "[]",
        "{\"k\":\"plain > 16 bytes string\",\"ctrl\":\"\\u0000\\u0007\\b\\t\\n\\f\\r\\\"\\\\\"}",
        "{\"min\":-9223372036854775808,\"max\":9223372036854775807," ++
            "\"f\":1.25,\"u\":\"日本語🚀\"}",
        "[null,true,false,0,-0,123,{\"nested\":[1,2,3]}]",
    };
    for (samples) |raw| {
        const val = try parseValueLeaky(arena.allocator(), raw);
        const ref = try std.json.Stringify.valueAlloc(allocator, val, .{});
        defer allocator.free(ref);
        const got = try stringifyValueAlloc(allocator, val);
        defer allocator.free(got);
        try std.testing.expectEqualStrings(ref, got);
    }
}

test "strict string skipping matches decoding across every vector boundary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const pad: [40]u8 = @splat('a');
    for (0..33) |prefix| {
        for ([_][]const u8{
            "\\\"",                "\\n\\r\\t", "\\\\",    "\\\\\\\"", "\\/", "\\b\\f", "\\u1234",
            "\\uD800\\uDC00",      "\\uD800",   "\\uDC00", "\\x",      "\"",  "\x01",   "\x80",
            "☃",
            "日本語🙂é",
            "\\\\path\\\\to\\\\f", "\\\\\\\\",
            "\\u1234\\n☃\\x",
        }) |sequence| {
            for ([_][]const u8{ "\"", "\"\\n" }) |lead| {
                const bytes = try allocator.print("{s}{s}{s}{s}\"", .{
                    lead, pad[0..prefix], sequence, pad,
                });
                const start = lead.len + prefix;
                for (start..start + sequence.len + 1) |end| {
                    try expectSameStringEnd(allocator, bytes[0..end]);
                }
                try expectSameStringEnd(allocator, bytes);
            }
        }
    }
}

fn expectSameStringEnd(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var decoded = Cursor{ .input = bytes, .pos = 0 };
    var skipped = decoded;
    if (parseString(&decoded, allocator)) |_| {
        try skipStringStrict(&skipped);
        try std.testing.expectEqual(decoded.pos, skipped.pos);
    } else |err| {
        try std.testing.expectError(err, skipStringStrict(&skipped));
    }
}

test "fast_json scanSummaryObjectLeaky enforces filters and strict nested checks" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const item_done =
        "{\"type\":\"event_msg\",\"timestamp\":\"t1\",\"payload\":" ++
        "{\"type\":\"item_completed\",\"data\":{\"x\":1}}}";
    const reasoning =
        "{\"type\":\"response_item\",\"payload\":{\"type\":\"reasoning\",\"turn_id\":\"u1\"}}";
    const dup_nested =
        "{\"type\":\"event_msg\",\"payload\":" ++
        "{\"type\":\"item_completed\",\"d\":{\"a\":1,\"a\":2}}}";
    const with_step =
        "{\"type\":\"event_msg\",\"payload\":{\"type\":\"item_completed\"},\"step_index\":0}";
    try std.testing.expect((try scanSummaryObjectLeaky(a, item_done, .codex_trace_no_occ)) != null);
    try std.testing.expect((try scanSummaryObjectLeaky(a, reasoning, .codex_trace_no_occ)) != null);
    try std.testing.expect(
        (try scanSummaryObjectLeaky(a, reasoning, .codex_trace_no_occ_need_item)) == null,
    );
    try std.testing.expect((try scanSummaryObjectLeaky(a, with_step, .codex_summary)) == null);
    try std.testing.expectError(
        error.DuplicateField,
        scanSummaryObjectLeaky(a, dup_nested, .codex_summary),
    );
    const payload_before_type =
        "{\"payload\":{\"type\":\"user_message\"},\"type\":\"event_msg\"}";
    try std.testing.expect(
        (try scanSummaryObjectLeaky(a, payload_before_type, .codex_summary)) == null,
    );
    const role_before_type =
        "{\"type\":\"response_item\",\"payload\":{\"role\":\"user\",\"type\":\"message\"}}";
    try std.testing.expect(
        (try scanSummaryObjectLeaky(a, role_before_type, .codex_summary)) == null,
    );
    var deep_buf: std.ArrayList(u8) = .empty;
    const prefix = "{\"type\":\"event_msg\",\"payload\":{\"type\":\"item_completed\",\"d\":";
    try deep_buf.appendSlice(a, prefix);
    for (0..70) |_| try deep_buf.append(a, '[');
    try deep_buf.append(a, '1');
    for (0..70) |_| try deep_buf.append(a, ']');
    try deep_buf.appendSlice(a, "}}");
    try std.testing.expect(
        (try scanSummaryObjectLeaky(a, deep_buf.items, .codex_summary)) == null,
    );
}

test "fast_json scanSummaryObjectLeaky parses non-negative i64 ordinals strictly" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tail = ",\"type\":\"response_item\",\"payload\":{\"type\":\"reasoning\"}}";
    const ok_zero = try scanSummaryObjectLeaky(a, "{\"ordinal\":0" ++ tail, .codex_summary);
    try std.testing.expectEqual(@as(?u64, 0), ok_zero.?.ordinal);
    const ok_pos = try scanSummaryObjectLeaky(a, "{\"ordinal\":15943" ++ tail, .codex_summary);
    try std.testing.expectEqual(@as(?u64, 15943), ok_pos.?.ordinal);
    const absent = try scanSummaryObjectLeaky(a, "{" ++ tail[1..], .codex_summary);
    try std.testing.expectEqual(@as(?u64, null), absent.?.ordinal);
    for ([_][]const u8{
        "{\"ordinal\":-1" ++ tail,
        "{\"ordinal\":1.5" ++ tail,
        "{\"ordinal\":\"15\"" ++ tail,
        "{\"ordinal\":null" ++ tail,
        "{\"ordinal\":9223372036854775808" ++ tail,
    }) |raw| {
        const scanned = try scanSummaryObjectLeaky(a, raw, .codex_summary);
        try std.testing.expectEqual(@as(?u64, null), scanned.?.ordinal);
    }
    try std.testing.expectError(
        error.SyntaxError,
        scanSummaryObjectLeaky(a, "{\"ordinal\":01" ++ tail, .codex_summary),
    );
}

fn mapStdJsonError(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.DuplicateField => error.DuplicateField,
        error.UnexpectedEndOfInput => error.UnexpectedEndOfInput,
        else => error.SyntaxError,
    };
}

fn expectExactJsonOutcome(allocator: std.mem.Allocator, input: []const u8) !void {
    var ref_arena = std.heap.ArenaAllocator.init(allocator);
    defer ref_arena.deinit();
    var fast_arena = std.heap.ArenaAllocator.init(allocator);
    defer fast_arena.deinit();
    const ref_res = std.json.parseFromSliceLeaky(std.json.Value, ref_arena.allocator(), input, .{});
    const fast_res = parseValueLeaky(fast_arena.allocator(), input);
    if (ref_res) |ref_val| {
        const fast_val = try fast_res;
        const ref_json = try std.json.Stringify.valueAlloc(ref_arena.allocator(), ref_val, .{});
        const fast_json = try stringifyValueAlloc(fast_arena.allocator(), fast_val);
        try std.testing.expectEqualStrings(ref_json, fast_json);
    } else |ref_err| {
        try std.testing.expectError(mapStdJsonError(ref_err), fast_res);
    }
}

test "fast_json matches std.json exact error codes across truncated and malformed inputs" {
    const cases = [_][]const u8{
        "1.",
        "1e",
        "1e+",
        "1e-",
        "-",
        "tx",
        "fx",
        "nx",
        "tru",
        "fals",
        "nul",
        "\"\\u12G\"",
        "\"\\u12\"",
        "\"\\uD800x\"",
        "\"\\uD800\\x\"",
        "\"\\uD800\\u12\"",
        "\"\\uD800\\u0",
        "\"\\uD800\\u00",
        "\"\\uD800\\uD0",
        "\"\\uD800\\uD8",
        "\"\\uD800\\uDC0",
        "\"\\uD800\\uDC0G",
        "\"\xE0\x80\"",
        "\"\xE0\xA0\"",
        "\"\xF0\x80\"",
        "\"\xF0\x90\x80\"",
        "{\"a\":1,\"a\":01}",
        "{\"a\":1,\"a\":-01}",
    };
    for (cases) |sample| try expectExactJsonOutcome(std.testing.allocator, sample);
}

test "fast_json stringifyValueAlloc depth > 256 and OOM does not panic or double-free" {
    const base_alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(base_alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var cur: std.json.Value = .{ .integer = 42 };
    for (0..270) |_| {
        var arr = std.json.Array.init(a);
        try arr.append(cur);
        cur = .{ .array = arr };
    }
    var expected: std.ArrayList(u8) = .empty;
    for (0..270) |_| try expected.append(a, '[');
    try expected.appendSlice(a, "42");
    for (0..270) |_| try expected.append(a, ']');
    const full = try stringifyValueAlloc(base_alloc, cur);
    defer base_alloc.free(full);
    try std.testing.expectEqualStrings(expected.items, full);

    var saw_oom = false;
    for (0..64) |fail_idx| {
        var failing = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_idx });
        const res = stringifyValueAlloc(failing.allocator(), cur);
        if (res) |buf| {
            failing.allocator().free(buf);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
    }
    try std.testing.expect(saw_oom);
}

fn appendGenJson(rng: std.Random, out: *std.ArrayList(u8), a: std.mem.Allocator) !void {
    const GenFrame = struct { is_object: bool, remaining: u8, idx: u8 };
    var stack: [4]GenFrame = undefined;
    var depth: usize = 0;
    const nums = [_][]const u8{
        "0",                   "-0",   "42",   "-9223372036854775808",
        "9223372036854775808", "1.25", "1e-7", "1e500",
    };
    const strs = [_][]const u8{
        "\"\"",
        "\"plain ascii > sixteen bytes!\"",
        "\"a\\nb\\t\\\"\\\\\"",
        "\"\\uD83D\\uDE00\"",
        "\"日本語🚀\"",
    };
    const keys = [_][]const u8{ "\"k0\":", "\"k1\":", "\"k2\":" };
    for (0..64) |_| {
        const cap: u8 = if (depth >= stack.len) 5 else 7;
        const choice = rng.intRangeLessThan(u8, 0, cap);
        switch (choice) {
            0 => try out.appendSlice(a, "null"),
            1 => try out.appendSlice(a, if (rng.boolean()) "true" else "false"),
            2 => try out.appendSlice(a, nums[rng.intRangeLessThan(usize, 0, nums.len)]),
            3, 4 => try out.appendSlice(a, strs[rng.intRangeLessThan(usize, 0, strs.len)]),
            5 => {
                const n = rng.intRangeLessThan(u8, 0, 4);
                try out.append(a, '[');
                if (n == 0) {
                    try out.append(a, ']');
                } else {
                    stack[depth] = .{ .is_object = false, .remaining = n - 1, .idx = 1 };
                    depth += 1;
                    continue;
                }
            },
            else => {
                const n = rng.intRangeLessThan(u8, 0, 4);
                try out.append(a, '{');
                if (n == 0) {
                    try out.append(a, '}');
                } else {
                    try out.appendSlice(a, keys[0]);
                    stack[depth] = .{ .is_object = true, .remaining = n - 1, .idx = 1 };
                    depth += 1;
                    continue;
                }
            },
        }
        var closed_all = true;
        while (depth > 0) {
            const top = &stack[depth - 1];
            if (top.remaining > 0) {
                try out.append(a, ',');
                if (top.is_object) try out.appendSlice(a, keys[top.idx]);
                top.remaining -= 1;
                top.idx += 1;
                closed_all = false;
                break;
            }
            try out.append(a, if (top.is_object) '}' else ']');
            depth -= 1;
        }
        if (closed_all) return;
    }
    while (depth > 0) : (depth -= 1) {
        try out.append(a, if (stack[depth - 1].is_object) '}' else ']');
    }
}

test "seeded fast_json property sweep matches std.json on valid and truncated prefixes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]u64{ 0xfa57_0001, 0xfa57_0002, 0xfa57_0003 }) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const rng = prng.random();
        for (0..32) |_| {
            var buf: std.ArrayList(u8) = .empty;
            try appendGenJson(rng, &buf, a);
            try expectExactJsonOutcome(std.testing.allocator, buf.items);
            if (buf.items.len > 1) {
                const cut = rng.intRangeLessThan(usize, 1, buf.items.len);
                try expectExactJsonOutcome(std.testing.allocator, buf.items[0..cut]);
            }
        }
    }
}

test "fast_json stringify matches std for invalid UTF-8 values and keys under a seeded sweep" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x7f8_2026);
    const rng = prng.random();
    const alphabet = "a\"\\\n\x01\x7f\x80\xc3\xa9\xe2\x82\xac\xff";
    var invalid_seen: usize = 0;
    for (0..2000) |_| {
        var bytes: [40]u8 = undefined;
        const text = bytes[0..rng.uintAtMost(usize, bytes.len)];
        for (text) |*byte| byte.* = alphabet[rng.uintLessThan(usize, alphabet.len)];
        if (!std.unicode.utf8ValidateSlice(text)) invalid_seen += 1;
        var object: std.json.ObjectMap = .empty;
        defer object.deinit(allocator);
        try object.put(allocator, text, .{ .string = text });
        const value = std.json.Value{ .object = object };
        const want = try std.json.Stringify.valueAlloc(allocator, value, .{});
        defer allocator.free(want);
        const got = try stringifyValueAlloc(allocator, value);
        defer allocator.free(got);
        try std.testing.expectEqualStrings(want, got);
    }
    try std.testing.expect(invalid_seen > 100);
}

test "fast_json decimal integers cover the extremes of every supported width" {
    const allocator = std.testing.allocator;
    inline for (.{ u8, i64, u64, u65, i128, u128 }) |T| {
        for ([_]T{ std.math.minInt(T), 0, std.math.maxInt(T) }) |value| {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(allocator);
            try appendDecimalInt(&out, allocator, value);
            var buffer: [48]u8 = undefined;
            const want = try std.fmt.bufPrint(&buffer, "{d}", .{value});
            try std.testing.expectEqualStrings(want, out.items);
        }
    }
}
