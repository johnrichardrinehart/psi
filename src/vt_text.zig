const std = @import("std");
const lua = @import("lua_c.zig");
const c = lua.c;

const ESC: u8 = 0x1b;
const BEL: u8 = 0x07;
const TAB: u8 = 0x09;
const SPACE: u8 = 0x20;
const UNICODE_MAX: u32 = 0x10ffff;

const UNDERLINE_OFF = "\x1b[24m";
const OSC8_CLOSE_BEL = "\x1b]8;;\x07";
const OSC8_CLOSE_ST = "\x1b]8;;\x1b\\";

/// Codepoint terminal display cell width powered by libghostty-vt's Unicode tables.
pub fn cellWidth(cp: i64) i32 {
    if (cp < 0 or cp > UNICODE_MAX) return 1;
    return @intCast(c.ghostty_unicode_codepoint_width(@intCast(cp)));
}

/// Paste safety validation powered by libghostty-vt.
pub fn isSafePaste(data: []const u8) bool {
    if (data.len == 0) return true;
    return c.ghostty_paste_is_safe(data.ptr, data.len);
}

/// Paste encoding powered by libghostty-vt.
pub fn encodePaste(alloc: std.mem.Allocator, data: []const u8, bracketed: bool) ![]u8 {
    const mutable = try alloc.dupe(u8, data);
    defer alloc.free(mutable);
    const out_cap = data.len + 16;
    const out = try alloc.alloc(u8, out_cap);
    errdefer alloc.free(out);
    var written: usize = 0;
    const rc = c.ghostty_paste_encode(
        mutable.ptr,
        mutable.len,
        bracketed,
        out.ptr,
        out.len,
        &written,
    );
    if (rc != c.GHOSTTY_SUCCESS) return error.PasteEncodeFailed;
    return alloc.realloc(out, written) catch out[0..written];
}

fn isControl(cp: u32) bool {
    return cp < 0x20 or (cp >= 0x7f and cp <= 0x9f);
}

fn codepointWidth(cp: u32) i32 {
    if (cp == 0x09) return 3; // Tab width in psi TUI text layout
    if (cp > UNICODE_MAX) return 1;
    if (isControl(cp)) return 0;
    const w: i32 = @intCast(c.ghostty_unicode_codepoint_width(cp));
    if (w <= 0) return 0;
    if (w >= 2) return 2;
    return 1;
}

fn isRegionalIndicator(cp: u32) bool {
    return cp >= 0x1f1e6 and cp <= 0x1f1ff;
}

fn isEmojiModifier(cp: u32) bool {
    return cp >= 0x1f3fb and cp <= 0x1f3ff;
}

fn isIndicLinker(cp: u32) bool {
    return switch (cp) {
        0x094d,
        0x09cd,
        0x0acd,
        0x0b4d,
        0x0c4d,
        0x0d4d,
        0x1039,
        0x17d2,
        0x1a60,
        0x1b44,
        0x1bab,
        0xa9c0,
        0xaaf6,
        0x10a3f,
        0x11133,
        0x113d0,
        0x1193e,
        0x11a47,
        0x11a99,
        0x11f42,
        => true,
        else => false,
    };
}

