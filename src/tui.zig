const std = @import("std");
const build_options = @import("build_options");
const c = @import("lua_c.zig").c;
const Session = @import("session.zig").Session;

const ENABLE_MOUSE = "\x1b[?1000h\x1b[?1006h";
const DISABLE_MOUSE = "\x1b[?1006l\x1b[?1000l";
const ENABLE_BRACKETED_PASTE = "\x1b[?2004h";
const DISABLE_BRACKETED_PASTE = "\x1b[?2004l";
const ENTER_ALT_SEQ = "\x1b[?1049h" ++ ENABLE_MOUSE ++ ENABLE_BRACKETED_PASTE ++ "\x1b[?25h\x1b[2J\x1b[H";
const LEAVE_ALT_SEQ = DISABLE_BRACKETED_PASTE ++ DISABLE_MOUSE ++ "\x1b[?2026l\x1b[0m\x1b[?25h\x1b[?1049l";
const LEAVE_INLINE_SEQ = DISABLE_BRACKETED_PASTE ++ "\x1b[?2026l\x1b[0m\x1b[?25h";

pub const SYNC_BEGIN = "\x1b[?2026h";
pub const SYNC_END = "\x1b[?2026l";
pub const CURSOR_HIDE = "\x1b[?25l";
pub const CURSOR_SHOW = "\x1b[?25h";
pub const RESET_STYLE = "\x1b[0m";
pub const CLEAR_LINE = "\x1b[2K";
pub const CLOSE_OSC8 = "\x1b]8;;\x07";
pub const CLEAR_SCREEN = "\x1b[2J\x1b[3J\x1b[H";

pub const DEFAULT_WIDTH: i32 = 80;
pub const DEFAULT_HEIGHT: i32 = 24;
pub const FIRST_CELL: i64 = 1;
pub const POLL_INFINITE_MS: i64 = -1;
pub const POLL_MAX_MS: i64 = 3600000;
const ESCAPE_INITIAL_TIMEOUT_MS: i32 = 25;
const ESCAPE_CONTINUE_TIMEOUT_MS: i32 = 5;
const UTF8_CONTINUE_TIMEOUT_MS: i32 = 25;

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn dup(oldfd: c_int) c_int;
extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
extern "c" fn isatty(fd: c_int) c_int;
extern "c" fn tcgetattr(fd: c_int, termios_p: *std.c.termios) c_int;
extern "c" fn tcsetattr(fd: c_int, optional_actions: std.c.TCSA, termios_p: *const std.c.termios) c_int;
extern "c" fn atexit(func: *const fn () callconv(.c) void) c_int;
extern "c" fn setlocale(category: c_int, locale: ?[*:0]const u8) ?[*:0]const u8;
extern "c" fn kill(pid: std.c.pid_t, sig: c_int) c_int;
extern "c" fn getpid() std.c.pid_t;
extern "c" fn system(command: [*:0]const u8) c_int;
extern "c" fn fflush(stream: ?*anyopaque) c_int;
extern "c" fn sigprocmask(how: c_int, set: ?*const std.c.sigset_t, oldset: ?*std.c.sigset_t) c_int;
extern "c" fn sigaddset(set: *std.c.sigset_t, signum: c_int) c_int;
extern "c" fn fchmod(fd: c_int, mode: std.c.mode_t) c_int;
extern "c" fn mkdir(path: [*:0]const u8, mode: std.c.mode_t) c_int;
extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;

const Winsize = extern struct {
    ws_row: u16,
    ws_col: u16,
    ws_xpixel: u16,
    ws_ypixel: u16,
};

var g_original_termios: std.c.termios = undefined;
var g_has_original_termios: bool = false;
var g_alt_screen_active: bool = false;
var g_terminal_fd: c_int = -1;
var g_atexit_installed: bool = false;

var g_guard_active: bool = false;
var g_stdout_saved: c_int = -1;
var g_stderr_saved: c_int = -1;
var g_log_fd: c_int = -1;

// Render cache and input buffer state
var g_frame_active: bool = false;
var g_prev_lines: std.ArrayList([]u8) = .empty;
var g_prev_top: i64 = FIRST_CELL;
var g_prev_cursor_row: i64 = 0;
var g_prev_cursor_col: i64 = 0;
var g_prev_cursor_visible: bool = false;

var g_input_buf: [4096]u8 = undefined;
var g_input_pos: usize = 0;
var g_input_len: usize = 0;
var g_in_paste: bool = false;
var g_discard_escape_final: bool = false;

fn closeOnExec(fd: c_int) void {
    if (fd < 0) return;
    const flags = std.c.fcntl(fd, std.c.F.GETFD, @as(c_int, 0));
    if (flags >= 0) {
        _ = std.c.fcntl(fd, std.c.F.SETFD, flags | std.c.FD_CLOEXEC);
    }
}

