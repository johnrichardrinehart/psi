const std = @import("std");
const build_options = @import("build_options");
const embedded_data = @import("embedded_data");
const lua = @import("lua_c.zig");
const c = lua.c;
const AbortSignal = @import("abort.zig").AbortSignal;
const CliOptions = @import("cli.zig").CliOptions;
const Session = @import("session.zig").Session;
const Role = @import("session.zig").Role;
const process = @import("process.zig");
const http = @import("http.zig");
const json = @import("json.zig");
const vt_text = @import("vt_text.zig");
const tui = @import("tui.zig");
const line_edit = @import("line_edit.zig");

const alloc = std.heap.c_allocator;

const FILE_WRITE_MAX_BYTES: usize = 16 * 1024 * 1024;
const READ_FILE_MAX_BYTES: usize = 262144;
const RANDOM_BYTES_MAX: i64 = 1048576;

const FILE_LOCK_MT: [:0]const u8 = "psi.file_lock";
const PROCESS_HANDLE_MT: [:0]const u8 = "psi.process_handle";
const HTTP_STREAM_MT: [:0]const u8 = "psi.http_stream";
const NOREF: c_int = -2;

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn getcwd(buf: [*]u8, size: usize) ?[*:0]u8;
extern "c" fn realpath(path: [*:0]const u8, resolved_path: ?[*]u8) ?[*:0]u8;
extern "c" fn chmod(path: [*:0]const u8, mode: std.c.mode_t) c_int;
extern "c" fn fchmod(fd: c_int, mode: std.c.mode_t) c_int;
extern "c" fn mkdir(path: [*:0]const u8, mode: std.c.mode_t) c_int;
extern "c" fn unlink(path: [*:0]const u8) c_int;
extern "c" fn rename(oldpath: [*:0]const u8, newpath: [*:0]const u8) c_int;
extern "c" fn fsync(fd: c_int) c_int;
extern "c" fn flock(fd: c_int, operation: c_int) c_int;
extern "c" fn mkstemp(template: [*:0]u8) c_int;
extern "c" fn getpid() std.c.pid_t;
extern "c" fn isatty(fd: c_int) c_int;
extern "c" fn time(tloc: ?*c_long) c_long;
extern "c" fn localtime_r(timep: *const c_long, result: *Tm) ?*Tm;
extern "c" fn gettimeofday(tv: *Timeval, tz: ?*anyopaque) c_int;
extern "c" fn nanosleep(req: *const std.c.timespec, rem: ?*std.c.timespec) c_int;
extern "c" fn free(ptr: ?*anyopaque) void;
extern "c" fn opendir(name: [*:0]const u8) ?*std.c.DIR;
extern "c" fn readdir(dirp: *std.c.DIR) ?*std.c.dirent;
extern "c" fn closedir(dirp: *std.c.DIR) c_int;
extern "c" fn fopen(pathname: [*:0]const u8, mode: [*:0]const u8) ?*std.c.FILE;
extern "c" fn fclose(stream: *std.c.FILE) c_int;
extern "c" fn fread(ptr: *anyopaque, size: usize, nmemb: usize, stream: *std.c.FILE) usize;
extern "c" fn fwrite(ptr: *const anyopaque, size: usize, nmemb: usize, stream: *std.c.FILE) usize;
extern "c" fn fseek(stream: *std.c.FILE, offset: c_long, whence: c_int) c_int;
extern "c" fn ftell(stream: *std.c.FILE) c_long;
extern "c" fn fflush(stream: ?*std.c.FILE) c_int;
extern "c" fn ferror(stream: *std.c.FILE) c_int;
extern "c" fn fileno(stream: *std.c.FILE) c_int;
extern "c" fn fgets(s: [*]u8, size: c_int, stream: *std.c.FILE) ?[*:0]u8;
extern "c" var stdin: *std.c.FILE;
extern "c" var stdout: *std.c.FILE;
extern "c" var stderr: *std.c.FILE;

const Tm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: ?[*:0]const u8,
};

const Timeval = extern struct {
    tv_sec: c_long,
    tv_usec: c_long,
};

pub const Usage = struct {
    input: i64 = 0,
    output: i64 = 0,
    cache_read: i64 = 0,
    cache_write: i64 = 0,
    total: i64 = 0,
    context_window: i64 = 0,
};

pub const HostContext = struct {
    vm: ?*Vm = null,
    session: ?*Session = null,
    abort_signal: ?*AbortSignal = null,
    usage: Usage = .{},
};

pub const Vm = struct {
    L: ?*lua.State = null,
    boot_file: [:0]const u8 = "",
    tui_active: bool = false,
    tui_tick_callback_ref: c_int = NOREF,
    tui_tool_progress_callback_ref: c_int = NOREF,
    host: HostContext = .{},

    pub fn init(
        self: *Vm,
        boot_file: [:0]const u8,
        load_extensions: bool,
        interactive: bool,
        trust_override: i32,
    ) !void {
        self.* = .{
            .boot_file = boot_file,
        };
        self.host.vm = self;

        const L = c.luaL_newstate() orelse return error.LuaInitFailed;
        self.L = L;
        errdefer {
            c.lua_close(L);
            self.L = null;
        }

        lua.openLibs(L);
        setHost(L, &self.host);

        applyPackagePath(L, boot_file);
        registerEmbeddedSearcher(L);
        registerPsiTable(L);

        _ = c.lua_getglobal(L, "psi");
        c.lua_pushboolean(L, if (load_extensions) 1 else 0);
        c.lua_setfield(L, -2, "load_user_extensions");
        c.lua_pushboolean(L, if (interactive) 1 else 0);
        c.lua_setfield(L, -2, "interactive");
        if (trust_override >= 0) {
            c.lua_pushboolean(L, trust_override);
        } else {
            c.lua_pushnil(L);
        }
        c.lua_setfield(L, -2, "trust_override");
        lua.pop(L, 1);

        if (boot_file.len > 0 and fileExists(boot_file)) {
            if (lua.doFile(L, boot_file.ptr) != lua.OK) {
                const detail = if (lua.toString(L, -1)) |s| std.mem.span(s) else "<unknown>";
                writeStderrFmt("failed to load Lua bootstrap: {s}\n{s}\n", .{ boot_file, detail });
                return error.BootFailed;
            }
        } else if (embedded_data.findLuaBytecode("boot")) |boot_bc| {
            // Lua 5.5 "B" mode: zero-copy fixed-buffer bytecode pointing directly into .rodata
            if (lua.loadBufferMode(L, boot_bc, "=boot", "B") != lua.OK or lua.pcall(L, 0, 0, 0) != lua.OK) {
                const detail = if (lua.toString(L, -1)) |s| std.mem.span(s) else "<unknown>";
                writeStderrFmt("psi: embedded boot failed: {s}\n", .{detail});
                return error.BootFailed;
            }
        } else {
            const boot_src = embedded_data.findLua("boot") orelse {
                writeStderr("psi: no embedded boot module compiled in\n");
                return error.BootFailed;
            };
            if (lua.loadBuffer(L, boot_src, "=boot") != lua.OK or lua.pcall(L, 0, 0, 0) != lua.OK) {
                const detail = if (lua.toString(L, -1)) |s| std.mem.span(s) else "<unknown>";
                writeStderrFmt("psi: embedded boot failed: {s}\n", .{detail});
                return error.BootFailed;
            }
        }
    }

    pub fn deinit(self: *Vm) void {
        const L = self.L orelse return;
        if (build_options.enable_tui) {
            tui.resetRenderCache();
            tui.resetInputState();
        }
        if (self.tui_tick_callback_ref != NOREF) {
            c.luaL_unref(L, lua.REGISTRYINDEX, self.tui_tick_callback_ref);
            self.tui_tick_callback_ref = NOREF;
        }
        if (self.tui_tool_progress_callback_ref != NOREF) {
            c.luaL_unref(L, lua.REGISTRYINDEX, self.tui_tool_progress_callback_ref);
            self.tui_tool_progress_callback_ref = NOREF;
        }
        setHost(L, null);
        c.lua_close(L);
        self.L = null;
        self.host.session = null;
        self.host.vm = null;
    }

    pub fn bindSession(self: *Vm, session: *Session) void {
        self.host.session = session;
    }

    pub fn setTuiActive(self: *Vm, active: bool) void {
        self.tui_active = active;
    }

    pub fn runLuaMode(self: *Vm, mode: [:0]const u8, options: *const CliOptions) bool {
        const L = self.L orelse return false;
        if (!pushDotted(L, "psi.modes.run")) {
            writeStderr("undefined Lua procedure: psi.modes.run\n");
            return false;
        }

        lua.newtable(L);
        lua.pushSlice(L, mode);
        c.lua_setfield(L, -2, "mode");
        if (options.payload) |p| {
            lua.pushSlice(L, p);
            c.lua_setfield(L, -2, "payload");
        }
        if (options.session_file) |sf| {
            lua.pushSlice(L, sf);
            c.lua_setfield(L, -2, "session_file");
        }
        if (options.resume_session) {
            c.lua_pushboolean(L, 1);
            c.lua_setfield(L, -2, "resume");
        }
        c.lua_pushboolean(L, if (options.no_session) 1 else 0);
        c.lua_setfield(L, -2, "no_session");
        if (options.continue_recent) {
            c.lua_pushboolean(L, 1);
            c.lua_setfield(L, -2, "continue_recent");
        }
        c.lua_pushboolean(L, if (options.load_extensions) 1 else 0);
        c.lua_setfield(L, -2, "load_extensions");
        if (options.model) |m| {
            lua.pushSlice(L, m);
            c.lua_setfield(L, -2, "model");
        }
        if (options.thinking_level) |tl| {
            lua.pushSlice(L, tl);
            c.lua_setfield(L, -2, "thinking_level");
        }
        if (options.layout_mode) |lm| {
            lua.pushSlice(L, lm);
            c.lua_setfield(L, -2, "layout_mode");
        }
        if (options.prompt_template_file) |pt| {
            lua.pushSlice(L, pt);
            c.lua_setfield(L, -2, "prompt_template_file");
        }
        if (options.no_context_files) {
            c.lua_pushboolean(L, 1);
            c.lua_setfield(L, -2, "no_context_files");
        }
        if (options.no_prompt_templates) {
            c.lua_pushboolean(L, 1);
            c.lua_setfield(L, -2, "no_prompt_templates");
        }
        if (options.max_tokens > 0) {
            c.lua_pushinteger(L, @intCast(options.max_tokens));
            c.lua_setfield(L, -2, "max_tokens");
        }
        c.lua_pushinteger(L, @intCast(options.keep_recent));
        c.lua_setfield(L, -2, "keep_recent");

        if (lua.pcall(L, 1, 1, 0) != lua.OK) {
            const detail = if (lua.toString(L, -1)) |s| std.mem.span(s) else "<unknown>";
            writeStderrFmt("Lua error in psi.modes.run: {s}\n", .{detail});
            lua.pop(L, 1);
            return false;
        }
        const ok = c.lua_toboolean(L, -1) != 0;
        lua.pop(L, 1);
        return ok;
    }
};

fn getHost(L: *lua.State) ?*HostContext {
    const slot: *?*HostContext = @ptrCast(@alignCast(lua.getExtraSpace(L)));
    return slot.*;
}

fn setHost(L: *lua.State, host: ?*HostContext) void {
    const slot: *?*HostContext = @ptrCast(@alignCast(lua.getExtraSpace(L)));
    slot.* = host;
}

fn writeStderr(s: []const u8) void {
    @branchHint(.cold);
    _ = std.c.write(std.posix.STDERR_FILENO, s.ptr, s.len);
}

fn writeStderrFmt(comptime fmt: []const u8, args: anytype) void {
    @branchHint(.cold);
    var buf: [2048]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    writeStderr(s);
}

fn pushDotted(L: *lua.State, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, name, '.');
    var first = true;
    while (it.next()) |tok| {
        if (tok.len == 0 or tok.len >= 256) {
            if (!first) lua.pop(L, 1);
            return false;
        }
        var zbuf: [256]u8 = undefined;
        @memcpy(zbuf[0..tok.len], tok);
        zbuf[tok.len] = 0;
        if (first) {
            _ = c.lua_getglobal(L, @ptrCast(&zbuf));
            first = false;
        } else {
            _ = c.lua_getfield(L, -1, @ptrCast(&zbuf));
            lua.remove(L, -2);
        }
        if (lua.isNil(L, -1)) {
            lua.pop(L, 1);
            return false;
        }
    }
    return !first;
}

