module [
    CliMode,
    CliOptions,
    parse,
    usage_text,
    encode_options,
]

import Runtime

CliMode : [
    Help,
    Version,
    Print,
    Eval,
    Repl,
    SystemPrompt,
    Agent,
    Compact,
    Tui,
]

CliOptions : {
    mode : CliMode,
    payload : Str,
    has_payload : Bool,
    boot_file : Str,
    session_file : Str,
    has_session_file : Bool,
    model : Str,
    has_model : Bool,
    thinking_level : Str,
    has_thinking_level : Bool,
    layout_mode : Str,
    has_layout_mode : Bool,
    prompt_template_file : Str,
    has_prompt_template_file : Bool,
    max_tokens : I64,
    keep_recent : I64,
    resume : Bool,
    continue_recent : Bool,
    no_session : Bool,
    load_extensions : Bool,
    no_context_files : Bool,
    no_prompt_templates : Bool,
    trust_override : I32,
}

default_options : Bool, Str -> CliOptions
default_options = |tui_enabled, default_boot| {
    mode: if tui_enabled then Tui else Repl,
    payload: "",
    has_payload: Bool.false,
    boot_file: default_boot,
    session_file: "",
    has_session_file: Bool.false,
    model: "",
    has_model: Bool.false,
    thinking_level: "",
    has_thinking_level: Bool.false,
    layout_mode: "",
    has_layout_mode: Bool.false,
    prompt_template_file: "",
    has_prompt_template_file: Bool.false,
    max_tokens: 0,
    keep_recent: 12,
    resume: Bool.false,
    continue_recent: Bool.false,
    no_session: Bool.false,
    load_extensions: Bool.true,
    no_context_files: Bool.false,
    no_prompt_templates: Bool.false,
    trust_override: -1,
}

valid_thinking : Str -> Bool
valid_thinking = |level|
    level
    == "off"
    or level
    == "minimal"
    or level
    == "low"
    or level
    == "medium"
    or level
    == "high"
    or level
    == "xhigh"
    or level
    == "max"

normalize_argv : List Str -> List Str
normalize_argv = |args|
    n = List.len args
    step = |i, acc|
        if i >= n then
            acc
        else
            arg = Result.with_default (List.get args i) ""
            mapped =
                when arg is
                    "--approve" -> "--trust"
                    "--no-approve" -> "--no-trust"
                    "-na" -> "--no-trust"
                    "-ne" -> "--no-extensions"
                    "-nc" -> "--no-context-files"
                    "-np" -> "--no-prompt-templates"
                    _ -> arg
            acc1 = List.append acc mapped
            acc2 =
                if arg == "--compact" then
                    next_is_missing =
                        when List.get args (i + 1) is
                            Err _ -> Bool.true
                            Ok next_arg -> Str.starts_with next_arg "-"
                    if next_is_missing then
                        List.append acc1 "12"
                    else
                        acc1
                else
                    acc1
            step (i + 1) acc2
    step 0 []

ParseState : {
    opts : CliOptions,
    saw_help : Bool,
    saw_version : Bool,
    saw_print : Bool,
    saw_eval : Bool,
    saw_system_prompt : Bool,
    saw_agent : Bool,
    saw_compact : Bool,
    saw_tui : Bool,
    saw_repl : Bool,
    saw_trust : Bool,
    saw_no_trust : Bool,
    saw_max_tokens : Bool,
}

initial_state : Bool, Str -> ParseState
initial_state = |tui_enabled, default_boot| {
    opts: default_options tui_enabled default_boot,
    saw_help: Bool.false,
    saw_version: Bool.false,
    saw_print: Bool.false,
    saw_eval: Bool.false,
    saw_system_prompt: Bool.false,
    saw_agent: Bool.false,
    saw_compact: Bool.false,
    saw_tui: Bool.false,
    saw_repl: Bool.false,
    saw_trust: Bool.false,
    saw_no_trust: Bool.false,
    saw_max_tokens: Bool.false,
}

