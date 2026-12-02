const std = @import("std");
const lua = @import("lua_c.zig");
const c = lua.c;

pub const JSON_DEPTH_MAX: usize = 1000;

/// Unique sentinel address exposed as `psi.json_null` lightuserdata.
pub var json_null_sentinel: u8 = 0;

pub fn markArray(L: *lua.State) void {
    lua.newtable(L);
    _ = c.lua_pushlstring(L, "array", 5);
    c.lua_setfield(L, -2, "__jsontype");
    _ = c.lua_setmetatable(L, -2);
}

fn tableIsArray(L: *lua.State, raw_idx: c_int) bool {
    const idx = c.lua_absindex(L, raw_idx);
    if (c.lua_getmetatable(L, idx) != 0) {
        _ = c.lua_getfield(L, -1, "__jsontype");
        if (c.lua_type(L, -1) == lua.TSTRING) {
            if (lua.toLString(L, -1)) |tag| {
                const is_arr = std.mem.eql(u8, tag, "array");
                const is_obj = std.mem.eql(u8, tag, "object");
                lua.pop(L, 2);
                if (is_arr) return true;
                if (is_obj) return false;
            } else {
                lua.pop(L, 2);
            }
        } else {
            lua.pop(L, 2);
        }
    }

    var count: lua.Integer = 0;
    c.lua_pushnil(L);
    while (c.lua_next(L, idx) != 0) {
        if (c.lua_type(L, -2) == lua.TSTRING) {
            lua.pop(L, 2);
            return false;
        }
        count += 1;
        lua.pop(L, 1);
    }
    if (count == 0) return false;
    var i: lua.Integer = 1;
    while (i <= count) : (i += 1) {
        _ = c.lua_rawgeti(L, idx, i);
        const is_nil = lua.isNil(L, -1);
        lua.pop(L, 1);
        if (is_nil) return false;
    }
    return true;
}

/// SIMD 16-byte scanner for JSON string boundaries (quote, backslash, or control < 0x20).
/// Compiles to 128-bit NEON on aarch64 (Cortex-A53 ASIMD) and SSE2 on x86_64.
inline fn findNextJsonSpecial(s: []const u8, start: usize) usize {
    const Vec = @Vector(16, u8);
    const v_quote: Vec = @splat('"');
    const v_bs: Vec = @splat('\\');
    const v_ctrl: Vec = @splat(0x20);
    var i = start;
    while (i + 16 <= s.len) {
        const chunk: Vec = s[i..][0..16].*;
        const hit_quote = chunk == v_quote;
        const hit_bs = chunk == v_bs;
        const hit_ctrl = chunk < v_ctrl;
        const any_hit = @select(u8, hit_quote, @as(Vec, @splat(1)), @as(Vec, @splat(0))) |
            @select(u8, hit_bs, @as(Vec, @splat(1)), @as(Vec, @splat(0))) |
            @select(u8, hit_ctrl, @as(Vec, @splat(1)), @as(Vec, @splat(0)));
        if (@reduce(.Or, any_hit) != 0) {
            const mask: u16 = @bitCast(any_hit != @as(Vec, @splat(0)));
            return i + @ctz(mask);
        }
        i += 16;
    }
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (ch == '"' or ch == '\\' or ch < 0x20) return i;
    }
    return s.len;
}

fn appendJsonString(alloc: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(alloc, '"');
    var start: usize = 0;
    while (start < s.len) {
        const i = findNextJsonSpecial(s, start);
        if (i > start) try out.appendSlice(alloc, s[start..i]);
        if (i >= s.len) break;
        const ch = s[i];
        const esc: ?[]const u8 = switch (ch) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\x08' => "\\b",
            '\x0c' => "\\f",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => null,
        };
        if (esc) |e| {
            try out.appendSlice(alloc, e);
        } else {
            @branchHint(.cold);
            var ubuf: [6]u8 = undefined;
            const hex = "0123456789abcdef";
            ubuf[0] = '\\';
            ubuf[1] = 'u';
            ubuf[2] = '0';
            ubuf[3] = '0';
            ubuf[4] = hex[ch >> 4];
            ubuf[5] = hex[ch & 0x0f];
            try out.appendSlice(alloc, &ubuf);
        }
        start = i + 1;
    }
    try out.append(alloc, '"');
}