// ------------------------------------------------------------------
// OS / Path / Filesystem helpers
// ------------------------------------------------------------------

fn currentDateAlloc() ?[]u8 {
    const now = time(null);
    var lt: Tm = undefined;
    if (localtime_r(&now, &lt) == null) return null;
    return std.fmt.allocPrint(alloc, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        @as(u32, @intCast(lt.tm_year + 1900)),
        @as(u32, @intCast(lt.tm_mon + 1)),
        @as(u32, @intCast(lt.tm_mday)),
    }) catch null;
}

fn currentCwdAlloc() ?[]u8 {
    var size: usize = 256;
    while (true) {
        const buf = alloc.alloc(u8, size) catch return null;
        if (getcwd(buf.ptr, buf.len) != null) {
            const len = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
            const trimmed = alloc.dupe(u8, buf[0..len]) catch {
                alloc.free(buf);
                return null;
            };
            alloc.free(buf);
            return trimmed;
        }
        alloc.free(buf);
        if (size >= 8192) return alloc.dupe(u8, ".") catch null;
        size *= 2;
    }
}

fn isAbsPath(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path[0] == '/') return true;
    if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '/' or path[2] == '\\')) {
        return true;
    }
    return false;
}

fn pathJoinAlloc(base: []const u8, name: []const u8) ?[]u8 {
    if (base.len == 0 or isAbsPath(name) or std.mem.eql(u8, base, ".")) {
        return alloc.dupe(u8, name) catch null;
    }
    if (name.len == 0) return alloc.dupe(u8, base) catch null;
    const need_sep = base[base.len - 1] != '/' and base[base.len - 1] != '\\';
    if (need_sep) {
        return std.fmt.allocPrint(alloc, "{s}/{s}", .{ base, name }) catch null;
    }
    return std.fmt.allocPrint(alloc, "{s}{s}", .{ base, name }) catch null;
}

fn expandPathAlloc(path: []const u8) ?[]u8 {
    var p = path;
    if (p.len > 0 and p[0] == '@') p = p[1..];
    if (p.len == 0 or p[0] != '~' or (p.len > 1 and p[1] != '/')) {
        return alloc.dupe(u8, p) catch null;
    }
    const home_z = getenv("HOME") orelse return alloc.dupe(u8, p) catch null;
    const home = std.mem.span(home_z);
    if (home.len == 0) return alloc.dupe(u8, p) catch null;
    if (p.len == 1) return alloc.dupe(u8, home) catch null;
    return pathJoinAlloc(home, p[2..]);
}

fn resolvePathAlloc(path: []const u8) ?[]u8 {
    const expanded = expandPathAlloc(path) orelse return null;
    if (isAbsPath(expanded)) return expanded;
    defer alloc.free(expanded);
    const cwd = currentCwdAlloc() orelse return null;
    defer alloc.free(cwd);
    return pathJoinAlloc(cwd, expanded);
}

fn realpathAlloc(path: []const u8) ?[]u8 {
    const expanded = expandPathAlloc(path) orelse return null;
    defer alloc.free(expanded);
    const expanded_z = alloc.dupeZ(u8, expanded) catch return null;
    defer alloc.free(expanded_z);
    const resolved = realpath(expanded_z.ptr, null) orelse return null;
    defer free(@ptrCast(@constCast(resolved)));
    return alloc.dupe(u8, std.mem.span(resolved)) catch null;
}

fn parentDirectoryAlloc(path: []const u8) ?[]u8 {
    if (path.len == 0) return alloc.dupe(u8, ".") catch null;
    var end = path.len;
    while (end > 1 and (path[end - 1] == '/' or path[end - 1] == '\\')) : (end -= 1) {}
    var i = end;
    while (i > 0 and path[i - 1] != '/' and path[i - 1] != '\\') : (i -= 1) {}
    if (i == 0) return alloc.dupe(u8, ".") catch null;
    while (i > 1 and (path[i - 1] == '/' or path[i - 1] == '\\')) : (i -= 1) {}
    if (i == 1 and (path[0] == '/' or path[0] == '\\')) return alloc.dupe(u8, "/") catch null;
    return alloc.dupe(u8, path[0..i]) catch null;
}

fn statPath(path: [:0]const u8) ?c.struct_stat {
    if (path.len == 0) return null;
    var st: c.struct_stat = undefined;
    if (c.stat(path.ptr, &st) != 0) return null;
    return st;
}

fn fileExists(path: [:0]const u8) bool {
    return statPath(path) != null;
}

fn fileIsRegular(path: [:0]const u8) bool {
    const st = statPath(path) orelse return false;
    return (st.st_mode & c.S_IFMT) == c.S_IFREG;
}

fn mkdirOne(path: [:0]const u8) bool {
    if (path.len == 0) return false;
    if (statPath(path)) |st| {
        return (st.st_mode & c.S_IFMT) == c.S_IFDIR;
    }
    if (mkdir(path.ptr, 0o777) == 0) return true;
    if (std.c._errno().* == @intFromEnum(std.c.E.EXIST)) {
        if (statPath(path)) |st| {
            return (st.st_mode & c.S_IFMT) == c.S_IFDIR;
        }
    }
    return false;
}

fn mkdirP(path: []const u8) bool {
    if (path.len == 0) return false;
    const buf = alloc.dupeZ(u8, path) catch return false;
    defer alloc.free(buf);

    var n = path.len;
    while (n > 1 and (buf[n - 1] == '/' or buf[n - 1] == '\\')) {
        n -= 1;
        buf[n] = 0;
    }
    var i: usize = if (buf[0] == '/' or buf[0] == '\\') 1 else 0;
    while (i < n) : (i += 1) {
        if (buf[i] == '/' or buf[i] == '\\') {
            const sep = buf[i];
            buf[i] = 0;
            if (buf[0] != 0 and !mkdirOne(buf[0..i :0])) return false;
            buf[i] = sep;
            while (i + 1 < n and (buf[i + 1] == '/' or buf[i + 1] == '\\')) : (i += 1) {}
        }
    }
    return mkdirOne(buf[0..n :0]);
}

fn mkdirParent(path: []const u8) bool {
    const parent = parentDirectoryAlloc(path) orelse return false;
    defer alloc.free(parent);
    if (std.mem.eql(u8, parent, ".") or std.mem.eql(u8, parent, "/")) return true;
    return mkdirP(parent);
}

var g_atomic_counter: u64 = 0;

fn fileWriteAtomic(path: [:0]const u8, content: []const u8, mode: std.c.mode_t) bool {
    g_atomic_counter += 1;
    var tmp_buf: [1024]u8 = undefined;
    const tmp_z = std.fmt.bufPrintZ(&tmp_buf, "{s}.psi-tmp-{d}-{d}-{d}", .{
        path,
        getpid(),
        time(null),
        g_atomic_counter,
    }) catch return false;

    const fd = std.c.open(tmp_z.ptr, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
    }, mode);
    if (fd < 0) return false;

    var off: usize = 0;
    while (off < content.len) {
        const n = std.c.write(fd, content.ptr + off, content.len - off);
        if (n < 0) {
            if (std.c._errno().* == @intFromEnum(std.c.E.INTR)) continue;
            _ = std.c.close(fd);
            _ = unlink(tmp_z.ptr);
            return false;
        }
        off += @intCast(n);
    }

    if (fsync(fd) != 0 and std.c._errno().* != @intFromEnum(std.c.E.INVAL)) {
        _ = std.c.close(fd);
        _ = unlink(tmp_z.ptr);
        return false;
    }
    if (std.c.close(fd) != 0) {
        _ = unlink(tmp_z.ptr);
        return false;
    }
    if (rename(tmp_z.ptr, path.ptr) != 0) {
        _ = unlink(tmp_z.ptr);
        return false;
    }

    // Fsync parent directory
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| {
        var dir_buf: [1024]u8 = undefined;
        const dir_z: [:0]const u8 = if (slash == 0)
            "/"
        else if (slash < dir_buf.len) blk: {
            @memcpy(dir_buf[0..slash], path[0..slash]);
            dir_buf[slash] = 0;
            break :blk dir_buf[0..slash :0];
        } else "";
        if (dir_z.len > 0) {
            const dfd = std.c.open(dir_z.ptr, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
            if (dfd >= 0) {
                _ = fsync(dfd);
                _ = std.c.close(dfd);
            }
        }
    }
    return true;
}

fn fileAppendMode(path: [:0]const u8, content: []const u8, mode: std.c.mode_t, do_sync: bool) bool {
    var fd = std.c.open(path.ptr, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .EXCL = true,
    }, mode);
    if (fd >= 0) {
        _ = fchmod(fd, mode);
    } else if (std.c._errno().* == @intFromEnum(std.c.E.EXIST)) {
        fd = std.c.open(path.ptr, .{ .ACCMODE = .WRONLY, .APPEND = true }, @as(std.c.mode_t, 0));
        if (fd < 0) return false;
    } else {
        return false;
    }

    var off: usize = 0;
    while (off < content.len) {
        const n = std.c.write(fd, content.ptr + off, content.len - off);
        if (n < 0) {
            if (std.c._errno().* == @intFromEnum(std.c.E.INTR)) continue;
            _ = std.c.close(fd);
            return false;
        }
        off += @intCast(n);
    }
    if (do_sync and fsync(fd) != 0 and std.c._errno().* != @intFromEnum(std.c.E.INVAL)) {
        _ = std.c.close(fd);
        return false;
    }
    return std.c.close(fd) == 0;
}

fn readRandomBytes(buf: []u8) bool {
    if (buf.len == 0) return true;
    const fd = std.c.open("/dev/urandom", .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return false;
    var off: usize = 0;
    while (off < buf.len) {
        const n = std.c.read(fd, buf.ptr + off, buf.len - off);
        if (n < 0) {
            if (std.c._errno().* == @intFromEnum(std.c.E.INTR)) continue;
            _ = std.c.close(fd);
            return false;
        }
        if (n == 0) {
            _ = std.c.close(fd);
            return false;
        }
        off += @intCast(n);
    }
    return std.c.close(fd) == 0;
}

// ------------------------------------------------------------------
// TUI callback helpers
// ------------------------------------------------------------------

fn emitTuiCallbackError(L: *lua.State, label: []const u8, detail: []const u8) bool {
    const host = getHost(L) orelse return false;
    const vm = host.vm orelse return false;
    if (!vm.tui_active) return false;

    var buf: [2048]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "Lua error in {s}: {s}", .{ label, detail }) catch return false;
    const top = c.lua_gettop(L);
    _ = c.lua_getglobal(L, "psi");
    if (lua.isTable(L, -1)) {
        _ = c.lua_getfield(L, -1, "notice");
        if (lua.isTable(L, -1)) {
            _ = c.lua_getfield(L, -1, "error");
            if (lua.isFunction(L, -1)) {
                lua.pushSlice(L, msg);
                if (lua.pcall(L, 1, 0, 0) == lua.OK) {
                    c.lua_settop(L, top);
                    return true;
                }
            }
        }
    }
    c.lua_settop(L, top);
    return false;
}

fn invokeRegistryCallback0(L: *lua.State, ref: c_int, label: []const u8) void {
    if (ref == NOREF) return;
    _ = c.lua_rawgeti(L, lua.REGISTRYINDEX, ref);
    if (lua.pcall(L, 0, 0, 0) != lua.OK) {
        const detail = if (lua.toString(L, -1)) |s| std.mem.span(s) else "<unknown>";
        if (!emitTuiCallbackError(L, label, detail)) {
            writeStderrFmt("Lua error in {s}: {s}\n", .{ label, detail });
        }
        lua.pop(L, 1);
    }
}

fn invokeRegistryCallback2(L: *lua.State, ref: c_int, label: []const u8, a: []const u8, b: []const u8) void {
    if (ref == NOREF) return;
    _ = c.lua_rawgeti(L, lua.REGISTRYINDEX, ref);
    lua.pushSlice(L, a);
    lua.pushSlice(L, b);
    if (lua.pcall(L, 2, 0, 0) != lua.OK) {
        const detail = if (lua.toString(L, -1)) |s| std.mem.span(s) else "<unknown>";
        if (!emitTuiCallbackError(L, label, detail)) {
            writeStderrFmt("Lua error in {s}: {s}\n", .{ label, detail });
        }
        lua.pop(L, 1);
    }
}

