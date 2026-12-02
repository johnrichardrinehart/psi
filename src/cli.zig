const std = @import("std");
const build_options = @import("build_options");

pub const CliMode = enum {
    help,
    version,
    print,
    eval,
    repl,
    system_prompt,
    agent,
    compact,
    tui,

    pub fn luaName(self: CliMode) ?[:0]const u8 {
        return switch (self) {
            .print => "print",
            .eval => "eval",
            .repl => "repl",
            .system_prompt => "system-prompt",
            .agent => "agent",
            .compact => "compact",
            .tui => "tui",
            .help, .version => null,
        };
    }
};

pub const CliOptions = struct {
    mode: CliMode = if (build_options.enable_tui) .tui else .repl,
    payload: ?[:0]const u8 = null,
    boot_file: [:0]const u8 = build_options.lua_boot_file,
    session_file: ?[:0]const u8 = null,
    model: ?[:0]const u8 = null,
    thinking_level: ?[:0]const u8 = null,
    layout_mode: ?[:0]const u8 = null,
    prompt_template_file: ?[:0]const u8 = null,
    max_tokens: i64 = 0,
    keep_recent: i64 = 12,
    resume_session: bool = false,
    continue_recent: bool = false,
    no_session: bool = false,
    load_extensions: bool = true,
    no_context_files: bool = false,
    no_prompt_templates: bool = false,
    /// -1: default/store, 0: --no-trust, 1: --trust
    trust_override: i32 = -1,
};

fn isValidThinking(level: []const u8) bool {
    const valid = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };
    for (valid) |v| {
        if (std.mem.eql(u8, level, v)) return true;
    }
    return false;
}

fn writeErr(msg: []const u8) void {
    _ = std.c.write(std.posix.STDERR_FILENO, msg.ptr, msg.len);
}

fn writeOut(msg: []const u8) void {
    _ = std.c.write(std.posix.STDOUT_FILENO, msg.ptr, msg.len);
}

fn parseInt64(s: []const u8) ?i64 {
    if (s.len == 0) return null;
    return std.fmt.parseInt(i64, s, 10) catch null;
}

const LongSplit = struct { name: []const u8, val: ?[:0]const u8 };

fn splitLongEq(arg: [:0]const u8) LongSplit {
    if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
        return .{ .name = arg[0..eq], .val = arg[eq + 1 ..] };
    }
    return .{ .name = arg, .val = null };
}

