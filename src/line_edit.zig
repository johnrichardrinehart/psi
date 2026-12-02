const std = @import("std");
const build_options = @import("build_options");

extern "c" fn isatty(fd: c_int) c_int;
extern "c" fn tcgetattr(fd: c_int, termios_p: *std.c.termios) c_int;
extern "c" fn tcsetattr(fd: c_int, optional_actions: std.c.TCSA, termios_p: *const std.c.termios) c_int;

const MAX_HISTORY: usize = 1000;
const alloc = std.heap.c_allocator;

var g_history: std.ArrayList([]u8) = .empty;

pub fn addHistory(line: []const u8) void {
    if (!build_options.enable_repl_editline) return;
    if (line.len == 0) return;
    if (g_history.items.len > 0 and std.mem.eql(u8, g_history.items[g_history.items.len - 1], line)) {
        return;
    }
    if (g_history.items.len >= MAX_HISTORY) {
        alloc.free(g_history.items[0]);
        _ = g_history.orderedRemove(0);
    }
    const copy = alloc.dupe(u8, line) catch return;
    g_history.append(alloc, copy) catch {
        alloc.free(copy);
    };
}

fn writeAll(fd: c_int, data: []const u8) void {
    var off: usize = 0;
    while (off < data.len) {
        const n = std.c.write(fd, data.ptr + off, data.len - off);
        if (n > 0) {
            off += @intCast(n);
        } else if (n < 0 and std.c._errno().* == @intFromEnum(std.c.E.INTR)) {
            continue;
        } else {
            break;
        }
    }
}

fn readByte(fd: c_int) ?u8 {
    var b: [1]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &b, 1);
        if (n == 1) return b[0];
        if (n == 0) return null;
        if (std.c._errno().* == @intFromEnum(std.c.E.INTR)) continue;
        return null;
    }
}

fn readLinePlain(prompt: []const u8, is_tty_in: bool) ?[]u8 {
    if (is_tty_in and prompt.len > 0) {
        writeAll(std.posix.STDOUT_FILENO, prompt);
    }
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);

    var saw_any = false;
    while (true) {
        const b = readByte(std.posix.STDIN_FILENO) orelse {
            if (!saw_any) {
                buf.deinit(alloc);
                return null;
            }
            break;
        };
        saw_any = true;
        if (b == '\n') break;
        buf.append(alloc, b) catch {
            buf.deinit(alloc);
            return null;
        };
    }
    while (buf.items.len > 0 and buf.items[buf.items.len - 1] == '\r') {
        _ = buf.pop();
    }
    return buf.toOwnedSlice(alloc) catch null;
}

fn redrawLine(prompt: []const u8, buf: []const u8, cursor: usize) void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    out.ensureTotalCapacity(alloc, prompt.len + buf.len + 32) catch return;
    out.append(alloc, '\r') catch return;
    out.appendSlice(alloc, prompt) catch return;
    out.appendSlice(alloc, buf) catch return;
    out.appendSlice(alloc, "\x1b[0K") catch return;
    if (cursor < buf.len) {
        var cbuf: [32]u8 = undefined;
        const move_back = buf.len - cursor;
        const seq = std.fmt.bufPrint(&cbuf, "\x1b[{d}D", .{move_back}) catch return;
        out.appendSlice(alloc, seq) catch return;
    }
    writeAll(std.posix.STDOUT_FILENO, out.items);
}

fn prevUtf8Boundary(buf: []const u8, pos: usize) usize {
    if (pos == 0) return 0;
    var p = pos - 1;
    while (p > 0 and (buf[p] & 0xC0) == 0x80) : (p -= 1) {}
    return p;
}

fn nextUtf8Boundary(buf: []const u8, pos: usize) usize {
    if (pos >= buf.len) return buf.len;
    var p = pos + 1;
    while (p < buf.len and (buf[p] & 0xC0) == 0x80) : (p += 1) {}
    return p;
}

