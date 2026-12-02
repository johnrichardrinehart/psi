use std::io::{self, Write};

pub const PSI_VERSION: &str = env!("CARGO_PKG_VERSION");
pub const PSI_GIT_COMMIT: &str = env!("PSI_GIT_COMMIT");
pub const PSI_LUA_BOOT_FILE: &str = env!("PSI_LUA_BOOT_FILE");

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CliMode {
    Help,
    Version,
    Print,
    Eval,
    Repl,
    SystemPrompt,
    Agent,
    Compact,
    Tui,
}

impl CliMode {
    pub fn lua_name(self) -> Option<&'static str> {
        match self {
            Self::Print => Some("print"),
            Self::Eval => Some("eval"),
            Self::Repl => Some("repl"),
            Self::SystemPrompt => Some("system-prompt"),
            Self::Agent => Some("agent"),
            Self::Compact => Some("compact"),
            Self::Tui => Some("tui"),
            Self::Help | Self::Version => None,
        }
    }
}

#[derive(Clone, Debug)]
pub struct CliOptions {
    pub mode: CliMode,
    pub payload: Option<String>,
    pub boot_file: Option<String>,
    pub session_file: Option<String>,
    pub model: Option<String>,
    pub thinking_level: Option<String>,
    pub layout_mode: Option<String>,
    pub prompt_template_file: Option<String>,
    pub max_tokens: i64,
    pub keep_recent: i64,
    pub resume: bool,
    pub continue_recent: bool,
    pub no_session: bool,
    pub load_extensions: bool,
    pub no_context_files: bool,
    pub no_prompt_templates: bool,
    /// None = default/ask, Some(true) = --trust, Some(false) = --no-trust.
    pub trust_override: Option<bool>,
}

pub struct CliOptionSpec {
    pub short: Option<&'static str>,
    pub long: &'static str,
    pub arg: Option<&'static str>,
    pub desc: &'static str,
}

// Kept as a flat static table so scripts/gen-docs.lua can parse CLI options directly.
pub const CLI_OPTION_SPECS: &[CliOptionSpec] = &[
    CliOptionSpec {
        short: Some("h"),
        long: "help",
        arg: None,
        desc: "show help",
    },
    CliOptionSpec {
        short: Some("v"),
        long: "version",
        arg: None,
        desc: "show version",
    },
    CliOptionSpec {
        short: None,
        long: "tui",
        arg: None,
        desc: "run the inline interactive TUI",
    },
    CliOptionSpec {
        short: None,
        long: "repl",
        arg: None,
        desc: "run the interactive line editor shell",
    },
    CliOptionSpec {
        short: None,
        long: "print",
        arg: Some("TEXT"),
        desc: "run the bootstrap print-mode handler",
    },
    CliOptionSpec {
        short: None,
        long: "eval",
        arg: Some("EXPR"),
        desc: "evaluate a Lua expression and print the result",
    },
    CliOptionSpec {
        short: None,
        long: "boot",
        arg: Some("FILE"),
        desc: "override the Lua bootstrap file",
    },
    CliOptionSpec {
        short: None,
        long: "system-prompt",
        arg: None,
        desc: "print the default coding-agent system prompt",
    },
    CliOptionSpec {
        short: None,
        long: "agent",
        arg: Some("TEXT"),
        desc: "run a single coding-agent turn",
    },
    CliOptionSpec {
        short: None,
        long: "model",
        arg: Some("MODEL"),
        desc: "model to use with --agent",
    },
    CliOptionSpec {
        short: None,
        long: "thinking",
        arg: Some("LEVEL"),
        desc: "thinking level: off, minimal, low, medium, high, xhigh, max",
    },
    CliOptionSpec {
        short: None,
        long: "max-tokens",
        arg: Some("N"),
        desc: "max output tokens for --agent",
    },
    CliOptionSpec {
        short: None,
        long: "compact",
        arg: Some("N"),
        desc: "compact the current session, keeping the most recent N messages",
    },
    CliOptionSpec {
        short: None,
        long: "session",
        arg: Some("FILE"),
        desc: "load and save a JSONL session file",
    },
    CliOptionSpec {
        short: None,
        long: "no-session",
        arg: None,
        desc: "keep the session in memory without saving it",
    },
    CliOptionSpec {
        short: Some("r"),
        long: "resume",
        arg: None,
        desc: "pick a session to resume (TUI picker)",
    },
    CliOptionSpec {
        short: Some("c"),
        long: "continue",
        arg: None,
        desc: "continue the most recent session for the current directory",
    },
    CliOptionSpec {
        short: None,
        long: "chat",
        arg: None,
        desc: "use the chat-style TUI (transcript flows into terminal scrollback)",
    },
    CliOptionSpec {
        short: None,
        long: "no-extensions",
        arg: None,
        desc: "disable user extension discovery (alias -ne)",
    },
    CliOptionSpec {
        short: None,
        long: "no-context-files",
        arg: None,
        desc: "disable AGENTS.md and CLAUDE.md discovery (alias -nc)",
    },
    CliOptionSpec {
        short: None,
        long: "no-prompt-templates",
        arg: None,
        desc: "disable prompt template discovery (alias -np)",
    },
    CliOptionSpec {
        short: None,
        long: "prompt-template",
        arg: Some("FILE"),
        desc: "load an extra prompt template file or directory",
    },
    CliOptionSpec {
        short: Some("a"),
        long: "trust",
        arg: None,
        desc: "trust this directory's .psi resources (alias --approve)",
    },
    CliOptionSpec {
        short: None,
        long: "no-trust",
        arg: None,
        desc: "skip this directory's .psi resources (aliases --no-approve, -na)",
    },
];