pub fn parse(argv: []const [:0]const u8) !CliOptions {
    var opts: CliOptions = .{};

    var saw_help = false;
    var saw_version = false;
    var primary_modes: usize = 0;
    var saw_trust = false;
    var saw_no_trust = false;
    var saw_max_tokens = false;

    // Track per-flag counts to reject duplicate single-occurrence options cleanly if needed,
    // while preserving argtable3 behavior (last or single).
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const raw = argv[i];

        // Aliases normalized exactly like src/runtime/cli.c
        const normalized_name: []const u8 = blk: {
            if (std.mem.eql(u8, raw, "--approve")) break :blk "--trust";
            if (std.mem.eql(u8, raw, "--no-approve") or std.mem.eql(u8, raw, "-na")) break :blk "--no-trust";
            if (std.mem.eql(u8, raw, "-ne")) break :blk "--no-extensions";
            if (std.mem.eql(u8, raw, "-nc")) break :blk "--no-context-files";
            if (std.mem.eql(u8, raw, "-np")) break :blk "--no-prompt-templates";
            break :blk raw;
        };

        // Handle --compact without N (or followed by another option starting with '-')
        if (std.mem.eql(u8, normalized_name, "--compact")) {
            primary_modes += 1;
            opts.mode = .compact;
            if (i + 1 < argv.len and argv[i + 1].len > 0 and argv[i + 1][0] != '-') {
                i += 1;
                opts.keep_recent = parseInt64(argv[i]) orelse {
                    writeErr("invalid value for --compact\n");
                    return error.InvalidArgs;
                };
            } else {
                opts.keep_recent = 12;
            }
            continue;
        }

        // Long options (--foo or --foo=bar)
        if (std.mem.startsWith(u8, normalized_name, "--")) {
            const parts: LongSplit = if (normalized_name.ptr == raw.ptr) splitLongEq(raw) else .{ .name = normalized_name, .val = null };
            const name = parts.name;
            const eq_val = parts.val;

            if (std.mem.eql(u8, name, "--help") and eq_val == null) {
                saw_help = true;
            } else if (std.mem.eql(u8, name, "--version") and eq_val == null) {
                saw_version = true;
            } else if (std.mem.eql(u8, name, "--tui") and eq_val == null) {
                primary_modes += 1;
                opts.mode = .tui;
            } else if (std.mem.eql(u8, name, "--repl") and eq_val == null) {
                primary_modes += 1;
                opts.mode = .repl;
            } else if (std.mem.eql(u8, name, "--system-prompt") and eq_val == null) {
                primary_modes += 1;
                opts.mode = .system_prompt;
            } else if (std.mem.eql(u8, name, "--no-session") and eq_val == null) {
                opts.no_session = true;
            } else if (std.mem.eql(u8, name, "--resume") and eq_val == null) {
                opts.resume_session = true;
            } else if (std.mem.eql(u8, name, "--continue") and eq_val == null) {
                opts.continue_recent = true;
            } else if (std.mem.eql(u8, name, "--chat") and eq_val == null) {
                opts.layout_mode = "chat";
            } else if (std.mem.eql(u8, name, "--no-extensions") and eq_val == null) {
                opts.load_extensions = false;
            } else if (std.mem.eql(u8, name, "--no-context-files") and eq_val == null) {
                opts.no_context_files = true;
            } else if (std.mem.eql(u8, name, "--no-prompt-templates") and eq_val == null) {
                opts.no_prompt_templates = true;
            } else if (std.mem.eql(u8, name, "--trust") and eq_val == null) {
                saw_trust = true;
            } else if (std.mem.eql(u8, name, "--no-trust") and eq_val == null) {
                saw_no_trust = true;
            } else if (std.mem.eql(u8, name, "--print")) {
                const val = eq_val orelse blk: {
                    if (i + 1 >= argv.len) {
                        writeErr("missing argument for --print\n");
                        return error.InvalidArgs;
                    }
                    i += 1;
                    break :blk argv[i];
                };
                primary_modes += 1;
                opts.mode = .print;
                opts.payload = val;
            } else if (std.mem.eql(u8, name, "--eval")) {
                const val = eq_val orelse blk: {
                    if (i + 1 >= argv.len) {
                        writeErr("missing argument for --eval\n");
                        return error.InvalidArgs;
                    }
                    i += 1;
                    break :blk argv[i];
                };
                primary_modes += 1;
                opts.mode = .eval;
                opts.payload = val;
            } else if (std.mem.eql(u8, name, "--boot")) {
                const val = eq_val orelse blk: {
                    if (i + 1 >= argv.len) {
                        writeErr("missing argument for --boot\n");
                        return error.InvalidArgs;
                    }
                    i += 1;
                    break :blk argv[i];
                };
                opts.boot_file = val;
            } else if (std.mem.eql(u8, name, "--agent")) {
                const val = eq_val orelse blk: {
                    if (i + 1 >= argv.len) {
                        writeErr("missing argument for --agent\n");
                        return error.InvalidArgs;
                    }
                    i += 1;
                    break :blk argv[i];
                };
                primary_modes += 1;
                opts.mode = .agent;
                opts.payload = val;
            } else if (std.mem.eql(u8, name, "--model")) {
                const val = eq_val orelse blk: {
                    if (i + 1 >= argv.len) {
                        writeErr("missing argument for --model\n");
                        return error.InvalidArgs;
                    }
                    i += 1;
                    break :blk argv[i];
                };
                opts.model = val;
            } else if (std.mem.eql(u8, name, "--thinking")) {
                const val = eq_val orelse blk: {
                    if (i + 1 >= argv.len) {
                        writeErr("missing argument for --thinking\n");
                        return error.InvalidArgs;
                    }
                    i += 1;
                    break :blk argv[i];
                };
                opts.thinking_level = val;
            } else if (std.mem.eql(u8, name, "--max-tokens")) {
                const val = eq_val orelse blk: {
                    if (i + 1 >= argv.len) {
                        writeErr("missing argument for --max-tokens\n");
                        return error.InvalidArgs;
                    }
                    i += 1;
                    break :blk argv[i];
                };
                saw_max_tokens = true;
                opts.max_tokens = parseInt64(val) orelse {
                    writeErr("invalid value for --max-tokens\n");
                    return error.InvalidArgs;
                };
            } else if (std.mem.eql(u8, name, "--compact")) {
                const val = eq_val orelse "12";
                primary_modes += 1;
                opts.mode = .compact;
                opts.keep_recent = parseInt64(val) orelse {
                    writeErr("invalid value for --compact\n");
                    return error.InvalidArgs;
                };
            } else if (std.mem.eql(u8, name, "--session")) {
                const val = eq_val orelse blk: {
                    if (i + 1 >= argv.len) {
                        writeErr("missing argument for --session\n");
                        return error.InvalidArgs;
                    }
                    i += 1;
                    break :blk argv[i];
                };
                opts.session_file = val;
            } else if (std.mem.eql(u8, name, "--prompt-template")) {
                const val = eq_val orelse blk: {
                    if (i + 1 >= argv.len) {
                        writeErr("missing argument for --prompt-template\n");
                        return error.InvalidArgs;
                    }
                    i += 1;
                    break :blk argv[i];
                };
                opts.prompt_template_file = val;
            } else {
                var buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "invalid option \"{s}\"\n", .{raw}) catch "invalid option\n";
                writeErr(msg);
                return error.InvalidArgs;
            }
            continue;
        }

        // Short literal flags (-h, -v, -r, -c, -a, or bundled e.g. -ra)
        if (raw.len >= 2 and raw[0] == '-') {
            for (raw[1..]) |ch| {
                switch (ch) {
                    'h' => saw_help = true,
                    'v' => saw_version = true,
                    'r' => opts.resume_session = true,
                    'c' => opts.continue_recent = true,
                    'a' => saw_trust = true,
                    else => {
                        var buf: [128]u8 = undefined;
                        const msg = std.fmt.bufPrint(&buf, "invalid option \"-{c}\"\n", .{ch}) catch "invalid option\n";
                        writeErr(msg);
                        return error.InvalidArgs;
                    },
                }
            }
            continue;
        }

        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "unexpected argument \"{s}\"\n", .{raw}) catch "unexpected argument\n";
        writeErr(msg);
        return error.InvalidArgs;
    }

    if (saw_help) {
        opts.mode = .help;
        return opts;
    }
    if (saw_version) {
        opts.mode = .version;
        return opts;
    }

    if (primary_modes > 1) {
        writeErr("choose only one primary mode flag\n");
        return error.InvalidArgs;
    }

    // Like Pi, in-memory startup takes precedence over session selectors.
    if (opts.no_session) {
        opts.resume_session = false;
        opts.continue_recent = false;
        opts.session_file = null;
    }
    if (opts.resume_session and opts.continue_recent) {
        writeErr("--resume and --continue are mutually exclusive\n");
        return error.InvalidArgs;
    }
    if (saw_trust and saw_no_trust) {
        writeErr("--trust and --no-trust are mutually exclusive\n");
        return error.InvalidArgs;
    }
    if (saw_trust) opts.trust_override = 1;
    if (saw_no_trust) opts.trust_override = 0;

    if (opts.thinking_level) |lvl| {
        if (!isValidThinking(lvl)) {
            writeErr("invalid value for --thinking\n");
            return error.InvalidArgs;
        }
    }
    if (saw_max_tokens and opts.max_tokens <= 0) {
        writeErr("invalid value for --max-tokens\n");
        return error.InvalidArgs;
    }
    if (opts.keep_recent < 0) {
        writeErr("invalid value for --compact\n");
        return error.InvalidArgs;
    }

    return opts;
}

