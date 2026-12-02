const std = @import("std");
const posix = std.posix;
const build_options = @import("build_options");
const AbortSignal = @import("abort.zig").AbortSignal;

pub const OUTPUT_MAX_BYTES: usize = 262144;
pub const ABORT_EXIT_STATUS: i32 = 130;
const ABORT_WAIT_LIMIT_MS: i32 = 1500;
const ABORT_ESCALATE_MS: i32 = 500;
const READ_CHUNK: usize = 4096;
const DRAIN_MAX_BYTES: usize = 64 * 1024;
const POLL_DELAY_MS: i32 = 20;
const MS_TO_NS: i64 = 1_000_000;
const POLL_DELAY_NS: i64 = POLL_DELAY_MS * MS_TO_NS;

extern "c" fn setpgid(pid: std.c.pid_t, pgid: std.c.pid_t) c_int;
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn waitpid(pid: std.c.pid_t, status: ?*c_int, options: c_int) std.c.pid_t;
extern "c" fn nanosleep(req: *const std.c.timespec, rem: ?*std.c.timespec) c_int;
extern "c" fn fork() std.c.pid_t;
extern "c" fn pipe(fds: *[2]c_int) c_int;
extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
extern "c" fn _exit(status: c_int) noreturn;

fn emptySigset() std.c.sigset_t {
    var mask: std.c.sigset_t = undefined;
    _ = std.c.sigemptyset(&mask);
    return mask;
}

fn killSig(pid: std.c.pid_t, sig: std.c.SIG) void {
    _ = std.c.kill(pid, sig);
}

fn sleepNs(ns: i64) void {
    const req: std.c.timespec = .{
        .sec = @intCast(@divTrunc(ns, 1_000_000_000)),
        .nsec = @intCast(@rem(ns, 1_000_000_000)),
    };
    _ = nanosleep(&req, null);
}

fn setNonBlock(fd: c_int) void {
    const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
    if (flags >= 0) {
        const o_nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
        _ = std.c.fcntl(fd, std.c.F.SETFL, flags | o_nonblock);
    }
}

pub const ProcessResult = struct {
    output: []u8,
    exit_status: i32,
    truncated: bool,

    pub fn deinit(self: *ProcessResult, alloc: std.mem.Allocator) void {
        alloc.free(self.output);
    }
};

pub const PollResult = union(enum) {
    chunk: []u8,
    timeout,
    done,
    err,
};