mode_count : ParseState -> U64
mode_count = |st|
    b = |flag| if flag then 1 else 0
    b st.saw_print
    + b st.saw_eval
    + b st.saw_system_prompt
    + b st.saw_agent
    + b st.saw_compact
    + b st.saw_tui
    + b st.saw_repl

parse_i64_strict : Str -> Result I64 [InvalidInt]
parse_i64_strict = |s|
    when Str.to_i64 s is
        Ok v -> Ok v
        Err _ -> Err InvalidInt

split_eq : Str -> { key : Str, has_val : Bool, val : Str }
split_eq = |arg|
    when Str.split_first arg "=" is
        Ok { before, after } -> { key: before, has_val: Bool.true, val: after }
        Err _ -> { key: arg, has_val: Bool.false, val: "" }

apply_short_flag : ParseState, U8 -> Result ParseState Str
apply_short_flag = |st, ch|
    opts = st.opts
    when ch is
        'h' -> Ok { st & saw_help: Bool.true }
        'v' -> Ok { st & saw_version: Bool.true }
        'r' -> Ok { st & opts: { opts & resume: Bool.true } }
        'c' -> Ok { st & opts: { opts & continue_recent: Bool.true } }
        'a' -> Ok { st & saw_trust: Bool.true }
        _ -> Err "invalid option -${Str.from_utf8_lossy [ch]}"

apply_short_bundle : ParseState, List U8, U64 -> Result ParseState Str
apply_short_bundle = |st, bytes, idx|
    if idx >= List.len bytes then
        Ok st
    else
        ch = Result.with_default (List.get bytes idx) 0
        when apply_short_flag st ch is
            Err msg -> Err msg
            Ok next_st -> apply_short_bundle next_st bytes (idx + 1)

