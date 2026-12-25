const std = @import("std");
const zstd = std.compress.zstd;

const Frame = zstd.Decompress.Frame;
const Limit = std.Io.Limit;
const LiteralsSection = zstd.Decompress.LiteralsSection;
const Reader = std.Io.Reader;
const SequencesSection = zstd.Decompress.SequencesSection;
const Table = zstd.Decompress.Table;

pub const window_bytes_max = zstd.default_window_len;
pub const input_buffer_bytes = zstd.block_size_max + 16;

const copy_slack = 32;
const history_blocks = 4;
pub const window_buffer_bytes = 2 * window_bytes_max + zstd.block_size_max + copy_slack;

/// Decodes Zstandard frames one block at a time into `window`, which the caller owns.
/// Decoded bytes are `window[seek..end]`; earlier bytes are the history of later matches.
pub const Decoder = struct {
    input: *Reader,
    window: []u8,
    seek: usize = 0,
    end: usize = 0,
    state: State = .new_frame,
    err: ?anyerror = null,
    repeat_offsets: [3]u32 = undefined,
    literal_lengths: SequenceTable(zstd.table_accuracy_log_max.literal) = .{},
    match_lengths: SequenceTable(zstd.table_accuracy_log_max.match) = .{},
    offsets: SequenceTable(zstd.table_accuracy_log_max.offset) = .{},
    huffman: HuffmanTable = .{},
    huffman_ready: bool = false,
    literals: [zstd.block_size_max + copy_slack]u8 = undefined,

    const State = union(enum) {
        new_frame,
        in_frame: struct { frame: Frame, decoded_bytes: usize },
        skipping_frame: usize,
    };

    const block_size_max = zstd.block_size_max;

    pub fn init(self: *Decoder, input: *Reader, window: []u8) void {
        std.debug.assert(input.buffer.len >= input_buffer_bytes);
        std.debug.assert(window.len >= window_buffer_bytes);
        self.input = input;
        self.window = window;
        self.seek = 0;
        self.end = 0;
        self.state = .new_frame;
        self.err = null;
    }

    pub fn buffered(self: *const Decoder) []const u8 {
        return self.window[self.seek..self.end];
    }

    /// Decodes at most one block; the caller consumed every buffered byte first.
    pub fn next(self: *Decoder) Reader.Error!void {
        std.debug.assert(self.seek == self.end);
        self.advance() catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
            else => |cause| {
                self.err = cause;
                return error.ReadFailed;
            },
        };
    }

    fn advance(self: *Decoder) !void {
        switch (self.state) {
            .new_frame => try self.startFrame(),
            .in_frame => {},
            .skipping_frame => |*remaining| {
                remaining.* -= try self.input.discard(.limited(remaining.*));
                if (remaining.* == 0) self.state = .new_frame;
                return;
            },
        }
        if (self.state == .in_frame) try self.decodeBlock();
    }

    fn startFrame(self: *Decoder) !void {
        self.seek = 0;
        self.end = 0;
        const magic = try self.input.takeEnumNonexhaustive(Frame.Magic, .little);
        switch (magic.kind() orelse return error.BadMagic) {
            .zstandard => {
                const header = try Frame.Zstandard.Header.decode(self.input);
                self.state = .{ .in_frame = .{
                    .frame = try Frame.init(header, window_bytes_max, false),
                    .decoded_bytes = 0,
                } };
                self.repeat_offsets = .{
                    zstd.start_repeated_offset_1,
                    zstd.start_repeated_offset_2,
                    zstd.start_repeated_offset_3,
                };
                self.literal_lengths.ready = false;
                self.match_lengths.ready = false;
                self.offsets.ready = false;
                self.huffman_ready = false;
            },
            .skippable => {
                const frame_bytes = try self.input.takeInt(u32, .little);
                if (frame_bytes != 0) self.state = .{ .skipping_frame = frame_bytes };
            },
        }
    }

    fn decodeBlock(self: *Decoder) !void {
        const progress = &self.state.in_frame;
        const block_limit = progress.frame.block_size_max;
        const header = try self.input.takeStruct(Frame.Zstandard.Block.Header, .little);
        if (header.size > block_limit) return error.BlockOversize;
        self.reserveBlock(progress.frame.window_size);
        const start = self.end;
        switch (header.type) {
            .raw => {
                @memcpy(self.window[start..][0..header.size], try self.input.take(header.size));
                self.end += header.size;
            },
            .rle => {
                @memset(self.window[start..][0..header.size], try self.input.takeByte());
                self.end += header.size;
            },
            .compressed => self.end = try self.decodeCompressed(
                try self.input.take(header.size),
                start + block_limit,
                progress.frame.window_size,
            ),
            .reserved => return error.ReservedBlock,
        }
        progress.decoded_bytes += self.end - start;
        if (progress.frame.content_size) |content_bytes| {
            if (progress.decoded_bytes > content_bytes) return error.MalformedFrame;
            if (header.last and progress.decoded_bytes != content_bytes) {
                return error.MalformedFrame;
            }
        }
        if (!header.last) return;
        if (progress.frame.has_checksum) _ = try self.input.takeInt(u32, .little);
        self.state = .new_frame;
    }

    /// Slides the frame's window to the front once the buffer it needs is full. The buffer
    /// spans twice the frame's own window, so each decoded byte moves at most once.
    fn reserveBlock(self: *Decoder, window_bytes: usize) void {
        std.debug.assert(window_bytes <= window_bytes_max);
        const history = @max(window_bytes, history_blocks * block_size_max);
        const capacity = 2 * history + block_size_max;
        std.debug.assert(capacity + copy_slack <= self.window.len);
        if (capacity - self.end >= block_size_max) return;
        const keep: usize = @min(window_bytes, self.end);
        @memmove(self.window[0..keep], self.window[self.end - keep .. self.end]);
        self.end = keep;
        self.seek = keep;
    }

    fn decodeCompressed(
        self: *Decoder,
        block: []const u8,
        end_max: usize,
        window_bytes: usize,
    ) !usize {
        var source: Reader = .fixed(block);
        var remaining: Limit = .limited(block.len);
        const literals = try self.decodeLiterals(&source, &remaining);
        const header = try SequencesSection.Header.decode(&source, &remaining);
        if (header.sequence_count == 0) {
            if (source.bufferedLen() != 0) return error.MalformedCompressedBlock;
            return self.appendLiterals(literals, self.end, end_max);
        }
        try self.literal_lengths.load(&source, header.literal_lengths, .literal);
        try self.offsets.load(&source, header.offsets, .offset);
        try self.match_lengths.load(&source, header.match_lengths, .match);
        var bits = try ReverseBits.init(source.buffered());
        var run = SequenceRun{
            .decoder = self,
            .literals = literals,
            .end = self.end,
            .end_max = end_max,
            .window_bytes = window_bytes,
        };
        try run.execute(&bits, header.sequence_count);
        if (!bits.finished()) return error.MalformedCompressedBlock;
        return self.appendLiterals(literals[run.literal_index..], run.end, end_max);
    }

    fn appendLiterals(self: *Decoder, literals: []const u8, end: usize, end_max: usize) !usize {
        if (literals.len > end_max - end) return error.BlockOversize;
        @memcpy(self.window[end..][0..literals.len], literals);
        return end + literals.len;
    }

    fn decodeLiterals(self: *Decoder, source: *Reader, remaining: *Limit) ![]const u8 {
        const header = try LiteralsSection.Header.decode(source, remaining);
        const size: usize = header.regenerated_size;
        if (size > block_size_max) return error.MalformedLiteralsSection;
        const output = self.literals[0..size];
        switch (header.block_type) {
            .raw => {
                @memcpy(output, try source.take(size));
                return output;
            },
            .rle => {
                @memset(output, try source.takeByte());
                return output;
            },
            .compressed, .treeless => {},
        }
        const section_start = source.seek;
        if (header.block_type == .compressed) {
            self.huffman_ready = false;
            const tree = try LiteralsSection.HuffmanTree.decode(source, remaining);
            try self.huffman.build(&tree);
            self.huffman_ready = true;
        } else if (!self.huffman_ready) return error.TreelessLiteralsFirst;
        const tree_bytes = source.seek - section_start;
        const section_bytes: usize = header.compressed_size.?;
        if (section_bytes < tree_bytes) return error.MalformedLiteralsSection;
        const streams = try source.take(section_bytes - tree_bytes);
        if (header.size_format == 0) {
            try self.huffman.decodeOne(streams, output);
        } else {
            try self.huffman.decodeFour(streams, output);
        }
        return output;
    }
};