fn writeFdAll(fd: c_int, data: []const u8) void {
    if (fd < 0 or data.len == 0) return;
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

pub fn writeTerminal(data: []const u8) void {
    writeFdAll(g_terminal_fd, data);
}

pub fn setAltScreenActive(active: bool) void {
    g_alt_screen_active = active;
}

pub fn resetInputState() void {
    g_input_pos = 0;
    g_input_len = 0;
    g_in_paste = false;
    g_discard_escape_final = false;
}

pub fn resetRenderCache() void {
    const alloc = std.heap.c_allocator;
    for (g_prev_lines.items) |line| {
        alloc.free(line);
    }
    g_prev_lines.deinit(alloc);
    g_prev_lines = .empty;
    g_prev_top = FIRST_CELL;
    g_prev_cursor_row = 0;
    g_prev_cursor_col = 0;
    g_prev_cursor_visible = false;
}

fn mkdirs700(path: []const u8) bool {
    if (path.len == 0 or path.len >= 4096) return false;
    var buf: [4096]u8 = undefined;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;

    var i: usize = if (buf[0] == '/') 1 else 0;
    while (i < path.len) : (i += 1) {
        if (buf[i] == '/') {
            buf[i] = 0;
            if (buf[0] != 0) {
                if (mkdir(@ptrCast(&buf), 0o700) != 0 and std.c._errno().* != @intFromEnum(std.c.E.EXIST)) {
                    return false;
                }
            }
            buf[i] = '/';
        }
    }
    if (mkdir(@ptrCast(&buf), 0o700) != 0 and std.c._errno().* != @intFromEnum(std.c.E.EXIST)) {
        return false;
    }
    return true;
}

fn openDebugLog() c_int {
    var dir_buf: [4096]u8 = undefined;
    var path_buf: [4096]u8 = undefined;

    const dir_slice: []const u8 = blk: {
        if (getenv("XDG_STATE_HOME")) |xdg| {
            const s = std.mem.span(xdg);
            if (s.len > 0) {
                break :blk std.fmt.bufPrint(&dir_buf, "{s}/psi", .{s}) catch return -1;
            }
        }
        if (getenv("HOME")) |home| {
            const s = std.mem.span(home);
            if (s.len > 0) {
                break :blk std.fmt.bufPrint(&dir_buf, "{s}/.local/state/psi", .{s}) catch return -1;
            }
        }
        return -1;
    };

    if (!mkdirs700(dir_slice)) return -1;
    const path_z = std.fmt.bufPrintZ(&path_buf, "{s}/debug.log", .{dir_slice}) catch return -1;

    const fd = std.c.open(path_z.ptr, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
        .NOFOLLOW = true,
    }, @as(std.c.mode_t, 0o600));
    if (fd >= 0) {
        var st: c.struct_stat = undefined;
        if (c.fstat(fd, &st) != 0 or
            (st.st_mode & c.S_IFMT) != c.S_IFREG or
            st.st_nlink != 1 or
            fchmod(fd, 0o600) != 0)
        {
            _ = std.c.close(fd);
            return -1;
        }
    }
    return fd;
}

fn stdioGuardBegin() bool {
    if (g_guard_active) return true;
    _ = fflush(null);
    var log_fd = openDebugLog();
    if (log_fd < 0) {
        log_fd = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0));
    }
    if (log_fd < 0) return false;

    g_stdout_saved = dup(std.posix.STDOUT_FILENO);
    g_stderr_saved = dup(std.posix.STDERR_FILENO);
    closeOnExec(g_stdout_saved);
    closeOnExec(g_stderr_saved);
    g_log_fd = log_fd;
    if (g_stdout_saved < 0 or g_stderr_saved < 0 or
        dup2(log_fd, std.posix.STDOUT_FILENO) < 0 or
        dup2(log_fd, std.posix.STDERR_FILENO) < 0)
    {
        stdioGuardEnd();
        return false;
    }
    g_guard_active = true;
    return true;
}

fn stdioGuardEnd() void {
    _ = fflush(null);
    if (g_stdout_saved >= 0) {
        _ = dup2(g_stdout_saved, std.posix.STDOUT_FILENO);
        _ = std.c.close(g_stdout_saved);
    }
    if (g_stderr_saved >= 0) {
        _ = dup2(g_stderr_saved, std.posix.STDERR_FILENO);
        _ = std.c.close(g_stderr_saved);
    }
    if (g_log_fd >= 0) {
        _ = std.c.close(g_log_fd);
    }
    g_guard_active = false;
    g_stdout_saved = -1;
    g_stderr_saved = -1;
    g_log_fd = -1;
}

