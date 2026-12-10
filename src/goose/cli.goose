namespace cli;

import ffi;

let MODE_HELP:          i32 = 0;
let MODE_VERSION:       i32 = 1;
let MODE_PRINT:         i32 = 2;
let MODE_EVAL:          i32 = 3;
let MODE_REPL:          i32 = 4;
let MODE_SYSTEM_PROMPT: i32 = 5;
let MODE_AGENT:         i32 = 6;
let MODE_COMPACT:       i32 = 7;
let MODE_TUI:           i32 = 8;

extern fn psi_c_argv_ptr(idx: i32) -> u64;

fn view_argv(idx: i32) -> const u8[:] {
    return ffi::view_cstr(psi_c_argv_ptr(idx));
}

struct Options {
    mode:                i32,
    keep_recent:         i64,
    max_tokens:          i64,
    load_extensions:     i32,
    no_context_files:    i32,
    no_prompt_templates: i32,
    no_session:          i32,
    resume:              i32,
    continue_recent:     i32,
    trust_override:      i32,
    has_payload:         bool,
    has_session_file:    bool,
    has_model:           bool,
    has_thinking:        bool,
    has_layout:          bool,
    has_prompt_template: bool,
}

struct Span {
    off: i64,
    len: i64,
}

var opts:          Options;
var arena:         u8[>..];
var payload_span:  Span;
var boot_span:     Span;
var session_span:  Span;
var model_span:    Span;
var thinking_span: Span;
var layout_span:   Span;
var template_span: Span;
var err_span:      Span;
var usage_span:    Span;

fn store_span(s: const u8[:]) -> Span {
    let off = arena.len;
    arena.append(s);
    return Span { off: off, len: s.len };
}

fn span_bytes(sp: Span) -> const u8[:] {
    if sp.len <= 0 || sp.off < 0 || sp.off + sp.len > arena.len {
        return "";
    }
    return arena[sp.off..sp.off + sp.len];
}

fn set_err2(a: const u8[:], b: const u8[:]) {
    let off = arena.len;
    arena.append(a);
    arena.append(b);
    err_span = Span { off: off, len: arena.len - off };
}

fn set_err3(a: const u8[:], b: const u8[:], c: const u8[:]) {
    let off = arena.len;
    arena.append(a);
    arena.append(b);
    arena.append(c);
    err_span = Span { off: off, len: arena.len - off };
}

fn set_err4(a: const u8[:], b: const u8[:], c: const u8[:], d: const u8[:]) {
    let off = arena.len;
    arena.append(a);
    arena.append(b);
    arena.append(c);
    arena.append(d);
    err_span = Span { off: off, len: arena.len - off };
}

fn eq(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len {
        return false;
    }
    for i in a.len {
        if a[i] != b[i] {
            return false;
        }
    }
    return true;
}

fn valid_thinking(s: const u8[:]) -> bool {
    return eq(s, "off") || eq(s, "minimal") || eq(s, "low") || eq(s, "medium") ||
        eq(s, "high") || eq(s, "xhigh") || eq(s, "max");
}

fn parse_i64_strict(s: const u8[:]) -> i64, bool {
    if s.len == 0 {
        return 0, false;
    }
    var i: i64 = 0;
    var neg = false;
    if s[0] == '-' {
        neg = true;
        i = 1;
        if i >= s.len {
            return 0, false;
        }
    }
    var acc: u64 = 0;
    let max_pos: u64 = 9223372036854775807;
    let max_neg: u64 = 9223372036854775808;
    let limit = if neg { max_neg } else { max_pos };
    while i < s.len {
        let ch = s[i];
        if ch < '0' || ch > '9' {
            return 0, false;
        }
        let d = (ch - '0') as! u64;
        if acc > (limit - d) / 10 {
            return 0, false;
        }
        acc = acc * 10 + d;
        i += 1;
    }
    if neg {
        if acc == max_neg {
            return -9223372036854775807 - 1, true;
        }
        return -(acc as! i64), true;
    }
    return acc as! i64, true;
}

fn find_eq(s: const u8[:]) -> i64 {
    for i in s.len {
        if s[i] == '=' {
            return i;
        }
    }
    return -1;
}