/// Read one line from stdin. Uses a raw-TTY line editor with history when stdin
/// and stdout are TTYs and `enable_repl_editline` is enabled; falls back to
/// plain line reading on pipes or when editline is disabled.
/// Caller owns the returned slice (allocated with `std.heap.c_allocator`).
pub fn readLine(prompt: []const u8) ?[]u8 {
    const is_tty_in = isatty(std.posix.STDIN_FILENO) != 0;
    const is_tty_out = isatty(std.posix.STDOUT_FILENO) != 0;
    if (!build_options.enable_repl_editline or !is_tty_in or !is_tty_out) {
        return readLinePlain(prompt, is_tty_in);
    }

    var orig: std.c.termios = undefined;
    if (tcgetattr(std.posix.STDIN_FILENO, &orig) != 0) {
        return readLinePlain(prompt, is_tty_in);
    }
    var raw = orig;
    raw.iflag.BRKINT = false;
    raw.iflag.ICRNL = false;
    raw.iflag.INPCK = false;
    raw.iflag.ISTRIP = false;
    raw.iflag.IXON = false;
    raw.cflag.CSIZE = .CS8;
    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;
    raw.lflag.IEXTEN = false;
    raw.lflag.ISIG = false;
    raw.cc[@intFromEnum(std.c.V.MIN)] = 1;
    raw.cc[@intFromEnum(std.c.V.TIME)] = 0;

    if (tcsetattr(std.posix.STDIN_FILENO, .FLUSH, &raw) != 0) {
        return readLinePlain(prompt, is_tty_in);
    }
    defer _ = tcsetattr(std.posix.STDIN_FILENO, .FLUSH, &orig);

    writeAll(std.posix.STDOUT_FILENO, prompt);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    var saved_draft: std.ArrayList(u8) = .empty;
    defer saved_draft.deinit(alloc);

    var cursor: usize = 0;
    var hist_idx: usize = g_history.items.len;

    while (true) {
        const b = readByte(std.posix.STDIN_FILENO) orelse {
            if (buf.items.len == 0) return null;
            writeAll(std.posix.STDOUT_FILENO, "\r\n");
            return buf.toOwnedSlice(alloc) catch null;
        };

        switch (b) {
            '\r', '\n' => {
                writeAll(std.posix.STDOUT_FILENO, "\r\n");
                return buf.toOwnedSlice(alloc) catch null;
            },
            0x03 => { // Ctrl-C: clear line and return empty
                writeAll(std.posix.STDOUT_FILENO, "^C\r\n");
                buf.clearRetainingCapacity();
                return buf.toOwnedSlice(alloc) catch null;
            },
            0x04 => { // Ctrl-D: EOF if empty, delete char forward otherwise
                if (buf.items.len == 0) {
                    writeAll(std.posix.STDOUT_FILENO, "\r\n");
                    return null;
                }
                if (cursor < buf.items.len) {
                    const next = nextUtf8Boundary(buf.items, cursor);
                    buf.replaceRange(alloc, cursor, next - cursor, &.{}) catch {};
                    redrawLine(prompt, buf.items, cursor);
                }
            },
            0x01 => { // Ctrl-A: Home
                cursor = 0;
                redrawLine(prompt, buf.items, cursor);
            },
            0x05 => { // Ctrl-E: End
                cursor = buf.items.len;
                redrawLine(prompt, buf.items, cursor);
            },
            0x02 => { // Ctrl-B: Left
                cursor = prevUtf8Boundary(buf.items, cursor);
                redrawLine(prompt, buf.items, cursor);
            },
            0x06 => { // Ctrl-F: Right
                cursor = nextUtf8Boundary(buf.items, cursor);
                redrawLine(prompt, buf.items, cursor);
            },
            0x0b => { // Ctrl-K: kill to end
                buf.shrinkRetainingCapacity(cursor);
                redrawLine(prompt, buf.items, cursor);
            },
            0x15 => { // Ctrl-U: kill to start
                buf.replaceRange(alloc, 0, cursor, &.{}) catch {};
                cursor = 0;
                redrawLine(prompt, buf.items, cursor);
            },
            0x17 => { // Ctrl-W: delete previous word
                var p = cursor;
                while (p > 0 and buf.items[p - 1] == ' ') : (p -= 1) {}
                while (p > 0 and buf.items[p - 1] != ' ') : (p -= 1) {}
                buf.replaceRange(alloc, p, cursor - p, &.{}) catch {};
                cursor = p;
                redrawLine(prompt, buf.items, cursor);
            },
            0x0c => { // Ctrl-L: clear screen + redraw
                writeAll(std.posix.STDOUT_FILENO, "\x1b[H\x1b[2J");
                redrawLine(prompt, buf.items, cursor);
            },
            0x7f, 0x08 => { // Backspace
                if (cursor > 0) {
                    const prev = prevUtf8Boundary(buf.items, cursor);
                    buf.replaceRange(alloc, prev, cursor - prev, &.{}) catch {};
                    cursor = prev;
                    redrawLine(prompt, buf.items, cursor);
                }
            },
            0x10 => { // Ctrl-P: history up
                if (hist_idx > 0) {
                    if (hist_idx == g_history.items.len) {
                        saved_draft.clearRetainingCapacity();
                        saved_draft.appendSlice(alloc, buf.items) catch {};
                    }
                    hist_idx -= 1;
                    buf.clearRetainingCapacity();
                    buf.appendSlice(alloc, g_history.items[hist_idx]) catch {};
                    cursor = buf.items.len;
                    redrawLine(prompt, buf.items, cursor);
                }
            },
            0x0e => { // Ctrl-N: history down
                if (hist_idx < g_history.items.len) {
                    hist_idx += 1;
                    buf.clearRetainingCapacity();
                    if (hist_idx == g_history.items.len) {
                        buf.appendSlice(alloc, saved_draft.items) catch {};
                    } else {
                        buf.appendSlice(alloc, g_history.items[hist_idx]) catch {};
                    }
                    cursor = buf.items.len;
                    redrawLine(prompt, buf.items, cursor);
                }
            },
            0x1b => { // Escape sequence
                const b1 = readByte(std.posix.STDIN_FILENO) orelse continue;
                if (b1 == '[') {
                    const b2 = readByte(std.posix.STDIN_FILENO) orelse continue;
                    switch (b2) {
                        'A' => { // Up
                            if (hist_idx > 0) {
                                if (hist_idx == g_history.items.len) {
                                    saved_draft.clearRetainingCapacity();
                                    saved_draft.appendSlice(alloc, buf.items) catch {};
                                }
                                hist_idx -= 1;
                                buf.clearRetainingCapacity();
                                buf.appendSlice(alloc, g_history.items[hist_idx]) catch {};
                                cursor = buf.items.len;
                                redrawLine(prompt, buf.items, cursor);
                            }
                        },
                        'B' => { // Down
                            if (hist_idx < g_history.items.len) {
                                hist_idx += 1;
                                buf.clearRetainingCapacity();
                                if (hist_idx == g_history.items.len) {
                                    buf.appendSlice(alloc, saved_draft.items) catch {};
                                } else {
                                    buf.appendSlice(alloc, g_history.items[hist_idx]) catch {};
                                }
                                cursor = buf.items.len;
                                redrawLine(prompt, buf.items, cursor);
                            }
                        },
                        'C' => { // Right
                            cursor = nextUtf8Boundary(buf.items, cursor);
                            redrawLine(prompt, buf.items, cursor);
                        },
                        'D' => { // Left
                            cursor = prevUtf8Boundary(buf.items, cursor);
                            redrawLine(prompt, buf.items, cursor);
                        },
                        'H' => {
                            cursor = 0;
                            redrawLine(prompt, buf.items, cursor);
                        },
                        'F' => {
                            cursor = buf.items.len;
                            redrawLine(prompt, buf.items, cursor);
                        },
                        '1', '3', '4', '7', '8' => {
                            const b3 = readByte(std.posix.STDIN_FILENO) orelse continue;
                            if (b3 == '~') {
                                if (b2 == '3' and cursor < buf.items.len) {
                                    const next = nextUtf8Boundary(buf.items, cursor);
                                    buf.replaceRange(alloc, cursor, next - cursor, &.{}) catch {};
                                    redrawLine(prompt, buf.items, cursor);
                                } else if (b2 == '1' or b2 == '7') {
                                    cursor = 0;
                                    redrawLine(prompt, buf.items, cursor);
                                } else if (b2 == '4' or b2 == '8') {
                                    cursor = buf.items.len;
                                    redrawLine(prompt, buf.items, cursor);
                                }
                            }
                        },
                        else => {},
                    }
                }
            },
            else => {
                if (b >= 0x20) {
                    buf.insert(alloc, cursor, b) catch continue;
                    cursor += 1;
                    redrawLine(prompt, buf.items, cursor);
                }
            },
        }
    }
}

test "line_edit utf8 boundary helpers and history deduplication" {
    const s = "a中b";
    try std.testing.expectEqual(@as(usize, 0), prevUtf8Boundary(s, 1));
    try std.testing.expectEqual(@as(usize, 1), prevUtf8Boundary(s, 4));
    try std.testing.expectEqual(@as(usize, 4), nextUtf8Boundary(s, 1));
    try std.testing.expectEqual(@as(usize, 5), nextUtf8Boundary(s, 4));
}
