const std = @import("std");

pub const Role = enum {
    user,
    assistant,
    tool_call,
    tool_result,
    custom,
    branch_summary,
    compaction_summary,

    pub fn name(self: Role) [:0]const u8 {
        return switch (self) {
            .user => "user",
            .assistant => "assistant",
            .tool_call => "tool-call",
            .tool_result => "tool-result",
            .custom => "custom",
            .branch_summary => "branch-summary",
            .compaction_summary => "compaction-summary",
        };
    }

    pub fn fromName(s: ?[]const u8) Role {
        const text = s orelse return .custom;
        if (std.mem.eql(u8, text, "user")) return .user;
        if (std.mem.eql(u8, text, "assistant")) return .assistant;
        if (std.mem.eql(u8, text, "tool-call")) return .tool_call;
        if (std.mem.eql(u8, text, "tool-result")) return .tool_result;
        if (std.mem.eql(u8, text, "branch-summary")) return .branch_summary;
        if (std.mem.eql(u8, text, "compaction-summary")) return .compaction_summary;
        return .custom;
    }
};

pub const Message = struct {
    role: Role,
    text: ?[:0]u8,
    data_json: ?[:0]u8,
    token_estimate: usize,

    pub fn deinit(self: *Message, alloc: std.mem.Allocator) void {
        if (self.text) |t| alloc.free(t);
        if (self.data_json) |d| alloc.free(d);
        self.text = null;
        self.data_json = null;
        self.token_estimate = 0;
    }
};

pub fn estimateTokens(text: ?[]const u8) usize {
    const s = text orelse return 0;
    if (s.len == 0) return 0;
    return (s.len + 3) / 4;
}

pub fn calibrateTokens(pi_tokens: usize) usize {
    const max_val: usize = std.math.maxInt(usize);
    if (pi_tokens > (max_val - 199) / 221) return max_val;
    return (221 * pi_tokens + 199) / 200;
}

pub const Session = struct {
    alloc: std.mem.Allocator,
    messages: std.ArrayList(Message) = .empty,
    token_prefix: std.ArrayList(usize) = .empty,
    id: ?[:0]u8 = null,
    path: ?[:0]u8 = null,
    parent_id: ?[:0]u8 = null,

    pub fn init(alloc: std.mem.Allocator) Session {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Session) void {
        self.clearMessages();
        if (self.id) |s| self.alloc.free(s);
        if (self.path) |s| self.alloc.free(s);
        if (self.parent_id) |s| self.alloc.free(s);
        self.id = null;
        self.path = null;
        self.parent_id = null;
    }

    pub fn clearMessages(self: *Session) void {
        for (self.messages.items) |*msg| {
            msg.deinit(self.alloc);
        }
        self.messages.deinit(self.alloc);
        self.messages = .empty;
        self.token_prefix.deinit(self.alloc);
        self.token_prefix = .empty;
    }

    pub fn appendWithEstimate(
        self: *Session,
        role: Role,
        text: ?[]const u8,
        data_json: ?[]const u8,
        token_estimate: usize,
    ) !void {
        if (self.token_prefix.items.len == 0) {
            try self.token_prefix.append(self.alloc, 0);
        }

        const owned_text: ?[:0]u8 = if (text) |t| try self.alloc.dupeZ(u8, t) else null;
        errdefer if (owned_text) |t| self.alloc.free(t);

        const owned_data: ?[:0]u8 = if (data_json) |d| try self.alloc.dupeZ(u8, d) else null;
        errdefer if (owned_data) |d| self.alloc.free(d);

        try self.messages.append(self.alloc, .{
            .role = role,
            .text = owned_text,
            .data_json = owned_data,
            .token_estimate = token_estimate,
        });
        errdefer _ = self.messages.pop();

        const prev = self.token_prefix.items[self.token_prefix.items.len - 1];
        try self.token_prefix.append(self.alloc, prev +| token_estimate);
    }

    pub fn append(self: *Session, role: Role, text: ?[]const u8, data_json: ?[]const u8) !void {
        const est = calibrateTokens(estimateTokens(text));
        try self.appendWithEstimate(role, text, data_json, est);
    }

    fn setString(self: *Session, slot: *?[:0]u8, value: ?[]const u8) !void {
        if (value) |v| {
            const copy = try self.alloc.dupeZ(u8, v);
            if (slot.*) |old| self.alloc.free(old);
            slot.* = copy;
        } else {
            if (slot.*) |old| self.alloc.free(old);
            slot.* = null;
        }
    }

    pub fn setId(self: *Session, value: ?[]const u8) !void {
        try self.setString(&self.id, value);
    }

    pub fn setPath(self: *Session, value: ?[]const u8) !void {
        try self.setString(&self.path, value);
    }

    pub fn setParentId(self: *Session, value: ?[]const u8) !void {
        try self.setString(&self.parent_id, value);
    }

    pub fn count(self: *const Session) usize {
        return self.messages.items.len;
    }

    pub fn tokenEstimateFrom(self: *const Session, start_index_1based: usize) usize {
        const n = self.messages.items.len;
        if (n == 0 or self.token_prefix.items.len <= n) return 0;
        const start = if (start_index_1based < 1) 1 else start_index_1based;
        if (start > n) return 0;
        return self.token_prefix.items[n] - self.token_prefix.items[start - 1];
    }

    pub fn keepRecentByTokens(self: *const Session, target_tokens: usize) usize {
        const n = self.messages.items.len;
        if (n == 0 or self.token_prefix.items.len <= n) return 0;
        const total = self.token_prefix.items[n];
        if (target_tokens >= total) return n;

        const threshold = total - target_tokens;
        var lo: usize = 0;
        var hi: usize = n;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.token_prefix.items[mid] < threshold) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        const start = @min(lo + 1, n);
        return n - start + 1;
    }
};

test "Session append and token prefix queries" {
    var s = Session.init(std.testing.allocator);
    defer s.deinit();

    try s.appendWithEstimate(.user, "hello", null, 10);
    try s.appendWithEstimate(.assistant, "world", "{\"ok\":true}", 20);
    try s.appendWithEstimate(.user, "bye", null, 30);

    try std.testing.expectEqual(@as(usize, 3), s.count());
    try std.testing.expectEqual(@as(usize, 60), s.tokenEstimateFrom(1));
    try std.testing.expectEqual(@as(usize, 50), s.tokenEstimateFrom(2));
    try std.testing.expectEqual(@as(usize, 30), s.tokenEstimateFrom(3));
    try std.testing.expectEqual(@as(usize, 0), s.tokenEstimateFrom(4));
    try std.testing.expectEqual(@as(usize, 2), s.keepRecentByTokens(50));
    try std.testing.expectEqual(@as(usize, 1), s.keepRecentByTokens(30));
    try std.testing.expectEqual(@as(usize, 3), s.keepRecentByTokens(100));
}