fn parse_args(argc: i32, tui_enabled: bool, default_boot: const u8[:]) -> bool {
    opts = Options {
        mode:                if tui_enabled { MODE_TUI } else { MODE_REPL },
        keep_recent:         12,
        max_tokens:          0,
        load_extensions:     1,
        no_context_files:    0,
        no_prompt_templates: 0,
        no_session:          0,
        resume:              0,
        continue_recent:     0,
        trust_override:      -1,
        has_payload:         false,
        has_session_file:    false,
        has_model:           false,
        has_thinking:        false,
        has_layout:          false,
        has_prompt_template: false,
    };
    arena.clear();
    let empty_sp = Span { off: 0, len: 0 };
    payload_span = empty_sp;
    boot_span = store_span(default_boot);
    session_span = empty_sp;
    model_span = empty_sp;
    thinking_span = empty_sp;
    layout_span = empty_sp;
    template_span = empty_sp;
    err_span = empty_sp;
    usage_span = empty_sp;

    let raw_prog = if argc > 0 { view_argv(0) } else { "" };
    let prog = if raw_prog.len > 0 { raw_prog } else { "psi" };

    var seen_help = false;
    var seen_version = false;
    var seen_tui = false;
    var seen_repl = false;
    var seen_print = false;
    var seen_eval = false;
    var seen_system_prompt = false;
    var seen_agent = false;
    var seen_compact = false;
    var seen_max_tokens = false;
    var seen_thinking = false;
    var seen_trust = false;
    var seen_no_trust = false;
    var print_sp = empty_sp;
    var eval_sp = empty_sp;
    var agent_sp = empty_sp;
    var thinking_val_sp = empty_sp;
    var max_tokens_val: i64 = 0;
    var compact_val:    i64 = 12;

    var i: i32 = 1;
    while i < argc {
        let arg = view_argv(i);

        if eq(arg, "-ne") {
            opts.load_extensions = 0;
            i += 1;
            continue;
        }
        if eq(arg, "-nc") {
            opts.no_context_files = 1;
            i += 1;
            continue;
        }
        if eq(arg, "-np") {
            opts.no_prompt_templates = 1;
            i += 1;
            continue;
        }
        if eq(arg, "-na") {
            seen_no_trust = true;
            i += 1;
            continue;
        }

        if arg.len >= 2 && arg[0] == '-' && arg[1] == '-' {
            let rest = arg[2..];
            let eq_pos = find_eq(rest);
            let has_inline = eq_pos >= 0;
            let name = if has_inline { rest[0..eq_pos] } else { rest };
            let inline_val = if has_inline { rest[eq_pos + 1..] } else { rest[0..0] };

            if eq(name, "help") {
                if has_inline {
                    set_err2(prog, ": unexpected argument for --help\n");
                    return false;
                }
                seen_help = true;
            } else if eq(name, "version") {
                if has_inline {
                    set_err2(prog, ": unexpected argument for --version\n");
                    return false;
                }
                seen_version = true;
            } else if eq(name, "tui") {
                seen_tui = true;
            } else if eq(name, "repl") {
                seen_repl = true;
            } else if eq(name, "print") {
                var v = inline_val;
                if !has_inline {
                    if i + 1 >= argc {
                        set_err2(prog, ": missing argument for --print\n");
                        return false;
                    }
                    i += 1;
                    v = view_argv(i);
                }
                seen_print = true;
                print_sp = store_span(v);
            } else if eq(name, "eval") {
                var v = inline_val;
                if !has_inline {
                    if i + 1 >= argc {
                        set_err2(prog, ": missing argument for --eval\n");
                        return false;
                    }
                    i += 1;
                    v = view_argv(i);
                }
                seen_eval = true;
                eval_sp = store_span(v);
            } else if eq(name, "boot") {
                var v = inline_val;
                if !has_inline {
                    if i + 1 >= argc {
                        set_err2(prog, ": missing argument for --boot\n");
                        return false;
                    }
                    i += 1;
                    v = view_argv(i);
                }
                boot_span = store_span(v);
            } else if eq(name, "system-prompt") {
                seen_system_prompt = true;
            } else if eq(name, "agent") {
                var v = inline_val;
                if !has_inline {
                    if i + 1 >= argc {
                        set_err2(prog, ": missing argument for --agent\n");
                        return false;
                    }
                    i += 1;
                    v = view_argv(i);
                }
                seen_agent = true;
                agent_sp = store_span(v);
            } else if eq(name, "model") {
                var v = inline_val;
                if !has_inline {
                    if i + 1 >= argc {
                        set_err2(prog, ": missing argument for --model\n");
                        return false;
                    }
                    i += 1;
                    v = view_argv(i);
                }
                model_span = store_span(v);
                opts.has_model = true;
            } else if eq(name, "thinking") {
                var v = inline_val;
                if !has_inline {
                    if i + 1 >= argc {
                        set_err2(prog, ": missing argument for --thinking\n");
                        return false;
                    }
                    i += 1;
                    v = view_argv(i);
                }
                seen_thinking = true;
                thinking_val_sp = store_span(v);
            } else if eq(name, "max-tokens") {
                var v = inline_val;
                if !has_inline {
                    if i + 1 >= argc {
                        set_err2(prog, ": missing argument for --max-tokens\n");
                        return false;
                    }
                    i += 1;
                    v = view_argv(i);
                }
                let parsed, ok = parse_i64_strict(v);
                if !ok {
                    set_err2(prog, ": invalid integer for --max-tokens\n");
                    return false;
                }
                max_tokens_val = parsed;
                seen_max_tokens = true;
            } else if eq(name, "compact") {
                seen_compact = true;
                if has_inline {
                    let parsed, ok = parse_i64_strict(inline_val);
                    if !ok {
                        set_err2(prog, ": invalid integer for --compact\n");
                        return false;
                    }
                    compact_val = parsed;
                } else if i + 1 >= argc {
                    compact_val = 12;
                } else {
                    let nxt = view_argv(i + 1);
                    if nxt.len > 0 && nxt[0] == '-' {
                        compact_val = 12;
                    } else {
                        i += 1;
                        let parsed, ok = parse_i64_strict(nxt);
                        if !ok {
                            set_err2(prog, ": invalid integer for --compact\n");
                            return false;
                        }
                        compact_val = parsed;
                    }
                }
            } else if eq(name, "session") {
                var v = inline_val;
                if !has_inline {
                    if i + 1 >= argc {
                        set_err2(prog, ": missing argument for --session\n");
                        return false;
                    }
                    i += 1;
                    v = view_argv(i);
                }
                session_span = store_span(v);
                opts.has_session_file = true;
            } else if eq(name, "no-session") {
                opts.no_session = 1;
            } else if eq(name, "resume") {
                opts.resume = 1;
            } else if eq(name, "continue") {
                opts.continue_recent = 1;
            } else if eq(name, "chat") {
                layout_span = store_span("chat");
                opts.has_layout = true;
            } else if eq(name, "no-extensions") {
                opts.load_extensions = 0;
            } else if eq(name, "no-context-files") {
                opts.no_context_files = 1;
            } else if eq(name, "no-prompt-templates") {
                opts.no_prompt_templates = 1;
            } else if eq(name, "prompt-template") {
                var v = inline_val;
                if !has_inline {
                    if i + 1 >= argc {
                        set_err2(prog, ": missing argument for --prompt-template\n");
                        return false;
                    }
                    i += 1;
                    v = view_argv(i);
                }
                template_span = store_span(v);
                opts.has_prompt_template = true;
            } else if eq(name, "trust") || eq(name, "approve") {
                seen_trust = true;
            } else if eq(name, "no-trust") || eq(name, "no-approve") {
                seen_no_trust = true;
            } else {
                set_err4(prog, ": invalid option ", arg, "\n");
                return false;
            }
            i += 1;
            continue;
        }

        if arg.len >= 2 && arg[0] == '-' {
            for k in 1..arg.len {
                let c = arg[k];
                if c == 'h' {
                    seen_help = true;
                } else if c == 'v' {
                    seen_version = true;
                } else if c == 'r' {
                    opts.resume = 1;
                } else if c == 'c' {
                    opts.continue_recent = 1;
                } else if c == 'a' {
                    seen_trust = true;
                } else {
                    let off = arena.len;
                    arena.append(prog);
                    arena.append(": invalid option -");
                    arena.push(c);
                    arena.push('\n');
                    err_span = Span { off: off, len: arena.len - off };
                    return false;
                }
            }
            i += 1;
            continue;
        }

        set_err4(prog, ": unexpected argument ", arg, "\n");
        return false;
    }

    if seen_help {
        opts.mode = MODE_HELP;
        return true;
    }
    if seen_version {
        opts.mode = MODE_VERSION;
        return true;
    }

    var mode_count: i32 = 0;
    if seen_print { mode_count += 1; }
    if seen_eval { mode_count += 1; }
    if seen_system_prompt { mode_count += 1; }
    if seen_agent { mode_count += 1; }
    if seen_compact { mode_count += 1; }
    if seen_tui { mode_count += 1; }
    if seen_repl { mode_count += 1; }
    if mode_count > 1 {
        err_span = store_span("choose only one primary mode flag\n");
        return false;
    }

    if seen_print {
        opts.mode = MODE_PRINT;
        payload_span = print_sp;
        opts.has_payload = true;
    } else if seen_tui {
        opts.mode = MODE_TUI;
    } else if seen_repl {
        opts.mode = MODE_REPL;
    } else if seen_eval {
        opts.mode = MODE_EVAL;
        payload_span = eval_sp;
        opts.has_payload = true;
    } else if seen_system_prompt {
        opts.mode = MODE_SYSTEM_PROMPT;
    } else if seen_agent {
        opts.mode = MODE_AGENT;
        payload_span = agent_sp;
        opts.has_payload = true;
    } else if seen_compact {
        opts.mode = MODE_COMPACT;
        opts.keep_recent = compact_val;
    }

    if opts.no_session != 0 {
        opts.resume = 0;
        opts.continue_recent = 0;
        opts.has_session_file = false;
        session_span = empty_sp;
    }
    if opts.resume != 0 && opts.continue_recent != 0 {
        err_span = store_span("--resume and --continue are mutually exclusive\n");
        return false;
    }
    if seen_trust && seen_no_trust {
        err_span = store_span("--trust and --no-trust are mutually exclusive\n");
        return false;
    }
    if seen_trust {
        opts.trust_override = 1;
    }
    if seen_no_trust {
        opts.trust_override = 0;
    }
    if seen_thinking {
        if !valid_thinking(span_bytes(thinking_val_sp)) {
            err_span = store_span("invalid value for --thinking\n");
            return false;
        }
        thinking_span = thinking_val_sp;
        opts.has_thinking = true;
    }
    if seen_max_tokens {
        opts.max_tokens = max_tokens_val;
        if opts.max_tokens <= 0 {
            err_span = store_span("invalid value for --max-tokens\n");
            return false;
        }
    }
    if opts.keep_recent < 0 {
        err_span = store_span("invalid value for --compact\n");
        return false;
    }
    return true;
}