/// Reads a bitstream backwards from its last byte, whose highest set bit ends the stream.
const ReverseBits = struct {
    bytes: []const u8,
    position: usize,
    container: u64,
    consumed: u32,

    const container_bytes = @sizeOf(u64);
    const container_bits = @bitSizeOf(u64);

    fn init(bytes: []const u8) error{MissingStartBit}!ReverseBits {
        if (bytes.len == 0) return error.MissingStartBit;
        const last = bytes[bytes.len - 1];
        if (last == 0) return error.MissingStartBit;
        const padding: u32 = @as(u32, @clz(last)) + 1;
        if (bytes.len >= container_bytes) {
            const position = bytes.len - container_bytes;
            return .{
                .bytes = bytes,
                .position = position,
                .container = std.mem.readInt(u64, bytes[position..][0..container_bytes], .little),
                .consumed = padding,
            };
        }
        var partial: [container_bytes]u8 = @splat(0);
        @memcpy(partial[container_bytes - bytes.len ..], bytes);
        return .{
            .bytes = bytes,
            .position = 0,
            .container = std.mem.readInt(u64, &partial, .little),
            .consumed = padding,
        };
    }

    /// Leaves at least 57 unread bits in the container unless the stream is nearly spent.
    inline fn refill(self: *ReverseBits) void {
        if (self.position == 0) return;
        const bytes: usize = @min(self.consumed / 8, self.position);
        self.position -= bytes;
        self.consumed -= @intCast(bytes * 8);
        self.container = std.mem.readInt(
            u64,
            self.bytes[self.position..][0..container_bytes],
            .little,
        );
    }

    inline fn canRefillFully(self: *const ReverseBits) bool {
        return self.position >= container_bytes;
    }

    inline fn peek(self: *const ReverseBits, count: u6) u64 {
        const shifted = self.container << @truncate(self.consumed);
        return (shifted >> 1) >> (container_bits - 1 - count);
    }

    inline fn take(self: *ReverseBits, count: u6) u64 {
        const value = self.peek(count);
        self.consumed += count;
        return value;
    }

    inline fn field(self: *ReverseBits, count: u8) u32 {
        std.debug.assert(count < 32);
        return @intCast(self.take(@intCast(count)));
    }

    inline fn overrun(self: *const ReverseBits) bool {
        return self.consumed > container_bits;
    }

    fn finished(self: *const ReverseBits) bool {
        const loaded: usize = @min(self.bytes.len, container_bytes);
        const unread_padding = (container_bytes - loaded) * 8;
        return self.position * 8 + container_bits == self.consumed + unread_padding;
    }
};

