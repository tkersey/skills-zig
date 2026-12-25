const std = @import("std");
const claude_parser = @import("claude_parser.zig");
const discovery = @import("antigravity_discovery.zig");

const uuid_text_len = 36;
const sidecar_suffix = ".json";

/// Names the conversations whose sidecar directory may hold a given child. It only rules
/// candidates out: every candidate it returns is still probed live, and a directory whose
/// listing cannot settle the question is returned for every child.
pub const SiblingIndex = struct {
    arena: std.heap.ArenaAllocator,
    candidates: []const discovery.SiblingCandidate = &.{},
    unsettled: []const u32 = &.{},
    parents_by_child: std.AutoHashMapUnmanaged([uuid_text_len]u8, std.ArrayList(u32)) = .empty,

    /// Returns null when the live scan must report the brain directory itself.
    pub fn build(
        io: std.Io,
        dir: std.Io.Dir,
        gpa: std.mem.Allocator,
        brain_base: []const u8,
    ) !?SiblingIndex {
        var index = SiblingIndex{ .arena = std.heap.ArenaAllocator.init(gpa) };
        errdefer index.arena.deinit();
        const brain_dir = discovery.openBrainDir(io, dir, brain_base) catch |err| switch (err) {
            error.Canceled => return err,
            else => {
                index.arena.deinit();
                return null;
            },
        };
        defer brain_dir.close(io);
        const allocator = index.arena.allocator();
        const listing = try discovery.listSiblingCandidates(
            io,
            brain_dir,
            allocator,
            discovery.parent_probe_entries_max,
        );
        switch (listing) {
            .unreadable => {
                index.arena.deinit();
                return null;
            },
            .candidates => |candidates| index.candidates = candidates,
        }
        var unsettled: std.ArrayList(u32) = .empty;
        for (index.candidates, 0..) |candidate, position| {
            if (!try index.addChildren(io, brain_dir, candidate, @intCast(position))) {
                try unsettled.append(allocator, @intCast(position));
            }
        }
        index.unsettled = unsettled.items;
        return index;
    }

    pub fn deinit(self: *SiblingIndex) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Lists the candidates to probe for `child_id` in ascending name order, or null when
    /// the index cannot answer for this identifier.
    pub fn candidatesAlloc(
        self: *const SiblingIndex,
        allocator: std.mem.Allocator,
        child_id: []const u8,
    ) !?[]discovery.SiblingCandidate {
        if (!claude_parser.isUuid(child_id)) return null;
        var key: [uuid_text_len]u8 = undefined;
        _ = std.ascii.lowerString(&key, child_id);
        const found = self.parents_by_child.get(key);
        const parents: []const u32 = if (found) |list| list.items else &.{};
        const selected = try allocator.alloc(
            discovery.SiblingCandidate,
            parents.len + self.unsettled.len,
        );
        var parent_index: usize = 0;
        var unsettled_index: usize = 0;
        for (selected) |*slot| {
            const take_parent = unsettled_index == self.unsettled.len or
                (parent_index < parents.len and
                    parents[parent_index] < self.unsettled[unsettled_index]);
            const position = if (take_parent)
                parents[parent_index]
            else
                self.unsettled[unsettled_index];
            if (take_parent) parent_index += 1 else unsettled_index += 1;
            slot.* = self.candidates[position];
        }
        return selected;
    }

    /// Returns false when the listing cannot prove which children the directory lacks.
    fn addChildren(
        self: *SiblingIndex,
        io: std.Io,
        brain_dir: std.Io.Dir,
        candidate: discovery.SiblingCandidate,
        position: u32,
    ) !bool {
        if (candidate.linked) return false;
        const sidecars = switch (try discovery.openSidecarDir(io, brain_dir, candidate)) {
            .absent => return true,
            .opened => |opened| opened,
            .non_canonical, .unreadable => return false,
        };
        defer sidecars.close(io);
        const listed = discovery.openIterateSearchDir(io, sidecars, ".", false) catch |err|
            return if (err == error.Canceled) error.Canceled else false;
        defer listed.close(io);
        var children: std.ArrayList([uuid_text_len]u8) = .empty;
        const allocator = self.arena.allocator();
        var entries = listed.iterate();
        for (0..discovery.parent_probe_entries_max) |_| {
            const entry = (entries.next(io) catch |err|
                return if (err == error.Canceled) error.Canceled else false) orelse break;
            for (entry.name) |byte| if (!std.ascii.isAscii(byte)) return false;
            const child = childOf(entry.name) orelse continue;
            try children.append(allocator, child);
        } else return false;
        for (children.items) |child| {
            const slot = try self.parents_by_child.getOrPut(allocator, child);
            if (!slot.found_existing) slot.value_ptr.* = .empty;
            const parents = slot.value_ptr;
            if (parents.items.len != 0 and parents.items[parents.items.len - 1] == position) {
                continue;
            }
            try parents.append(allocator, position);
        }
        return true;
    }

    fn childOf(file_name: []const u8) ?[uuid_text_len]u8 {
        if (file_name.len != uuid_text_len + sidecar_suffix.len) return null;
        if (!std.ascii.eqlIgnoreCase(file_name[uuid_text_len..], sidecar_suffix)) return null;
        var child: [uuid_text_len]u8 = undefined;
        _ = std.ascii.lowerString(&child, file_name[0..uuid_text_len]);
        return child;
    }
};
