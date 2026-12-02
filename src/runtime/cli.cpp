#include "psi/runtime.hpp"

#include <charconv>
#include <cstdio>
#include <cstring>
#include <string_view>

#ifndef PSI_ENABLE_TUI
#define PSI_ENABLE_TUI 0
#endif

namespace {

enum class OptKind {
    Lit,
    Str,
    Int
};

struct OptSpec {
    const char *short_opt;
    const char *long_opt;
    const char *var_name;
    const char *desc;
    OptKind kind;
};

constexpr OptSpec kOptSpecs[] = {
    {"h", "help", nullptr, "show help", OptKind::Lit},
    {"v", "version", nullptr, "show version", OptKind::Lit},
    {nullptr, "tui", nullptr, "run the inline interactive TUI", OptKind::Lit},
    {nullptr, "repl", nullptr, "run the interactive line editor shell", OptKind::Lit},
    {nullptr, "print", "TEXT", "run the bootstrap print-mode handler", OptKind::Str},
    {nullptr, "eval", "EXPR", "evaluate a Lua expression and print the result", OptKind::Str},
    {nullptr, "boot", "FILE", "override the Lua bootstrap file", OptKind::Str},
    {nullptr, "system-prompt", nullptr, "print the default coding-agent system prompt",
        OptKind::Lit},
    {nullptr, "agent", "TEXT", "run a single coding-agent turn", OptKind::Str},
    {nullptr, "model", "MODEL", "model to use with --agent", OptKind::Str},
    {nullptr, "thinking", "LEVEL", "thinking level: off, minimal, low, medium, high, xhigh, max",
        OptKind::Str},
    {nullptr, "max-tokens", "N", "max output tokens for --agent", OptKind::Int},
    {nullptr, "compact", "N", "compact the current session, keeping the most recent N messages",
        OptKind::Int},
    {nullptr, "session", "FILE", "load and save a JSONL session file", OptKind::Str},
    {nullptr, "no-session", nullptr, "keep the session in memory without saving it", OptKind::Lit},
    {"r", "resume", nullptr, "pick a session to resume (TUI picker)", OptKind::Lit},
    {"c", "continue", nullptr, "continue the most recent session for the current directory",
        OptKind::Lit},
    {nullptr, "chat", nullptr, "use the chat-style TUI (transcript flows into terminal scrollback)",
        OptKind::Lit},
    {nullptr, "no-extensions", nullptr, "disable user extension discovery (alias -ne)",
        OptKind::Lit},
    {nullptr, "no-context-files", nullptr, "disable AGENTS.md and CLAUDE.md discovery (alias -nc)",
        OptKind::Lit},
    {nullptr, "no-prompt-templates", nullptr, "disable prompt template discovery (alias -np)",
        OptKind::Lit},
    {nullptr, "prompt-template", "FILE", "load an extra prompt template file or directory",
        OptKind::Str},
    {"a", "trust", nullptr, "trust this directory's .psi resources (alias --approve)",
        OptKind::Lit},
    {nullptr, "no-trust", nullptr,
        "skip this directory's .psi resources (aliases --no-approve, -na)", OptKind::Lit},
};

bool valid_thinking(std::string_view level) noexcept {
    return level == "off" || level == "minimal" || level == "low" || level == "medium" ||
        level == "high" || level == "xhigh" || level == "max";
}

bool parse_long(std::string_view sv, long &out) noexcept {
    if (sv.empty()) {
        return false;
    }
    const char *begin = sv.data();
    const char *end = begin + sv.size();
    long value = 0;
    auto [ptr, ec] = std::from_chars(begin, end, value);
    if (ec != std::errc{} || ptr != end) {
        return false;
    }
    out = value;
    return true;
}

} // namespace