fn applyRawMode(attrs: *std.c.termios) void {
    attrs.iflag.BRKINT = false;
    attrs.iflag.ICRNL = false;
    attrs.iflag.INPCK = false;
    attrs.iflag.ISTRIP = false;
    attrs.iflag.IXON = false;
    attrs.oflag.OPOST = false;
    attrs.cflag.CSIZE = .CS8;
    attrs.lflag.ECHO = false;
    attrs.lflag.ICANON = false;
    attrs.lflag.IEXTEN = false;
    attrs.lflag.ISIG = false;
    attrs.cc[@intFromEnum(std.c.V.MIN)] = 0;
    attrs.cc[@intFromEnum(std.c.V.TIME)] = 0;
}

fn enterTerminal() bool {
    if (tcgetattr(std.posix.STDIN_FILENO, &g_original_termios) != 0) return false;
    g_has_original_termios = true;
    var raw = g_original_termios;
    applyRawMode(&raw);
    if (tcsetattr(std.posix.STDIN_FILENO, .FLUSH, &raw) != 0) return false;
    writeFdAll(std.posix.STDOUT_FILENO, ENABLE_BRACKETED_PASTE);
    return true;
}

fn leaveTerminal() void {
    if (g_alt_screen_active) {
        writeFdAll(std.posix.STDOUT_FILENO, LEAVE_ALT_SEQ);
        g_alt_screen_active = false;
    } else {
        writeFdAll(std.posix.STDOUT_FILENO, LEAVE_INLINE_SEQ);
    }
    if (g_has_original_termios) {
        _ = tcsetattr(std.posix.STDIN_FILENO, .FLUSH, &g_original_termios);
    }
    g_alt_screen_active = false;
}

fn atexitRestore() callconv(.c) void {
    stdioGuardEnd();
    if (g_has_original_termios) {
        leaveTerminal();
        g_has_original_termios = false;
    }
    if (g_terminal_fd >= 0) {
        _ = std.c.close(g_terminal_fd);
        g_terminal_fd = -1;
    }
}

pub fn beginTuiOwnership() bool {
    if (isatty(std.posix.STDIN_FILENO) == 0 or isatty(std.posix.STDOUT_FILENO) == 0) {
        const msg = "TUI mode requires a terminal\n";
        _ = std.c.write(std.posix.STDERR_FILENO, msg.ptr, msg.len);
        return false;
    }

    // Adopt LC_CTYPE for terminal locale while keeping LC_NUMERIC="C"
    _ = setlocale(0, ""); // LC_CTYPE = 0 on glibc Linux
    if (!g_atexit_installed) {
        if (atexit(atexitRestore) != 0) return false;
        g_atexit_installed = true;
    }
    if (!enterTerminal()) return false;
    g_terminal_fd = dup(std.posix.STDOUT_FILENO);
    closeOnExec(g_terminal_fd);
    if (g_terminal_fd < 0 or !stdioGuardBegin()) {
        stdioGuardEnd();
        leaveTerminal();
        g_has_original_termios = false;
        if (g_terminal_fd >= 0) {
            _ = std.c.close(g_terminal_fd);
            g_terminal_fd = -1;
        }
        const msg = "failed to establish TUI terminal ownership\n";
        _ = std.c.write(std.posix.STDERR_FILENO, msg.ptr, msg.len);
        return false;
    }
    return true;
}

pub fn endTuiOwnership() void {
    resetRenderCache();
    resetInputState();
    stdioGuardEnd();
    leaveTerminal();
    g_has_original_termios = false;
    if (g_terminal_fd >= 0) {
        _ = std.c.close(g_terminal_fd);
        g_terminal_fd = -1;
    }
}

pub fn suspendTerminal() bool {
    stdioGuardEnd();
    if (g_alt_screen_active) {
        writeFdAll(std.posix.STDOUT_FILENO, LEAVE_ALT_SEQ);
    } else {
        writeFdAll(std.posix.STDOUT_FILENO, LEAVE_INLINE_SEQ);
    }
    if (g_has_original_termios and tcsetattr(std.posix.STDIN_FILENO, .FLUSH, &g_original_termios) != 0) {
        return false;
    }
    return true;
}

pub fn resumeTerminal() bool {
    if (!g_has_original_termios) return false;
    var raw = g_original_termios;
    applyRawMode(&raw);
    if (tcsetattr(std.posix.STDIN_FILENO, .FLUSH, &raw) != 0) return false;
    if (g_alt_screen_active) {
        writeFdAll(std.posix.STDOUT_FILENO, ENTER_ALT_SEQ);
    } else {
        writeFdAll(std.posix.STDOUT_FILENO, ENABLE_BRACKETED_PASTE);
    }
    return stdioGuardBegin();
}