fn setRegistryCallback(L: *lua.State, ref_slot: *c_int, arg_idx: c_int) void {
    if (ref_slot.* != NOREF) {
        c.luaL_unref(L, lua.REGISTRYINDEX, ref_slot.*);
        ref_slot.* = NOREF;
    }
    if (lua.isNil(L, arg_idx)) return;
    c.luaL_checktype(L, arg_idx, lua.TFUNCTION);
    c.lua_pushvalue(L, arg_idx);
    ref_slot.* = c.luaL_ref(L, lua.REGISTRYINDEX);
}

fn requireTui(L: *lua.State) void {
    const host = getHost(L);
    const vm = if (host) |h| h.vm else null;
    if (vm == null or !vm.?.tui_active) {
        _ = lua.raiseError(L, "TUI API is only available in --tui mode");
    }
}

// ------------------------------------------------------------------
// Lua FFI primitives
// ------------------------------------------------------------------

fn lfnVersion(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    lua.pushSlice(L, build_options.version);
    return 1;
}

fn lfnLog(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const msg = lua.checkLString(L, 1);
    writeStderr("[psi] ");
    writeStderr(msg);
    writeStderr("\n");
    return 0;
}

fn lfnCellWidth(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const cp = c.luaL_checkinteger(L, 1);
    c.lua_pushinteger(L, vt_text.cellWidth(cp));
    return 1;
}

fn lfnVtPasteIsSafe(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const text = lua.optLString(L, 1, "");
    c.lua_pushboolean(L, if (vt_text.isSafePaste(text)) 1 else 0);
    return 1;
}

fn lfnTuiTextStripAnsi(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const text = lua.optLString(L, 1, "");
    const stripped = vt_text.stripAnsi(alloc, text) catch return lua.raiseError(L, "out of memory");
    defer alloc.free(stripped);
    lua.pushSlice(L, stripped);
    return 1;
}

fn lfnTuiTextVisibleWidth(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const text = lua.optLString(L, 1, "");
    c.lua_pushinteger(L, vt_text.visibleWidth(text));
    return 1;
}

fn lfnTuiTextByteIndexForWidth(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const text = lua.optLString(L, 1, "");
    const width_arg = c.luaL_optinteger(L, 2, 0);
    const start_arg = c.luaL_optinteger(L, 3, 0);
    const finish_arg = c.luaL_optinteger(L, 4, @intCast(text.len));

    const end_pos: usize = if (finish_arg < 0 or @as(usize, @intCast(finish_arg)) > text.len)
        text.len
    else
        @intCast(finish_arg);
    const start_pos: usize = if (start_arg < 0) 0 else @intCast(start_arg);
    const max_w: i32 = if (width_arg < 0) 0 else @intCast(@min(width_arg, std.math.maxInt(i32)));

    const idx = vt_text.byteIndexForWidth(text, max_w, start_pos, end_pos);
    c.lua_pushinteger(L, @intCast(idx));
    return 1;
}

fn lfnTuiTextPadLine(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const text = lua.optLString(L, 1, "");
    const width_arg = c.luaL_optinteger(L, 2, 1);
    const width: i32 = if (width_arg < 1) 1 else @intCast(@min(width_arg, std.math.maxInt(i32)));
    const vis = vt_text.visibleWidth(text);
    const spaces: usize = if (width > vis) @intCast(width - vis) else 0;
    if (spaces == 0) {
        lua.pushSlice(L, text);
        return 1;
    }
    const out = alloc.alloc(u8, text.len + spaces) catch return lua.raiseError(L, "out of memory");
    defer alloc.free(out);
    @memcpy(out[0..text.len], text);
    @memset(out[text.len..], ' ');
    lua.pushSlice(L, out);
    return 1;
}

fn lfnTuiTextWrapAnsi(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const text = lua.optLString(L, 1, "");
    const width_arg = c.luaL_optinteger(L, 2, 1);
    const width: i32 = if (width_arg < 1) 1 else @intCast(@min(width_arg, std.math.maxInt(i32)));
    var preserve_ws = false;
    if (lua.isTable(L, 3)) {
        _ = c.lua_getfield(L, 3, "preserve_whitespace");
        preserve_ws = c.lua_toboolean(L, -1) != 0;
        lua.pop(L, 1);
    }
    vt_text.wrapAnsiToLuaTable(alloc, L, text, width, preserve_ws) catch {
        return lua.raiseError(L, "out of memory");
    };
    return 1;
}

fn lfnSessionMessageCount(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const s = if (getHost(L)) |h| h.session else null;
    c.lua_pushinteger(L, if (s) |sess| @intCast(sess.count()) else 0);
    return 1;
}

fn lfnReadFile(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const path = std.mem.span(c.luaL_checklstring(L, 1, null));
    if (!fileIsRegular(path)) {
        c.lua_pushnil(L);
        return 1;
    }
    const f = fopen(path.ptr, "rb") orelse {
        c.lua_pushnil(L);
        return 1;
    };
    defer _ = fclose(f);
    if (fseek(f, 0, 2) != 0) {
        c.lua_pushnil(L);
        return 1;
    }
    const size = ftell(f);
    if (size < 0 or @as(usize, @intCast(size)) > READ_FILE_MAX_BYTES) {
        c.lua_pushnil(L);
        return 1;
    }
    const size_n: usize = @intCast(size);
    if (fseek(f, 0, 0) != 0) {
        c.lua_pushnil(L);
        return 1;
    }
    const buf = alloc.alloc(u8, size_n) catch {
        c.lua_pushnil(L);
        return 1;
    };
    defer alloc.free(buf);
    const got = if (size_n > 0) fread(buf.ptr, 1, size_n, f) else 0;
    if (got != size_n) {
        c.lua_pushnil(L);
        return 1;
    }
    lua.pushSlice(L, buf);
    return 1;
}

fn lfnReadFilePrefix(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const path = std.mem.span(c.luaL_checklstring(L, 1, null));
    var req = c.luaL_optinteger(L, 2, 32);
    if (req < 0) req = 0;
    if (req > @as(lua.Integer, READ_FILE_MAX_BYTES)) req = @intCast(READ_FILE_MAX_BYTES);
    const limit: usize = @intCast(req);

    const f = fopen(path.ptr, "rb") orelse {
        c.lua_pushnil(L);
        return 1;
    };
    defer _ = fclose(f);

    if (limit == 0) {
        lua.pushSlice(L, "");
        return 1;
    }
    const buf = alloc.alloc(u8, limit) catch return lua.raiseError(L, "out of memory");
    defer alloc.free(buf);
    const got = fread(buf.ptr, 1, limit, f);
    lua.pushSlice(L, buf[0..got]);
    return 1;
}

fn lfnReadFileLimited(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const path = std.mem.span(c.luaL_checklstring(L, 1, null));
    var max_req = c.luaL_optinteger(L, 2, @intCast(READ_FILE_MAX_BYTES));
    if (max_req <= 0) max_req = @intCast(READ_FILE_MAX_BYTES);
    if (max_req > @as(lua.Integer, FILE_WRITE_MAX_BYTES)) max_req = @intCast(FILE_WRITE_MAX_BYTES);
    const max_bytes: usize = @intCast(max_req);

    const f = fopen(path.ptr, "rb") orelse {
        c.lua_pushnil(L);
        return 1;
    };
    defer _ = fclose(f);
    if (fseek(f, 0, 2) != 0) {
        c.lua_pushnil(L);
        return 1;
    }
    const size = ftell(f);
    if (size < 0 or @as(usize, @intCast(size)) > max_bytes) {
        c.lua_pushnil(L);
        return 1;
    }
    const size_n: usize = @intCast(size);
    if (fseek(f, 0, 0) != 0) {
        c.lua_pushnil(L);
        return 1;
    }
    const buf = alloc.alloc(u8, size_n) catch {
        c.lua_pushnil(L);
        return 1;
    };
    defer alloc.free(buf);
    const got = if (size_n > 0) fread(buf.ptr, 1, size_n, f) else 0;
    if (got != size_n) {
        c.lua_pushnil(L);
        return 1;
    }
    lua.pushSlice(L, buf);
    return 1;
}

fn lfnRandomBytes(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const req = c.luaL_checkinteger(L, 1);
    if (req < 0 or req > RANDOM_BYTES_MAX) {
        c.lua_pushnil(L);
        lua.pushSlice(L, "invalid byte count");
        return 2;
    }
    const len: usize = @intCast(req);
    if (len == 0) {
        lua.pushSlice(L, "");
        return 1;
    }
    const buf = alloc.alloc(u8, len) catch return lua.raiseError(L, "out of memory");
    defer alloc.free(buf);
    if (!readRandomBytes(buf)) {
        c.lua_pushnil(L);
        lua.pushSlice(L, "secure random source unavailable");
        return 2;
    }
    lua.pushSlice(L, buf);
    return 1;
}

fn lfnReadFileBytes(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const path = std.mem.span(c.luaL_checklstring(L, 1, null));
    var offset: i64 = c.luaL_optinteger(L, 2, 0);
    var limit: i64 = c.luaL_optinteger(L, 3, 4096);
    if (offset < 0) offset = 0;
    if (limit <= 0) limit = 1;
    if (limit > @as(i64, READ_FILE_MAX_BYTES)) limit = @intCast(READ_FILE_MAX_BYTES);

    const f = fopen(path.ptr, "rb") orelse {
        c.lua_pushnil(L);
        return 1;
    };
    defer _ = fclose(f);

    if (fseek(f, 0, 2) != 0) {
        c.lua_pushnil(L);
        return 1;
    }
    const size: i64 = ftell(f);
    if (size < 0) {
        c.lua_pushnil(L);
        return 1;
    }
    if (offset > size) offset = size;
    if (fseek(f, @intCast(offset), 0) != 0) {
        c.lua_pushnil(L);
        return 1;
    }
    if (limit > size - offset) limit = size - offset;
    const limit_n: usize = @intCast(limit);
    const buf = alloc.alloc(u8, limit_n) catch return lua.raiseError(L, "out of memory");
    defer alloc.free(buf);
    const got = if (limit_n > 0) fread(buf.ptr, 1, limit_n, f) else 0;
    if (got != limit_n) {
        c.lua_pushnil(L);
        return 1;
    }

    lua.newtable(L);
    lua.pushSlice(L, buf);
    c.lua_setfield(L, -2, "bytes");
    c.lua_pushinteger(L, offset);
    c.lua_setfield(L, -2, "offset");
    c.lua_pushinteger(L, @intCast(limit_n));
    c.lua_setfield(L, -2, "limit");
    c.lua_pushinteger(L, size);
    c.lua_setfield(L, -2, "total_bytes");
    if (offset + limit < size) {
        c.lua_pushinteger(L, offset + limit);
        c.lua_setfield(L, -2, "next_offset");
        c.lua_pushboolean(L, 1);
    } else {
        c.lua_pushnil(L);
        c.lua_setfield(L, -2, "next_offset");
        c.lua_pushboolean(L, 0);
    }
    c.lua_setfield(L, -2, "truncated");
    return 1;
}

/// SIMD 16-byte newline search for fast line scanning in `read_file_slice`.
inline fn findNewlineSimd(slice: []const u8) ?usize {
    const Vec = @Vector(16, u8);
    const v_nl: Vec = @splat('\n');
    var i: usize = 0;
    while (i + 16 <= slice.len) {
        const chunk: Vec = slice[i..][0..16].*;
        const eq = chunk == v_nl;
        if (@reduce(.Or, eq)) {
            const mask: u16 = @bitCast(eq);
            return i + @ctz(mask);
        }
        i += 16;
    }
    while (i < slice.len) : (i += 1) {
        if (slice[i] == '\n') return i;
    }
    return null;
}

/// SIMD 16-byte newline counter for skipping outside the requested slice window.
inline fn countNewlinesSimd(slice: []const u8) i64 {
    const Vec = @Vector(16, u8);
    const v_nl: Vec = @splat('\n');
    var count: i64 = 0;
    var i: usize = 0;
    while (i + 16 <= slice.len) {
        const chunk: Vec = slice[i..][0..16].*;
        const mask: u16 = @bitCast(chunk == v_nl);
        count += @popCount(mask);
        i += 16;
    }
    while (i < slice.len) : (i += 1) {
        if (slice[i] == '\n') count += 1;
    }
    return count;
}