fn isIndicConsonant(cp: u32) bool {
    if (cp < 0x0915 or cp > 0x11f33) return false;
    return (cp >= 0x0915 and cp <= 0x0939) or
        (cp >= 0x0958 and cp <= 0x095f) or
        (cp >= 0x0978 and cp <= 0x097f) or
        (cp >= 0x0995 and cp <= 0x09a8) or
        (cp >= 0x09aa and cp <= 0x09b0) or
        cp == 0x09b2 or
        (cp >= 0x09b6 and cp <= 0x09b9) or
        (cp >= 0x09dc and cp <= 0x09dd) or
        cp == 0x09df or
        (cp >= 0x09f0 and cp <= 0x09f1) or
        (cp >= 0x0a95 and cp <= 0x0aa8) or
        (cp >= 0x0aaa and cp <= 0x0ab0) or
        (cp >= 0x0ab2 and cp <= 0x0ab3) or
        (cp >= 0x0ab5 and cp <= 0x0ab9) or
        cp == 0x0af9 or
        (cp >= 0x0b15 and cp <= 0x0b28) or
        (cp >= 0x0b2a and cp <= 0x0b30) or
        (cp >= 0x0b32 and cp <= 0x0b33) or
        (cp >= 0x0b35 and cp <= 0x0b39) or
        (cp >= 0x0b5c and cp <= 0x0b5d) or
        cp == 0x0b5f or
        cp == 0x0b71 or
        (cp >= 0x0c15 and cp <= 0x0c28) or
        (cp >= 0x0c2a and cp <= 0x0c39) or
        (cp >= 0x0c58 and cp <= 0x0c5a) or
        (cp >= 0x0d15 and cp <= 0x0d3a) or
        (cp >= 0x1000 and cp <= 0x102a) or
        cp == 0x103f or
        (cp >= 0x1050 and cp <= 0x1055) or
        (cp >= 0x105a and cp <= 0x105d) or
        cp == 0x1061 or
        (cp >= 0x1065 and cp <= 0x1066) or
        (cp >= 0x106e and cp <= 0x1070) or
        (cp >= 0x1075 and cp <= 0x1081) or
        cp == 0x108e or
        (cp >= 0x1780 and cp <= 0x17b3) or
        (cp >= 0x1a20 and cp <= 0x1a54) or
        (cp >= 0x1b0b and cp <= 0x1b0c) or
        (cp >= 0x1b13 and cp <= 0x1b33) or
        (cp >= 0x1b45 and cp <= 0x1b4c) or
        (cp >= 0x1b83 and cp <= 0x1ba0) or
        (cp >= 0x1bae and cp <= 0x1baf) or
        (cp >= 0x1bbb and cp <= 0x1bbd) or
        (cp >= 0xa989 and cp <= 0xa98b) or
        (cp >= 0xa98f and cp <= 0xa9b2) or
        (cp >= 0xa9e0 and cp <= 0xa9e4) or
        (cp >= 0xa9e7 and cp <= 0xa9ef) or
        (cp >= 0xa9fa and cp <= 0xa9fe) or
        (cp >= 0xaa60 and cp <= 0xaa6f) or
        (cp >= 0xaa71 and cp <= 0xaa73) or
        cp == 0xaa7a or
        (cp >= 0xaa7e and cp <= 0xaa7f) or
        (cp >= 0xaae0 and cp <= 0xaaea) or
        (cp >= 0xabc0 and cp <= 0xabda) or
        cp == 0x10a00 or
        (cp >= 0x10a10 and cp <= 0x10a13) or
        (cp >= 0x10a15 and cp <= 0x10a17) or
        (cp >= 0x10a19 and cp <= 0x10a35) or
        (cp >= 0x11103 and cp <= 0x11126) or
        cp == 0x11144 or
        cp == 0x11147 or
        (cp >= 0x11380 and cp <= 0x11389) or
        cp == 0x1138b or
        cp == 0x1138e or
        (cp >= 0x11390 and cp <= 0x113b5) or
        (cp >= 0x11900 and cp <= 0x11906) or
        cp == 0x11909 or
        (cp >= 0x1190c and cp <= 0x11913) or
        (cp >= 0x11915 and cp <= 0x11916) or
        (cp >= 0x11918 and cp <= 0x1192f) or
        cp == 0x11a00 or
        (cp >= 0x11a0b and cp <= 0x11a32) or
        cp == 0x11a50 or
        (cp >= 0x11a5c and cp <= 0x11a83) or
        (cp >= 0x11f04 and cp <= 0x11f10) or
        (cp >= 0x11f12 and cp <= 0x11f33);
}

fn isZeroWidthClusterModifier(cp: u32) bool {
    if (cp == 0x200d or cp > UNICODE_MAX or isControl(cp)) return false;
    return isEmojiModifier(cp) or c.ghostty_unicode_codepoint_width(cp) == 0;
}