parse : List Str, Bool, Str -> Result CliOptions Str
parse = |raw_args, tui_enabled, default_boot|
    # Drop argv[0] (program name) before normalizing flags.
    flag_args = List.drop_first raw_args 1
    args = normalize_argv flag_args
    n = List.len args

    take_value = |i, flag_name, has_inline, inline_val|
        if has_inline then
            Ok { val: inline_val, next_i: i + 1 }
        else if i + 1 < n then
            Ok { val: Result.with_default (List.get args (i + 1)) "", next_i: i + 2 }
        else
            Err "missing argument for ${flag_name}"

    loop = |i, st|
        if i >= n then
            Ok st
        else
            arg = Result.with_default (List.get args i) ""
            if arg == "--" then
                if i + 1 < n then
                    Err "unexpected argument ${Result.with_default (List.get args (i + 1)) ""}"
                else
                    Ok st
            else if Str.starts_with arg "--" then
                { key, has_val, val } = split_eq arg
                opts = st.opts
                when key is
                    "--help" ->
                        if has_val then
                            Err "unexpected argument for --help"
                        else
                            loop (i + 1) { st & saw_help: Bool.true }

                    "--version" ->
                        if has_val then
                            Err "unexpected argument for --version"
                        else
                            loop (i + 1) { st & saw_version: Bool.true }

                    "--tui" ->
                        if has_val then
                            Err "unexpected argument for --tui"
                        else
                            loop (i + 1) { st & saw_tui: Bool.true }

                    "--repl" ->
                        if has_val then
                            Err "unexpected argument for --repl"
                        else
                            loop (i + 1) { st & saw_repl: Bool.true }

                    "--system-prompt" ->
                        if has_val then
                            Err "unexpected argument for --system-prompt"
                        else
                            loop (i + 1) { st & saw_system_prompt: Bool.true }

                    "--no-session" ->
                        if has_val then
                            Err "unexpected argument for --no-session"
                        else
                            loop (i + 1) { st & opts: { opts & no_session: Bool.true } }

                    "--resume" ->
                        if has_val then
                            Err "unexpected argument for --resume"
                        else
                            loop (i + 1) { st & opts: { opts & resume: Bool.true } }

                    "--continue" ->
                        if has_val then
                            Err "unexpected argument for --continue"
                        else
                            loop (i + 1) { st & opts: { opts & continue_recent: Bool.true } }

                    "--chat" ->
                        if has_val then
                            Err "unexpected argument for --chat"
                        else
                            loop (i + 1) { st & opts: { opts & layout_mode: "chat", has_layout_mode: Bool.true } }

                    "--no-extensions" ->
                        if has_val then
                            Err "unexpected argument for --no-extensions"
                        else
                            loop (i + 1) { st & opts: { opts & load_extensions: Bool.false } }

                    "--no-context-files" ->
                        if has_val then
                            Err "unexpected argument for --no-context-files"
                        else
                            loop (i + 1) { st & opts: { opts & no_context_files: Bool.true } }

                    "--no-prompt-templates" ->
                        if has_val then
                            Err "unexpected argument for --no-prompt-templates"
                        else
                            loop (i + 1) { st & opts: { opts & no_prompt_templates: Bool.true } }

                    "--trust" ->
                        if has_val then
                            Err "unexpected argument for --trust"
                        else
                            loop (i + 1) { st & saw_trust: Bool.true }

                    "--no-trust" ->
                        if has_val then
                            Err "unexpected argument for --no-trust"
                        else
                            loop (i + 1) { st & saw_no_trust: Bool.true }

                    "--print" ->
                        when take_value i "--print" has_val val is
                            Err msg -> Err msg
                            Ok { val: v, next_i } ->
                                loop next_i { st & saw_print: Bool.true, opts: { opts & payload: v, has_payload: Bool.true } }

                    "--eval" ->
                        when take_value i "--eval" has_val val is
                            Err msg -> Err msg
                            Ok { val: v, next_i } ->
                                loop next_i { st & saw_eval: Bool.true, opts: { opts & payload: v, has_payload: Bool.true } }

                    "--boot" ->
                        when take_value i "--boot" has_val val is
                            Err msg -> Err msg
                            Ok { val: v, next_i } ->
                                loop next_i { st & opts: { opts & boot_file: v } }

                    "--agent" ->
                        when take_value i "--agent" has_val val is
                            Err msg -> Err msg
                            Ok { val: v, next_i } ->
                                loop next_i { st & saw_agent: Bool.true, opts: { opts & payload: v, has_payload: Bool.true } }

                    "--model" ->
                        when take_value i "--model" has_val val is
                            Err msg -> Err msg
                            Ok { val: v, next_i } ->
                                loop next_i { st & opts: { opts & model: v, has_model: Bool.true } }

                    "--thinking" ->
                        when take_value i "--thinking" has_val val is
                            Err msg -> Err msg
                            Ok { val: v, next_i } ->
                                loop next_i { st & opts: { opts & thinking_level: v, has_thinking_level: Bool.true } }

                    "--max-tokens" ->
                        when take_value i "--max-tokens" has_val val is
                            Err msg -> Err msg
                            Ok { val: v, next_i } ->
                                when parse_i64_strict v is
                                    Err _ -> Err "invalid argument \"${v}\" to option --max-tokens"
                                    Ok num ->
                                        loop next_i { st & saw_max_tokens: Bool.true, opts: { opts & max_tokens: num } }

                    "--compact" ->
                        when take_value i "--compact" has_val val is
                            Err msg -> Err msg
                            Ok { val: v, next_i } ->
                                when parse_i64_strict v is
                                    Err _ -> Err "invalid argument \"${v}\" to option --compact"
                                    Ok num ->
                                        loop next_i { st & saw_compact: Bool.true, opts: { opts & keep_recent: num } }

                    "--session" ->
                        when take_value i "--session" has_val val is
                            Err msg -> Err msg
                            Ok { val: v, next_i } ->
                                loop next_i { st & opts: { opts & session_file: v, has_session_file: Bool.true } }

                    "--prompt-template" ->
                        when take_value i "--prompt-template" has_val val is
                            Err msg -> Err msg
                            Ok { val: v, next_i } ->
                                loop next_i { st & opts: { opts & prompt_template_file: v, has_prompt_template_file: Bool.true } }

                    _ -> Err "invalid option ${key}"
            else if Str.starts_with arg "-" and arg != "-" then
                bytes = Str.to_utf8 arg
                when apply_short_bundle st bytes 1 is
                    Err msg -> Err msg
                    Ok next_st -> loop (i + 1) next_st
            else
                Err "unexpected argument ${arg}"

    when loop 0 (initial_state tui_enabled default_boot) is
        Err msg -> Err msg
        Ok st ->
            opts0 = st.opts
            if st.saw_help then
                Ok { opts0 & mode: Help }
            else if st.saw_version then
                Ok { opts0 & mode: Version }
            else if mode_count st > 1 then
                Err "choose only one primary mode flag"
            else
                resolved_mode =
                    if st.saw_print then
                        Print
                    else if st.saw_tui then
                        Tui
                    else if st.saw_repl then
                        Repl
                    else if st.saw_eval then
                        Eval
                    else if st.saw_system_prompt then
                        SystemPrompt
                    else if st.saw_agent then
                        Agent
                    else if st.saw_compact then
                        Compact
                    else
                        opts0.mode
                opts1 =
                    if opts0.no_session then
                        { opts0 &
                            mode: resolved_mode,
                            resume: Bool.false,
                            continue_recent: Bool.false,
                            session_file: "",
                            has_session_file: Bool.false,
                        }
                    else
                        { opts0 & mode: resolved_mode }
                if opts1.resume and opts1.continue_recent then
                    Err "--resume and --continue are mutually exclusive"
                else if st.saw_trust and st.saw_no_trust then
                    Err "--trust and --no-trust are mutually exclusive"
                else if opts1.has_thinking_level and !(valid_thinking opts1.thinking_level) then
                    Err "invalid value for --thinking"
                else if st.saw_max_tokens and opts1.max_tokens <= 0 then
                    Err "invalid value for --max-tokens"
                else if opts1.keep_recent < 0 then
                    Err "invalid value for --compact"
                else
                    trust_override =
                        if st.saw_trust then
                            1
                        else if st.saw_no_trust then
                            0
                        else
                            -1
                    Ok { opts1 & trust_override }