pub fn suspendProcess() bool {
    if (!suspendTerminal()) return false;
    var empty_mask: std.c.sigset_t = undefined;
    _ = std.c.sigemptyset(&empty_mask);
    var dfl: std.c.Sigaction = .{
        .handler = .{ .handler = std.c.SIG.DFL },
        .mask = empty_mask,
        .flags = 0,
    };
    var prev: std.c.Sigaction = undefined;
    _ = std.c.sigaction(std.c.SIG.TSTP, &dfl, &prev);

    var mask: std.c.sigset_t = undefined;
    var prev_mask: std.c.sigset_t = undefined;
    _ = std.c.sigemptyset(&mask);
    _ = std.c.sigemptyset(&prev_mask);
    _ = sigaddset(&mask, @intFromEnum(std.c.SIG.TSTP));
    _ = sigprocmask(std.c.SIG.UNBLOCK, &mask, &prev_mask);
    _ = kill(getpid(), @intFromEnum(std.c.SIG.TSTP));
    _ = sigprocmask(std.c.SIG.SETMASK, &prev_mask, null);
    _ = std.c.sigaction(std.c.SIG.TSTP, &prev, null);
    resetInputState();
    return resumeTerminal();
}

pub fn runExternalEditor(alloc: std.mem.Allocator, path: []const u8, editor: []const u8) !i32 {
    var cmd: std.ArrayList(u8) = .empty;
    defer cmd.deinit(alloc);
    try cmd.appendSlice(alloc, editor);
    try cmd.append(alloc, ' ');
    try cmd.append(alloc, '\'');
    for (path) |ch| {
        if (ch == '\'') {
            try cmd.appendSlice(alloc, "'\\''");
        } else {
            try cmd.append(alloc, ch);
        }
    }
    try cmd.append(alloc, '\'');
    try cmd.append(alloc, 0);

    if (!suspendTerminal()) return error.SuspendFailed;
    const status = system(@ptrCast(cmd.items.ptr));
    if (!resumeTerminal()) return error.ResumeFailed;
    resetRenderCache();
    resetInputState();
    return status;
}

pub fn printResumeCommand(session: *const Session) void {
    const label: []const u8 = if (session.id) |id|
        (if (id.len > 0) id else if (session.path) |p| p else return)
    else if (session.path) |p|
        p
    else
        return;
    if (label.len == 0) return;

    writeFdAll(std.posix.STDOUT_FILENO, "\nResume with: psi --session '");
    for (label) |ch| {
        if (ch == '\'') {
            writeFdAll(std.posix.STDOUT_FILENO, "'\\''");
        } else {
            const b = [1]u8{ch};
            writeFdAll(std.posix.STDOUT_FILENO, &b);
        }
    }
    writeFdAll(std.posix.STDOUT_FILENO, "'\n");
}

pub fn getTerminalSize() struct { width: i32, height: i32 } {
    var ws: Winsize = .{ .ws_row = 0, .ws_col = 0, .ws_xpixel = 0, .ws_ypixel = 0 };
    var w: i32 = DEFAULT_WIDTH;
    var h: i32 = DEFAULT_HEIGHT;
    if (ioctl(std.posix.STDIN_FILENO, std.c.T.IOCGWINSZ, &ws) == 0) {
        if (ws.ws_col > 0) w = @intCast(ws.ws_col);
        if (ws.ws_row > 0) h = @intCast(ws.ws_row);
    }
    return .{ .width = w, .height = h };
}

// ------------------------------------------------------------------
// Buffered input + escape sequence parsing + chunked bracketed paste
// ------------------------------------------------------------------

fn fillInput(timeout_ms: i32) bool {
    if (g_input_pos < g_input_len) return true;
    var pfd = [1]std.c.pollfd{.{
        .fd = std.posix.STDIN_FILENO,
        .events = std.c.POLL.IN,
        .revents = 0,
    }};
    const res = std.c.poll(&pfd, 1, timeout_ms);
    if (res <= 0 or (pfd[0].revents & std.c.POLL.IN) == 0) return false;
    const n = std.c.read(std.posix.STDIN_FILENO, &g_input_buf, g_input_buf.len);
    if (n <= 0) return false;
    g_input_pos = 0;
    g_input_len = @intCast(n);
    return true;
}

fn readByte(timeout_ms: i32) ?u8 {
    if (!fillInput(timeout_ms)) return null;
    const b = g_input_buf[g_input_pos];
    g_input_pos += 1;
    return b;
}

fn utf8TailLen(lead: u8) usize {
    if (lead < 0xc2 or lead > 0xf4) return 0;
    if (lead <= 0xdf) return 1;
    if (lead <= 0xef) return 2;
    return 3;
}