pub fn readEscape(text: []const u8, i: usize) ?usize {
    if (i >= text.len or text[i] != ESC) return null;
    if (i + 1 >= text.len) return i + 1;
    const next_b = text[i + 1];
    if (next_b == '[') {
        var j = i + 2;
        while (j < text.len) : (j += 1) {
            const b = text[j];
            if (b >= 0x40 and b <= 0x7e) return j + 1;
        }
        return text.len;
    }
    if (next_b == ']' or next_b == '_') {
        var j = i + 2;
        while (j < text.len) : (j += 1) {
            const b = text[j];
            if (b == BEL) return j + 1;
            if (b == ESC and j + 1 < text.len and text[j + 1] == '\\') return j + 2;
        }
        return text.len;
    }
    return i + 2;
}

fn hardNewlineEnd(text: []const u8, i: usize) ?usize {
    if (i >= text.len) return null;
    if (text[i] == '\r') {
        if (i + 1 < text.len and text[i + 1] == '\n') return i + 2;
        return i + 1;
    }
    if (text[i] == '\n') return i + 1;
    return null;
}

fn decodeUtf8(text: []const u8, i: usize) struct { cp: u32, next: usize } {
    if (i >= text.len) return .{ .cp = 0, .next = i };
    const b1 = text[i];
    if (b1 < 0x80) return .{ .cp = b1, .next = i + 1 };
    const b2: u8 = if (i + 1 < text.len) text[i + 1] else 0;
    const b3: u8 = if (i + 2 < text.len) text[i + 2] else 0;
    const b4: u8 = if (i + 3 < text.len) text[i + 3] else 0;

    if (b1 >= 0xc2 and b1 <= 0xdf and (b2 & 0xc0) == 0x80) {
        return .{
            .cp = (@as(u32, b1 - 0xc0) << 6) | @as(u32, b2 - 0x80),
            .next = i + 2,
        };
    }
    if (b1 >= 0xe0 and b1 <= 0xef and (b2 & 0xc0) == 0x80 and (b3 & 0xc0) == 0x80) {
        return .{
            .cp = (@as(u32, b1 - 0xe0) << 12) | (@as(u32, b2 - 0x80) << 6) | @as(u32, b3 - 0x80),
            .next = i + 3,
        };
    }
    if (b1 >= 0xf0 and b1 <= 0xf4 and (b2 & 0xc0) == 0x80 and (b3 & 0xc0) == 0x80 and (b4 & 0xc0) == 0x80) {
        return .{
            .cp = (@as(u32, b1 - 0xf0) << 18) | (@as(u32, b2 - 0x80) << 12) | (@as(u32, b3 - 0x80) << 6) | @as(u32, b4 - 0x80),
            .next = i + 4,
        };
    }
    return .{ .cp = b1, .next = i + 1 };
}

pub fn nextCluster(text: []const u8, start: usize) struct { next: usize, width: i32 } {
    const first = decodeUtf8(text, start);
    var after = first.next;
    const cp = first.cp;
    var width = codepointWidth(cp);
    const cluster_is_indic = isIndicConsonant(cp);
    var indic_chain_valid = cluster_is_indic;
    var indic_linker_pending = false;

    if (isRegionalIndicator(cp)) {
        width = 2;
        const second = decodeUtf8(text, after);
        if (isRegionalIndicator(second.cp)) {
            after = second.next;
        }
    }

    var i = after;
    var saw_zwj = false;
    while (i < text.len) {
        const nxt = decodeUtf8(text, i);
        const next_cp = nxt.cp;
        if (indic_chain_valid and isIndicLinker(next_cp)) {
            indic_linker_pending = true;
            i = nxt.next;
        } else if (next_cp == 0x200c) {
            indic_chain_valid = false;
            indic_linker_pending = false;
            saw_zwj = false;
            i = nxt.next;
        } else if (isZeroWidthClusterModifier(next_cp)) {
            i = nxt.next;
        } else if (next_cp == 0x200d) {
            if (!cluster_is_indic) saw_zwj = true;
            i = nxt.next;
        } else if (indic_chain_valid and indic_linker_pending and isIndicConsonant(next_cp)) {
            width += codepointWidth(next_cp);
            indic_linker_pending = false;
            i = nxt.next;
        } else if (saw_zwj) {
            const next_w = codepointWidth(next_cp);
            if (next_w > width) width = next_w;
            if (width < 2) width = 2;
            saw_zwj = false;
            i = nxt.next;
        } else {
            break;
        }
    }

    return .{ .next = i, .width = width };
}