const HuffmanTable = struct {
    entries: [1 << bits_max]Entry = undefined,
    bits: u6 = 0,

    const bits_max = 11;
    const symbols_per_refill = 57 / bits_max;
    const Entry = packed struct(u16) { symbol: u8, bits: u8 };

    fn build(self: *HuffmanTable, tree: *const LiteralsSection.HuffmanTree) !void {
        const table_bits: u6 = tree.max_bit_count;
        if (table_bits == 0 or table_bits > bits_max) return error.MalformedHuffmanTree;
        const size = @as(usize, 1) << table_bits;
        var filled: usize = 0;
        const count = @as(usize, tree.symbol_count_minus_one) + 1;
        if (count < 2) return error.MalformedHuffmanTree;
        for (tree.nodes[0..count]) |node| {
            if (node.weight == 0 or node.weight > table_bits) return error.MalformedHuffmanTree;
            const span = @as(usize, 1) << (node.weight - 1);
            if (span > size - filled) return error.MalformedHuffmanTree;
            @memset(self.entries[filled..][0..span], .{
                .symbol = node.symbol,
                .bits = @as(u8, table_bits) + 1 - node.weight,
            });
            filled += span;
        }
        if (filled != size) return error.MalformedHuffmanTree;
        self.bits = table_bits;
    }

    inline fn symbol(self: *const HuffmanTable, bits: *ReverseBits) u8 {
        const entry = self.entries[@intCast(bits.peek(self.bits))];
        bits.consumed += entry.bits;
        return entry.symbol;
    }

    fn decodeOne(self: *const HuffmanTable, stream: []const u8, output: []u8) !void {
        var bits = try ReverseBits.init(stream);
        try self.decodeTail(&bits, output);
    }

    fn decodeTail(self: *const HuffmanTable, bits: *ReverseBits, output: []u8) !void {
        var index: usize = 0;
        while (output.len - index >= symbols_per_refill and !bits.overrun()) {
            bits.refill();
            inline for (0..symbols_per_refill) |step| output[index + step] = self.symbol(bits);
            index += symbols_per_refill;
        }
        bits.refill();
        for (output[index..]) |*byte| {
            if (bits.overrun()) break;
            byte.* = self.symbol(bits);
        }
        if (!bits.finished()) return error.UnexpectedEndOfLiteralStream;
    }

    fn decodeFour(self: *const HuffmanTable, streams: []const u8, output: []u8) !void {
        const jump_bytes = 6;
        if (streams.len < jump_bytes) return error.MalformedLiteralsSection;
        const segment = (output.len + 3) / 4;
        if (segment * 3 > output.len) return error.MalformedLiteralsSection;
        var bits: [4]ReverseBits = undefined;
        var outputs: [4][]u8 = undefined;
        var start: usize = jump_bytes;
        for (0..4) |index| {
            const size: usize = if (index < 3)
                std.mem.readInt(u16, streams[index * 2 ..][0..2], .little)
            else
                streams.len - start;
            if (size > streams.len - start) return error.MalformedLiteralsSection;
            bits[index] = try ReverseBits.init(streams[start..][0..size]);
            start += size;
            const output_end = if (index < 3) segment * (index + 1) else output.len;
            outputs[index] = output[segment * index .. output_end];
        }
        const decoded = self.decodeInterleaved(&bits, &outputs);
        for (&bits, outputs) |*stream, segment_output| {
            try self.decodeTail(stream, segment_output[decoded..]);
        }
    }

    /// Decodes equal prefixes of all four segments while no stream nears its start.
    fn decodeInterleaved(
        self: *const HuffmanTable,
        shared_bits: *[4]ReverseBits,
        outputs: *const [4][]u8,
    ) usize {
        var bits = shared_bits.*;
        defer shared_bits.* = bits;
        const shortest = outputs[3].len;
        var index: usize = 0;
        while (index + symbols_per_refill <= shortest) : (index += symbols_per_refill) {
            var refillable = true;
            inline for (&bits) |*stream| refillable = refillable and stream.canRefillFully();
            if (!refillable) break;
            inline for (&bits) |*stream| stream.refill();
            inline for (0..symbols_per_refill) |step| {
                inline for (&bits, outputs) |*stream, output| {
                    output[index + step] = self.symbol(stream);
                }
            }
        }
        return index;
    }
};