fn lfnReadFileSlice(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const path = std.mem.span(c.luaL_checklstring(L, 1, null));
    var offset: i64 = c.luaL_optinteger(L, 2, 0);
    var limit: i64 = c.luaL_optinteger(L, 3, 2000);
    var max_bytes: i64 = c.luaL_optinteger(L, 4, @intCast(READ_FILE_MAX_BYTES));

    if (offset < 0) offset = 0;
    if (limit <= 0) limit = 1;
    if (max_bytes <= 0 or max_bytes > @as(i64, FILE_WRITE_MAX_BYTES)) {
        max_bytes = @intCast(READ_FILE_MAX_BYTES);
    }

    if (!fileIsRegular(path)) {
        c.lua_pushnil(L);
        return 1;
    }
    const f = fopen(path.ptr, "rb") orelse {
        c.lua_pushnil(L);
        return 1;
    };
    defer _ = fclose(f);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    out.ensureTotalCapacity(alloc, 4096) catch return lua.raiseError(L, "out of memory");

    var read_buf: [8192]u8 = undefined;
    var line: i64 = 0;
    var total_lines: i64 = 0;
    var saw_any = false;
    var last_was_nl = false;
    var truncated = false;
    const max_bytes_u: usize = @intCast(max_bytes);

    while (true) {
        const read_count = fread(&read_buf, 1, read_buf.len, f);
        if (read_count == 0) break;
        saw_any = true;
        // Fast SIMD path: once past the requested window (or truncated), just count newlines.
        if (truncated or (line >= offset and (line - offset) >= limit)) {
            const nl_count = countNewlinesSimd(read_buf[0..read_count]);
            total_lines += nl_count;
            line += nl_count;
        } else {
            var pos: usize = 0;
            while (pos < read_count) {
                const slice = read_buf[pos..read_count];
                const nl_idx = findNewlineSimd(slice);
                const has_nl = nl_idx != null;
                const span = if (nl_idx) |idx| idx + 1 else slice.len;
                if (line >= offset and (line - offset) < limit and !truncated) {
                    var want = span;
                    if (out.items.len >= max_bytes_u) {
                        truncated = true;
                        want = 0;
                    } else if (want > max_bytes_u - out.items.len) {
                        truncated = true;
                        want = max_bytes_u - out.items.len;
                    }
                    if (want > 0) {
                        out.appendSlice(alloc, slice[0..want]) catch return lua.raiseError(L, "out of memory");
                    }
                }
                pos += span;
                if (has_nl) {
                    total_lines += 1;
                    line += 1;
                }
            }
        }
        last_was_nl = read_buf[read_count - 1] == '\n';
        if (read_count < read_buf.len) break;
    }

    if (ferror(f) != 0) {
        c.lua_pushnil(L);
        return 1;
    }
    if (saw_any and !last_was_nl) total_lines += 1;
    var len = out.items.len;
    while (len > 0 and out.items[len - 1] == '\n') : (len -= 1) {}

    lua.newtable(L);
    lua.pushSlice(L, out.items[0..len]);
    c.lua_setfield(L, -2, "text");
    c.lua_pushinteger(L, total_lines);
    c.lua_setfield(L, -2, "total_lines");
    c.lua_pushinteger(L, offset);
    c.lua_setfield(L, -2, "offset");
    c.lua_pushinteger(L, limit);
    c.lua_setfield(L, -2, "limit");
    if (offset < total_lines and limit < total_lines - offset) {
        c.lua_pushinteger(L, offset + limit);
        c.lua_setfield(L, -2, "next_offset");
        c.lua_pushboolean(L, 1);
    } else {
        c.lua_pushnil(L);
        c.lua_setfield(L, -2, "next_offset");
        c.lua_pushboolean(L, if (truncated) 1 else 0);
    }
    c.lua_setfield(L, -2, "truncated");
    c.lua_pushboolean(L, if (truncated) 1 else 0);
    c.lua_setfield(L, -2, "truncated_bytes");
    return 1;
}

fn lfnFileWrite(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const path = std.mem.span(c.luaL_checklstring(L, 1, null));
    const content = lua.checkLString(L, 2);
    if (content.len > FILE_WRITE_MAX_BYTES) {
        c.lua_pushboolean(L, 0);
        return 1;
    }
    const f = fopen(path.ptr, "wb") orelse {
        c.lua_pushboolean(L, 0);
        return 1;
    };
    if (content.len > 0 and fwrite(content.ptr, 1, content.len, f) != content.len) {
        _ = fclose(f);
        c.lua_pushboolean(L, 0);
        return 1;
    }
    if (fclose(f) != 0) {
        c.lua_pushboolean(L, 0);
        return 1;
    }
    c.lua_pushboolean(L, 1);
    return 1;
}

fn lfnAtomicWriteWithMode(L: *lua.State, mode: std.c.mode_t) c_int {
    const path = std.mem.span(c.luaL_checklstring(L, 1, null));
    const content = lua.checkLString(L, 2);
    if (content.len > FILE_WRITE_MAX_BYTES) {
        c.lua_pushboolean(L, 0);
        return 1;
    }
    c.lua_pushboolean(L, if (fileWriteAtomic(path, content, mode)) 1 else 0);
    return 1;
}

fn lfnFileWriteSecure(L_opt: ?*lua.State) callconv(.c) c_int {
    return lfnAtomicWriteWithMode(L_opt.?, 0o600);
}

fn lfnFileWriteAtomic(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const mode: std.c.mode_t = @intCast(c.luaL_optinteger(L, 3, 0o644) & 0o777);
    return lfnAtomicWriteWithMode(L, mode);
}

fn lfnFileLockClose(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const fd_ptr: *c_int = @ptrCast(@alignCast(c.luaL_checkudata(L, 1, FILE_LOCK_MT.ptr)));
    if (fd_ptr.* >= 0) {
        _ = std.c.close(fd_ptr.*);
        fd_ptr.* = -1;
    }
    return 0;
}

fn lfnFileTryLock(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const path = std.mem.span(c.luaL_checklstring(L, 1, null));
    const handle = lua.newUserdata(L, c_int);
    handle.* = -1;
    c.luaL_setmetatable(L, FILE_LOCK_MT.ptr);

    const fd = std.c.open(path.ptr, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .NONBLOCK = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, @as(std.c.mode_t, 0o600));
    if (fd < 0) {
        c.lua_pushnil(L);
        lua.pushSlice(L, "could not acquire file lock");
        return 2;
    }
    var st: c.struct_stat = undefined;
    if (c.fstat(fd, &st) != 0 or (st.st_mode & c.S_IFMT) != c.S_IFREG) {
        _ = std.c.close(fd);
        c.lua_pushnil(L);
        lua.pushSlice(L, "could not acquire file lock");
        return 2;
    }
    if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) < 0) {
        _ = std.c.close(fd);
        c.lua_pushnil(L);
        lua.pushSlice(L, "could not acquire file lock");
        return 2;
    }
    // LOCK_EX | LOCK_NB == 2 | 4 == 6 on Linux/Unix
    if (flock(fd, std.c.LOCK.EX | std.c.LOCK.NB) == 0) {
        handle.* = fd;
        return 1;
    }
    const lock_errno = std.c._errno().*;
    _ = std.c.close(fd);
    if (lock_errno == @intFromEnum(std.c.E.AGAIN)) {
        c.lua_pushnil(L);
        lua.pushSlice(L, "busy");
        return 2;
    }
    c.lua_pushnil(L);
    lua.pushSlice(L, "could not acquire file lock");
    return 2;
}

fn lfnFileAppendImpl(L: *lua.State, do_sync: bool) c_int {
    const path = std.mem.span(c.luaL_checklstring(L, 1, null));
    const content = lua.checkLString(L, 2);
    if (content.len > FILE_WRITE_MAX_BYTES) {
        c.lua_pushboolean(L, 0);
        return 1;
    }
    if (c.lua_gettop(L) >= 3 and !lua.isNil(L, 3)) {
        const mode: std.c.mode_t = @intCast(c.luaL_checkinteger(L, 3) & 0o777);
        c.lua_pushboolean(L, if (fileAppendMode(path, content, mode, do_sync)) 1 else 0);
        return 1;
    }
    const f = fopen(path.ptr, "ab") orelse {
        c.lua_pushboolean(L, 0);
        return 1;
    };
    if (content.len > 0 and fwrite(content.ptr, 1, content.len, f) != content.len) {
        _ = fclose(f);
        c.lua_pushboolean(L, 0);
        return 1;
    }
    if (fflush(f) != 0) {
        _ = fclose(f);
        c.lua_pushboolean(L, 0);
        return 1;
    }
    if (do_sync) {
        const fd = fileno(f);
        if (fd >= 0 and fsync(fd) != 0 and std.c._errno().* != @intFromEnum(std.c.E.INVAL)) {
            _ = fclose(f);
            c.lua_pushboolean(L, 0);
            return 1;
        }
    }
    if (fclose(f) != 0) {
        c.lua_pushboolean(L, 0);
        return 1;
    }
    c.lua_pushboolean(L, 1);
    return 1;
}

fn lfnFileAppend(L_opt: ?*lua.State) callconv(.c) c_int {
    return lfnFileAppendImpl(L_opt.?, true);
}

fn lfnFileAppendNosync(L_opt: ?*lua.State) callconv(.c) c_int {
    return lfnFileAppendImpl(L_opt.?, false);
}

fn lfnTempfilePath(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const prefix = lua.optLString(L, 1, "psi-bash-");
    const tmpdir: []const u8 = blk: {
        for ([_][:0]const u8{ "TMPDIR", "TEMP", "TMP" }) |k| {
            if (getenv(k.ptr)) |v| {
                const s = std.mem.span(v);
                if (s.len > 0) break :blk s;
            }
        }
        break :blk "/tmp";
    };

    var safe_buf: [64]u8 = undefined;
    var j: usize = 0;
    for (prefix) |ch| {
        if (j + 1 >= safe_buf.len) break;
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.') {
            safe_buf[j] = ch;
            j += 1;
        }
    }
    const safe_prefix: []const u8 = if (j > 0) safe_buf[0..j] else "psi-";

    var tmpl_buf: [1024]u8 = undefined;
    const tmpl = std.fmt.bufPrintZ(&tmpl_buf, "{s}/{s}XXXXXX", .{ tmpdir, safe_prefix }) catch {
        c.lua_pushnil(L);
        return 1;
    };
    const fd = mkstemp(tmpl.ptr);
    if (fd < 0) {
        c.lua_pushnil(L);
        return 1;
    }
    _ = fchmod(fd, 0o600);
    if (std.c.close(fd) != 0) {
        _ = unlink(tmpl.ptr);
        c.lua_pushnil(L);
        return 1;
    }
    lua.pushSlice(L, tmpl);
    return 1;
}

fn pushOwnedOrNil(L: *lua.State, maybe_s: ?[]u8) c_int {
    if (maybe_s) |s| {
        defer alloc.free(s);
        lua.pushSlice(L, s);
    } else {
        c.lua_pushnil(L);
    }
    return 1;
}

fn lfnCurrentDate(L_opt: ?*lua.State) callconv(.c) c_int {
    return pushOwnedOrNil(L_opt.?, currentDateAlloc());
}

fn lfnCwd(L_opt: ?*lua.State) callconv(.c) c_int {
    return pushOwnedOrNil(L_opt.?, currentCwdAlloc());
}

fn lfnParentDirectory(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    return pushOwnedOrNil(L, parentDirectoryAlloc(lua.checkLString(L, 1)));
}

fn lfnPathJoin(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    return pushOwnedOrNil(L, pathJoinAlloc(lua.checkLString(L, 1), lua.checkLString(L, 2)));
}

fn lfnPathExpand(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    return pushOwnedOrNil(L, expandPathAlloc(lua.checkLString(L, 1)));
}

fn lfnPathResolve(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    return pushOwnedOrNil(L, resolvePathAlloc(lua.checkLString(L, 1)));
}

fn lfnPathRealpath(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    return pushOwnedOrNil(L, realpathAlloc(lua.checkLString(L, 1)));
}

fn lfnFileExists(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const path = std.mem.span(c.luaL_checklstring(L, 1, null));
    c.lua_pushboolean(L, if (fileExists(path)) 1 else 0);
    return 1;
}

fn lfnFileType(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const path = std.mem.span(c.luaL_checklstring(L, 1, null));
    const st = statPath(path) orelse {
        c.lua_pushnil(L);
        return 1;
    };
    const kind: []const u8 = switch (st.st_mode & c.S_IFMT) {
        c.S_IFDIR => "directory",
        c.S_IFREG => "file",
        else => "other",
    };
    lua.pushSlice(L, kind);
    return 1;
}

fn lfnFileMode(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const path = std.mem.span(c.luaL_checklstring(L, 1, null));
    const st = statPath(path) orelse {
        c.lua_pushnil(L);
        return 1;
    };
    c.lua_pushinteger(L, @intCast(st.st_mode & 0o777));
    return 1;
}