/// SIMD 16-byte search for ESC (0x1b). Compiles to NEON on aarch64 and SSE2 on x86_64.
inline fn findEscSimd(text: []const u8, start: usize) usize {
    const Vec = @Vector(16, u8);
    const v_esc: Vec = @splat(ESC);
    var i = start;
    while (i + 16 <= text.len) {
        const chunk: Vec = text[i..][0..16].*;
        const eq = chunk == v_esc;
        if (@reduce(.Or, eq)) {
            const mask: u16 = @bitCast(eq);
            return i + @ctz(mask);
        }
        i += 16;
    }
    while (i < text.len) : (i += 1) {
        if (text[i] == ESC) return i;
    }
    return text.len;
}

/// Returns true iff all 16 bytes in `chunk` are printable ASCII (0x20..0x7e).
inline fn isAllPrintableAscii16(chunk: @Vector(16, u8)) bool {
    const Vec = @Vector(16, u8);
    const lo = chunk >= @as(Vec, @splat(0x20));
    const hi = chunk < @as(Vec, @splat(0x7f));
    return @reduce(.And, lo) and @reduce(.And, hi);
}

pub fn stripAnsi(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    const first_esc = findEscSimd(text, 0);
    if (first_esc >= text.len) {
        return alloc.dupe(u8, text);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, text.len);
    try out.appendSlice(alloc, text[0..first_esc]);
    var i: usize = first_esc;
    while (i < text.len) {
        if (text[i] == ESC) {
            if (readEscape(text, i)) |next_i| {
                i = next_i;
                continue;
            }
            try out.append(alloc, ESC);
            i += 1;
            continue;
        }
        const next_esc = findEscSimd(text, i);
        try out.appendSlice(alloc, text[i..next_esc]);
        i = next_esc;
    }
    return out.toOwnedSlice(alloc);
}

pub fn visibleWidth(text: []const u8) i32 {
    var i: usize = 0;
    var width: i32 = 0;
    while (i < text.len) {
        if (i + 16 <= text.len) {
            const chunk: @Vector(16, u8) = text[i..][0..16].*;
            if (isAllPrintableAscii16(chunk)) {
                // Keep last byte for nextCluster if a UTF-8 combining sequence may follow.
                const step: usize = if (i + 16 >= text.len or text[i + 16] < 0x80) 16 else 15;
                width += @intCast(step);
                i += step;
                continue;
            }
        }
        const b = text[i];
        if (b >= 0x20 and b < 0x7f) {
            if (i + 1 >= text.len or text[i + 1] < 0x80) {
                width += 1;
                i += 1;
                continue;
            }
        }
        if (b == ESC) {
            if (readEscape(text, i)) |next_i| {
                i = next_i;
                continue;
            }
        }
        const cl = nextCluster(text, i);
        width += cl.width;
        i = cl.next;
    }
    return width;
}