fn valid_thinking(level: &str) -> bool {
    matches!(
        level,
        "off" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max"
    )
}

fn normalize_args(args: &[String]) -> Vec<String> {
    let mut out = Vec::with_capacity(args.len() + 2);
    for (idx, arg) in args.iter().enumerate() {
        let mapped = match arg.as_str() {
            "--approve" => "--trust",
            "--no-approve" | "-na" => "--no-trust",
            "-ne" => "--no-extensions",
            "-nc" => "--no-context-files",
            "-np" => "--no-prompt-templates",
            other => other,
        };
        out.push(mapped.to_string());
        if arg == "--compact" && args.get(idx + 1).is_none_or(|next| next.starts_with('-')) {
            out.push("12".to_string());
        }
    }
    out
}

pub fn parse_args(raw_args: &[String]) -> Result<CliOptions, String> {
    let default_mode = if cfg!(feature = "tui") {
        CliMode::Tui
    } else {
        CliMode::Repl
    };
    let mut opts = CliOptions {
        mode: default_mode,
        payload: None,
        boot_file: (!PSI_LUA_BOOT_FILE.is_empty()).then(|| PSI_LUA_BOOT_FILE.to_string()),
        session_file: None,
        model: None,
        thinking_level: None,
        layout_mode: None,
        prompt_template_file: None,
        max_tokens: 0,
        keep_recent: 12,
        resume: false,
        continue_recent: false,
        no_session: false,
        load_extensions: true,
        no_context_files: false,
        no_prompt_templates: false,
        trust_override: None,
    };

    let args = normalize_args(raw_args);
    let mut help = false;
    let mut version = false;
    let mut mode_count = 0usize;
    let mut saw_trust = false;
    let mut saw_no_trust = false;

    let mut i = 1usize; // skip argv[0]
    while i < args.len() {
        let arg = &args[i];
        let (flag, inline_val) = if let Some(rest) = arg.strip_prefix("--") {
            if let Some((name, val)) = rest.split_once('=') {
                (format!("--{name}"), Some(val.to_string()))
            } else {
                (arg.clone(), None)
            }
        } else {
            (arg.clone(), None)
        };

        let take_value =
            |i: &mut usize, inline: Option<String>, name: &str| -> Result<String, String> {
                if let Some(v) = inline {
                    return Ok(v);
                }
                if *i + 1 >= args.len() {
                    return Err(format!("missing argument for {name}"));
                }
                *i += 1;
                Ok(args[*i].clone())
            };

        match flag.as_str() {
            "-h" | "--help" => help = true,
            "-v" | "--version" => version = true,
            "--tui" => {
                opts.mode = CliMode::Tui;
                mode_count += 1;
            }
            "--repl" => {
                opts.mode = CliMode::Repl;
                mode_count += 1;
            }
            "--print" => {
                opts.mode = CliMode::Print;
                opts.payload = Some(take_value(&mut i, inline_val, "--print")?);
                mode_count += 1;
            }
            "--eval" => {
                opts.mode = CliMode::Eval;
                opts.payload = Some(take_value(&mut i, inline_val, "--eval")?);
                mode_count += 1;
            }
            "--system-prompt" => {
                opts.mode = CliMode::SystemPrompt;
                mode_count += 1;
            }
            "--agent" => {
                opts.mode = CliMode::Agent;
                opts.payload = Some(take_value(&mut i, inline_val, "--agent")?);
                mode_count += 1;
            }
            "--compact" => {
                let raw = take_value(&mut i, inline_val, "--compact")?;
                let parsed: i64 = raw
                    .parse()
                    .map_err(|_| "invalid value for --compact".to_string())?;
                opts.mode = CliMode::Compact;
                opts.keep_recent = parsed;
                mode_count += 1;
            }
            "--boot" => {
                opts.boot_file = Some(take_value(&mut i, inline_val, "--boot")?);
            }
            "--model" => {
                opts.model = Some(take_value(&mut i, inline_val, "--model")?);
            }
            "--thinking" => {
                let val = take_value(&mut i, inline_val, "--thinking")?;
                opts.thinking_level = Some(val);
            }
            "--max-tokens" => {
                let raw = take_value(&mut i, inline_val, "--max-tokens")?;
                let parsed: i64 = raw
                    .parse()
                    .map_err(|_| "invalid value for --max-tokens".to_string())?;
                opts.max_tokens = parsed;
            }
            "--session" => {
                opts.session_file = Some(take_value(&mut i, inline_val, "--session")?);
            }
            "--no-session" => opts.no_session = true,
            "-r" | "--resume" => opts.resume = true,
            "-c" | "--continue" => opts.continue_recent = true,
            "--chat" => opts.layout_mode = Some("chat".to_string()),
            "--no-extensions" => opts.load_extensions = false,
            "--no-context-files" => opts.no_context_files = true,
            "--no-prompt-templates" => opts.no_prompt_templates = true,
            "--prompt-template" => {
                opts.prompt_template_file =
                    Some(take_value(&mut i, inline_val, "--prompt-template")?);
            }
            "-a" | "--trust" => saw_trust = true,
            "--no-trust" => saw_no_trust = true,
            other => {
                // Support combined short flags like -rc or -h.
                if other.starts_with('-') && !other.starts_with("--") && other.len() > 2 {
                    for ch in other[1..].chars() {
                        match ch {
                            'h' => help = true,
                            'v' => version = true,
                            'r' => opts.resume = true,
                            'c' => opts.continue_recent = true,
                            'a' => saw_trust = true,
                            _ => return Err(format!("invalid option -{ch}")),
                        }
                    }
                } else {
                    return Err(format!("unexpected option {other}"));
                }
            }
        }
        i += 1;
    }

    if help {
        opts.mode = CliMode::Help;
        return Ok(opts);
    }
    if version {
        opts.mode = CliMode::Version;
        return Ok(opts);
    }
    if mode_count > 1 {
        return Err("choose only one primary mode flag".to_string());
    }
    if opts.no_session {
        opts.resume = false;
        opts.continue_recent = false;
        opts.session_file = None;
    }
    if opts.resume && opts.continue_recent {
        return Err("--resume and --continue are mutually exclusive".to_string());
    }
    if saw_trust && saw_no_trust {
        return Err("--trust and --no-trust are mutually exclusive".to_string());
    }
    if saw_trust {
        opts.trust_override = Some(true);
    } else if saw_no_trust {
        opts.trust_override = Some(false);
    }
    if let Some(ref level) = opts.thinking_level
        && !valid_thinking(level)
    {
        return Err("invalid value for --thinking".to_string());
    }
    if raw_args
        .iter()
        .any(|a| a == "--max-tokens" || a.starts_with("--max-tokens="))
        && opts.max_tokens <= 0
    {
        return Err("invalid value for --max-tokens".to_string());
    }
    if opts.keep_recent < 0 {
        return Err("invalid value for --compact".to_string());
    }

    Ok(opts)
}