fn scanPasteChunk(start: usize) usize {
    var cursor = start;
    while (cursor < g_input_len) {
        const b = g_input_buf[cursor];
        if ((b >= 0x20 and b <= 0x7e) or b == '\r' or b == '\n' or b == '\t') {
            cursor += 1;
        } else if (b >= 0xc2) {
            const tail = utf8TailLen(b);
            if (tail == 0 or cursor + 1 + tail > g_input_len) break;
            var ok = true;
            for (1..tail + 1) |k| {
                if ((g_input_buf[cursor + k] & 0xc0) != 0x80) {
                    ok = false;
                    break;
                }
            }
            if (!ok) return cursor;
            cursor += 1 + tail;
        } else {
            break;
        }
    }
    return cursor;
}

fn isCsiFinal(b: u8) bool {
    return b >= 0x40 and b <= 0x7e;
}

fn isOrphanEscapeFinal(b: u8) bool {
    return b == '~' or (b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z');
}

fn escapeSequenceComplete(buf: []const u8) bool {
    if (buf.len == 0) return true;
    if (buf[0] == '[') {
        for (buf[1..]) |b| {
            if (isCsiFinal(b)) return true;
        }
        return false;
    }
    if (buf[0] == 'O') return buf.len >= 2;
    return true;
}

fn parseUint(s: []const u8, pos: *usize) ?u32 {
    const start = pos.*;
    var val: u32 = 0;
    while (pos.* < s.len and s[pos.*] >= '0' and s[pos.*] <= '9') : (pos.* += 1) {
        val = val *| 10 +| (s[pos.*] - '0');
    }
    if (pos.* == start) return null;
    return val;
}

fn escapeSequenceKey(seq: []const u8) ?[]const u8 {
    if (seq.len == 0) return "escape";
    if (std.mem.eql(u8, seq, "b") or std.mem.eql(u8, seq, "B")) return "alt-b";
    if (std.mem.eql(u8, seq, "f") or std.mem.eql(u8, seq, "F")) return "alt-f";
    if (std.mem.eql(u8, seq, "d") or std.mem.eql(u8, seq, "D")) return "alt-d";
    if (std.mem.eql(u8, seq, "y") or std.mem.eql(u8, seq, "Y")) return "alt-y";
    if (std.mem.eql(u8, seq, "\x08") or std.mem.eql(u8, seq, "\x7f")) return "alt-backspace";
    if (std.mem.eql(u8, seq, "\r") or std.mem.eql(u8, seq, "\n")) return "alt-enter";
    if (std.mem.eql(u8, seq, "[A") or std.mem.eql(u8, seq, "OA")) return "up";
    if (std.mem.eql(u8, seq, "[B") or std.mem.eql(u8, seq, "OB")) return "down";
    if (std.mem.eql(u8, seq, "[C") or std.mem.eql(u8, seq, "OC")) return "right";
    if (std.mem.eql(u8, seq, "[D") or std.mem.eql(u8, seq, "OD")) return "left";
    if (std.mem.eql(u8, seq, "[Z")) return "shift-tab";
    if (std.mem.eql(u8, seq, "[H") or std.mem.eql(u8, seq, "OH") or
        std.mem.eql(u8, seq, "[1~") or std.mem.eql(u8, seq, "[7~")) return "home";
    if (std.mem.eql(u8, seq, "[F") or std.mem.eql(u8, seq, "OF") or
        std.mem.eql(u8, seq, "[4~") or std.mem.eql(u8, seq, "[8~")) return "end";
    if (std.mem.eql(u8, seq, "[3~")) return "delete";
    if (std.mem.eql(u8, seq, "[200~")) return "paste-start";
    if (std.mem.eql(u8, seq, "[201~")) return "paste-end";
    if (std.mem.eql(u8, seq, "[5~")) return "page-up";
    if (std.mem.eql(u8, seq, "[6~")) return "page-down";

    if (seq[0] == '[') {
        // SGR mouse: [<button;col;rowM or m
        if (seq.len >= 2 and seq[1] == '<') {
            var pos: usize = 2;
            const button = parseUint(seq, &pos) orelse return null;
            if (pos >= seq.len or seq[pos] != ';') return null;
            pos += 1;
            _ = parseUint(seq, &pos) orelse return null;
            if (pos >= seq.len or seq[pos] != ';') return null;
            pos += 1;
            _ = parseUint(seq, &pos) orelse return null;
            if (pos >= seq.len) return null;
            const final = seq[pos];
            if (final == 'M' and (button & 64) != 0) {
                if ((button & 3) == 0) return if ((button & 8) != 0) "alt-wheel-up" else "wheel-up";
                if ((button & 3) == 1) return if ((button & 8) != 0) "alt-wheel-down" else "wheel-down";
            }
            return null;
        }

        // CSI numeric parameter sequences: [first;second<final> or [first;second;third<final>
        var pos: usize = 1;
        const first = parseUint(seq, &pos) orelse return null;
        if (pos >= seq.len or seq[pos] != ';') return null;
        pos += 1;
        const second = parseUint(seq, &pos) orelse return null;
        if (pos >= seq.len) return null;

        if (seq[pos] == ';') {
            pos += 1;
            const third = parseUint(seq, &pos) orelse return null;
            if (pos >= seq.len) return null;
            const final = seq[pos];
            if (final == '~' and first == 27 and third == 13 and second >= 2) {
                if (second == 3 or second == 4) return "alt-enter";
                return "shift-enter";
            }
            return null;
        }

        const final = seq[pos];
        if (first == 1 and second == 5) {
            return switch (final) {
                'A' => "ctrl-up",
                'B' => "ctrl-down",
                'C' => "ctrl-right",
                'D' => "ctrl-left",
                'H' => "ctrl-home",
                'F' => "ctrl-end",
                else => null,
            };
        }
        if (first == 1 and second == 3) {
            return switch (final) {
                'A' => "alt-up",
                'B' => "alt-down",
                'C' => "alt-right",
                'D' => "alt-left",
                else => null,
            };
        }
        if (first == 3 and second == 3 and final == '~') return "alt-delete";
        if (first == 5 and second == 5 and final == '~') return "ctrl-page-up";
        if (first == 6 and second == 5 and final == '~') return "ctrl-page-down";
        if ((final == 'u' or final == '~') and (first == 13 or first == 57414) and second >= 2) {
            if (second == 3 or second == 4) return "alt-enter";
            return "shift-enter";
        }
        if (final == 'u' and first == 9 and second == 2) return "shift-tab";
        if (final == 'u' and first == 112 and second == 6) return "shift-ctrl-p";
        if (final == 'u' and first == 45 and second == 5) return "ctrl--";
    }
    return null;
}

pub const KeyEvent = struct {
    key_buf: [32]u8 = undefined,
    key_len: usize = 0,
    text_buf: [8]u8 = undefined,
    text_len: usize = 0,
    /// Non-null slice when returning a chunked bracketed paste directly from g_input_buf.
    paste_slice: ?[]const u8 = null,

    pub fn keySlice(self: *const KeyEvent) []const u8 {
        return self.key_buf[0..self.key_len];
    }

    pub fn textSlice(self: *const KeyEvent) []const u8 {
        if (self.paste_slice) |p| return p;
        return self.text_buf[0..self.text_len];
    }

    fn setKey(self: *KeyEvent, s: []const u8) void {
        const n = @min(s.len, self.key_buf.len);
        @memcpy(self.key_buf[0..n], s[0..n]);
        self.key_len = n;
    }

    fn setTextByte(self: *KeyEvent, b: u8) void {
        self.text_buf[0] = b;
        self.text_len = 1;
    }
};

pub fn pollKey(timeout_ms_arg: i64) ?KeyEvent {
    const timeout_ms: i32 = @intCast(std.math.clamp(timeout_ms_arg, POLL_INFINITE_MS, POLL_MAX_MS));

    // Fast chunked bracketed-paste path
    if (g_in_paste and !g_discard_escape_final) {
        if (!fillInput(timeout_ms)) return null;
        const start = g_input_pos;
        const cursor = scanPasteChunk(start);
        if (cursor > start) {
            g_input_pos = cursor;
            var ev: KeyEvent = .{};
            ev.setKey("text");
            ev.paste_slice = g_input_buf[start..cursor];
            return ev;
        }
    }

    const ch = readByte(timeout_ms) orelse return null;
    if (g_discard_escape_final and isOrphanEscapeFinal(ch)) {
        g_discard_escape_final = false;
        return null;
    }
    g_discard_escape_final = false;

    var ev: KeyEvent = .{};
    if (ch == 27) {
        // Collect escape sequence up to 63 bytes (matching C buffer of 64 incl NUL)
        var seq_buf: [63]u8 = undefined;
        var seq_len: usize = 0;
        var esc_timeout: i32 = ESCAPE_INITIAL_TIMEOUT_MS;
        while (true) {
            const next_b = readByte(esc_timeout) orelse break;
            if (seq_len >= seq_buf.len) break;
            seq_buf[seq_len] = next_b;
            seq_len += 1;
            if (escapeSequenceComplete(seq_buf[0..seq_len])) break;
            esc_timeout = ESCAPE_CONTINUE_TIMEOUT_MS;
        }
        const seq = seq_buf[0..seq_len];
        if (!escapeSequenceComplete(seq)) {
            g_discard_escape_final = true;
            return null;
        }
        const key_name = escapeSequenceKey(seq) orelse return null;
        if (std.mem.eql(u8, key_name, "paste-start")) {
            g_in_paste = true;
        } else if (std.mem.eql(u8, key_name, "paste-end")) {
            g_in_paste = false;
        }
        ev.setKey(key_name);
        return ev;
    }

    if (ch == 127 or ch == 8) {
        ev.setKey("backspace");
        return ev;
    }
    if (ch == '\t') {
        ev.setKey("tab");
        ev.setTextByte('\t');
        return ev;
    }
    if (ch == '\r' or ch == '\n') {
        ev.setKey(if (ch == '\n') "ctrl-j" else "enter");
        ev.setTextByte(ch);
        return ev;
    }
    if (ch == 31) {
        ev.setKey("ctrl--");
        return ev;
    }
    if (ch >= 1 and ch <= 26) {
        var ctrl = [6]u8{ 'c', 't', 'r', 'l', '-', 'a' + (ch - 1) };
        ev.setKey(&ctrl);
        return ev;
    }
    if (ch >= 0xc2) {
        const expected = utf8TailLen(ch);
        if (expected == 0) return null;
        ev.text_buf[0] = ch;
        for (1..expected + 1) |k| {
            const cont = readByte(UTF8_CONTINUE_TIMEOUT_MS) orelse return null;
            if ((cont & 0xc0) != 0x80) return null;
            ev.text_buf[k] = cont;
        }
        ev.text_len = expected + 1;
        ev.setKey("text");
        return ev;
    }
    if (ch >= 0x20 and ch <= 0x7e) {
        ev.setKey("text");
        ev.setTextByte(ch);
        return ev;
    }
    return null;
}

// ------------------------------------------------------------------
// Batched Terminal Rendering
// ------------------------------------------------------------------

fn appendSanitizedLineText(alloc: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\r' or text[i] == '\n') {
            if (i > start) try out.appendSlice(alloc, text[start..i]);
            try out.append(alloc, ' ');
            if (text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n') {
                i += 2;
            } else {
                i += 1;
            }
            start = i;
        } else {
            i += 1;
        }
    }
    if (start < text.len) try out.appendSlice(alloc, text[start..]);
}