pub const ProcessHandle = struct {
    alloc: std.mem.Allocator,
    child_pid: std.c.pid_t,
    pipe_fd: c_int,
    stdin_fd: c_int,
    aborted: bool = false,
    eof_seen: bool = false,
    reaped: bool = false,
    wait_status: c_int = 0,
    output: std.ArrayList(u8) = .empty,
    truncated: bool = false,
    abort_signal: ?*const AbortSignal = null,

    pub fn beginExec(
        alloc: std.mem.Allocator,
        argv: []const [:0]const u8,
        abort_signal: ?*const AbortSignal,
        use_stdin_pipe: bool,
        protocol_stdout: bool,
        env_pairs: ?[]const [:0]const u8,
    ) !*ProcessHandle {
        if (argv.len == 0) return error.InvalidArgv;

        // Build NULL-terminated argv pointer array before fork so child does zero allocations.
        const c_argv = try alloc.allocSentinel(?[*:0]const u8, argv.len, null);
        defer alloc.free(c_argv);
        for (argv, 0..) |arg, i| {
            c_argv[i] = arg.ptr;
        }

        var pipe_fds: [2]c_int = .{ -1, -1 };
        var stdin_fds: [2]c_int = .{ -1, -1 };

        if (pipe(&pipe_fds) != 0) return error.PipeFailed;
        errdefer {
            _ = std.c.close(pipe_fds[0]);
            _ = std.c.close(pipe_fds[1]);
        }

        if (use_stdin_pipe) {
            if (pipe(&stdin_fds) != 0) return error.PipeFailed;
        }
        errdefer {
            if (stdin_fds[0] >= 0) _ = std.c.close(stdin_fds[0]);
            if (stdin_fds[1] >= 0) _ = std.c.close(stdin_fds[1]);
        }

        const child_pid = fork();
        if (child_pid < 0) return error.ForkFailed;

        if (child_pid == 0) {
            _ = setpgid(0, 0);
            var sa_dfl: std.c.Sigaction = .{
                .handler = .{ .handler = std.c.SIG.DFL },
                .mask = emptySigset(),
                .flags = 0,
            };
            _ = std.c.sigaction(std.c.SIG.PIPE, &sa_dfl, null);

            if (std.c.close(pipe_fds[0]) != 0) _exit(127);
            if (stdin_fds[1] >= 0 and std.c.close(stdin_fds[1]) != 0) _exit(127);

            if (use_stdin_pipe) {
                if (dup2(stdin_fds[0], 0) < 0) _exit(127);
                if (stdin_fds[0] > 2 and std.c.close(stdin_fds[0]) != 0) _exit(127);
            } else {
                const devnull = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
                if (devnull < 0) _exit(127);
                if (dup2(devnull, 0) < 0) _exit(127);
                if (devnull > 2 and std.c.close(devnull) != 0) _exit(127);
            }

            if (dup2(pipe_fds[1], 1) < 0) _exit(127);
            if (protocol_stdout) {
                const devnull = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0));
                if (devnull < 0) _exit(127);
                if (dup2(devnull, 2) < 0) _exit(127);
                if (devnull > 2 and std.c.close(devnull) != 0) _exit(127);
            } else {
                if (dup2(pipe_fds[1], 2) < 0) _exit(127);
            }
            if (std.c.close(pipe_fds[1]) != 0) _exit(127);

            if (env_pairs) |pairs| {
                for (pairs) |pair| {
                    if (std.mem.indexOfScalar(u8, pair, '=')) |eq| {
                        if (eq > 0 and eq < 256) {
                            var key_buf: [256]u8 = undefined;
                            @memcpy(key_buf[0..eq], pair[0..eq]);
                            key_buf[eq] = 0;
                            const val_ptr: [*:0]const u8 = @ptrCast(pair.ptr + eq + 1);
                            _ = setenv(@ptrCast(&key_buf), val_ptr, 1);
                        }
                    }
                }
            }

            _ = execvp(argv[0].ptr, c_argv.ptr);
            _exit(127);
        }

        _ = std.c.close(pipe_fds[1]);
        if (stdin_fds[0] >= 0) _ = std.c.close(stdin_fds[0]);
        setNonBlock(pipe_fds[0]);
        if (stdin_fds[1] >= 0) setNonBlock(stdin_fds[1]);

        _ = setpgid(child_pid, child_pid);

        const h = alloc.create(ProcessHandle) catch |e| {
            _ = std.c.close(pipe_fds[0]);
            if (stdin_fds[1] >= 0) _ = std.c.close(stdin_fds[1]);
            killSig(-child_pid, std.c.SIG.TERM);
            _ = waitpid(child_pid, null, 0);
            return e;
        };
        h.* = .{
            .alloc = alloc,
            .child_pid = child_pid,
            .pipe_fd = pipe_fds[0],
            .stdin_fd = stdin_fds[1],
            .abort_signal = abort_signal,
        };
        return h;
    }

    pub fn beginShell(alloc: std.mem.Allocator, command: [:0]const u8, abort_signal: ?*const AbortSignal) !*ProcessHandle {
        const argv = [_][:0]const u8{ "sh", "-lc", command };
        return beginExec(alloc, &argv, abort_signal, false, false, null);
    }

    pub fn beginArgv(alloc: std.mem.Allocator, argv: []const [:0]const u8, abort_signal: ?*const AbortSignal) !*ProcessHandle {
        return beginExec(alloc, argv, abort_signal, false, false, null);
    }

    pub fn beginStdioArgv(
        alloc: std.mem.Allocator,
        argv: []const [:0]const u8,
        env_pairs: ?[]const [:0]const u8,
        abort_signal: ?*const AbortSignal,
    ) !*ProcessHandle {
        if (!build_options.enable_mcp) return error.Disabled;
        return beginExec(alloc, argv, abort_signal, true, true, env_pairs);
    }

    pub fn writeAll(self: *ProcessHandle, data: []const u8) !void {
        if (!build_options.enable_mcp) return error.Disabled;
        if (self.stdin_fd < 0) return error.StdinClosed;

        var ignore_pipe: std.c.Sigaction = .{
            .handler = .{ .handler = std.c.SIG.IGN },
            .mask = emptySigset(),
            .flags = 0,
        };
        var old_pipe: std.c.Sigaction = undefined;
        const have_old = std.c.sigaction(std.c.SIG.PIPE, &ignore_pipe, &old_pipe) == 0;
        defer if (have_old) {
            _ = std.c.sigaction(std.c.SIG.PIPE, &old_pipe, null);
        };

        var written: usize = 0;
        while (written < data.len) {
            if (AbortSignal.isTriggered(self.abort_signal) and !self.aborted) {
                self.aborted = true;
                killSig(-self.child_pid, std.c.SIG.TERM);
                return error.Aborted;
            }
            const n = std.c.write(self.stdin_fd, data.ptr + written, data.len - written);
            if (n > 0) {
                written += @intCast(n);
                continue;
            }
            const err = std.c._errno().*;
            if (n < 0 and err == @intFromEnum(std.c.E.INTR)) continue;
            if (n < 0 and err == @intFromEnum(std.c.E.AGAIN)) {
                sleepNs(POLL_DELAY_NS);
                continue;
            }
            return error.WriteFailed;
        }
    }

    pub fn tryWrite(self: *ProcessHandle, data: []const u8) !usize {
        if (!build_options.enable_mcp) return error.Disabled;
        if (self.stdin_fd < 0) return error.StdinClosed;
        if (data.len == 0) return 0;

        if (AbortSignal.isTriggered(self.abort_signal) and !self.aborted) {
            self.aborted = true;
            killSig(-self.child_pid, std.c.SIG.TERM);
            return error.Aborted;
        }

        var ignore_pipe: std.c.Sigaction = .{
            .handler = .{ .handler = std.c.SIG.IGN },
            .mask = emptySigset(),
            .flags = 0,
        };
        var old_pipe: std.c.Sigaction = undefined;
        const have_old = std.c.sigaction(std.c.SIG.PIPE, &ignore_pipe, &old_pipe) == 0;
        defer if (have_old) {
            _ = std.c.sigaction(std.c.SIG.PIPE, &old_pipe, null);
        };

        const n = std.c.write(self.stdin_fd, data.ptr, data.len);
        if (n > 0) return @intCast(n);
        const err = std.c._errno().*;
        if (n < 0 and (err == @intFromEnum(std.c.E.AGAIN) or err == @intFromEnum(std.c.E.INTR))) {
            return 0;
        }
        return error.WriteFailed;
    }

    pub fn closeStdin(self: *ProcessHandle) void {
        if (self.stdin_fd >= 0) {
            _ = std.c.close(self.stdin_fd);
            self.stdin_fd = -1;
        }
    }

    pub fn terminate(self: *ProcessHandle) void {
        self.closeStdin();
        if (!self.reaped) {
            self.aborted = true;
            killSig(-self.child_pid, std.c.SIG.TERM);
        }
    }

    fn tryReap(self: *ProcessHandle) bool {
        if (self.reaped) return true;
        const r = waitpid(self.child_pid, &self.wait_status, std.c.W.NOHANG);
        if (r == self.child_pid or r < 0) {
            self.reaped = true;
            return true;
        }
        return false;
    }

    pub fn poll(self: *ProcessHandle, timeout_ms: i32, want_chunk: bool) PollResult {
        if (AbortSignal.isTriggered(self.abort_signal) and !self.aborted) {
            self.aborted = true;
            killSig(-self.child_pid, std.c.SIG.TERM);
        }

        var read_buf: [READ_CHUNK]u8 = undefined;
        var total_waited_ns: i64 = 0;
        const max_wait_ns: i64 = if (timeout_ms > 0) @as(i64, timeout_ms) * MS_TO_NS else 0;

        while (true) {
            var n = std.c.read(self.pipe_fd, &read_buf, read_buf.len);
            if (n > 0) {
                var acc: std.ArrayList(u8) = .empty;
                if (want_chunk) {
                    acc.ensureTotalCapacity(self.alloc, READ_CHUNK) catch return .err;
                }
                var drained: usize = 0;

                while (true) {
                    const read_size: usize = @intCast(n);
                    const slice = read_buf[0..read_size];
                    if (want_chunk) {
                        acc.appendSlice(self.alloc, slice) catch {
                            acc.deinit(self.alloc);
                            return .err;
                        };
                    }
                    if (self.output.items.len < OUTPUT_MAX_BYTES) {
                        const remain = OUTPUT_MAX_BYTES - self.output.items.len;
                        const to_copy = @min(read_size, remain);
                        if (read_size > remain) self.truncated = true;
                        self.output.appendSlice(self.alloc, slice[0..to_copy]) catch {};
                    } else {
                        self.truncated = true;
                    }
                    drained += read_size;
                    if (drained >= DRAIN_MAX_BYTES) break;
                    n = std.c.read(self.pipe_fd, &read_buf, read_buf.len);
                    if (n <= 0) break;
                }

                if (want_chunk) {
                    const owned = acc.toOwnedSlice(self.alloc) catch {
                        acc.deinit(self.alloc);
                        return .err;
                    };
                    return .{ .chunk = owned };
                } else {
                    return .{ .chunk = &.{} };
                }
            }

            if (n == 0) {
                self.eof_seen = true;
                return .done;
            }

            const err = std.c._errno().*;
            if (err == @intFromEnum(std.c.E.AGAIN) or err == @intFromEnum(std.c.E.INTR)) {
                if (self.tryReap()) {
                    self.eof_seen = true;
                    return .done;
                }
                if (self.aborted) {
                    self.eof_seen = true;
                    return .done;
                }
                if (timeout_ms <= 0) return .timeout;

                const rem_ms = @divTrunc(max_wait_ns - total_waited_ns, MS_TO_NS);
                const step_ms: i32 = @intCast(@min(@as(i64, POLL_DELAY_MS), rem_ms));
                if (step_ms <= 0) return .timeout;

                var pfd = [1]std.c.pollfd{.{
                    .fd = self.pipe_fd,
                    .events = std.c.POLL.IN,
                    .revents = 0,
                }};
                _ = std.c.poll(&pfd, 1, step_ms);
                total_waited_ns += @as(i64, step_ms) * MS_TO_NS;

                if (AbortSignal.isTriggered(self.abort_signal) and !self.aborted) {
                    self.aborted = true;
                    killSig(-self.child_pid, std.c.SIG.TERM);
                }
                continue;
            }

            self.eof_seen = true;
            return .done;
        }
    }

    pub fn finish(self: *ProcessHandle) ProcessResult {
        const alloc = self.alloc;
        self.closeStdin();
        if (self.pipe_fd >= 0) {
            _ = std.c.close(self.pipe_fd);
            self.pipe_fd = -1;
        }

        if (!self.reaped) {
            var waited_ms: i32 = 0;
            var sigkilled = false;
            while (true) {
                const r = waitpid(self.child_pid, &self.wait_status, std.c.W.NOHANG);
                if (r == self.child_pid or r < 0) {
                    self.reaped = true;
                    break;
                }
                if (!self.aborted and AbortSignal.isTriggered(self.abort_signal)) {
                    self.aborted = true;
                    killSig(-self.child_pid, std.c.SIG.TERM);
                }
                if (self.aborted) {
                    if (!sigkilled and waited_ms >= ABORT_ESCALATE_MS) {
                        killSig(-self.child_pid, std.c.SIG.KILL);
                        sigkilled = true;
                    }
                    if (waited_ms >= ABORT_WAIT_LIMIT_MS) {
                        _ = waitpid(self.child_pid, &self.wait_status, 0);
                        self.reaped = true;
                        break;
                    }
                }
                sleepNs(POLL_DELAY_NS);
                waited_ms += POLL_DELAY_MS;
            }
        }

        const exit_status: i32 = if (self.aborted)
            ABORT_EXIT_STATUS
        else if (std.c.W.IFEXITED(@intCast(self.wait_status)))
            @intCast(std.c.W.EXITSTATUS(@intCast(self.wait_status)))
        else if (std.c.W.IFSIGNALED(@intCast(self.wait_status)))
            128 + @as(i32, @intCast(@intFromEnum(std.c.W.TERMSIG(@intCast(self.wait_status)))))
        else
            -1;

        const out_slice: []u8 = self.output.toOwnedSlice(alloc) catch &.{};
        const truncated = self.truncated;
        alloc.destroy(self);
        return .{
            .output = out_slice,
            .exit_status = exit_status,
            .truncated = truncated,
        };
    }
};