pub fn printUsage(program_name: []const u8) void {
    @branchHint(.cold);
    var buf: [512]u8 = undefined;
    const hdr = std.fmt.bufPrint(
        &buf,
        "usage: {s} [-hvrca] [--tui] [--repl] [--print=TEXT] [--eval=EXPR] [--boot=FILE] [--system-prompt] [--agent=TEXT] [--model=MODEL] [--thinking=LEVEL] [--max-tokens=N] [--compact=N] [--session=FILE] [--no-session] [--chat] [--no-extensions] [--no-context-files] [--no-prompt-templates] [--prompt-template=FILE] [--no-trust]\n\n",
        .{program_name},
    ) catch "usage: psi [options]\n\n";
    writeOut(hdr);
    writeOut(
        \\  -h, --help               show help
        \\  -v, --version            show version
        \\  --tui                    run the inline interactive TUI
        \\  --repl                   run the interactive line editor shell
        \\  --print=TEXT             run the bootstrap print-mode handler
        \\  --eval=EXPR              evaluate a Lua expression and print the result
        \\  --boot=FILE              override the Lua bootstrap file
        \\  --system-prompt          print the default coding-agent system prompt
        \\  --agent=TEXT             run a single coding-agent turn
        \\  --model=MODEL            model to use with --agent
        \\  --thinking=LEVEL         thinking level: off, minimal, low, medium, high, xhigh, max
        \\  --max-tokens=N           max output tokens for --agent
        \\  --compact=N              compact the current session, keeping the most recent N messages
        \\  --session=FILE           load and save a JSONL session file
        \\  --no-session             keep the session in memory without saving it
        \\  -r, --resume             pick a session to resume (TUI picker)
        \\  -c, --continue           continue the most recent session for the current directory
        \\  --chat                   use the chat-style TUI (transcript flows into terminal scrollback)
        \\  --no-extensions          disable user extension discovery (alias -ne)
        \\  --no-context-files       disable AGENTS.md and CLAUDE.md discovery (alias -nc)
        \\  --no-prompt-templates    disable prompt template discovery (alias -np)
        \\  --prompt-template=FILE   load an extra prompt template file or directory
        \\  -a, --trust              trust this directory's .psi resources (alias --approve)
        \\  --no-trust               skip this directory's .psi resources (aliases --no-approve, -na)
        \\
        \\  --compact without N defaults to 12.
        \\
    );
}

