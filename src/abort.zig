const std = @import("std");

pub const AbortSignal = struct {
    flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn init() AbortSignal {
        return .{ .flag = std.atomic.Value(bool).init(false) };
    }

    pub fn trigger(self: *AbortSignal) void {
        self.flag.store(true, .release);
    }

    pub fn reset(self: *AbortSignal) void {
        self.flag.store(false, .release);
    }

    pub fn isTriggered(self: ?*const AbortSignal) bool {
        const s = self orelse return false;
        return s.flag.load(.acquire);
    }
};

test "AbortSignal trigger and reset" {
    var sig = AbortSignal.init();
    try std.testing.expect(!AbortSignal.isTriggered(&sig));
    sig.trigger();
    try std.testing.expect(AbortSignal.isTriggered(&sig));
    sig.reset();
    try std.testing.expect(!AbortSignal.isTriggered(&sig));
    try std.testing.expect(!AbortSignal.isTriggered(null));
}