pub fn byteIndexForWidth(text: []const u8, max_width: i32, start_pos: usize, end_pos: usize) usize {
    const end = @min(end_pos, text.len);
    var i = @min(start_pos, end);
    if (max_width <= 0) return i;
    var seen: i32 = 0;
    while (i < end) {
        if (i + 16 <= end and max_width - seen >= 16) {
            const chunk: @Vector(16, u8) = text[i..][0..16].*;
            if (isAllPrintableAscii16(chunk)) {
                const step: usize = if (i + 16 >= end or text[i + 16] < 0x80) 16 else 15;
                seen += @intCast(step);
                i += step;
                continue;
            }
        }
        const b = text[i];
        if (b >= 0x20 and b < 0x7f) {
            if (i + 1 >= end or text[i + 1] < 0x80) {
                if (seen + 1 > max_width) return i;
                seen += 1;
                i += 1;
                continue;
            }
        }
        if (b == ESC) {
            if (readEscape(text[0..end], i)) |next_i| {
                i = next_i;
                continue;
            }
        }
        const cl = nextCluster(text[0..end], i);
        if (seen + cl.width > max_width) return i;
        seen += cl.width;
        i = cl.next;
    }
    return end;
}

/// Reusable libghostty-vt SGR + OSC parsers (allocated once per wrap/process, zero alloc per sequence).
pub const VtParsers = struct {
    sgr: c.GhosttySgrParser = null,
    osc: c.GhosttyOscParser = null,

    pub fn ensureInit(self: *VtParsers) void {
        if (self.sgr == null) {
            _ = c.ghostty_sgr_new(null, &self.sgr);
        }
        if (self.osc == null) {
            _ = c.ghostty_osc_new(null, &self.osc);
        }
    }

    pub fn deinit(self: *VtParsers) void {
        if (self.sgr != null) {
            c.ghostty_sgr_free(self.sgr);
            self.sgr = null;
        }
        if (self.osc != null) {
            c.ghostty_osc_free(self.osc);
            self.osc = null;
        }
    }

    pub fn analyzeSgr(self: *VtParsers, seq: []const u8) SgrEffect {
        if (seq.len < 3 or seq[0] != ESC or seq[1] != '[' or seq[seq.len - 1] != 'm') {
            return .{};
        }
        if (seq.len == 3) {
            return .{ .resets = true, .set_underline = false };
        }
        self.ensureInit();
        const parser = self.sgr orelse return .{};

        // Parse SGR parameter list (supporting both ';' and ':' subparameter separators).
        var params: [32]u16 = undefined;
        var seps: [32]u8 = undefined;
        var count: usize = 0;
        var cur: u16 = 0;
        var saw_any = false;

        for (seq[2 .. seq.len - 1]) |ch| {
            if (ch >= '0' and ch <= '9') {
                cur = cur *| 10 +| (ch - '0');
                saw_any = true;
            } else if (ch == ';' or ch == ':') {
                if (count < params.len) {
                    params[count] = cur;
                    seps[count] = ch;
                    count += 1;
                }
                cur = 0;
                saw_any = true;
            } else {
                return .{};
            }
        }
        if (saw_any and count < params.len) {
            params[count] = cur;
            seps[count] = ';';
            count += 1;
        }

        if (c.ghostty_sgr_set_params(parser, &params, @ptrCast(&seps), count) != c.GHOSTTY_SUCCESS) {
            return .{};
        }

        var effect: SgrEffect = .{};
        var attr: c.GhosttySgrAttribute = undefined;
        while (c.ghostty_sgr_next(parser, &attr)) {
            switch (c.ghostty_sgr_attribute_tag(attr)) {
                c.GHOSTTY_SGR_ATTR_UNSET => {
                    effect.resets = true;
                    effect.set_underline = false;
                },
                c.GHOSTTY_SGR_ATTR_UNDERLINE => {
                    const val = c.ghostty_sgr_attribute_value(&attr);
                    effect.set_underline = (val.*.underline != c.GHOSTTY_SGR_UNDERLINE_NONE);
                },
                else => {},
            }
        }
        return effect;
    }

    pub fn analyzeOsc8(self: *VtParsers, seq: []const u8) Osc8Action {
        if (seq.len < 5 or seq[0] != ESC or seq[1] != ']') return .none;
        var payload_end: usize = undefined;
        var term_byte: u8 = undefined;
        var term_kind: OscTerminator = undefined;
        if (seq[seq.len - 1] == BEL) {
            payload_end = seq.len - 1;
            term_byte = BEL;
            term_kind = .bel;
        } else if (seq.len >= 6 and seq[seq.len - 2] == ESC and seq[seq.len - 1] == '\\') {
            payload_end = seq.len - 2;
            term_byte = '\\';
            term_kind = .st;
        } else {
            return .none;
        }

        self.ensureInit();
        const parser = self.osc orelse return .none;
        c.ghostty_osc_reset(parser);
        for (seq[2..payload_end]) |byte| {
            c.ghostty_osc_next(parser, byte);
        }
        const cmd = c.ghostty_osc_end(parser, term_byte);
        return switch (c.ghostty_osc_command_type(cmd)) {
            c.GHOSTTY_OSC_COMMAND_HYPERLINK_START => .{ .start = term_kind },
            c.GHOSTTY_OSC_COMMAND_HYPERLINK_END => .end,
            else => .none,
        };
    }
};