fn SequenceTable(comptime accuracy_log_max: u6) type {
    return struct {
        entries: [1 << accuracy_log_max]Entry = undefined,
        accuracy_log: u6 = 0,
        ready: bool = false,

        const Self = @This();
        const Entry = struct { base: u32, next: u16, extra_bits: u8, state_bits: u8 };
        const Kind = enum { literal, match, offset };

        fn load(
            self: *Self,
            source: *Reader,
            mode: SequencesSection.Header.Mode,
            comptime kind: Kind,
        ) !void {
            const name = @tagName(kind);
            const symbols_max = @field(zstd.table_symbol_count_max, name);
            switch (mode) {
                .repeat => if (!self.ready) return error.RepeatModeFirst,
                .rle => {
                    const symbol = try source.takeByte();
                    if (symbol >= symbols_max) return error.InvalidBitStream;
                    self.entries[0] = entry(kind, .{ .symbol = symbol, .baseline = 0, .bits = 0 });
                    self.accuracy_log = 0;
                },
                .predefined => {
                    const table = @field(Table, "predefined_" ++ name).fse;
                    for (self.entries[0..table.len], table) |*slot, state| {
                        slot.* = entry(kind, state);
                    }
                    self.accuracy_log = @field(zstd.default_accuracy_log, name);
                },
                .fse => try self.loadDescribed(source, kind, symbols_max),
            }
            self.ready = true;
        }

        fn loadDescribed(
            self: *Self,
            source: *Reader,
            comptime kind: Kind,
            symbols_max: usize,
        ) !void {
            self.ready = false;
            var bits: @typeInfo(@typeInfo(@TypeOf(Table.decode)).@"fn".param_types[0].?)
                .pointer.child = .{ .bytes = source.buffered() };
            var states: [1 << accuracy_log_max]Table.Fse = undefined;
            const size = try Table.decode(&bits, symbols_max, accuracy_log_max, &states);
            source.toss(bits.index);
            for (self.entries[0..size], states[0..size]) |*slot, state| slot.* = entry(kind, state);
            self.accuracy_log = std.math.log2_int(usize, size);
        }

        fn entry(comptime kind: Kind, state: Table.Fse) Entry {
            const base: u32, const extra_bits: u8 = switch (kind) {
                .literal => zstd.literals_length_code_table[state.symbol],
                .match => zstd.match_length_code_table[state.symbol],
                .offset => .{ @as(u32, 1) << @intCast(state.symbol), state.symbol },
            };
            return .{
                .base = base,
                .next = state.baseline,
                .extra_bits = extra_bits,
                .state_bits = @intCast(state.bits),
            };
        }

        inline fn start(self: *const Self, bits: *ReverseBits) u32 {
            return bits.field(self.accuracy_log);
        }
    };
}