#[cold]
#[inline(never)]
pub fn print_usage(program_name: &str) {
    let mut out = io::stdout().lock();
    let _ = write!(out, "usage: {program_name}");
    for spec in CLI_OPTION_SPECS {
        let _ = write!(out, " [");
        if let Some(s) = spec.short {
            let _ = write!(out, "-{s}|");
        }
        let _ = write!(out, "--{}", spec.long);
        if let Some(arg) = spec.arg {
            let _ = write!(out, " {arg}");
        }
        let _ = write!(out, "]");
    }
    let _ = writeln!(out, "\n");
    for spec in CLI_OPTION_SPECS {
        let mut label = String::new();
        if let Some(s) = spec.short {
            label.push('-');
            label.push_str(s);
            label.push_str(", ");
        }
        label.push_str("--");
        label.push_str(spec.long);
        if let Some(arg) = spec.arg {
            label.push('=');
            label.push_str(arg);
        }
        let _ = writeln!(out, "  {label:<24} {}", spec.desc);
    }
    let _ = writeln!(out, "\n  --compact without N defaults to 12.");
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(items: &[&str]) -> Vec<String> {
        items.iter().map(|v| (*v).to_string()).collect()
    }

    #[test]
    fn parses_aliases_and_compact_default() {
        let opts = parse_args(&s(&["psi", "-ne", "-nc", "-np", "--approve", "--compact"]))
            .expect("should parse");
        assert_eq!(opts.mode, CliMode::Compact);
        assert_eq!(opts.keep_recent, 12);
        assert!(!opts.load_extensions);
        assert!(opts.no_context_files);
        assert!(opts.no_prompt_templates);
        assert_eq!(opts.trust_override, Some(true));
    }

    #[test]
    fn rejects_invalid_thinking_and_conflicting_modes() {
        assert!(
            parse_args(&s(&["psi", "--thinking", "sideways", "--eval", "return 1"]))
                .unwrap_err()
                .contains("invalid value for --thinking")
        );
        assert!(
            parse_args(&s(&["psi", "--tui", "--repl"]))
                .unwrap_err()
                .contains("choose only one primary mode flag")
        );
        assert!(
            parse_args(&s(&["psi", "--resume", "--continue"]))
                .unwrap_err()
                .contains("mutually exclusive")
        );
    }

    #[test]
    fn no_session_clears_session_selectors() {
        let opts = parse_args(&s(&[
            "psi",
            "--no-session",
            "--resume",
            "--session",
            "x.jsonl",
        ]))
        .expect("should parse");
        assert!(opts.no_session);
        assert!(!opts.resume);
        assert!(opts.session_file.is_none());
    }
}
