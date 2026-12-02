const std = @import("std");
const build_options = @import("build_options");
const cli = @import("cli.zig");
const AbortSignal = @import("abort.zig").AbortSignal;
const Session = @import("session.zig").Session;
const Vm = @import("vm.zig").Vm;
const tui = @import("tui.zig");

extern "c" fn isatty(fd: c_int) c_int;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

var g_cli_abort: ?*AbortSignal = null;
var g_prev_sigint: std.c.Sigaction = undefined;
var g_sigint_installed: bool = false;

fn sigintHandler(_: std.c.SIG) callconv(.c) void {
    if (g_cli_abort) |sig| {
        sig.trigger();
    }
}

fn installSigint(sig: *AbortSignal) void {
    g_cli_abort = sig;
    var mask: std.c.sigset_t = undefined;
    _ = std.c.sigemptyset(&mask);
    var sa: std.c.Sigaction = .{
        .handler = .{ .handler = sigintHandler },
        .mask = mask,
        .flags = 0, // No SA_RESTART so blocking syscalls return EINTR
    };
    if (std.c.sigaction(std.c.SIG.INT, &sa, &g_prev_sigint) == 0) {
        g_sigint_installed = true;
    }
}

fn restoreSigint() void {
    if (g_sigint_installed) {
        _ = std.c.sigaction(std.c.SIG.INT, &g_prev_sigint, null);
        g_sigint_installed = false;
    }
    g_cli_abort = null;
}

fn envFalsey(name: [:0]const u8) bool {
    const raw = getenv(name.ptr) orelse return false;
    const val = std.mem.span(raw);
    return std.mem.eql(u8, val, "0") or
        std.ascii.eqlIgnoreCase(val, "off") or
        std.ascii.eqlIgnoreCase(val, "false") or
        std.ascii.eqlIgnoreCase(val, "no");
}

fn envWindowsAnsiAllowed() bool {
    const os_raw = getenv("OS") orelse return true;
    if (!std.mem.eql(u8, std.mem.span(os_raw), "Windows_NT")) return true;
    return !envFalsey("PSI_ANSI");
}

fn runCliMode(options: *const cli.CliOptions) u8 {
    const mode_name = options.mode.luaName() orelse return 1;
    var session = Session.init(std.heap.c_allocator);
    defer session.deinit();

    const interactive = options.mode == .repl and
        isatty(std.posix.STDIN_FILENO) != 0 and
        isatty(std.posix.STDOUT_FILENO) != 0;

    var vm: Vm = .{};
    vm.init(options.boot_file, options.load_extensions, interactive, options.trust_override) catch return 1;
    defer vm.deinit();

    vm.bindSession(&session);

    var abort_sig = AbortSignal.init();
    vm.host.abort_signal = &abort_sig;
    installSigint(&abort_sig);
    defer restoreSigint();

    return if (vm.runLuaMode(mode_name, options)) 0 else 1;
}

fn runTuiMode(options: *const cli.CliOptions) u8 {
    if (!build_options.enable_tui) {
        const msg = "TUI mode is not compiled in\n";
        _ = std.c.write(std.posix.STDERR_FILENO, msg.ptr, msg.len);
        return 1;
    }

    if (!envWindowsAnsiAllowed()) {
        const msg = "psi: ANSI/TUI disabled by PSI_ANSI=0; starting --repl instead\n";
        _ = std.c.write(std.posix.STDERR_FILENO, msg.ptr, msg.len);
        var fallback = options.*;
        fallback.mode = .repl;
        return runCliMode(&fallback);
    }

    if (isatty(std.posix.STDIN_FILENO) == 0 or isatty(std.posix.STDOUT_FILENO) == 0) {
        const msg = "TUI mode requires a terminal\n";
        _ = std.c.write(std.posix.STDERR_FILENO, msg.ptr, msg.len);
        return 1;
    }

    var session = Session.init(std.heap.c_allocator);
    defer session.deinit();

    var vm: Vm = .{};
    vm.init(options.boot_file, options.load_extensions, true, options.trust_override) catch return 1;
    defer vm.deinit();

    vm.bindSession(&session);
    var abort_sig = AbortSignal.init();
    vm.host.abort_signal = &abort_sig;

    if (!tui.beginTuiOwnership()) return 1;
    vm.setTuiActive(true);
    const ok = vm.runLuaMode("tui", options);
    vm.setTuiActive(false);
    tui.endTuiOwnership();

    if (!options.no_session) {
        tui.printResumeCommand(&session);
    }
    return if (ok) 0 else 1;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const raw_args = init.args.vector;
    const alloc = std.heap.c_allocator;
    const argv = alloc.alloc([:0]const u8, raw_args.len) catch return 1;
    defer alloc.free(argv);
    for (raw_args, 0..) |ptr, i| {
        argv[i] = std.mem.span(ptr);
    }

    const prog_name: []const u8 = if (argv.len > 0) argv[0] else "psi";
    const options = cli.parse(argv) catch {
        cli.printUsage(prog_name);
        return 1;
    };

    return switch (options.mode) {
        .help => blk: {
            cli.printUsage(prog_name);
            break :blk 0;
        },
        .version => blk: {
            const ver = build_options.version ++ "\n";
            _ = std.c.write(std.posix.STDOUT_FILENO, ver.ptr, ver.len);
            break :blk 0;
        },
        .tui => runTuiMode(&options),
        .print, .eval, .repl, .system_prompt, .agent, .compact => runCliMode(&options),
    };
}

test {
    _ = @import("abort.zig");
    _ = @import("cli.zig");
    _ = @import("session.zig");
    _ = @import("process.zig");
    _ = @import("json.zig");
    _ = @import("vt_text.zig");
    _ = @import("tui.zig");
    _ = @import("line_edit.zig");
    _ = @import("vm.zig");
}
