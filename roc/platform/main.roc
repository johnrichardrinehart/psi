platform "psi-host"
    requires {} {
        main! : List Str => I32,
        path_expand : Str, Str -> Str,
        path_join : Str, Str -> Str,
        path_parent : Str -> Str,
        path_resolve : Str, Str, Str -> Str,
        runtime_version : U8 -> Str,
        session_calibrate_tokens : U64 -> U64,
        session_estimate_tokens : Str -> U64,
        session_json_index : Str -> Str,
        session_role_from_name : Str -> U32,
        session_role_name : U32 -> Str,
        session_shell_quote : Str -> Str,
        text_byte_index_for_width : Str, I64, I64, I64 -> I64,
        text_cell_width : U32 -> I32,
        text_pad_line : Str, I64 -> Str,
        text_strip_ansi : Str -> Str,
        text_visible_width : Str -> I64,
        text_wrap_ansi : Str, I64, Bool -> List Str,
        tui_escape_complete : Str -> Bool,
        tui_escape_key : Str -> Str,
        tui_format_render_frame : Str, I64, I64, Bool -> Str,
    }
    exposes [Host]
    packages {}
    imports []
    provides [
        main_for_host!,
        path_expand_for_host,
        path_join_for_host,
        path_parent_for_host,
        path_resolve_for_host,
        runtime_version_for_host,
        session_calibrate_tokens_for_host,
        session_estimate_tokens_for_host,
        session_json_index_for_host,
        session_role_from_name_for_host,
        session_role_name_for_host,
        session_shell_quote_for_host,
        text_byte_index_for_width_for_host,
        text_cell_width_for_host,
        text_pad_line_for_host,
        text_strip_ansi_for_host,
        text_visible_width_for_host,
        text_wrap_ansi_for_host,
        tui_escape_complete_for_host,
        tui_escape_key_for_host,
        tui_format_render_frame_for_host,
    ]

main_for_host! : List Str => I32
main_for_host! = |args| main! args

path_parent_for_host : Str -> Str
path_parent_for_host = |p| path_parent p

path_join_for_host : Str, Str -> Str
path_join_for_host = |base, name| path_join base name

path_expand_for_host : Str, Str -> Str
path_expand_for_host = |p, home| path_expand p home

path_resolve_for_host : Str, Str, Str -> Str
path_resolve_for_host = |p, home, cwd| path_resolve p home cwd

runtime_version_for_host : U8 -> Str
runtime_version_for_host = |dummy| runtime_version dummy

session_estimate_tokens_for_host : Str -> U64
session_estimate_tokens_for_host = |text| session_estimate_tokens text

session_calibrate_tokens_for_host : U64 -> U64
session_calibrate_tokens_for_host = |tokens| session_calibrate_tokens tokens

session_role_from_name_for_host : Str -> U32
session_role_from_name_for_host = |name| session_role_from_name name

session_role_name_for_host : U32 -> Str
session_role_name_for_host = |role| session_role_name role

session_json_index_for_host : Str -> Str
session_json_index_for_host = |text| session_json_index text

session_shell_quote_for_host : Str -> Str
session_shell_quote_for_host = |text| session_shell_quote text

text_cell_width_for_host : U32 -> I32
text_cell_width_for_host = |cp| text_cell_width cp

text_strip_ansi_for_host : Str -> Str
text_strip_ansi_for_host = |text| text_strip_ansi text

text_visible_width_for_host : Str -> I64
text_visible_width_for_host = |text| text_visible_width text

text_byte_index_for_width_for_host : Str, I64, I64, I64 -> I64
text_byte_index_for_width_for_host = |text, width, start, finish|
    text_byte_index_for_width text width start finish

text_pad_line_for_host : Str, I64 -> Str
text_pad_line_for_host = |text, width| text_pad_line text width

text_wrap_ansi_for_host : Str, I64, Bool -> List Str
text_wrap_ansi_for_host = |text, width, preserve| text_wrap_ansi text width preserve

tui_escape_complete_for_host : Str -> Bool
tui_escape_complete_for_host = |seq| tui_escape_complete seq

tui_escape_key_for_host : Str -> Str
tui_escape_key_for_host = |seq| tui_escape_key seq

tui_format_render_frame_for_host : Str, I64, I64, Bool -> Str
tui_format_render_frame_for_host = |frame, row, col, visible|
    tui_format_render_frame frame row col visible