fn appendJsonNumber(alloc: std.mem.Allocator, out: *std.ArrayList(u8), val: f64) !void {
    if (!std.math.isFinite(val)) {
        try out.appendSlice(alloc, "null");
        return;
    }
    var buf: [64]u8 = undefined;
    // Match cJSON formatting cleanly: integer-valued doubles within safe range print without .0
    if (val == @trunc(val) and @abs(val) < 9007199254740992.0) {
        const iv: i64 = @intFromFloat(val);
        const s = std.fmt.bufPrint(&buf, "{d}", .{iv}) catch "0";
        try out.appendSlice(alloc, s);
        return;
    }
    const s = std.fmt.bufPrint(&buf, "{d}", .{val}) catch "0";
    try out.appendSlice(alloc, s);
}

fn encodeValue(
    alloc: std.mem.Allocator,
    L: *lua.State,
    raw_idx: c_int,
    depth: usize,
    out: *std.ArrayList(u8),
) !void {
    if (depth == 0) return error.TooDeep;
    const idx = c.lua_absindex(L, raw_idx);
    const t = c.lua_type(L, idx);

    switch (t) {
        lua.TSTRING => {
            const s = lua.toLString(L, idx) orelse "";
            try appendJsonString(alloc, out, s);
        },
        lua.TBOOLEAN => {
            try out.appendSlice(alloc, if (c.lua_toboolean(L, idx) != 0) "true" else "false");
        },
        lua.TNUMBER => {
            if (c.lua_isinteger(L, idx) != 0) {
                const iv = lua.toInteger(L, idx);
                var buf: [32]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "{d}", .{iv}) catch "0";
                try out.appendSlice(alloc, s);
            } else {
                try appendJsonNumber(alloc, out, lua.toNumber(L, idx));
            }
        },
        lua.TNIL => {
            try out.appendSlice(alloc, "null");
        },
        lua.TTABLE => {
            if (c.lua_checkstack(L, 8) == 0) return error.StackOverflow;
            if (tableIsArray(L, idx)) {
                try out.append(alloc, '[');
                const n: lua.Integer = @intCast(c.lua_rawlen(L, idx));
                var i: lua.Integer = 1;
                while (i <= n) : (i += 1) {
                    if (i > 1) try out.append(alloc, ',');
                    _ = c.lua_rawgeti(L, idx, i);
                    encodeValue(alloc, L, -1, depth - 1, out) catch |err| {
                        lua.pop(L, 1);
                        return err;
                    };
                    lua.pop(L, 1);
                }
                try out.append(alloc, ']');
            } else {
                try out.append(alloc, '{');
                var first = true;
                var emitted = std.StringHashMap(void).init(alloc);
                defer emitted.deinit();

                // Check __jsonorder metatable field first
                if (c.lua_getmetatable(L, idx) != 0) {
                    _ = c.lua_getfield(L, -1, "__jsonorder");
                    if (lua.isTable(L, -1)) {
                        const order_idx = c.lua_gettop(L);
                        const n: lua.Integer = @intCast(c.lua_rawlen(L, order_idx));
                        var i: lua.Integer = 1;
                        while (i <= n) : (i += 1) {
                            _ = c.lua_rawgeti(L, order_idx, i);
                            if (c.lua_type(L, -1) == lua.TSTRING) {
                                if (lua.toLString(L, -1)) |key| {
                                    if (!emitted.contains(key)) {
                                        const key_z = lua.toString(L, -1).?;
                                        _ = c.lua_getfield(L, idx, key_z);
                                        if (!lua.isNil(L, -1)) {
                                            if (!first) try out.append(alloc, ',');
                                            first = false;
                                            try appendJsonString(alloc, out, key);
                                            try out.append(alloc, ':');
                                            encodeValue(alloc, L, -1, depth - 1, out) catch |err| {
                                                lua.pop(L, 4);
                                                return err;
                                            };
                                            try emitted.put(key, {});
                                        }
                                        lua.pop(L, 1);
                                    }
                                }
                            }
                            lua.pop(L, 1);
                        }
                    }
                    lua.pop(L, 2);
                }

                // Remaining string keys
                c.lua_pushnil(L);
                while (c.lua_next(L, idx) != 0) {
                    if (c.lua_type(L, -2) == lua.TSTRING) {
                        if (lua.toLString(L, -2)) |key| {
                            if (!std.mem.eql(u8, key, "__kind") and
                                !std.mem.eql(u8, key, "__jsontype") and
                                !emitted.contains(key))
                            {
                                if (!first) try out.append(alloc, ',');
                                first = false;
                                try appendJsonString(alloc, out, key);
                                try out.append(alloc, ':');
                                encodeValue(alloc, L, -1, depth - 1, out) catch |err| {
                                    lua.pop(L, 2);
                                    return err;
                                };
                            }
                        }
                    }
                    lua.pop(L, 1);
                }
                try out.append(alloc, '}');
            }
        },
        else => {
            // Lightuserdata (including psi.json_null), functions, etc. encode as null (matches cJSON fallback).
            try out.appendSlice(alloc, "null");
        },
    }
}

