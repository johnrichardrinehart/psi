module [
    version,
    is_truthy,
    is_falsey,
    ascii_contains_ci,
    windows_ansi_allowed,
    mode_name,
]

version : Str
version = "0.4.0"

is_truthy : Str -> Bool
is_truthy = |val|
    val
    == "1"
    or val
    == "on"
    or val
    == "true"
    or val
    == "yes"
    or val
    == "ON"
    or val
    == "TRUE"
    or val
    == "YES"

is_falsey : Str -> Bool
is_falsey = |val|
    val
    == "0"
    or val
    == "off"
    or val
    == "false"
    or val
    == "no"
    or val
    == "OFF"
    or val
    == "FALSE"
    or val
    == "NO"

to_ascii_lower : U8 -> U8
to_ascii_lower = |b|
    if b >= 'A' and b <= 'Z' then
        b + 32
    else
        b

ascii_contains_ci : Str, Str -> Bool
ascii_contains_ci = |haystack, needle|
    h = Str.to_utf8 haystack
    n = Str.to_utf8 needle
    h_len = List.len h
    n_len = List.len n
    if n_len == 0 then
        Bool.true
    else if n_len > h_len then
        Bool.false
    else
        search = |i|
            if i + n_len > h_len then
                Bool.false
            else if match_at h n i 0 n_len then
                Bool.true
            else
                search (i + 1)
        search 0

match_at : List U8, List U8, U64, U64, U64 -> Bool
match_at = |h, n, offset, j, n_len|
    if j >= n_len then
        Bool.true
    else
        hb = Result.with_default (List.get h (offset + j)) 0
        nb = Result.with_default (List.get n j) 0
        if to_ascii_lower hb == to_ascii_lower nb then
            match_at h n offset (j + 1) n_len
        else
            Bool.false

windows_ansi_allowed :
    {
        is_windows : Bool,
        os_env : Str,
        psi_ansi : Str,
        wt_session : Str,
        ansicon : Str,
        msystem : Str,
        term_program : Str,
        conemu_ansi : Str,
        term : Str,
    }
    -> Bool
windows_ansi_allowed = |env|
    win = env.is_windows or env.os_env == "Windows_NT"
    if !win then
        Bool.true
    else if is_falsey env.psi_ansi then
        Bool.false
    else if is_truthy env.psi_ansi then
        Bool.true
    else if
        !(Str.is_empty env.wt_session)
        or !(Str.is_empty env.ansicon)
        or !(Str.is_empty env.msystem)
    then
        Bool.true
    else if ascii_contains_ci env.term_program "mintty" then
        Bool.true
    else if
        env.conemu_ansi
        == "ON"
        or env.conemu_ansi
        == "on"
        or env.conemu_ansi
        == "1"
        or env.conemu_ansi
        == "true"
        or env.conemu_ansi
        == "TRUE"
    then
        Bool.true
    else if
        !(Str.is_empty env.term)
        and env.term
        != "dumb"
        and (
            ascii_contains_ci env.term "cygwin"
            or ascii_contains_ci env.term "msys"
            or ascii_contains_ci env.term "mintty"
        )
    then
        Bool.true
    else
        Bool.true

mode_name : [Help, Version, Print, Eval, Repl, SystemPrompt, Agent, Compact, Tui] -> Str
mode_name = |mode|
    when mode is
        Help -> "help"
        Version -> "version"
        Print -> "print"
        Eval -> "eval"
        Repl -> "repl"
        SystemPrompt -> "system-prompt"
        Agent -> "agent"
        Compact -> "compact"
        Tui -> "tui"

expect ascii_contains_ci "MinTTY-xterm" "mintty" == Bool.true
expect ascii_contains_ci "xterm-256color" "mintty" == Bool.false
expect
    windows_ansi_allowed {
        is_windows: Bool.true,
        os_env: "Windows_NT",
        psi_ansi: "0",
        wt_session: "1",
        ansicon: "",
        msystem: "",
        term_program: "",
        conemu_ansi: "",
        term: "xterm",
    }
    == Bool.false
expect
    windows_ansi_allowed {
        is_windows: Bool.false,
        os_env: "",
        psi_ansi: "0",
        wt_session: "",
        ansicon: "",
        msystem: "",
        term_program: "",
        conemu_ansi: "",
        term: "",
    }
    == Bool.true