fn appendFmt(alloc: std.mem.Allocator, out: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    var buf: [256]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    try out.appendSlice(alloc, s);
}

pub fn clearScreen(force_physical: bool) void {
    if (force_physical) {
        resetRenderCache();
        writeTerminal(CLEAR_SCREEN);
    }
}

pub fn drawRawLine(row_arg: i64, text: []const u8) void {
    const row = @max(row_arg, FIRST_CELL);
    const alloc = std.heap.c_allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    appendFmt(alloc, &out, "\x1b[{d};{d}H{s}", .{ row, FIRST_CELL, CLEAR_LINE }) catch return;
    appendSanitizedLineText(alloc, &out, text) catch return;
    out.appendSlice(alloc, RESET_STYLE) catch return;
    writeTerminal(out.items);
}

pub fn renderFrame(frame: []const u8, row_arg: i64, col_arg: i64, visible: bool) void {
    const row = @max(row_arg, FIRST_CELL);
    const col = @max(col_arg, FIRST_CELL);
    const alloc = std.heap.c_allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    out.ensureTotalCapacity(alloc, frame.len + 64) catch return;
    out.appendSlice(alloc, SYNC_BEGIN) catch return;
    out.appendSlice(alloc, CURSOR_HIDE) catch return;
    out.appendSlice(alloc, frame) catch return;
    out.appendSlice(alloc, RESET_STYLE) catch return;
    if (visible) {
        appendFmt(alloc, &out, "\x1b[{d};{d}H{s}", .{ row, col, CURSOR_SHOW }) catch return;
    }
    out.appendSlice(alloc, SYNC_END) catch return;
    writeTerminal(out.items);
    g_frame_active = false;
}