pub fn encodeLuaToJson(alloc: std.mem.Allocator, L: *lua.State, idx: c_int) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, 128);
    try encodeValue(alloc, L, idx, JSON_DEPTH_MAX, &out);
    return out.toOwnedSlice(alloc);
}

// ------------------------------------------------------------------
// Direct-to-Lua RFC 8259 JSON parser (zero intermediate AST!)
// ------------------------------------------------------------------

const Parser = struct {
    src: []const u8,
    pos: usize = 0,
    alloc: std.mem.Allocator,
    scratch: std.ArrayList(u8) = .empty,

    fn deinit(self: *Parser) void {
        self.scratch.deinit(self.alloc);
    }

    inline fn skipWs(self: *Parser) void {
        while (self.pos < self.src.len) {
            switch (self.src[self.pos]) {
                ' ', '\t', '\n', '\r' => self.pos += 1,
                else => break,
            }
        }
    }

    fn parseHex4(self: *Parser) !u16 {
        if (self.pos + 4 > self.src.len) return error.InvalidJson;
        var val: u16 = 0;
        for (self.src[self.pos .. self.pos + 4]) |ch| {
            const d: u16 = switch (ch) {
                '0'...'9' => ch - '0',
                'a'...'f' => ch - 'a' + 10,
                'A'...'F' => ch - 'A' + 10,
                else => return error.InvalidJson,
            };
            val = (val << 4) | d;
        }
        self.pos += 4;
        return val;
    }

    fn parseStringSlice(self: *Parser) ![]const u8 {
        if (self.pos >= self.src.len or self.src[self.pos] != '"') {
            @branchHint(.cold);
            return error.InvalidJson;
        }
        self.pos += 1;
        const start = self.pos;

        // Fast SIMD path: scan 16 bytes at a time for '"', '\\', or control byte < 0x20
        const i = findNextJsonSpecial(self.src, start);
        if (i >= self.src.len) {
            @branchHint(.cold);
            return error.InvalidJson;
        }
        const hit = self.src[i];
        if (hit == '"') {
            self.pos = i + 1;
            return self.src[start..i];
        }
        if (hit < 0x20) {
            @branchHint(.cold);
            return error.InvalidJson;
        }

        // Slow path: unescape into scratch buffer
        self.scratch.clearRetainingCapacity();
        try self.scratch.appendSlice(self.alloc, self.src[start..i]);
        self.pos = i;

        while (self.pos < self.src.len) {
            const next_spec = findNextJsonSpecial(self.src, self.pos);
            if (next_spec > self.pos) {
                try self.scratch.appendSlice(self.alloc, self.src[self.pos..next_spec]);
                self.pos = next_spec;
            }
            if (self.pos >= self.src.len) {
                @branchHint(.cold);
                return error.InvalidJson;
            }
            const ch = self.src[self.pos];
            self.pos += 1;
            if (ch == '"') {
                return self.scratch.items;
            }
            if (ch == '\\') {
                if (self.pos >= self.src.len) {
                    @branchHint(.cold);
                    return error.InvalidJson;
                }
                const esc = self.src[self.pos];
                self.pos += 1;
                switch (esc) {
                    '"' => try self.scratch.append(self.alloc, '"'),
                    '\\' => try self.scratch.append(self.alloc, '\\'),
                    '/' => try self.scratch.append(self.alloc, '/'),
                    'b' => try self.scratch.append(self.alloc, '\x08'),
                    'f' => try self.scratch.append(self.alloc, '\x0c'),
                    'n' => try self.scratch.append(self.alloc, '\n'),
                    'r' => try self.scratch.append(self.alloc, '\r'),
                    't' => try self.scratch.append(self.alloc, '\t'),
                    'u' => {
                        const cu1 = try self.parseHex4();
                        var cp: u21 = cu1;
                        if (cu1 >= 0xD800 and cu1 <= 0xDBFF) {
                            if (self.pos + 2 > self.src.len or self.src[self.pos] != '\\' or self.src[self.pos + 1] != 'u') {
                                return error.InvalidJson;
                            }
                            self.pos += 2;
                            const cu2 = try self.parseHex4();
                            if (cu2 < 0xDC00 or cu2 > 0xDFFF) return error.InvalidJson;
                            cp = 0x10000 + ((@as(u21, cu1 - 0xD800) << 10) | @as(u21, cu2 - 0xDC00));
                        } else if (cu1 >= 0xDC00 and cu1 <= 0xDFFF) {
                            return error.InvalidJson;
                        }
                        var utf8_buf: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(cp, &utf8_buf) catch return error.InvalidJson;
                        try self.scratch.appendSlice(self.alloc, utf8_buf[0..n]);
                    },
                    else => return error.InvalidJson,
                }
            } else {
                @branchHint(.cold);
                return error.InvalidJson;
            }
        }
        return error.InvalidJson;
    }

    fn parseNumber(self: *Parser, L: *lua.State) !void {
        const start = self.pos;
        var is_float = false;
        if (self.pos < self.src.len and self.src[self.pos] == '-') self.pos += 1;
        if (self.pos >= self.src.len) return error.InvalidJson;

        if (self.src[self.pos] == '0') {
            self.pos += 1;
        } else if (self.src[self.pos] >= '1' and self.src[self.pos] <= '9') {
            while (self.pos < self.src.len and self.src[self.pos] >= '0' and self.src[self.pos] <= '9') : (self.pos += 1) {}
        } else {
            return error.InvalidJson;
        }

        if (self.pos < self.src.len and self.src[self.pos] == '.') {
            is_float = true;
            self.pos += 1;
            const frac_start = self.pos;
            while (self.pos < self.src.len and self.src[self.pos] >= '0' and self.src[self.pos] <= '9') : (self.pos += 1) {}
            if (self.pos == frac_start) return error.InvalidJson;
        }
        if (self.pos < self.src.len and (self.src[self.pos] == 'e' or self.src[self.pos] == 'E')) {
            is_float = true;
            self.pos += 1;
            if (self.pos < self.src.len and (self.src[self.pos] == '+' or self.src[self.pos] == '-')) self.pos += 1;
            const exp_start = self.pos;
            while (self.pos < self.src.len and self.src[self.pos] >= '0' and self.src[self.pos] <= '9') : (self.pos += 1) {}
            if (self.pos == exp_start) return error.InvalidJson;
        }

        const slice = self.src[start..self.pos];
        if (!is_float) {
            if (std.fmt.parseInt(lua.Integer, slice, 10)) |iv| {
                c.lua_pushinteger(L, iv);
                return;
            } else |_| {}
        }
        const d = std.fmt.parseFloat(f64, slice) catch return error.InvalidJson;
        if (d == d and d >= @as(f64, @floatFromInt(lua.MININTEGER)) and d <= @as(f64, @floatFromInt(lua.MAXINTEGER))) {
            const iv: lua.Integer = @intFromFloat(d);
            if (d == @as(f64, @floatFromInt(iv))) {
                c.lua_pushinteger(L, iv);
                return;
            }
        }
        c.lua_pushnumber(L, d);
    }

    fn parseValue(self: *Parser, L: *lua.State, preserve: bool, depth: usize) !void {
        if (depth == 0) return error.TooDeep;
        if (c.lua_checkstack(L, 8) == 0) return error.StackOverflow;

        self.skipWs();
        if (self.pos >= self.src.len) return error.InvalidJson;

        switch (self.src[self.pos]) {
            '{' => {
                self.pos += 1;
                lua.newtable(L);
                const obj_idx = c.lua_gettop(L);
                var order_idx: c_int = 0;
                var order_n: lua.Integer = 1;
                if (preserve) {
                    lua.newtable(L);
                    order_idx = c.lua_gettop(L);
                }

                self.skipWs();
                if (self.pos < self.src.len and self.src[self.pos] == '}') {
                    self.pos += 1;
                } else {
                    while (true) {
                        self.skipWs();
                        const key = try self.parseStringSlice();
                        // Push key onto Lua stack immediately (scratch may be reused by value)
                        lua.pushSlice(L, key);
                        self.skipWs();
                        if (self.pos >= self.src.len or self.src[self.pos] != ':') return error.InvalidJson;
                        self.pos += 1;
                        try self.parseValue(L, preserve, depth - 1);
                        if (preserve) {
                            // stack: ..., key, value
                            c.lua_pushvalue(L, -2); // key copy
                            c.lua_rawseti(L, order_idx, order_n);
                            order_n += 1;
                        }
                        c.lua_rawset(L, obj_idx);

                        self.skipWs();
                        if (self.pos >= self.src.len) return error.InvalidJson;
                        if (self.src[self.pos] == ',') {
                            self.pos += 1;
                            continue;
                        }
                        if (self.src[self.pos] == '}') {
                            self.pos += 1;
                            break;
                        }
                        return error.InvalidJson;
                    }
                }

                if (preserve) {
                    lua.newtable(L);
                    _ = c.lua_pushlstring(L, "object", 6);
                    c.lua_setfield(L, -2, "__jsontype");
                    c.lua_pushvalue(L, order_idx);
                    c.lua_setfield(L, -2, "__jsonorder");
                    _ = c.lua_setmetatable(L, obj_idx);
                    lua.pop(L, 1); // pop order table
                }
            },
            '[' => {
                self.pos += 1;
                lua.newtable(L);
                markArray(L);
                var arr_n: lua.Integer = 1;

                self.skipWs();
                if (self.pos < self.src.len and self.src[self.pos] == ']') {
                    self.pos += 1;
                } else {
                    while (true) {
                        try self.parseValue(L, preserve, depth - 1);
                        c.lua_rawseti(L, -2, arr_n);
                        arr_n += 1;

                        self.skipWs();
                        if (self.pos >= self.src.len) return error.InvalidJson;
                        if (self.src[self.pos] == ',') {
                            self.pos += 1;
                            continue;
                        }
                        if (self.src[self.pos] == ']') {
                            self.pos += 1;
                            break;
                        }
                        return error.InvalidJson;
                    }
                }
            },
            '"' => {
                const s = try self.parseStringSlice();
                lua.pushSlice(L, s);
            },
            't' => {
                if (self.pos + 4 <= self.src.len and std.mem.eql(u8, self.src[self.pos .. self.pos + 4], "true")) {
                    self.pos += 4;
                    c.lua_pushboolean(L, 1);
                } else return error.InvalidJson;
            },
            'f' => {
                if (self.pos + 5 <= self.src.len and std.mem.eql(u8, self.src[self.pos .. self.pos + 5], "false")) {
                    self.pos += 5;
                    c.lua_pushboolean(L, 0);
                } else return error.InvalidJson;
            },
            'n' => {
                if (self.pos + 4 <= self.src.len and std.mem.eql(u8, self.src[self.pos .. self.pos + 4], "null")) {
                    self.pos += 4;
                    if (preserve) {
                        c.lua_pushlightuserdata(L, @ptrCast(&json_null_sentinel));
                    } else {
                        c.lua_pushnil(L);
                    }
                } else return error.InvalidJson;
            },
            '-', '0'...'9' => {
                try self.parseNumber(L);
            },
            else => return error.InvalidJson,
        }
    }

    fn skipValue(self: *Parser, depth: usize) !void {
        if (depth == 0) return error.TooDeep;
        self.skipWs();
        if (self.pos >= self.src.len) return error.InvalidJson;
        switch (self.src[self.pos]) {
            '{' => {
                self.pos += 1;
                self.skipWs();
                if (self.pos < self.src.len and self.src[self.pos] == '}') {
                    self.pos += 1;
                    return;
                }
                while (true) {
                    self.skipWs();
                    _ = try self.parseStringSlice();
                    self.skipWs();
                    if (self.pos >= self.src.len or self.src[self.pos] != ':') return error.InvalidJson;
                    self.pos += 1;
                    try self.skipValue(depth - 1);
                    self.skipWs();
                    if (self.pos >= self.src.len) return error.InvalidJson;
                    if (self.src[self.pos] == ',') {
                        self.pos += 1;
                        continue;
                    }
                    if (self.src[self.pos] == '}') {
                        self.pos += 1;
                        return;
                    }
                    return error.InvalidJson;
                }
            },
            '[' => {
                self.pos += 1;
                self.skipWs();
                if (self.pos < self.src.len and self.src[self.pos] == ']') {
                    self.pos += 1;
                    return;
                }
                while (true) {
                    try self.skipValue(depth - 1);
                    self.skipWs();
                    if (self.pos >= self.src.len) return error.InvalidJson;
                    if (self.src[self.pos] == ',') {
                        self.pos += 1;
                        continue;
                    }
                    if (self.src[self.pos] == ']') {
                        self.pos += 1;
                        return;
                    }
                    return error.InvalidJson;
                }
            },
            '"' => {
                _ = try self.parseStringSlice();
            },
            't' => {
                if (self.pos + 4 <= self.src.len and std.mem.eql(u8, self.src[self.pos .. self.pos + 4], "true")) {
                    self.pos += 4;
                } else return error.InvalidJson;
            },
            'f' => {
                if (self.pos + 5 <= self.src.len and std.mem.eql(u8, self.src[self.pos .. self.pos + 5], "false")) {
                    self.pos += 5;
                } else return error.InvalidJson;
            },
            'n' => {
                if (self.pos + 4 <= self.src.len and std.mem.eql(u8, self.src[self.pos .. self.pos + 4], "null")) {
                    self.pos += 4;
                } else return error.InvalidJson;
            },
            '-', '0'...'9' => {
                if (self.src[self.pos] == '-') self.pos += 1;
                if (self.pos >= self.src.len) return error.InvalidJson;
                if (self.src[self.pos] == '0') {
                    self.pos += 1;
                } else if (self.src[self.pos] >= '1' and self.src[self.pos] <= '9') {
                    while (self.pos < self.src.len and self.src[self.pos] >= '0' and self.src[self.pos] <= '9') : (self.pos += 1) {}
                } else return error.InvalidJson;
                if (self.pos < self.src.len and self.src[self.pos] == '.') {
                    self.pos += 1;
                    const s = self.pos;
                    while (self.pos < self.src.len and self.src[self.pos] >= '0' and self.src[self.pos] <= '9') : (self.pos += 1) {}
                    if (self.pos == s) return error.InvalidJson;
                }
                if (self.pos < self.src.len and (self.src[self.pos] == 'e' or self.src[self.pos] == 'E')) {
                    self.pos += 1;
                    if (self.pos < self.src.len and (self.src[self.pos] == '+' or self.src[self.pos] == '-')) self.pos += 1;
                    const s = self.pos;
                    while (self.pos < self.src.len and self.src[self.pos] >= '0' and self.src[self.pos] <= '9') : (self.pos += 1) {}
                    if (self.pos == s) return error.InvalidJson;
                }
            },
            else => return error.InvalidJson,
        }
    }
};