fn append_opt_line(out: u8[>..]&, lhs: const u8[:], desc: const u8[:]) {
    out.append("  ");
    out.append(lhs);
    var spaces = 24 - lhs.len;
    if spaces < 1 {
        spaces = 1;
    } else {
        spaces += 1;
    }
    for _ in spaces {
        out.push(' ');
    }
    out.append(desc);
    out.push('\n');
}

fn build_usage(prog_arg: const u8[:]) {
    let off = arena.len;
    let prog = if prog_arg.len > 0 { prog_arg } else { "psi" };
    format(arena, "usage: ", prog, " [options]\n\n");
    append_opt_line(arena, "-h, --help", "show help");
    append_opt_line(arena, "-v, --version", "show version");
    append_opt_line(arena, "--tui", "run the inline interactive TUI");
    append_opt_line(arena, "--repl", "run the interactive line editor shell");
    append_opt_line(arena, "--print=TEXT", "run the bootstrap print-mode handler");
    append_opt_line(arena, "--eval=EXPR", "evaluate a Lua expression and print the result");
    append_opt_line(arena, "--boot=FILE", "override the Lua bootstrap file");
    append_opt_line(arena, "--system-prompt", "print the default coding-agent system prompt");
    append_opt_line(arena, "--agent=TEXT", "run a single coding-agent turn");
    append_opt_line(arena, "--model=MODEL", "model to use with --agent");
    append_opt_line(arena, "--thinking=LEVEL", "thinking level: off, minimal, low, medium, high, xhigh, max");
    append_opt_line(arena, "--max-tokens=N", "max output tokens for --agent");
    append_opt_line(arena, "--compact=N", "compact the current session, keeping the most recent N messages");
    append_opt_line(arena, "--session=FILE", "load and save a JSONL session file");
    append_opt_line(arena, "--no-session", "keep the session in memory without saving it");
    append_opt_line(arena, "-r, --resume", "pick a session to resume (TUI picker)");
    append_opt_line(arena, "-c, --continue", "continue the most recent session for the current directory");
    append_opt_line(arena, "--chat", "use the chat-style TUI (transcript flows into terminal scrollback)");
    append_opt_line(arena, "--no-extensions", "disable user extension discovery (alias -ne)");
    append_opt_line(arena, "--no-context-files", "disable AGENTS.md and CLAUDE.md discovery (alias -nc)");
    append_opt_line(arena, "--no-prompt-templates", "disable prompt template discovery (alias -np)");
    append_opt_line(arena, "--prompt-template=FILE", "load an extra prompt template file or directory");
    append_opt_line(arena, "-a, --trust", "trust this directory's .psi resources (alias --approve)");
    append_opt_line(arena, "--no-trust", "skip this directory's .psi resources (aliases --no-approve, -na)");
    arena.append("\n  --compact without N defaults to 12.\n");
    usage_span = Span { off: off, len: arena.len - off };
}