pub fn renderLines(
    lines: []const []const u8,
    cursor_row_arg: i64,
    cursor_col_arg: i64,
    cursor_visible: bool,
    force_full: bool,
    top_arg: i64,
) !void {
    const alloc = std.heap.c_allocator;
    const line_count = @max(lines.len, 1);
    const top = @max(top_arg, FIRST_CELL);
    const cursor_row = @min(@max(cursor_row_arg, FIRST_CELL), @as(i64, @intCast(line_count)));
    const cursor_col = @max(cursor_col_arg, FIRST_CELL);
    const physical_cursor_row = top + cursor_row - FIRST_CELL;

    const reuse = g_prev_lines.items.len == line_count;
    var changed_mask: []bool = &.{};
    defer if (changed_mask.len > 0) alloc.free(changed_mask);

    var next_lines: std.ArrayList([]u8) = .empty;
    errdefer {
        for (next_lines.items) |l| alloc.free(l);
        next_lines.deinit(alloc);
    }

    var lines_changed = false;
    if (reuse) {
        changed_mask = try alloc.alloc(bool, line_count);
        @memset(changed_mask, false);
        for (0..line_count) |i| {
            const line = if (i < lines.len) lines[i] else "";
            if (!std.mem.eql(u8, g_prev_lines.items[i], line)) {
                const copy = try alloc.dupe(u8, line);
                alloc.free(g_prev_lines.items[i]);
                g_prev_lines.items[i] = copy;
                changed_mask[i] = true;
                lines_changed = true;
            }
        }
    } else {
        try next_lines.ensureTotalCapacity(alloc, line_count);
        for (0..line_count) |i| {
            const line = if (i < lines.len) lines[i] else "";
            try next_lines.append(alloc, try alloc.dupe(u8, line));
        }
        lines_changed = true;
    }

    const full_redraw = force_full or !reuse or g_prev_top != top;
    const cursor_changed = g_prev_cursor_row != cursor_row or
        g_prev_cursor_col != cursor_col or
        g_prev_cursor_visible != cursor_visible;
    const any_output = full_redraw or cursor_changed or lines_changed;

    if (any_output) {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try out.ensureTotalCapacity(alloc, line_count * 64 + 128);
        try out.appendSlice(alloc, SYNC_BEGIN);
        try out.appendSlice(alloc, CURSOR_HIDE);

        if (full_redraw and g_prev_lines.items.len > 0 and (g_prev_top != top or g_prev_lines.items.len != line_count)) {
            for (0..g_prev_lines.items.len) |i| {
                try appendFmt(alloc, &out, "\x1b[{d};{d}H{s}", .{ g_prev_top + @as(i64, @intCast(i)), FIRST_CELL, CLEAR_LINE });
            }
        }

        const draw_src = if (reuse) g_prev_lines.items else next_lines.items;
        for (0..line_count) |i| {
            if (full_redraw or changed_mask[i]) {
                try appendFmt(alloc, &out, "\x1b[{d};{d}H{s}", .{ top + @as(i64, @intCast(i)), FIRST_CELL, CLEAR_LINE });
                try appendSanitizedLineText(alloc, &out, draw_src[i]);
                try out.appendSlice(alloc, RESET_STYLE);
                try out.appendSlice(alloc, CLOSE_OSC8);
            }
        }

        if (cursor_visible) {
            try appendFmt(alloc, &out, "\x1b[{d};{d}H{s}", .{ physical_cursor_row, cursor_col, CURSOR_SHOW });
        } else {
            try out.appendSlice(alloc, CURSOR_HIDE);
        }
        try out.appendSlice(alloc, SYNC_END);
        writeTerminal(out.items);
    }

    if (!reuse) {
        resetRenderCache();
        g_prev_lines = next_lines;
    }
    g_prev_top = top;
    g_prev_cursor_row = cursor_row;
    g_prev_cursor_col = cursor_col;
    g_prev_cursor_visible = cursor_visible;
    g_frame_active = false;
}