fn lfnFileChmod(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const path = std.mem.span(c.luaL_checklstring(L, 1, null));
    const mode: std.c.mode_t = @intCast(c.luaL_checkinteger(L, 2) & 0o777);
    c.lua_pushboolean(L, if (chmod(path.ptr, mode) == 0) 1 else 0);
    return 1;
}

fn lfnListDir(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const path = std.mem.span(c.luaL_checklstring(L, 1, null));
    const dir = opendir(path.ptr) orelse {
        c.lua_pushnil(L);
        return 1;
    };
    defer _ = closedir(dir);

    lua.newtable(L);
    var idx: lua.Integer = 1;
    while (readdir(dir)) |entry| {
        const name = std.mem.sliceTo(&entry.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        lua.pushSlice(L, name);
        c.lua_rawseti(L, -2, idx);
        idx += 1;
    }
    json.markArray(L);
    return 1;
}

fn lfnMkdirP(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    c.lua_pushboolean(L, if (mkdirP(lua.checkLString(L, 1))) 1 else 0);
    return 1;
}

fn lfnMkdirParent(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    c.lua_pushboolean(L, if (mkdirParent(lua.checkLString(L, 1))) 1 else 0);
    return 1;
}

fn lfnToolProgress(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const tool_id = if (lua.toLString(L, 1)) |s| s else "";
    const chunk = if (lua.isString(L, 2)) lua.toLString(L, 2) else null;
    if (chunk == null or chunk.?.len == 0) return 0;

    const host = getHost(L) orelse return 0;
    const vm = host.vm orelse return 0;
    invokeRegistryCallback2(L, vm.tui_tool_progress_callback_ref, "psi.tui_set_tool_progress_handler", tool_id, chunk.?);
    return 0;
}

// ------------------------------------------------------------------
// Process primitives
// ------------------------------------------------------------------

fn pushProcessResult(L: *lua.State, output: []const u8, exit_status: i32, truncated: bool) void {
    lua.newtable(L);
    lua.pushSlice(L, output);
    c.lua_setfield(L, -2, "output");
    c.lua_pushinteger(L, exit_status);
    c.lua_setfield(L, -2, "status");
    c.lua_pushboolean(L, if (truncated) 1 else 0);
    c.lua_setfield(L, -2, "truncated");
}

fn collectArgvTable(L: *lua.State, idx: c_int) ?[][:0]u8 {
    c.luaL_checktype(L, idx, lua.TTABLE);
    const n: usize = c.lua_rawlen(L, idx);
    if (n == 0) return null;

    // Pre-validate every entry so no Lua error leaks allocations
    for (1..n + 1) |i| {
        _ = c.lua_rawgeti(L, idx, @intCast(i));
        const t = c.lua_type(L, -1);
        lua.pop(L, 1);
        if (t != lua.TSTRING and t != lua.TNUMBER) return null;
    }

    const argv = alloc.alloc([:0]u8, n) catch return null;
    var filled: usize = 0;
    errdefer {
        for (argv[0..filled]) |s| alloc.free(s);
        alloc.free(argv);
    }

    for (1..n + 1) |i| {
        _ = c.lua_rawgeti(L, idx, @intCast(i));
        const s = lua.toLString(L, -1) orelse "";
        const copy = alloc.dupeZ(u8, s) catch {
            lua.pop(L, 1);
            for (argv[0..filled]) |a| alloc.free(a);
            alloc.free(argv);
            return null;
        };
        lua.pop(L, 1);
        argv[filled] = copy;
        filled += 1;
    }
    return argv;
}

fn freeArgvTable(argv: [][:0]u8) void {
    for (argv) |s| alloc.free(s);
    alloc.free(argv);
}

fn lfnProcessRun(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const cmd = std.mem.span(c.luaL_checklstring(L, 1, null));
    const host = getHost(L);
    var res = process.runShell(alloc, cmd, null, null, if (host) |h| h.abort_signal else null) catch {
        return lua.raiseError(L, "failed to run shell command");
    };
    defer res.deinit(alloc);
    pushProcessResult(L, res.output, res.exit_status, res.truncated);
    return 1;
}

fn lfnProcessRunArgv(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const host = getHost(L);
    const argv = collectArgvTable(L, 1) orelse {
        pushProcessResult(L, "invalid argv", -1, false);
        return 1;
    };
    defer freeArgvTable(argv);
    var res = process.runArgv(alloc, argv, if (host) |h| h.abort_signal else null) catch {
        pushProcessResult(L, "", -1, false);
        return 1;
    };
    defer res.deinit(alloc);
    pushProcessResult(L, res.output, res.exit_status, res.truncated);
    return 1;
}

fn checkProcessUd(L: *lua.State, idx: c_int) *?*process.ProcessHandle {
    return @ptrCast(@alignCast(c.luaL_checkudata(L, idx, PROCESS_HANDLE_MT.ptr)));
}

fn lfnProcessGc(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ud = checkProcessUd(L, 1);
    if (ud.*) |h| {
        ud.* = null;
        h.terminate();
        var res = h.finish();
        res.deinit(alloc);
    }
    return 0;
}

fn lfnProcessBegin(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const cmd = std.mem.span(c.luaL_checklstring(L, 1, null));
    const host = getHost(L);
    const h = process.ProcessHandle.beginShell(alloc, cmd, if (host) |ho| ho.abort_signal else null) catch {
        c.lua_pushnil(L);
        lua.pushSlice(L, "failed to spawn shell");
        return 2;
    };
    const ud = lua.newUserdata(L, ?*process.ProcessHandle);
    ud.* = h;
    c.luaL_setmetatable(L, PROCESS_HANDLE_MT.ptr);
    return 1;
}

fn lfnProcessBeginArgv(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const host = getHost(L);
    const argv = collectArgvTable(L, 1) orelse {
        c.lua_pushnil(L);
        lua.pushSlice(L, "invalid argv");
        return 2;
    };
    defer freeArgvTable(argv);
    const h = process.ProcessHandle.beginArgv(alloc, argv, if (host) |ho| ho.abort_signal else null) catch {
        c.lua_pushnil(L);
        lua.pushSlice(L, "failed to spawn process");
        return 2;
    };
    const ud = lua.newUserdata(L, ?*process.ProcessHandle);
    ud.* = h;
    c.luaL_setmetatable(L, PROCESS_HANDLE_MT.ptr);
    return 1;
}

fn lfnProcessBeginStdioArgv(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const host = getHost(L);
    const argv = collectArgvTable(L, 1) orelse {
        c.lua_pushnil(L);
        lua.pushSlice(L, "invalid argv");
        return 2;
    };
    defer freeArgvTable(argv);

    const env_pairs: ?[][:0]u8 = if (lua.isTable(L, 2)) collectArgvTable(L, 2) else null;
    defer if (env_pairs) |ep| freeArgvTable(ep);

    const h = process.ProcessHandle.beginStdioArgv(
        alloc,
        argv,
        if (env_pairs) |ep| ep else null,
        if (host) |ho| ho.abort_signal else null,
    ) catch {
        c.lua_pushnil(L);
        lua.pushSlice(L, "failed to spawn stdio process");
        return 2;
    };
    const ud = lua.newUserdata(L, ?*process.ProcessHandle);
    ud.* = h;
    c.luaL_setmetatable(L, PROCESS_HANDLE_MT.ptr);
    return 1;
}

fn lfnProcessWrite(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ud = checkProcessUd(L, 1);
    const h = ud.* orelse {
        c.lua_pushnil(L);
        lua.pushSlice(L, "process_write: handle already finished");
        return 2;
    };
    const data = lua.checkLString(L, 2);
    h.writeAll(data) catch {
        c.lua_pushnil(L);
        lua.pushSlice(L, "process_write failed");
        return 2;
    };
    c.lua_pushboolean(L, 1);
    return 1;
}

fn lfnProcessTryWrite(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ud = checkProcessUd(L, 1);
    const h = ud.* orelse {
        c.lua_pushnil(L);
        lua.pushSlice(L, "process_try_write: handle already finished");
        return 2;
    };
    const data = lua.checkLString(L, 2);
    const n = h.tryWrite(data) catch {
        c.lua_pushnil(L);
        lua.pushSlice(L, "process_try_write failed");
        return 2;
    };
    c.lua_pushinteger(L, @intCast(n));
    return 1;
}

fn lfnProcessCloseStdin(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ud = checkProcessUd(L, 1);
    if (ud.*) |h| {
        h.closeStdin();
    }
    c.lua_pushboolean(L, 1);
    return 1;
}

fn lfnProcessTerminate(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ud = checkProcessUd(L, 1);
    if (ud.*) |h| {
        h.terminate();
    }
    c.lua_pushboolean(L, 1);
    return 1;
}

fn lfnProcessPoll(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ud = checkProcessUd(L, 1);
    const h = ud.* orelse return lua.raiseError(L, "process_poll: handle already finished");
    const timeout_ms: i32 = @intCast(c.luaL_optinteger(L, 2, 0));
    switch (h.poll(timeout_ms, true)) {
        .chunk => |chunk| {
            defer alloc.free(chunk);
            lua.pushSlice(L, chunk);
            c.lua_pushboolean(L, 0);
        },
        .timeout => {
            c.lua_pushnil(L);
            c.lua_pushboolean(L, 0);
        },
        .done, .err => {
            c.lua_pushnil(L);
            c.lua_pushboolean(L, 1);
        },
    }
    return 2;
}

fn lfnProcessFinish(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ud = checkProcessUd(L, 1);
    const h = ud.* orelse {
        pushProcessResult(L, "", -1, false);
        return 1;
    };
    ud.* = null;
    var res = h.finish();
    defer res.deinit(alloc);
    pushProcessResult(L, res.output, res.exit_status, res.truncated);
    return 1;
}

// ------------------------------------------------------------------
// Session primitives
// ------------------------------------------------------------------

fn lfnSessionAppend(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const role_s = lua.checkLString(L, 1);
    const text = lua.checkLString(L, 2);
    const data: ?[]const u8 = if (lua.isString(L, 3)) lua.toLString(L, 3) else null;
    const est_arg: ?lua.Integer = if (c.lua_type(L, 4) == lua.TNUMBER) lua.toInteger(L, 4) else null;

    const s = (if (getHost(L)) |h| h.session else null) orelse {
        c.lua_pushboolean(L, 0);
        return 1;
    };
    const role = Role.fromName(role_s);
    const ok = if (est_arg) |est| (if (est >= 0) blk: {
        s.appendWithEstimate(role, text, data, @intCast(est)) catch break :blk false;
        break :blk true;
    } else blk: {
        s.append(role, text, data) catch break :blk false;
        break :blk true;
    }) else blk: {
        s.append(role, text, data) catch break :blk false;
        break :blk true;
    };
    c.lua_pushboolean(L, if (ok) 1 else 0);
    return 1;
}

fn lfnSessionClear(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const s = (if (getHost(L)) |h| h.session else null) orelse {
        c.lua_pushboolean(L, 0);
        return 1;
    };
    s.clearMessages();
    c.lua_pushboolean(L, 1);
    return 1;
}

fn lfnSessionSetId(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const s = (if (getHost(L)) |h| h.session else null) orelse {
        c.lua_pushboolean(L, 0);
        return 1;
    };
    const val: ?[]const u8 = if (lua.isString(L, 1)) lua.toLString(L, 1) else null;
    s.setId(val) catch {
        c.lua_pushboolean(L, 0);
        return 1;
    };
    c.lua_pushboolean(L, 1);
    return 1;
}

fn lfnSessionSetPath(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const s = (if (getHost(L)) |h| h.session else null) orelse {
        c.lua_pushboolean(L, 0);
        return 1;
    };
    const val: ?[]const u8 = if (lua.isString(L, 1)) lua.toLString(L, 1) else null;
    s.setPath(val) catch {
        c.lua_pushboolean(L, 0);
        return 1;
    };
    c.lua_pushboolean(L, 1);
    return 1;
}

fn lfnSessionSetParentId(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const s = (if (getHost(L)) |h| h.session else null) orelse {
        c.lua_pushboolean(L, 0);
        return 1;
    };
    const val: ?[]const u8 = if (lua.isString(L, 1)) lua.toLString(L, 1) else null;
    s.setParentId(val) catch {
        c.lua_pushboolean(L, 0);
        return 1;
    };
    c.lua_pushboolean(L, 1);
    return 1;
}

fn lfnSessionId(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const s = (if (getHost(L)) |h| h.session else null) orelse {
        c.lua_pushnil(L);
        return 1;
    };
    if (s.id) |v| lua.pushSlice(L, v) else c.lua_pushnil(L);
    return 1;
}

fn lfnSessionPath(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const s = (if (getHost(L)) |h| h.session else null) orelse {
        c.lua_pushnil(L);
        return 1;
    };
    if (s.path) |v| lua.pushSlice(L, v) else c.lua_pushnil(L);
    return 1;
}

fn lfnSessionParentId(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const s = (if (getHost(L)) |h| h.session else null) orelse {
        c.lua_pushnil(L);
        return 1;
    };
    if (s.parent_id) |v| lua.pushSlice(L, v) else c.lua_pushnil(L);
    return 1;
}

fn pushMessagesRange(L: *lua.State, s: ?*Session, start_0based: usize) c_int {
    lua.newtable(L);
    json.markArray(L);
    const sess = s orelse return 1;
    if (start_0based >= sess.messages.items.len) return 1;
    var out_idx: lua.Integer = 1;
    for (sess.messages.items[start_0based..]) |msg| {
        lua.newtable(L);
        lua.pushSlice(L, msg.role.name());
        c.lua_setfield(L, -2, "role");
        lua.pushSlice(L, if (msg.text) |t| t else "");
        c.lua_setfield(L, -2, "text");
        if (msg.data_json) |d| {
            lua.pushSlice(L, d);
            c.lua_setfield(L, -2, "data");
        }
        c.lua_rawseti(L, -2, out_idx);
        out_idx += 1;
    }
    return 1;
}

fn lfnSessionMessages(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const s = if (getHost(L)) |h| h.session else null;
    return pushMessagesRange(L, s, 0);
}

fn lfnSessionMessagesFrom(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const s = if (getHost(L)) |h| h.session else null;
    var start_arg = c.luaL_optinteger(L, 1, 1);
    if (start_arg < 1) start_arg = 1;
    return pushMessagesRange(L, s, @intCast(start_arg - 1));
}

fn lfnSessionTokenEstimateFrom(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const s = (if (getHost(L)) |h| h.session else null) orelse {
        c.lua_pushinteger(L, 0);
        return 1;
    };
    var start_arg = c.luaL_optinteger(L, 1, 1);
    if (start_arg < 1) start_arg = 1;
    c.lua_pushinteger(L, @intCast(s.tokenEstimateFrom(@intCast(start_arg))));
    return 1;
}

fn lfnSessionKeepRecentByTokens(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const s = (if (getHost(L)) |h| h.session else null) orelse {
        c.lua_pushinteger(L, 0);
        return 1;
    };
    const target_arg = c.luaL_optinteger(L, 1, 0);
    const target: usize = if (target_arg < 0) 0 else @intCast(target_arg);
    c.lua_pushinteger(L, @intCast(s.keepRecentByTokens(target)));
    return 1;
}

// ------------------------------------------------------------------
// JSON primitives
// ------------------------------------------------------------------

fn lfnJsonEncode(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    if (c.lua_gettop(L) < 1 or lua.isNil(L, 1)) {
        lua.pushSlice(L, "null");
        return 1;
    }
    const encoded = json.encodeLuaToJson(alloc, L, 1) catch {
        return lua.raiseError(L, "failed to encode value as JSON (cyclic or too deeply nested)");
    };
    defer alloc.free(encoded);
    lua.pushSlice(L, encoded);
    return 1;
}

fn lfnJsonDecode(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const text = lua.checkLString(L, 1);
    if (text.len == 0) {
        c.lua_pushnil(L);
        return 1;
    }
    const preserve = c.lua_toboolean(L, 2) != 0;
    json.decodeJsonToLua(alloc, L, text, preserve) catch {
        return lua.raiseError(L, "invalid JSON");
    };
    return 1;
}

fn lfnJsonSessionIndex(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const text = lua.checkLString(L, 1);
    var idx = json.parseSessionIndex(alloc, text);
    defer idx.deinit(alloc);
    if (!idx.valid) return 0;
    c.lua_pushboolean(L, 1);
    if (idx.type_str) |ts| lua.pushSlice(L, ts) else c.lua_pushnil(L);
    if (idx.timestamp_str) |ts| lua.pushSlice(L, ts) else c.lua_pushnil(L);
    return 3;
}

// ------------------------------------------------------------------
// HTTP primitives
// ------------------------------------------------------------------

fn collectHeaders(L: *lua.State, raw_idx: c_int) ![][:0]u8 {
    const idx = c.lua_absindex(L, raw_idx);
    const len: usize = c.lua_rawlen(L, idx);
    if (len == 0) return &.{};
    const headers = try alloc.alloc([:0]u8, len);
    var filled: usize = 0;
    errdefer {
        for (headers[0..filled]) |h| alloc.free(h);
        alloc.free(headers);
    }
    for (1..len + 1) |i| {
        _ = c.lua_rawgeti(L, idx, @intCast(i));
        const val = lua.toLString(L, -1) orelse "";
        const copy = alloc.dupeZ(u8, val) catch |err| {
            lua.pop(L, 1);
            return err;
        };
        lua.pop(L, 1);
        headers[filled] = copy;
        filled += 1;
    }
    return headers;
}

fn freeHeaders(headers: [][:0]u8) void {
    for (headers) |h| alloc.free(h);
    if (headers.len > 0) alloc.free(headers);
}

fn checkHttpStreamUd(L: *lua.State, idx: c_int) *?*http.HttpStream {
    return @ptrCast(@alignCast(c.luaL_checkudata(L, idx, HTTP_STREAM_MT.ptr)));
}

fn lfnHttpStreamGc(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ud = checkHttpStreamUd(L, 1);
    if (ud.*) |h| {
        ud.* = null;
        _ = h.finish(false);
    }
    return 0;
}

fn lfnHttpStreamBegin(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const url = lua.checkLString(L, 1);
    c.luaL_checktype(L, 2, lua.TTABLE);
    const body = lua.checkLString(L, 3);

    const headers = collectHeaders(L, 2) catch return lua.raiseError(L, "failed to collect headers");
    defer freeHeaders(headers);

    const host = getHost(L);
    const h = http.HttpStream.begin(alloc, url, headers, body, if (host) |ho| ho.abort_signal else null) catch {
        c.lua_pushnil(L);
        lua.pushSlice(L, "failed to start http stream");
        return 2;
    };
    const ud = lua.newUserdata(L, ?*http.HttpStream);
    ud.* = h;
    c.luaL_setmetatable(L, HTTP_STREAM_MT.ptr);
    return 1;
}

fn lfnHttpStreamPoll(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ud = checkHttpStreamUd(L, 1);
    const h = ud.* orelse return lua.raiseError(L, "http_stream_poll: handle already finished");
    const timeout_ms: i32 = @intCast(c.luaL_optinteger(L, 2, 0));
    switch (h.poll(timeout_ms)) {
        .chunk => |chunk| {
            defer alloc.free(chunk);
            lua.pushSlice(L, chunk);
            c.lua_pushboolean(L, 0);
        },
        .timeout => {
            c.lua_pushnil(L);
            c.lua_pushboolean(L, 0);
        },
        .done => {
            c.lua_pushnil(L);
            c.lua_pushboolean(L, 1);
        },
    }
    return 2;
}

fn lfnHttpStreamFinish(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ud = checkHttpStreamUd(L, 1);
    const h = ud.* orelse {
        c.lua_pushinteger(L, 0);
        return 1;
    };
    ud.* = null;
    const res = h.finish(true);
    c.lua_pushinteger(L, res.status);
    if (res.status < 0) {
        if (res.error_msg) |msg| {
            defer alloc.free(msg);
            lua.pushSlice(L, msg);
            return 2;
        }
    }
    if (res.error_msg) |msg| alloc.free(msg);
    return 1;
}

fn httpBufferedLua(L: *lua.State, url: [:0]const u8, body: ?[]const u8) c_int {
    const headers = collectHeaders(L, 2) catch return lua.raiseError(L, "failed to collect headers");
    defer freeHeaders(headers);

    const host = getHost(L);
    switch (http.requestBuffered(alloc, url, headers, body, if (host) |h| h.abort_signal else null)) {
        .ok => |ok| {
            defer alloc.free(ok.body);
            c.lua_pushinteger(L, ok.status_code);
            lua.pushSlice(L, ok.body);
            return 2;
        },
        .err => |msg| {
            defer alloc.free(msg);
            c.lua_pushnil(L);
            lua.pushSlice(L, if (msg.len > 0) msg else "http request failed");
            return 2;
        },
    }
}

fn lfnHttpPost(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const url = std.mem.span(c.luaL_checklstring(L, 1, null));
    c.luaL_checktype(L, 2, lua.TTABLE);
    const body = lua.checkLString(L, 3);
    return httpBufferedLua(L, url, body);
}

fn lfnHttpGet(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const url = std.mem.span(c.luaL_checklstring(L, 1, null));
    c.luaL_checktype(L, 2, lua.TTABLE);
    return httpBufferedLua(L, url, null);
}

// ------------------------------------------------------------------
// Abort, Usage, Embedded Data, Runtime Info, REPL, Timing
// ------------------------------------------------------------------

fn lfnIsAborted(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const host = getHost(L);
    c.lua_pushboolean(L, if (host != null and AbortSignal.isTriggered(host.?.abort_signal)) 1 else 0);
    return 1;
}

fn lfnAbortTrigger(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    if (getHost(L)) |host| {
        if (host.abort_signal) |sig| sig.trigger();
    }
    return 0;
}

fn lfnAbortReset(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    if (getHost(L)) |host| {
        if (host.abort_signal) |sig| sig.reset();
    }
    return 0;
}

fn lfnSetUsage(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const host = getHost(L) orelse return 0;
    host.usage = .{
        .input = c.luaL_optinteger(L, 1, 0),
        .output = c.luaL_optinteger(L, 2, 0),
        .cache_read = c.luaL_optinteger(L, 3, 0),
        .cache_write = c.luaL_optinteger(L, 4, 0),
        .total = c.luaL_optinteger(L, 5, 0),
        .context_window = c.luaL_optinteger(L, 6, 0),
    };
    return 0;
}

fn lfnEmbeddedDoc(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const name = lua.checkLString(L, 1);
    if (embedded_data.findDoc(name)) |content| {
        lua.pushSlice(L, content);
    } else {
        c.lua_pushnil(L);
    }
    return 1;
}

fn lfnEmbeddedDocNames(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    lua.newtable(L);
    for (embedded_data.docs, 1..) |entry, i| {
        lua.pushSlice(L, entry.name);
        c.lua_rawseti(L, -2, @intCast(i));
    }
    return 1;
}

fn lfnEmbeddedSource(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const name = lua.checkLString(L, 1);
    if (embedded_data.findLua(name)) |content| {
        lua.pushSlice(L, content);
    } else {
        c.lua_pushnil(L);
    }
    return 1;
}

fn lfnEmbeddedSourceNames(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    lua.newtable(L);
    for (embedded_data.lua_modules, 1..) |entry, i| {
        lua.pushSlice(L, entry.name);
        c.lua_rawseti(L, -2, @intCast(i));
    }
    return 1;
}

fn lfnRuntimeInfo(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const host = getHost(L);
    const date = currentDateAlloc() orelse return lua.raiseError(L, "failed to collect runtime info");
    defer alloc.free(date);
    const cwd = currentCwdAlloc() orelse return lua.raiseError(L, "failed to collect runtime info");
    defer alloc.free(cwd);

    lua.newtable(L);
    lua.pushSlice(L, build_options.version);
    c.lua_setfield(L, -2, "version");
    lua.pushSlice(L, build_options.git_commit);
    c.lua_setfield(L, -2, "git-commit");

    if (host != null and host.?.vm != null) {
        lua.pushSlice(L, host.?.vm.?.boot_file);
    } else {
        c.lua_pushnil(L);
    }
    c.lua_setfield(L, -2, "boot-file");

    lua.pushSlice(L, date);
    c.lua_setfield(L, -2, "current-date");
    lua.pushSlice(L, cwd);
    c.lua_setfield(L, -2, "current-working-directory");

    c.lua_pushboolean(L, if (build_options.enable_ansi) 1 else 0);
    c.lua_setfield(L, -2, "ansi");
    c.lua_pushboolean(L, if (build_options.enable_ansi and build_options.enable_color) 1 else 0);
    c.lua_setfield(L, -2, "color");
    c.lua_pushboolean(L, if (build_options.enable_mcp) 1 else 0);
    c.lua_setfield(L, -2, "mcp");
    c.lua_pushboolean(L, if (build_options.enable_repl_editline) 1 else 0);
    c.lua_setfield(L, -2, "repl-editline");
    c.lua_pushboolean(L, if (build_options.enable_tui) 1 else 0);
    c.lua_setfield(L, -2, "tui");

    const s_count: usize = if (host != null and host.?.session != null) host.?.session.?.count() else 0;
    c.lua_pushinteger(L, @intCast(s_count));
    c.lua_setfield(L, -2, "session-message-count");

    // Live primitives list
    lua.newtable(L);
    json.markArray(L);
    var next_idx: lua.Integer = 1;
    _ = c.lua_getglobal(L, "psi");
    if (lua.isTable(L, -1)) {
        c.lua_pushnil(L);
        while (c.lua_next(L, -2) != 0) {
            if (c.lua_type(L, -2) == lua.TSTRING and c.lua_type(L, -1) == lua.TFUNCTION) {
                c.lua_pushvalue(L, -2);
                c.lua_rawseti(L, -5, next_idx);
                next_idx += 1;
            }
            lua.pop(L, 1);
        }
    }
    lua.pop(L, 1);
    c.lua_setfield(L, -2, "primitives");
    return 1;
}

fn lfnReadline(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const prompt = if (lua.isString(L, 1)) (lua.toLString(L, 1) orelse "") else "";
    const line = line_edit.readLine(prompt) orelse {
        c.lua_pushnil(L);
        return 1;
    };
    defer alloc.free(line);
    lua.pushSlice(L, line);
    return 1;
}

fn lfnAddHistory(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    if (lua.isString(L, 1)) {
        if (lua.toLString(L, 1)) |line| {
            line_edit.addHistory(line);
        }
    }
    return 0;
}

fn lfnHostTick(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const host = getHost(L) orelse return 0;
    const vm = host.vm orelse return 0;
    invokeRegistryCallback0(L, vm.tui_tick_callback_ref, "psi.tui_set_tick_handler");
    return 0;
}

fn lfnSleepMs(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    var ms = c.luaL_optinteger(L, 1, 0);
    if (ms <= 0) return 0;
    if (ms > 3600000) ms = 3600000;
    const ts: std.c.timespec = .{
        .sec = @intCast(@divTrunc(ms, 1000)),
        .nsec = @intCast(@rem(ms, 1000) * 1_000_000),
    };
    _ = nanosleep(&ts, null);
    return 0;
}

fn lfnTimeMs(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    var tv: Timeval = .{ .tv_sec = 0, .tv_usec = 0 };
    if (gettimeofday(&tv, null) != 0) {
        c.lua_pushinteger(L, @as(lua.Integer, time(null)) * 1000);
        return 1;
    }
    c.lua_pushinteger(L, @as(lua.Integer, tv.tv_sec) * 1000 + @divTrunc(@as(lua.Integer, tv.tv_usec), 1000));
    return 1;
}

fn lfnStdoutWrite(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    if (lua.isString(L, 1)) {
        if (lua.toLString(L, 1)) |text| {
            if (text.len > 0) {
                _ = fwrite(text.ptr, 1, text.len, stdout);
                _ = fflush(stdout);
            }
        }
    }
    return 0;
}

fn lfnStdoutIsTty(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    c.lua_pushboolean(L, if (isatty(fileno(stdout)) != 0) 1 else 0);
    return 1;
}

fn lfnToolCall(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    _ = c.luaL_checklstring(L, 1, null);
    c.luaL_checktype(L, 2, lua.TTABLE);
    _ = c.lua_getglobal(L, "psi");
    _ = c.lua_getfield(L, -1, "tools");
    _ = c.lua_getfield(L, -1, "dispatch_alist");
    c.lua_pushvalue(L, 1);
    c.lua_pushvalue(L, 2);
    if (lua.pcall(L, 2, 1, 0) != lua.OK) {
        return c.lua_error(L);
    }
    lua.remove(L, -2);
    lua.remove(L, -2);
    return 1;
}

// ------------------------------------------------------------------
// TUI Lua primitives
// ------------------------------------------------------------------

fn lfnTuiUnavailable(L_opt: ?*lua.State) callconv(.c) c_int {
    return lua.raiseError(L_opt.?, "TUI support is not compiled in");
}

fn lfnTuiSize(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    requireTui(L);
    const sz = tui.getTerminalSize();
    lua.newtable(L);
    c.lua_pushinteger(L, sz.width);
    c.lua_setfield(L, -2, "width");
    c.lua_pushinteger(L, sz.height);
    c.lua_setfield(L, -2, "height");
    return 1;
}

fn lfnTuiPollKey(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    requireTui(L);
    const timeout_ms = c.luaL_optinteger(L, 1, tui.POLL_INFINITE_MS);
    const ev = tui.pollKey(timeout_ms) orelse {
        c.lua_pushnil(L);
        return 1;
    };
    lua.newtable(L);
    lua.pushSlice(L, ev.keySlice());
    c.lua_setfield(L, -2, "key");
    const txt = ev.textSlice();
    if (txt.len > 0) {
        lua.pushSlice(L, txt);
        c.lua_setfield(L, -2, "text");
    }
    return 1;
}

fn lfnTuiClear(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const force = c.lua_toboolean(L, 1) != 0;
    requireTui(L);
    tui.clearScreen(force);
    return 0;
}

fn lfnTuiDrawRawLine(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const row = c.luaL_checkinteger(L, 1);
    const text = if (lua.isString(L, 2)) (lua.toLString(L, 2) orelse "") else "";
    requireTui(L);
    tui.drawRawLine(row, text);
    return 0;
}

fn lfnTuiRenderFrame(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const frame = if (lua.isString(L, 1)) (lua.toLString(L, 1) orelse "") else "";
    const row = c.luaL_optinteger(L, 2, tui.FIRST_CELL);
    const col = c.luaL_optinteger(L, 3, tui.FIRST_CELL);
    const visible = c.lua_toboolean(L, 4) != 0;
    requireTui(L);
    tui.renderFrame(frame, row, col, visible);
    return 0;
}

fn lfnTuiRenderLines(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    requireTui(L);
    c.luaL_checktype(L, 1, lua.TTABLE);
    const raw_len = c.lua_rawlen(L, 1);
    const cursor_row = c.luaL_optinteger(L, 2, tui.FIRST_CELL);
    const cursor_col = c.luaL_optinteger(L, 3, tui.FIRST_CELL);
    const cursor_visible = c.lua_toboolean(L, 4) != 0;
    const force_full = c.lua_toboolean(L, 5) != 0;
    const top = c.luaL_optinteger(L, 6, tui.FIRST_CELL);

    const lines = alloc.alloc([]const u8, raw_len) catch return lua.raiseError(L, "out of memory");
    defer alloc.free(lines);
    for (0..raw_len) |i| {
        _ = c.lua_rawgeti(L, 1, @intCast(i + 1));
        lines[i] = if (lua.isString(L, -1)) (lua.toLString(L, -1) orelse "") else "";
        lua.pop(L, 1);
    }

    tui.renderLines(lines, cursor_row, cursor_col, cursor_visible, force_full, top) catch {
        return lua.raiseError(L, "out of memory");
    };
    return 0;
}

fn lfnTuiSetCursor(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const row = c.luaL_optinteger(L, 1, tui.FIRST_CELL);
    const col = c.luaL_optinteger(L, 2, tui.FIRST_CELL);
    const visible = c.lua_toboolean(L, 3) != 0;
    requireTui(L);
    tui.setCursor(row, col, visible);
    return 0;
}

fn lfnTuiRefresh(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    requireTui(L);
    tui.refresh();
    return 0;
}

fn lfnTuiSuspend(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    requireTui(L);
    if (!tui.suspendProcess()) {
        return lua.raiseError(L, "failed to restore TUI terminal ownership after suspend");
    }
    return 0;
}

fn lfnTuiExternalEditor(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    requireTui(L);
    const path = lua.checkLString(L, 1);
    const editor = lua.checkLString(L, 2);
    if (editor.len == 0) {
        c.lua_pushnil(L);
        lua.pushSlice(L, "No editor configured. Set VISUAL or EDITOR.");
        return 2;
    }
    const status = tui.runExternalEditor(alloc, path, editor) catch |err| {
        return switch (err) {
            error.SuspendFailed => lua.raiseError(L, "failed to release TUI terminal ownership"),
            error.ResumeFailed => lua.raiseError(L, "failed to reclaim TUI terminal ownership"),
            else => blk: {
                c.lua_pushnil(L);
                lua.pushSlice(L, "out of memory");
                break :blk 2;
            },
        };
    };
    c.lua_pushinteger(L, status);
    return 1;
}

fn lfnTuiWrite(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const text = if (lua.isString(L, 1)) (lua.toLString(L, 1) orelse "") else "";
    requireTui(L);
    tui.writeTerminal(text);
    return 0;
}

fn lfnTuiSetAltScreenActive(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const active = c.lua_toboolean(L, 1) != 0;
    requireTui(L);
    tui.setAltScreenActive(active);
    return 0;
}

fn lfnTuiSetTickHandler(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    requireTui(L);
    const host = getHost(L);
    const vm = if (host) |h| h.vm else null;
    if (vm == null) {
        c.lua_pushnil(L);
        return 1;
    }
    c.lua_settop(L, 1);
    setRegistryCallback(L, &vm.?.tui_tick_callback_ref, 1);
    return 0;
}

fn lfnTuiSetToolProgressHandler(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    requireTui(L);
    const host = getHost(L);
    const vm = if (host) |h| h.vm else null;
    if (vm == null) {
        c.lua_pushnil(L);
        return 1;
    }
    c.lua_settop(L, 1);
    setRegistryCallback(L, &vm.?.tui_tool_progress_callback_ref, 1);
    return 0;
}

// ------------------------------------------------------------------
// Registration & Embedded Searcher
// ------------------------------------------------------------------

fn registerGcMt(L: *lua.State, name: [:0]const u8, gc_fn: lua.CFunction) void {
    if (c.luaL_newmetatable(L, name.ptr) != 0) {
        lua.pushCFunction(L, gc_fn);
        c.lua_setfield(L, -2, "__gc");
    }
    lua.pop(L, 1);
}

fn regFn(L: *lua.State, name: [:0]const u8, func: lua.CFunction) void {
    lua.pushCFunction(L, func);
    c.lua_setfield(L, -2, name.ptr);
}

fn regDoc(L: *lua.State, name: [:0]const u8, func: lua.CFunction, doc: [:0]const u8) void {
    lua.pushCFunction(L, func);
    c.lua_setfield(L, -2, name.ptr);
    _ = c.lua_getfield(L, -1, "__doc_host");
    lua.pushSlice(L, doc);
    c.lua_setfield(L, -2, name.ptr);
    lua.pop(L, 1);
}

fn registerPsiTable(L: *lua.State) void {
    registerGcMt(L, HTTP_STREAM_MT, lfnHttpStreamGc);
    registerGcMt(L, PROCESS_HANDLE_MT, lfnProcessGc);
    registerGcMt(L, FILE_LOCK_MT, lfnFileLockClose);
    _ = c.luaL_getmetatable(L, FILE_LOCK_MT.ptr);
    lua.pushCFunction(L, lfnFileLockClose);
    c.lua_setfield(L, -2, "__close");
    lua.pop(L, 1);

    lua.newtable(L);
    c.lua_pushlightuserdata(L, @ptrCast(&json.json_null_sentinel));
    c.lua_setfield(L, -2, "json_null");

    lua.newtable(L);
    c.lua_setfield(L, -2, "__doc_host");

    regDoc(L, "version", lfnVersion, "Return psi's version string.");
    regDoc(L, "log", lfnLog, "Write one diagnostic line to stderr (quarantined in the TUI debug log while active).");
    regFn(L, "session_message_count", lfnSessionMessageCount);
    regDoc(L, "read_file", lfnReadFile, "Read a file off disk. Returns text on success, nil + error string on failure.");
    regDoc(L, "read_file_prefix", lfnReadFilePrefix, "Read at most N bytes from the beginning of a file. Returns a binary string or nil.");
    regDoc(L, "read_file_limited", lfnReadFileLimited, "Read a file only if it is at most N bytes. Returns a binary string or nil.");
    regDoc(L, "read_file_bytes", lfnReadFileBytes, "Read a byte range from a file. Returns bytes plus offset/size metadata.");
    regDoc(L, "read_file_slice", lfnReadFileSlice, "Read a [offset, offset+limit) line range from a file without slurping the whole file. Returns text plus line/truncation metadata.");
    regDoc(L, "file_write", lfnFileWrite, "Write text to a file (truncating). Creates parent directories if needed.");
    regFn(L, "file_write_secure", lfnFileWriteSecure);
    regFn(L, "file_try_lock", lfnFileTryLock);
    regFn(L, "file_write_atomic", lfnFileWriteAtomic);
    regDoc(L, "file_append", lfnFileAppend, "Append text to a file in 'ab' mode. Optional mode sets file permissions.");
    regDoc(L, "file_append_nosync", lfnFileAppendNosync, "Append text to a file without fsync. For scratch/spill files that need no durability.");
    regDoc(L, "tempfile_path", lfnTempfilePath, "Return a temp path under $TMPDIR, $TEMP, $TMP, or /tmp; POSIX creates it 0600.");
    regDoc(L, "random_bytes", lfnRandomBytes, "Return N bytes from the host secure random source, or nil plus an error.");
    regDoc(L, "current_date", lfnCurrentDate, "Return the current date as 'YYYY-MM-DD' in the host's local timezone.");
    regDoc(L, "cwd", lfnCwd, "Return the host process's current working directory.");
    regDoc(L, "parent_directory", lfnParentDirectory, "Return the parent directory of a path.");
    regDoc(L, "path_join", lfnPathJoin, "Join a base path and a name with the host's separator, normalizing duplicates.");
    regDoc(L, "path_expand", lfnPathExpand, "Expand leading '~' and '@' in a path, returning the absolute form.");
    regDoc(L, "path_resolve", lfnPathResolve, "Anchor a relative path at the current working directory; absolute paths pass through.");
    regDoc(L, "path_realpath", lfnPathRealpath, "Return the filesystem-canonical path, or nil when it cannot be resolved.");
    regDoc(L, "file_exists", lfnFileExists, "Return true when a path exists in the filesystem.");
    regDoc(L, "file_type", lfnFileType, "Return 'file', 'directory', 'other', or nil for the path's stat kind.");
    regDoc(L, "file_mode", lfnFileMode, "Return the path's permission bits as an integer, or nil on error/Windows.");
    regDoc(L, "file_chmod", lfnFileChmod, "Set a path's permission bits (masked to 0777); no-op false on Windows.");
    regDoc(L, "list_dir", lfnListDir, "Return an array of names in a directory, excluding '.' and '..'.");
    regDoc(L, "mkdir_p", lfnMkdirP, "Create a directory and any missing parents; succeeds if the path already exists.");
    regFn(L, "mkdir_parent", lfnMkdirParent);
    regDoc(L, "runtime_info", lfnRuntimeInfo, "Return a table describing compiled-in capabilities (TUI, ANSI, COLOR, REPL_EDITLINE).");
    regDoc(L, "cell_width", lfnCellWidth, "Return terminal display cell width for a Unicode codepoint.");
    regDoc(L, "vt_paste_is_safe", lfnVtPasteIsSafe, "Return true when paste data is safe per libghostty-vt paste validation.");
    regDoc(L, "tui_text_strip_ansi", lfnTuiTextStripAnsi, "Strip ANSI CSI/OSC terminal control sequences from text.");
    regDoc(L, "tui_text_visible_width", lfnTuiTextVisibleWidth, "Return terminal display cell width for UTF-8 text, ignoring ANSI control sequences.");
    regDoc(L, "tui_text_byte_index_for_width", lfnTuiTextByteIndexForWidth, "Return the byte length that fits within a terminal display cell width.");
    regDoc(L, "tui_text_pad_line", lfnTuiTextPadLine, "Pad text with spaces until it reaches a terminal display cell width.");
    regDoc(L, "tui_text_wrap_ansi", lfnTuiTextWrapAnsi, "Wrap styled terminal text to a display cell width while preserving SGR state.");
    regDoc(L, "time_ms", lfnTimeMs, "Return a wall-clock millisecond timestamp (gettimeofday); useful for timings, but not guaranteed monotonic across system clock adjustments.");
    regFn(L, "session_messages", lfnSessionMessages);
    regFn(L, "session_messages_from", lfnSessionMessagesFrom);
    regFn(L, "session_token_estimate_from", lfnSessionTokenEstimateFrom);
    regFn(L, "session_keep_recent_by_tokens", lfnSessionKeepRecentByTokens);
    regFn(L, "process_run", lfnProcessRun);
    regFn(L, "process_run_argv", lfnProcessRunArgv);
    regFn(L, "process_begin", lfnProcessBegin);
    regFn(L, "process_begin_argv", lfnProcessBeginArgv);
    if (build_options.enable_mcp) {
        regFn(L, "process_begin_stdio_argv", lfnProcessBeginStdioArgv);
        regFn(L, "process_write", lfnProcessWrite);
        regFn(L, "process_try_write", lfnProcessTryWrite);
        regFn(L, "process_close_stdin", lfnProcessCloseStdin);
        regFn(L, "process_terminate", lfnProcessTerminate);
    }
    regFn(L, "process_poll", lfnProcessPoll);
    regFn(L, "process_finish", lfnProcessFinish);
    regFn(L, "session_append", lfnSessionAppend);
    regFn(L, "session_clear", lfnSessionClear);
    regFn(L, "session_id", lfnSessionId);
    regFn(L, "session_parent_id", lfnSessionParentId);
    regFn(L, "session_path", lfnSessionPath);
    regFn(L, "session_set_id", lfnSessionSetId);
    regFn(L, "session_set_path", lfnSessionSetPath);
    regFn(L, "session_set_parent_id", lfnSessionSetParentId);
    regDoc(L, "is_aborted", lfnIsAborted, "Return true when Ctrl-C/Ctrl-G has fired; long-running Lua should poll this.");
    regFn(L, "abort_trigger", lfnAbortTrigger);
    regFn(L, "abort_reset", lfnAbortReset);
    regFn(L, "set_usage", lfnSetUsage);
    regDoc(L, "embedded_doc", lfnEmbeddedDoc, "Return the bytes of a doc embedded into the binary (e.g. 'README.md').");
    regDoc(L, "embedded_doc_names", lfnEmbeddedDocNames, "Return the array of names available to psi.embedded_doc.");
    regDoc(L, "embedded_source", lfnEmbeddedSource, "Return the raw Lua source of an embedded module (e.g. 'psi.render').");
    regFn(L, "embedded_source_names", lfnEmbeddedSourceNames);
    regDoc(L, "json_encode", lfnJsonEncode, "Encode a Lua value as JSON. Tables with string keys become objects; numeric become arrays.");
    regFn(L, "_json_session_index", lfnJsonSessionIndex);
    regDoc(L, "json_decode", lfnJsonDecode, "Decode JSON. Optional true preserves null as psi.json_null and object order. Invalid JSON raises an error.");
    regFn(L, "http_post", lfnHttpPost);
    regFn(L, "http_get", lfnHttpGet);
    regFn(L, "http_stream_begin", lfnHttpStreamBegin);
    regFn(L, "http_stream_poll", lfnHttpStreamPoll);
    regFn(L, "http_stream_finish", lfnHttpStreamFinish);
    regDoc(L, "tool_call", lfnToolCall, "Dispatch a tool through the full before/after hook chain. Prefer this over calling tool.impl directly, which skips hook processing.");
    regDoc(L, "readline", lfnReadline, "Prompt for one line of input via libedit (when REPL_EDITLINE=1) or fgets fallback. Returns nil on EOF.");
    regFn(L, "add_history", lfnAddHistory);
    regFn(L, "stdout_write", lfnStdoutWrite);
    regFn(L, "stdout_is_tty", lfnStdoutIsTty);
    regFn(L, "sleep_ms", lfnSleepMs);
    regFn(L, "host_tick", lfnHostTick);
    regFn(L, "tool_progress", lfnToolProgress);

    if (build_options.enable_tui) {
        regFn(L, "tui_size", lfnTuiSize);
        regFn(L, "tui_poll_key", lfnTuiPollKey);
        regFn(L, "tui_clear", lfnTuiClear);
        regFn(L, "tui_draw_line", lfnTuiDrawRawLine);
        regFn(L, "tui_draw_raw_line", lfnTuiDrawRawLine);
        regFn(L, "tui_render_frame", lfnTuiRenderFrame);
        regFn(L, "tui_render_lines", lfnTuiRenderLines);
        regFn(L, "tui_set_cursor", lfnTuiSetCursor);
        regFn(L, "tui_refresh", lfnTuiRefresh);
        regFn(L, "tui_suspend", lfnTuiSuspend);
        regFn(L, "tui_external_editor", lfnTuiExternalEditor);
        regFn(L, "tui_write", lfnTuiWrite);
        regFn(L, "tui_set_alt_screen_active", lfnTuiSetAltScreenActive);
        regFn(L, "tui_set_tick_handler", lfnTuiSetTickHandler);
        regFn(L, "tui_set_tool_progress_handler", lfnTuiSetToolProgressHandler);
    } else {
        regFn(L, "tui_size", lfnTuiUnavailable);
        regFn(L, "tui_poll_key", lfnTuiUnavailable);
        regFn(L, "tui_clear", lfnTuiUnavailable);
        regFn(L, "tui_draw_line", lfnTuiUnavailable);
        regFn(L, "tui_draw_raw_line", lfnTuiUnavailable);
        regFn(L, "tui_render_frame", lfnTuiUnavailable);
        regFn(L, "tui_render_lines", lfnTuiUnavailable);
        regFn(L, "tui_set_cursor", lfnTuiUnavailable);
        regFn(L, "tui_refresh", lfnTuiUnavailable);
        regFn(L, "tui_suspend", lfnTuiUnavailable);
        regFn(L, "tui_external_editor", lfnTuiUnavailable);
        regFn(L, "tui_write", lfnTuiUnavailable);
        regFn(L, "tui_set_alt_screen_active", lfnTuiUnavailable);
        regFn(L, "tui_set_tick_handler", lfnTuiUnavailable);
        regFn(L, "tui_set_tool_progress_handler", lfnTuiUnavailable);
    }

    c.lua_setglobal(L, "psi");
}

fn applyPackagePath(L: *lua.State, boot_file: [:0]const u8) void {
    if (boot_file.len == 0) return;
    const parent = parentDirectoryAlloc(boot_file) orelse return;
    defer alloc.free(parent);
    var buf: [4096]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/?.lua;{s}/?/init.lua", .{ parent, parent }) catch return;
    _ = c.lua_getglobal(L, "package");
    lua.pushSlice(L, path);
    c.lua_setfield(L, -2, "path");
    lua.pop(L, 1);
}

fn embeddedSearcher(L_opt: ?*lua.State) callconv(.c) c_int {
    const L = L_opt.?;
    const name = std.mem.span(c.luaL_checklstring(L, 1, null));
    if (embedded_data.findLuaBytecode(name)) |bc| {
        // Lua 5.5 "B" mode loads precompiled bytecode zero-copy from .rodata.
        if (lua.loadBufferMode(L, bc, name, "B") != lua.OK) {
            @branchHint(.cold);
            return c.lua_error(L);
        }
        return 1;
    }
    if (embedded_data.findLua(name)) |content| {
        if (lua.loadBuffer(L, content, name) != lua.OK) {
            @branchHint(.cold);
            return c.lua_error(L);
        }
        return 1;
    }
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "\n\tno embedded psi module '{s}'", .{name}) catch "\n\tno embedded psi module";
    lua.pushSlice(L, msg);
    return 1;
}

fn registerEmbeddedSearcher(L: *lua.State) void {
    _ = c.lua_getglobal(L, "package");
    _ = c.lua_getfield(L, -1, "searchers");
    const n: lua.Integer = @intCast(c.lua_rawlen(L, -1));
    var i: lua.Integer = n;
    while (i >= 2) : (i -= 1) {
        _ = c.lua_rawgeti(L, -1, i);
        c.lua_rawseti(L, -2, i + 1);
    }
    lua.pushCFunction(L, embeddedSearcher);
    c.lua_rawseti(L, -2, 2);
    lua.pop(L, 2);
}

test "path helpers match POSIX semantics" {
    const joined = pathJoinAlloc("/tmp/a", "b.txt").?;
    defer alloc.free(joined);
    try std.testing.expectEqualStrings("/tmp/a/b.txt", joined);

    const parent = parentDirectoryAlloc("/tmp/a/b.txt").?;
    defer alloc.free(parent);
    try std.testing.expectEqualStrings("/tmp/a", parent);
}