pub const ProgressFn = *const fn (userdata: ?*anyopaque, chunk: []const u8) void;

pub fn runShell(
    alloc: std.mem.Allocator,
    command: [:0]const u8,
    on_chunk: ?ProgressFn,
    userdata: ?*anyopaque,
    abort_signal: ?*const AbortSignal,
) !ProcessResult {
    const h = try ProcessHandle.beginShell(alloc, command, abort_signal);
    while (true) {
        switch (h.poll(POLL_DELAY_MS, on_chunk != null)) {
            .chunk => |chunk| {
                if (on_chunk) |cb| cb(userdata, chunk);
                if (on_chunk != null) alloc.free(chunk);
            },
            .timeout => {},
            .done, .err => break,
        }
    }
    return h.finish();
}

pub fn runArgv(
    alloc: std.mem.Allocator,
    argv: []const [:0]const u8,
    abort_signal: ?*const AbortSignal,
) !ProcessResult {
    const h = try ProcessHandle.beginArgv(alloc, argv, abort_signal);
    while (true) {
        switch (h.poll(POLL_DELAY_MS, false)) {
            .chunk, .timeout => {},
            .done, .err => break,
        }
    }
    return h.finish();
}

test "ProcessHandle runs shell echo" {
    var res = try runShell(std.testing.allocator, "printf 'hello-zig'", null, null, null);
    defer res.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(i32, 0), res.exit_status);
    try std.testing.expectEqualStrings("hello-zig", res.output);
    try std.testing.expect(!res.truncated);
}