pub const SgrEffect = struct {
    resets: bool = false,
    set_underline: ?bool = null,
};

pub const OscTerminator = enum { bel, st };

pub const Osc8Action = union(enum) {
    none,
    start: OscTerminator,
    end,
};

var g_vt_parsers: VtParsers = .{};

pub fn analyzeSgr(seq: []const u8) SgrEffect {
    return g_vt_parsers.analyzeSgr(seq);
}

pub fn analyzeOsc8(seq: []const u8) Osc8Action {
    return g_vt_parsers.analyzeOsc8(seq);
}

const WrapContext = struct {
    alloc: std.mem.Allocator,
    L: *lua.State,
    table_index: c_int,
    line_count: lua.Integer = 0,
    line_width: i32 = 0,
    word_width: i32 = 0,
    pending_space: bool = false,
    pending_space_width: i32 = 0,
    soft_wrapped: bool = false,
    width: i32,
    active_underline: bool = false,
    active_hyperlink_term: ?OscTerminator = null,
    line: std.ArrayList(u8) = .empty,
    word: std.ArrayList(u8) = .empty,
    active_sgr: std.ArrayList(u8) = .empty,
    active_hyperlink: std.ArrayList(u8) = .empty,

    fn deinit(self: *WrapContext) void {
        self.line.deinit(self.alloc);
        self.word.deinit(self.alloc);
        self.active_sgr.deinit(self.alloc);
        self.active_hyperlink.deinit(self.alloc);
    }

    fn updateActiveEscape(self: *WrapContext, seq: []const u8) !void {
        if (seq.len < 2 or seq[0] != ESC) return;
        if (seq[1] == '[') {
            if (seq.len < 3 or seq[seq.len - 1] != 'm') return;
            const eff = g_vt_parsers.analyzeSgr(seq);
            if (eff.set_underline) |u| {
                self.active_underline = u;
            }
            if (eff.resets) {
                self.active_sgr.clearRetainingCapacity();
                return;
            }
            try self.active_sgr.appendSlice(self.alloc, seq);
        } else if (seq[1] == ']') {
            switch (g_vt_parsers.analyzeOsc8(seq)) {
                .none => {},
                .end => {
                    self.active_hyperlink.clearRetainingCapacity();
                    self.active_hyperlink_term = null;
                },
                .start => |term| {
                    self.active_hyperlink.clearRetainingCapacity();
                    self.active_hyperlink_term = term;
                    try self.active_hyperlink.appendSlice(self.alloc, seq);
                },
            }
        }
    }

    fn updateActiveFromText(self: *WrapContext, text: []const u8) !void {
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] == ESC) {
                if (readEscape(text, i)) |next_i| {
                    try self.updateActiveEscape(text[i..next_i]);
                    i = next_i;
                    continue;
                }
            }
            i += 1;
        }
    }

    fn pushLine(self: *WrapContext, final_line: bool) !void {
        if (!final_line and self.line.items.len > 0 and self.active_underline) {
            try self.line.appendSlice(self.alloc, UNDERLINE_OFF);
        }
        if (!final_line and self.line.items.len > 0 and self.active_hyperlink.items.len > 0) {
            const close_seq = if (self.active_hyperlink_term == .bel) OSC8_CLOSE_BEL else OSC8_CLOSE_ST;
            try self.line.appendSlice(self.alloc, close_seq);
        }
        self.line_count += 1;
        lua.pushSlice(self.L, self.line.items);
        c.lua_rawseti(self.L, self.table_index, self.line_count);
        self.line.clearRetainingCapacity();

        if (!final_line and self.active_sgr.items.len > 0) {
            try self.line.appendSlice(self.alloc, self.active_sgr.items);
        }
        if (!final_line and self.active_hyperlink.items.len > 0) {
            try self.line.appendSlice(self.alloc, self.active_hyperlink.items);
        }
    }

    fn appendPiece(self: *WrapContext, piece: []const u8, piece_width: i32) !void {
        if (piece_width == 0) {
            try self.line.appendSlice(self.alloc, piece);
            return;
        }
        if (self.line_width > 0 and self.line_width + piece_width > self.width) {
            try self.pushLine(false);
            self.line_width = 0;
            self.soft_wrapped = true;
        }
        try self.line.appendSlice(self.alloc, piece);
        self.line_width += piece_width;
        self.soft_wrapped = false;
    }

    fn flushWord(self: *WrapContext) !void {
        if (self.word.items.len == 0) return;
        if (self.pending_space) {
            const space_width = if (self.pending_space_width > 0) self.pending_space_width else 1;
            if (self.line_width == 0 and self.soft_wrapped) {
                // Suppress leading whitespace on soft-wrapped continuation line.
            } else if (self.line_width > 0 and self.line_width + space_width + self.word_width > self.width) {
                try self.pushLine(false);
                self.line_width = 0;
                self.soft_wrapped = true;
            } else {
                try self.line.appendNTimes(self.alloc, SPACE, @intCast(space_width));
                self.line_width += space_width;
            }
        }
        self.pending_space = false;
        self.pending_space_width = 0;

        if (self.word_width <= self.width) {
            try self.appendPiece(self.word.items, self.word_width);
            try self.updateActiveFromText(self.word.items);
        } else {
            var j: usize = 0;
            while (j < self.word.items.len) {
                if (self.word.items[j] == ESC) {
                    if (readEscape(self.word.items, j)) |next_j| {
                        const seq = self.word.items[j..next_j];
                        try self.line.appendSlice(self.alloc, seq);
                        try self.updateActiveEscape(seq);
                        j = next_j;
                        continue;
                    }
                }
                const cl = nextCluster(self.word.items, j);
                try self.appendPiece(self.word.items[j..cl.next], cl.width);
                j = cl.next;
            }
        }

        self.word.clearRetainingCapacity();
        self.word_width = 0;
    }

    fn wrapPreserve(self: *WrapContext, text: []const u8) !void {
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] == ESC) {
                if (readEscape(text, i)) |next_i| {
                    const seq = text[i..next_i];
                    try self.line.appendSlice(self.alloc, seq);
                    try self.updateActiveEscape(seq);
                    i = next_i;
                    continue;
                }
            }
            if (hardNewlineEnd(text, i)) |next_i| {
                try self.pushLine(false);
                self.line_width = 0;
                i = next_i;
                continue;
            }
            const cl = nextCluster(text, i);
            try self.appendPiece(text[i..cl.next], cl.width);
            i = cl.next;
        }
    }
};