pub fn decodeJsonToLua(alloc: std.mem.Allocator, L: *lua.State, text: []const u8, preserve: bool) !void {
    const top = c.lua_gettop(L);
    var p: Parser = .{ .src = text, .alloc = alloc };
    defer p.deinit();

    p.parseValue(L, preserve, JSON_DEPTH_MAX) catch |err| {
        c.lua_settop(L, top);
        return err;
    };
    // Note: cJSON_Parse permits trailing whitespace/bytes (stops at end of value), matching existing C behavior.
}

pub const SessionIndex = struct {
    valid: bool,
    type_str: ?[]u8 = null,
    timestamp_str: ?[]u8 = null,

    pub fn deinit(self: *SessionIndex, alloc: std.mem.Allocator) void {
        if (self.type_str) |s| alloc.free(s);
        if (self.timestamp_str) |s| alloc.free(s);
    }
};

/// Fast scanner for session index lines without materializing any Lua table.
pub fn parseSessionIndex(alloc: std.mem.Allocator, text: []const u8) SessionIndex {
    var p: Parser = .{ .src = text, .alloc = alloc };
    defer p.deinit();

    p.skipWs();
    if (p.pos >= p.src.len or p.src[p.pos] != '{') return .{ .valid = false };
    p.pos += 1;

    var res: SessionIndex = .{ .valid = true };
    p.skipWs();
    if (p.pos < p.src.len and p.src[p.pos] == '}') {
        return res;
    }

    while (true) {
        p.skipWs();
        const key_slice = p.parseStringSlice() catch {
            res.deinit(alloc);
            return .{ .valid = false };
        };
        const want_type = std.mem.eql(u8, key_slice, "type");
        const want_ts = std.mem.eql(u8, key_slice, "timestamp");

        p.skipWs();
        if (p.pos >= p.src.len or p.src[p.pos] != ':') {
            res.deinit(alloc);
            return .{ .valid = false };
        }
        p.pos += 1;
        p.skipWs();

        if ((want_type or want_ts) and p.pos < p.src.len and p.src[p.pos] == '"') {
            const val_slice = p.parseStringSlice() catch {
                res.deinit(alloc);
                return .{ .valid = false };
            };
            const dup = alloc.dupe(u8, val_slice) catch null;
            if (want_type) {
                if (res.type_str) |old| alloc.free(old);
                res.type_str = dup;
            } else {
                if (res.timestamp_str) |old| alloc.free(old);
                res.timestamp_str = dup;
            }
        } else {
            if (want_type) {
                if (res.type_str) |old| alloc.free(old);
                res.type_str = null;
            } else if (want_ts) {
                if (res.timestamp_str) |old| alloc.free(old);
                res.timestamp_str = null;
            }
            p.skipValue(JSON_DEPTH_MAX) catch {
                res.deinit(alloc);
                return .{ .valid = false };
            };
        }

        p.skipWs();
        if (p.pos >= p.src.len) {
            res.deinit(alloc);
            return .{ .valid = false };
        }
        if (p.src[p.pos] == ',') {
            p.pos += 1;
            continue;
        }
        if (p.src[p.pos] == '}') {
            return res;
        }
        res.deinit(alloc);
        return .{ .valid = false };
    }
}

test "parseSessionIndex extracts type and timestamp" {
    var idx = parseSessionIndex(std.testing.allocator, "{\"type\":\"message\",\"nested\":{\"a\":[1,2]},\"timestamp\":\"2026-12-02T00:00:00Z\"}");
    defer idx.deinit(std.testing.allocator);
    try std.testing.expect(idx.valid);
    try std.testing.expectEqualStrings("message", idx.type_str.?);
    try std.testing.expectEqualStrings("2026-12-02T00:00:00Z", idx.timestamp_str.?);

    var bad = parseSessionIndex(std.testing.allocator, "[1,2,3]");
    defer bad.deinit(std.testing.allocator);
    try std.testing.expect(!bad.valid);
}