const SequenceRun = struct {
    decoder: *Decoder,
    literals: []const u8,
    literal_index: usize = 0,
    end: usize,
    end_max: usize,
    window_bytes: usize,

    fn execute(self: *SequenceRun, bits: *ReverseBits, count: usize) !void {
        const decoder = self.decoder;
        const mask_literal = decoder.literal_lengths.entries.len - 1;
        const mask_match = decoder.match_lengths.entries.len - 1;
        const mask_offset = decoder.offsets.entries.len - 1;
        bits.refill();
        var literal_state = decoder.literal_lengths.start(bits);
        var offset_state = decoder.offsets.start(bits);
        var match_state = decoder.match_lengths.start(bits);
        for (0..count) |index| {
            if (bits.overrun()) return error.InvalidBitStream;
            const literal = decoder.literal_lengths.entries[literal_state & mask_literal];
            const match = decoder.match_lengths.entries[match_state & mask_match];
            const offset = decoder.offsets.entries[offset_state & mask_offset];
            bits.refill();
            const offset_value = offset.base + bits.field(offset.extra_bits);
            const length_bits = literal.extra_bits + match.extra_bits;
            if (offset.extra_bits + length_bits > 30) bits.refill();
            const match_bytes = match.base + bits.field(match.extra_bits);
            const literal_bytes = literal.base + bits.field(literal.extra_bits);
            const distance = try self.resolveOffset(offset_value, literal_bytes == 0);
            try self.copySequence(literal_bytes, match_bytes, distance);
            if (index + 1 == count) break;
            if (offset.extra_bits + length_bits > 30) bits.refill();
            literal_state = literal.next + bits.field(literal.state_bits);
            match_state = match.next + bits.field(match.state_bits);
            offset_state = offset.next + bits.field(offset.state_bits);
        }
    }

    inline fn resolveOffset(self: *SequenceRun, value: u32, no_literals: bool) !u32 {
        const recent = &self.decoder.repeat_offsets;
        const first, const second, const third = recent.*;
        if (value > 3) {
            recent.* = .{ value - 3, first, second };
            return value - 3;
        }
        const distance = switch (value - 1 + @intFromBool(no_literals)) {
            0 => return first,
            1 => {
                recent.* = .{ second, first, third };
                return second;
            },
            2 => third,
            else => first - 1,
        };
        if (distance == 0) return error.InvalidBitStream;
        recent.* = .{ distance, first, second };
        return distance;
    }

    inline fn copySequence(
        self: *SequenceRun,
        literal_bytes: usize,
        match_bytes: usize,
        distance: usize,
    ) !void {
        if (literal_bytes > self.literals.len - self.literal_index) {
            return error.MalformedLiteralsLength;
        }
        if (literal_bytes + match_bytes > self.end_max - self.end) return error.MalformedSequence;
        const window = self.decoder.window;
        const match_start = self.end + literal_bytes;
        if (distance > @min(match_start, self.window_bytes)) return error.MalformedSequence;
        copyForward(window.ptr + self.end, self.literals.ptr + self.literal_index, literal_bytes);
        const target = window.ptr + match_start;
        const origin = target - distance;
        if (distance >= copy_unit) {
            copyForward(target, origin, match_bytes);
        } else if (distance == 1) {
            @memset(target[0..match_bytes], origin[0]);
        } else {
            for (0..match_bytes) |index| target[index] = origin[index];
        }
        self.literal_index += literal_bytes;
        self.end = match_start + match_bytes;
    }

    const copy_unit = 16;

    /// Copies whole units, so it may write up to `copy_slack` bytes past `count`. Both
    /// buffers reserve that slack, and the bytes past the end are overwritten or unread.
    inline fn copyForward(target: [*]u8, origin: [*]const u8, count: usize) void {
        comptime std.debug.assert(copy_unit <= copy_slack);
        copyUnit(target, origin);
        var index: usize = copy_unit;
        while (index < count) : (index += copy_unit) copyUnit(target + index, origin + index);
    }

    inline fn copyUnit(target: [*]u8, origin: [*]const u8) void {
        const unit: @Vector(copy_unit, u8) = origin[0..copy_unit].*;
        target[0..copy_unit].* = unit;
    }
};