pub fn wrapAnsiToLuaTable(
    alloc: std.mem.Allocator,
    L: *lua.State,
    text: []const u8,
    width: i32,
    preserve_whitespace: bool,
) !void {
    lua.newtable(L);
    const table_index = c.lua_gettop(L);
    var ctx: WrapContext = .{
        .alloc = alloc,
        .L = L,
        .table_index = table_index,
        .width = if (width < 1) 1 else width,
    };
    defer ctx.deinit();

    if (preserve_whitespace) {
        try ctx.wrapPreserve(text);
    } else {
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] == ESC) {
                if (readEscape(text, i)) |next_i| {
                    try ctx.word.appendSlice(alloc, text[i..next_i]);
                    i = next_i;
                    continue;
                }
            }
            if (hardNewlineEnd(text, i)) |next_i| {
                try ctx.flushWord();
                try ctx.pushLine(false);
                ctx.line_width = 0;
                ctx.pending_space = false;
                ctx.pending_space_width = 0;
                ctx.soft_wrapped = false;
                i = next_i;
                continue;
            }
            if (text[i] == SPACE or text[i] == TAB) {
                const cl = nextCluster(text, i);
                try ctx.flushWord();
                ctx.pending_space = true;
                ctx.pending_space_width += if (cl.width > 0) cl.width else 1;
                i = cl.next;
                continue;
            }
            const cl = nextCluster(text, i);
            try ctx.word.appendSlice(alloc, text[i..cl.next]);
            ctx.word_width += cl.width;
            i = cl.next;
        }
        try ctx.flushWord();
    }

    if (ctx.line.items.len > 0 or ctx.line_count == 0) {
        try ctx.pushLine(true);
    }
}