int psi_cli_parse(psi_cli_options *options, int argc, char **argv) {
    if (options == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }

    *options = psi_cli_options{};
    options->mode = PSI_ENABLE_TUI ? PSI_CLI_MODE_TUI : PSI_CLI_MODE_REPL;
    options->boot_file = PSI_LUA_BOOT_FILE;

    const char *prog = (argc > 0 && argv != nullptr && argv[0] != nullptr) ? argv[0] : "psi";

    bool seen_help = false;
    bool seen_version = false;
    bool seen_tui = false;
    bool seen_repl = false;
    bool seen_print = false;
    bool seen_eval = false;
    bool seen_system_prompt = false;
    bool seen_agent = false;
    bool seen_compact = false;
    bool seen_max_tokens = false;
    bool seen_thinking = false;
    bool seen_trust = false;
    bool seen_no_trust = false;
    const char *print_val = nullptr;
    const char *eval_val = nullptr;
    const char *agent_val = nullptr;
    const char *thinking_val = nullptr;
    long max_tokens_val = 0L;
    long compact_val = 12L;

    auto next_arg = [&](int &i, std::string_view inline_val, bool has_inline,
                        const char *flag_name) -> const char * {
        if (has_inline) {
            return inline_val.data();
        }
        if (i + 1 >= argc) {
            std::fprintf(stderr, "%s: missing argument for %s\n", prog, flag_name);
            return nullptr;
        }
        return argv[++i];
    };

    for (int i = 1; i < argc; ++i) {
        const char *raw = argv[i];
        const std::string_view arg(raw);

        /* Multi-character short aliases handled before short-flag bundling. */
        if (arg == "-ne") {
            options->load_extensions = 0;
            continue;
        }
        if (arg == "-nc") {
            options->no_context_files = 1;
            continue;
        }
        if (arg == "-np") {
            options->no_prompt_templates = 1;
            continue;
        }
        if (arg == "-na") {
            seen_no_trust = true;
            continue;
        }

        if (arg.starts_with("--")) {
            std::string_view name = arg.substr(2);
            std::string_view inline_val;
            bool has_inline = false;
            if (const size_t eq = name.find('='); eq != std::string_view::npos) {
                inline_val = name.substr(eq + 1);
                name = name.substr(0, eq);
                has_inline = true;
            }

            if (name == "help") {
                if (has_inline) [[unlikely]] {
                    std::fprintf(stderr, "%s: unexpected argument for --help\n", prog);
                    return PSI_STATUS_ERROR;
                }
                seen_help = true;
            } else if (name == "version") {
                if (has_inline) [[unlikely]] {
                    std::fprintf(stderr, "%s: unexpected argument for --version\n", prog);
                    return PSI_STATUS_ERROR;
                }
                seen_version = true;
            } else if (name == "tui") {
                seen_tui = true;
            } else if (name == "repl") {
                seen_repl = true;
            } else if (name == "print") {
                const char *v = next_arg(i, inline_val, has_inline, "--print");
                if (v == nullptr) {
                    return PSI_STATUS_ERROR;
                }
                seen_print = true;
                print_val = v;
            } else if (name == "eval") {
                const char *v = next_arg(i, inline_val, has_inline, "--eval");
                if (v == nullptr) {
                    return PSI_STATUS_ERROR;
                }
                seen_eval = true;
                eval_val = v;
            } else if (name == "boot") {
                const char *v = next_arg(i, inline_val, has_inline, "--boot");
                if (v == nullptr) {
                    return PSI_STATUS_ERROR;
                }
                options->boot_file = v;
            } else if (name == "system-prompt") {
                seen_system_prompt = true;
            } else if (name == "agent") {
                const char *v = next_arg(i, inline_val, has_inline, "--agent");
                if (v == nullptr) {
                    return PSI_STATUS_ERROR;
                }
                seen_agent = true;
                agent_val = v;
            } else if (name == "model") {
                const char *v = next_arg(i, inline_val, has_inline, "--model");
                if (v == nullptr) {
                    return PSI_STATUS_ERROR;
                }
                options->model = v;
            } else if (name == "thinking") {
                const char *v = next_arg(i, inline_val, has_inline, "--thinking");
                if (v == nullptr) {
                    return PSI_STATUS_ERROR;
                }
                seen_thinking = true;
                thinking_val = v;
            } else if (name == "max-tokens") {
                const char *v = next_arg(i, inline_val, has_inline, "--max-tokens");
                if (v == nullptr) {
                    return PSI_STATUS_ERROR;
                }
                if (!parse_long(v, max_tokens_val)) {
                    std::fprintf(stderr, "%s: invalid integer for --max-tokens\n", prog);
                    return PSI_STATUS_ERROR;
                }
                seen_max_tokens = true;
            } else if (name == "compact") {
                seen_compact = true;
                if (has_inline) {
                    if (!parse_long(inline_val, compact_val)) {
                        std::fprintf(stderr, "%s: invalid integer for --compact\n", prog);
                        return PSI_STATUS_ERROR;
                    }
                } else if (i + 1 >= argc || argv[i + 1][0] == '-') {
                    compact_val = 12L;
                } else {
                    const char *v = argv[++i];
                    if (!parse_long(v, compact_val)) {
                        std::fprintf(stderr, "%s: invalid integer for --compact\n", prog);
                        return PSI_STATUS_ERROR;
                    }
                }
            } else if (name == "session") {
                const char *v = next_arg(i, inline_val, has_inline, "--session");
                if (v == nullptr) {
                    return PSI_STATUS_ERROR;
                }
                options->session_file = v;
            } else if (name == "no-session") {
                options->no_session = 1;
            } else if (name == "resume") {
                options->resume = 1;
            } else if (name == "continue") {
                options->continue_recent = 1;
            } else if (name == "chat") {
                options->layout_mode = "chat";
            } else if (name == "no-extensions") {
                options->load_extensions = 0;
            } else if (name == "no-context-files") {
                options->no_context_files = 1;
            } else if (name == "no-prompt-templates") {
                options->no_prompt_templates = 1;
            } else if (name == "prompt-template") {
                const char *v = next_arg(i, inline_val, has_inline, "--prompt-template");
                if (v == nullptr) {
                    return PSI_STATUS_ERROR;
                }
                options->prompt_template_file = v;
            } else if (name == "trust" || name == "approve") {
                seen_trust = true;
            } else if (name == "no-trust" || name == "no-approve") {
                seen_no_trust = true;
            } else {
                std::fprintf(stderr, "%s: invalid option %s\n", prog, raw);
                return PSI_STATUS_ERROR;
            }
            continue;
        }

        if (arg.size() >= 2u && arg[0] == '-') {
            for (size_t k = 1u; k < arg.size(); ++k) {
                switch (arg[k]) {
                case 'h':
                    seen_help = true;
                    break;
                case 'v':
                    seen_version = true;
                    break;
                case 'r':
                    options->resume = 1;
                    break;
                case 'c':
                    options->continue_recent = 1;
                    break;
                case 'a':
                    seen_trust = true;
                    break;
                default:
                    std::fprintf(stderr, "%s: invalid option -%c\n", prog, arg[k]);
                    return PSI_STATUS_ERROR;
                }
            }
            continue;
        }

        std::fprintf(stderr, "%s: unexpected argument %s\n", prog, raw);
        return PSI_STATUS_ERROR;
    }

    if (seen_help) {
        options->mode = PSI_CLI_MODE_HELP;
        return PSI_STATUS_OK;
    }
    if (seen_version) {
        options->mode = PSI_CLI_MODE_VERSION;
        return PSI_STATUS_OK;
    }

    const int mode_count = (seen_print ? 1 : 0) + (seen_eval ? 1 : 0) +
        (seen_system_prompt ? 1 : 0) + (seen_agent ? 1 : 0) + (seen_compact ? 1 : 0) +
        (seen_tui ? 1 : 0) + (seen_repl ? 1 : 0);
    if (mode_count > 1) [[unlikely]] {
        std::fprintf(stderr, "choose only one primary mode flag\n");
        return PSI_STATUS_ERROR;
    }

    if (seen_print) {
        options->mode = PSI_CLI_MODE_PRINT;
        options->payload = print_val;
    } else if (seen_tui) {
        options->mode = PSI_CLI_MODE_TUI;
    } else if (seen_repl) {
        options->mode = PSI_CLI_MODE_REPL;
    } else if (seen_eval) {
        options->mode = PSI_CLI_MODE_EVAL;
        options->payload = eval_val;
    } else if (seen_system_prompt) {
        options->mode = PSI_CLI_MODE_SYSTEM_PROMPT;
    } else if (seen_agent) {
        options->mode = PSI_CLI_MODE_AGENT;
        options->payload = agent_val;
    } else if (seen_compact) {
        options->mode = PSI_CLI_MODE_COMPACT;
        options->keep_recent = compact_val;
    }

    if (options->no_session) {
        options->resume = 0;
        options->continue_recent = 0;
        options->session_file = nullptr;
    }
    if (options->resume && options->continue_recent) [[unlikely]] {
        std::fprintf(stderr, "--resume and --continue are mutually exclusive\n");
        return PSI_STATUS_ERROR;
    }
    if (seen_trust && seen_no_trust) [[unlikely]] {
        std::fprintf(stderr, "--trust and --no-trust are mutually exclusive\n");
        return PSI_STATUS_ERROR;
    }
    if (seen_trust) {
        options->trust_override = 1;
    }
    if (seen_no_trust) {
        options->trust_override = 0;
    }
    if (seen_thinking) {
        if (thinking_val == nullptr || !valid_thinking(thinking_val)) [[unlikely]] {
            std::fprintf(stderr, "invalid value for --thinking\n");
            return PSI_STATUS_ERROR;
        }
        options->thinking_level = thinking_val;
    }
    if (seen_max_tokens) {
        options->max_tokens = max_tokens_val;
        if (options->max_tokens <= 0L) [[unlikely]] {
            std::fprintf(stderr, "invalid value for --max-tokens\n");
            return PSI_STATUS_ERROR;
        }
    }
    if (options->keep_recent < 0L) [[unlikely]] {
        std::fprintf(stderr, "invalid value for --compact\n");
        return PSI_STATUS_ERROR;
    }

    return PSI_STATUS_OK;
}

PSI_COLD void psi_cli_usage(const char *program_name) {
    const char *prog = program_name != nullptr ? program_name : "psi";
    std::fprintf(stdout, "usage: %s [options]\n\n", prog);
    for (const OptSpec &opt : kOptSpecs) {
        char lhs[64];
        if (opt.short_opt != nullptr && opt.var_name != nullptr) {
            std::snprintf(
                lhs, sizeof(lhs), "-%s, --%s=%s", opt.short_opt, opt.long_opt, opt.var_name);
        } else if (opt.short_opt != nullptr) {
            std::snprintf(lhs, sizeof(lhs), "-%s, --%s", opt.short_opt, opt.long_opt);
        } else if (opt.var_name != nullptr) {
            std::snprintf(lhs, sizeof(lhs), "--%s=%s", opt.long_opt, opt.var_name);
        } else {
            std::snprintf(lhs, sizeof(lhs), "--%s", opt.long_opt);
        }
        std::fprintf(stdout, "  %-24s %s\n", lhs, opt.desc);
    }
    std::fputs("\n  --compact without N defaults to 12.\n", stdout);
}