test "CLI parses aliases, compact default, and no-session precedence" {
    const argv1 = [_][:0]const u8{ "psi", "-ne", "-nc", "-np", "-na", "--compact", "--no-session", "--resume", "--session", "x.jsonl" };
    const o1 = try parse(&argv1);
    try std.testing.expectEqual(CliMode.compact, o1.mode);
    try std.testing.expectEqual(@as(i64, 12), o1.keep_recent);
    try std.testing.expect(!o1.load_extensions);
    try std.testing.expect(o1.no_context_files);
    try std.testing.expect(o1.no_prompt_templates);
    try std.testing.expectEqual(@as(i32, 0), o1.trust_override);
    try std.testing.expect(o1.no_session);
    try std.testing.expect(!o1.resume_session);
    try std.testing.expect(o1.session_file == null);

    const argv2 = [_][:0]const u8{ "psi", "--eval", "return 1", "--thinking", "high", "--max-tokens", "1024", "--approve" };
    const o2 = try parse(&argv2);
    try std.testing.expectEqual(CliMode.eval, o2.mode);
    try std.testing.expectEqualStrings("return 1", o2.payload.?);
    try std.testing.expectEqualStrings("high", o2.thinking_level.?);
    try std.testing.expectEqual(@as(i64, 1024), o2.max_tokens);
    try std.testing.expectEqual(@as(i32, 1), o2.trust_override);
}