usage_text : Str -> Str
usage_text = |program_name|
    lines = [
        "usage: ${program_name} [-hvrca] [--tui] [--repl] [--print=TEXT] [--eval=EXPR] [--boot=FILE] [--system-prompt] [--agent=TEXT] [--model=MODEL] [--thinking=LEVEL] [--max-tokens=N] [--compact=N] [--session=FILE] [--no-session] [--chat] [--no-extensions] [--no-context-files] [--no-prompt-templates] [--prompt-template=FILE] [--no-trust]",
        "",
        "  -h, --help               show help",
        "  -v, --version            show version",
        "  --tui                    run the inline interactive TUI",
        "  --repl                   run the interactive line editor shell",
        "  --print=TEXT             run the bootstrap print-mode handler",
        "  --eval=EXPR              evaluate a Lua expression and print the result",
        "  --boot=FILE              override the Lua bootstrap file",
        "  --system-prompt          print the default coding-agent system prompt",
        "  --agent=TEXT             run a single coding-agent turn",
        "  --model=MODEL            model to use with --agent",
        "  --thinking=LEVEL         thinking level: off, minimal, low, medium, high, xhigh, max",
        "  --max-tokens=N           max output tokens for --agent",
        "  --compact=N              compact the current session, keeping the most recent N messages",
        "  --session=FILE           load and save a JSONL session file",
        "  --no-session             keep the session in memory without saving it",
        "  -r, --resume             pick a session to resume (TUI picker)",
        "  -c, --continue           continue the most recent session for the current directory",
        "  --chat                   use the chat-style TUI (transcript flows into terminal scrollback)",
        "  --no-extensions          disable user extension discovery (alias -ne)",
        "  --no-context-files       disable AGENTS.md and CLAUDE.md discovery (alias -nc)",
        "  --no-prompt-templates    disable prompt template discovery (alias -np)",
        "  --prompt-template=FILE   load an extra prompt template file or directory",
        "  -a, --trust              trust this directory's .psi resources (alias --approve)",
        "  --no-trust               skip this directory's .psi resources (aliases --no-approve, -na)",
        "",
        "  --compact without N defaults to 12.",
        "",
    ]
    Str.join_with lines "\n"

