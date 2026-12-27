/// Evaluates a programmer invariant in every optimization mode, including `fast`.
/// Unlike `std.debug.assert`, a violation traps cleanly instead of degrading into
/// unchecked undefined behavior in release builds.
pub inline fn check(ok: bool) void {
    if (!ok) {
        @branchHint(.cold);
        @panic("tiger-style invariant violated");
    }
}

/// Evaluates a programmer invariant in every optimization mode with a static message.
pub inline fn checkMsg(ok: bool, comptime message: []const u8) void {
    if (!ok) {
        @branchHint(.cold);
        @panic(message);
    }
}

test "invariant check permits true conditions" {
    check(true);
    checkMsg(1 + 1 == 2, "arithmetic holds");
}