pub fn setCursor(row_arg: i64, col_arg: i64, visible: bool) void {
    const row = @max(row_arg, FIRST_CELL);
    const col = @max(col_arg, FIRST_CELL);
    var buf: [96]u8 = undefined;
    var fbs: std.ArrayList(u8) = .empty;
    const alloc = std.heap.c_allocator;
    defer fbs.deinit(alloc);
    if (!visible and !g_frame_active) {
        fbs.appendSlice(alloc, SYNC_BEGIN) catch return;
        g_frame_active = true;
    }
    const seq = std.fmt.bufPrint(&buf, "{s}\x1b[{d};{d}H", .{ if (visible) CURSOR_SHOW else CURSOR_HIDE, row, col }) catch return;
    fbs.appendSlice(alloc, seq) catch return;
    writeTerminal(fbs.items);
}

pub fn refresh() void {
    if (g_frame_active) {
        writeTerminal(SYNC_END);
        g_frame_active = false;
    }
}

test "escapeSequenceKey parses arrows, Kitty CSI-u, paste markers, and SGR mouse wheel" {
    try std.testing.expectEqualStrings("escape", escapeSequenceKey("").?);
    try std.testing.expectEqualStrings("up", escapeSequenceKey("[A").?);
    try std.testing.expectEqualStrings("ctrl-left", escapeSequenceKey("[1;5D").?);
    try std.testing.expectEqualStrings("alt-right", escapeSequenceKey("[1;3C").?);
    try std.testing.expectEqualStrings("shift-enter", escapeSequenceKey("[13;2u").?);
    try std.testing.expectEqualStrings("alt-enter", escapeSequenceKey("[13;3u").?);
    try std.testing.expectEqualStrings("ctrl--", escapeSequenceKey("[45;5u").?);
    try std.testing.expectEqualStrings("paste-start", escapeSequenceKey("[200~").?);
    try std.testing.expectEqualStrings("paste-end", escapeSequenceKey("[201~").?);
    try std.testing.expectEqualStrings("wheel-up", escapeSequenceKey("[<64;10;20M").?);
    try std.testing.expectEqualStrings("alt-wheel-down", escapeSequenceKey("[<73;10;20M").?);
}
