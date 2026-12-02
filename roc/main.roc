app [
    main!,
    path_expand,
    path_join,
    path_parent,
    path_resolve,
    runtime_version,
    session_calibrate_tokens,
    session_estimate_tokens,
    session_json_index,
    session_role_from_name,
    session_role_name,
    session_shell_quote,
    text_byte_index_for_width,
    text_cell_width,
    text_pad_line,
    text_strip_ansi,
    text_visible_width,
    text_wrap_ansi,
    tui_escape_complete,
    tui_escape_key,
    tui_format_render_frame,
] { pf: platform "platform/main.roc" }

import pf.Host
import Cli
import Path
import Runtime
import Session
import Text
import Tui

main! : List Str => I32
main! = |args|
    program_name = Result.with_default (List.get args 0) "psi"
    tui_enabled = Host.tui_compiled_in! {}
    default_boot = Host.default_boot_file! {}
    when Cli.parse args tui_enabled default_boot is
        Err err_msg ->
            _ = Host.write_stderr! "${err_msg}\n"
            _ = Host.write_stdout! (Cli.usage_text program_name)
            1

        Ok opts ->
            when opts.mode is
                Help ->
                    _ = Host.write_stdout! (Cli.usage_text program_name)
                    0

                Version ->
                    _ = Host.write_stdout! "${Runtime.version}\n"
                    0

                Tui ->
                    is_win = Host.is_windows_host! {}
                    ansi_ok = Runtime.windows_ansi_allowed {
                        is_windows: is_win,
                        os_env: Host.get_env! "OS",
                        psi_ansi: Host.get_env! "PSI_ANSI",
                        wt_session: Host.get_env! "WT_SESSION",
                        ansicon: Host.get_env! "ANSICON",
                        msystem: Host.get_env! "MSYSTEM",
                        term_program: Host.get_env! "TERM_PROGRAM",
                        conemu_ansi: Host.get_env! "ConEmuANSI",
                        term: Host.get_env! "TERM",
                    }
                    final_opts =
                        if ansi_ok then
                            opts
                        else
                            _ = Host.write_stderr! "psi: ANSI/TUI disabled by PSI_ANSI=0; starting --repl instead\n"
                            { opts & mode: Repl }
                    Host.run_mode! (Cli.encode_options final_opts)

                _ ->
                    Host.run_mode! (Cli.encode_options opts)

path_parent : Str -> Str
path_parent = |p| Path.parent_directory p

path_join : Str, Str -> Str
path_join = |base, name| Path.join base name

path_expand : Str, Str -> Str
path_expand = |p, home| Path.expand p home

path_resolve : Str, Str, Str -> Str
path_resolve = |p, home, cwd| Path.resolve p home cwd

runtime_version : U8 -> Str
runtime_version = |_| Runtime.version

session_estimate_tokens : Str -> U64
session_estimate_tokens = |text| Session.estimate_tokens text

session_calibrate_tokens : U64 -> U64
session_calibrate_tokens = |tokens| Session.calibrate_tokens tokens

session_role_from_name : Str -> U32
session_role_from_name = |name| Session.role_from_name name

session_role_name : U32 -> Str
session_role_name = |role| Session.role_name role

session_json_index : Str -> Str
session_json_index = |text| Session.json_session_index text

session_shell_quote : Str -> Str
session_shell_quote = |text| Session.shell_quote text

text_cell_width : U32 -> I32
text_cell_width = |cp| Text.cell_width cp

text_strip_ansi : Str -> Str
text_strip_ansi = |text| Text.strip_ansi text

text_visible_width : Str -> I64
text_visible_width = |text| Text.visible_width text

text_byte_index_for_width : Str, I64, I64, I64 -> I64
text_byte_index_for_width = |text, width, start, finish|
    Text.byte_index_for_width text width start finish

text_pad_line : Str, I64 -> Str
text_pad_line = |text, width| Text.pad_line text width

text_wrap_ansi : Str, I64, Bool -> List Str
text_wrap_ansi = |text, width, preserve| Text.wrap_ansi text width preserve

tui_escape_complete : Str -> Bool
tui_escape_complete = |seq| Tui.escape_sequence_complete seq

tui_escape_key : Str -> Str
tui_escape_key = |seq| Tui.escape_sequence_key seq

tui_format_render_frame : Str, I64, I64, Bool -> Str
tui_format_render_frame = |frame, row, col, visible|
    Tui.format_render_frame frame row col visible