test "libghostty-vt cellWidth, SGR, OSC 8, and paste safety" {
    try std.testing.expectEqual(@as(i32, 1), cellWidth('A'));
    try std.testing.expectEqual(@as(i32, 2), cellWidth(0x4E2D));
    try std.testing.expectEqual(@as(i32, 2), cellWidth(0x1F600));
    try std.testing.expectEqual(@as(i32, 0), cellWidth(0x0301));
    try std.testing.expectEqual(@as(i32, 0), cellWidth(0x200D));
    try std.testing.expectEqual(@as(i32, 0), cellWidth(0x065F));
    try std.testing.expectEqual(@as(i32, 1), cellWidth(0x303F));
    try std.testing.expectEqual(@as(i32, 2), cellWidth(0x17000));

    // SGR via libghostty-vt: underline on/off, RGB with 4 doesn't trigger underline, colon curly underline works!
    try std.testing.expectEqual(true, analyzeSgr("\x1b[4m").set_underline.?);
    try std.testing.expectEqual(true, analyzeSgr("\x1b[4:3m").set_underline.?);
    try std.testing.expectEqual(false, analyzeSgr("\x1b[24m").set_underline.?);
    try std.testing.expectEqual(@as(?bool, null), analyzeSgr("\x1b[38;2;1;4;5m").set_underline);
    try std.testing.expect(analyzeSgr("\x1b[0m").resets);
    try std.testing.expect(analyzeSgr("\x1b[m").resets);

    // OSC 8 via libghostty-vt
    try std.testing.expectEqual(Osc8Action{ .start = .bel }, analyzeOsc8("\x1b]8;;https://example.com\x07"));
    try std.testing.expectEqual(Osc8Action{ .start = .st }, analyzeOsc8("\x1b]8;;https://example.com\x1b\\"));
    try std.testing.expectEqual(Osc8Action.end, analyzeOsc8("\x1b]8;;\x07"));
    try std.testing.expectEqual(Osc8Action.end, analyzeOsc8("\x1b]8;;\x1b\\"));

    // Paste safety & encoding via libghostty-vt
    try std.testing.expect(isSafePaste("hello world"));
    try std.testing.expect(!isSafePaste("echo hi\nrm -rf /"));
    try std.testing.expect(!isSafePaste("foo\x1b[201~bar"));
    const enc = try encodePaste(std.testing.allocator, "hello", true);
    defer std.testing.allocator.free(enc);
    try std.testing.expectEqualStrings("\x1b[200~hello\x1b[201~", enc);

    // Visible width + stripAnsi
    const stripped = try stripAnsi(std.testing.allocator, "\x1b[1mwide 界 family 👨‍👩‍👧‍👦\x1b[0m");
    defer std.testing.allocator.free(stripped);
    try std.testing.expectEqualStrings("wide 界 family 👨‍👩‍👧‍👦", stripped);
    try std.testing.expectEqual(@as(i32, 17), visibleWidth("\x1b[1mwide 界 family 👨‍👩‍👧‍👦\x1b[0m"));
}