# Length-prefixed key=value encoding so the C host parses structured options
# with zero record-layout ABI coupling and full binary/newline safety in values.
encode_field : Str, Str -> Str
encode_field = |key, value|
    len_str = Num.to_str (List.len (Str.to_utf8 value))
    "${key}=${len_str}:${value}\n"

bool_str : Bool -> Str
bool_str = |b| if b then "1" else "0"

encode_options : CliOptions -> Str
encode_options = |opts|
    parts = [
        encode_field "mode" (Runtime.mode_name opts.mode),
        encode_field "has_payload" (bool_str opts.has_payload),
        encode_field "payload" opts.payload,
        encode_field "boot_file" opts.boot_file,
        encode_field "has_session_file" (bool_str opts.has_session_file),
        encode_field "session_file" opts.session_file,
        encode_field "has_model" (bool_str opts.has_model),
        encode_field "model" opts.model,
        encode_field "has_thinking_level" (bool_str opts.has_thinking_level),
        encode_field "thinking_level" opts.thinking_level,
        encode_field "has_layout_mode" (bool_str opts.has_layout_mode),
        encode_field "layout_mode" opts.layout_mode,
        encode_field "has_prompt_template_file" (bool_str opts.has_prompt_template_file),
        encode_field "prompt_template_file" opts.prompt_template_file,
        encode_field "max_tokens" (Num.to_str opts.max_tokens),
        encode_field "keep_recent" (Num.to_str opts.keep_recent),
        encode_field "resume" (bool_str opts.resume),
        encode_field "continue_recent" (bool_str opts.continue_recent),
        encode_field "no_session" (bool_str opts.no_session),
        encode_field "load_extensions" (bool_str opts.load_extensions),
        encode_field "no_context_files" (bool_str opts.no_context_files),
        encode_field "no_prompt_templates" (bool_str opts.no_prompt_templates),
        encode_field "trust_override" (Num.to_str opts.trust_override),
    ]
    Str.join_with parts ""

expect
    when parse ["psi", "--version"] Bool.true "" is
        Ok opts -> opts.mode == Version
        Err _ -> Bool.false

expect
    when parse ["psi", "-ne", "-nc", "-np", "-na", "--eval", "return 1"] Bool.true "" is
        Ok opts ->
            opts.mode
            == Eval
            and opts.payload
            == "return 1"
            and opts.load_extensions
            == Bool.false
            and opts.no_context_files
            == Bool.true
            and opts.no_prompt_templates
            == Bool.true
            and opts.trust_override
            == 0

        Err _ -> Bool.false

expect
    when parse ["psi", "--compact"] Bool.true "" is
        Ok opts -> opts.mode == Compact and opts.keep_recent == 12
        Err _ -> Bool.false

expect
    when parse ["psi", "--thinking", "sideways", "--eval", "return 1"] Bool.true "" is
        Err msg -> msg == "invalid value for --thinking"
        Ok _ -> Bool.false

expect
    when parse ["psi", "--resume", "--continue"] Bool.true "" is
        Err msg -> msg == "--resume and --continue are mutually exclusive"
        Ok _ -> Bool.false

expect
    when parse ["psi", "--no-session", "--resume", "--continue", "--session", "x.jsonl"] Bool.true "" is
        Ok opts -> opts.no_session and !(opts.resume) and !(opts.continue_recent) and !(opts.has_session_file)
        Err _ -> Bool.false