const test_output_bytes_max = 1024 * 1024;

fn decodeForTest(decoder: *Decoder, window: []u8, frames: []const u8, out: []u8) !usize {
    var source: Reader = .fixed(frames);
    var input_buffer: [input_buffer_bytes]u8 = undefined;
    var limited = source.limited(.limited(frames.len), &input_buffer);
    const input = &limited.interface;
    decoder.init(input, window);
    var size: usize = 0;
    while (decoder.state != .new_frame or
        (input.bufferedLen() != 0 or source.bufferedLen() != 0))
    {
        try decoder.next();
        const bytes = decoder.buffered();
        if (bytes.len > out.len - size) return error.OutputTooLarge;
        @memcpy(out[size..][0..bytes.len], bytes);
        size += bytes.len;
        decoder.seek = decoder.end;
    }
    return size;
}

fn referenceDecode(frames: []const u8, window: []u8, out: []u8) !usize {
    var source: Reader = .fixed(frames);
    var reference = zstd.Decompress.init(&source, window, .{ .verify_checksum = false });
    return reference.reader.readSliceShort(out);
}

const DecoderComparison = struct {
    decoder: *Decoder,
    window: []u8,
    reference_window: []u8,
    got: []u8,
    want: []u8,

    fn init(allocator: std.mem.Allocator) !DecoderComparison {
        return .{
            .decoder = try allocator.create(Decoder),
            .window = try allocator.alloc(u8, window_buffer_bytes),
            .reference_window = try allocator.alloc(u8, window_bytes_max + zstd.block_size_max),
            .got = try allocator.alloc(u8, test_output_bytes_max),
            .want = try allocator.alloc(u8, test_output_bytes_max),
        };
    }

    /// Returns the decoded size, or null when this decoder rejects the frames. The standard
    /// decoder ignores unread bits at the end of a literal stream, which RFC 8878 calls
    /// corruption, so it may accept such frames, but never with the `intact` content.
    fn check(self: *const DecoderComparison, frames: []const u8, intact: []const u8) !?usize {
        const got = decodeForTest(self.decoder, self.window, frames, self.got) catch null;
        const want = referenceDecode(frames, self.reference_window, self.want) catch null;
        const size = got orelse {
            if (want) |accepted| {
                try std.testing.expect(!std.mem.eql(u8, intact, self.want[0..accepted]));
            }
            return null;
        };
        try std.testing.expectEqual(want, size);
        try std.testing.expectEqualSlices(u8, self.want[0..size], self.got[0..size]);
        return size;
    }
};

fn mixedTextFixture(allocator: std.mem.Allocator) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "libs/trace_core/testdata/compressed_mixed_text.jsonl.zst",
        allocator,
        .limited(128 * 1024),
    );
}

test "entropy-coded frames decode exactly as the standard decoder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const comparison = try DecoderComparison.init(arena.allocator());
    const frames = try mixedTextFixture(arena.allocator());
    const size = (try comparison.check(frames, "")) orelse return error.FixtureRejected;
    try std.testing.expect(size > 2 * zstd.block_size_max);
}

test "damaged frames never decode differently from the standard decoder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const comparison = try DecoderComparison.init(arena.allocator());
    const frames = try mixedTextFixture(arena.allocator());
    const size = (try comparison.check(frames, "")) orelse return error.FixtureRejected;
    const intact = try arena.allocator().dupe(u8, comparison.got[0..size]);
    var random = std.Random.DefaultPrng.init(1);
    var rejected: usize = 0;
    for (0..40) |round| {
        const reach = if (round % 2 == 0) 400 else frames.len;
        const index = random.random().uintLessThan(usize, reach);
        const bit = @as(u8, 1) << random.random().int(u3);
        frames[index] ^= bit;
        if (try comparison.check(frames, intact) == null) rejected += 1;
        frames[index] ^= bit;
        if (try comparison.check(frames[0 .. index + 1], intact) == null) rejected += 1;
    }
    try std.testing.expect(rejected > 40);
}
