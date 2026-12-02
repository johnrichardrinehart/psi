module [
    escape_sequence_complete,
    escape_sequence_key,
    format_render_frame,
]

is_csi_final : U8 -> Bool
is_csi_final = |b| b >= 0x40 and b <= 0x7e

escape_sequence_complete : Str -> Bool
escape_sequence_complete = |seq|
    bytes = Str.to_utf8 seq
    len = List.len bytes
    if len == 0 then
        Bool.true
    else
        first = Result.with_default (List.get bytes 0) 0
        if first == '[' then
            check = |i|
                if i >= len then
                    Bool.false
                else if is_csi_final (Result.with_default (List.get bytes i) 0) then
                    Bool.true
                else
                    check (i + 1)
            check 1
        else if first == 'O' then
            len >= 2
        else
            Bool.true

parse_uint : List U8, U64 -> Result { val : U64, next : U64 } [NoDigits]
parse_uint = |bytes, start|
    n = List.len bytes
    step = |i, acc, saw|
        if i < n then
            b = Result.with_default (List.get bytes i) 0
            if b >= '0' and b <= '9' then
                step (i + 1) (acc * 10 + Num.to_u64 (b - '0')) Bool.true
            else if saw then
                Ok { val: acc, next: i }
            else
                Err NoDigits
        else if saw then
            Ok { val: acc, next: i }
        else
            Err NoDigits
    step start 0 Bool.false

parse_csi_2 : List U8 -> Result { a : U64, b : U64, final : U8 } [NoMatch]
parse_csi_2 = |bytes|
    n = List.len bytes
    if n < 5 or Result.with_default (List.get bytes 0) 0 != '[' then
        Err NoMatch
    else
        when parse_uint bytes 1 is
            Err _ -> Err NoMatch
            Ok { val: a, next: i1 } ->
                if i1 >= n or Result.with_default (List.get bytes i1) 0 != ';' then
                    Err NoMatch
                else
                    when parse_uint bytes (i1 + 1) is
                        Err _ -> Err NoMatch
                        Ok { val: b, next: i2 } ->
                            if i2 < n then
                                Ok { a, b, final: Result.with_default (List.get bytes i2) 0 }
                            else
                                Err NoMatch

parse_csi_3 : List U8, U64 -> Result { a : U64, b : U64, c : U64, final : U8 } [NoMatch]
parse_csi_3 = |bytes, start|
    n = List.len bytes
    when parse_uint bytes start is
        Err _ -> Err NoMatch
        Ok { val: a, next: i1 } ->
            if i1 >= n or Result.with_default (List.get bytes i1) 0 != ';' then
                Err NoMatch
            else
                when parse_uint bytes (i1 + 1) is
                    Err _ -> Err NoMatch
                    Ok { val: b, next: i2 } ->
                        if i2 >= n or Result.with_default (List.get bytes i2) 0 != ';' then
                            Err NoMatch
                        else
                            when parse_uint bytes (i2 + 1) is
                                Err _ -> Err NoMatch
                                Ok { val: c, next: i3 } ->
                                    if i3 < n then
                                        Ok { a, b, c, final: Result.with_default (List.get bytes i3) 0 }
                                    else
                                        Err NoMatch

escape_sequence_key : Str -> Str
escape_sequence_key = |sequence|
    if Str.is_empty sequence then
        "escape"
    else
        when sequence is
            "b" | "B" -> "alt-b"
            "f" | "F" -> "alt-f"
            "d" | "D" -> "alt-d"
            "y" | "Y" -> "alt-y"
            "\r" | "\n" -> "alt-enter"
            "[A" | "OA" -> "up"
            "[B" | "OB" -> "down"
            "[C" | "OC" -> "right"
            "[D" | "OD" -> "left"
            "[Z" -> "shift-tab"
            "[H" | "OH" | "[1~" | "[7~" -> "home"
            "[F" | "OF" | "[4~" | "[8~" -> "end"
            "[3~" -> "delete"
            "[200~" -> "paste-start"
            "[201~" -> "paste-end"
            "[5~" -> "page-up"
            "[6~" -> "page-down"
            _ ->
                bytes = Str.to_utf8 sequence
                if bytes == [0x08] or bytes == [0x7f] then
                    "alt-backspace"
                else if
                    # SGR mouse: [<button;col;rowM or m
                    List.len bytes
                    >= 7
                    and Result.with_default (List.get bytes 0) 0
                    == '['
                    and Result.with_default (List.get bytes 1) 0
                    == '<'
                then
                    when parse_csi_3 bytes 2 is
                        Ok { a: button, final } if final == 'M' or final == 'm' ->
                            if final == 'M' and Num.bitwise_and button 64 != 0 then
                                low = Num.bitwise_and button 3
                                alt = Num.bitwise_and button 8 != 0
                                if low == 0 then
                                    if alt then "alt-wheel-up" else "wheel-up"
                                else if low == 1 then
                                    if alt then "alt-wheel-down" else "wheel-down"
                                else
                                    ""
                            else
                                ""

                        _ -> ""
                else if List.len bytes >= 5 and Result.with_default (List.get bytes 0) 0 == '[' then
                    when parse_csi_3 bytes 1 is
                        Ok { a: first, b: second, c: third, final } if final == '~' and first == 27 and third == 13 and second >= 2 ->
                            if second == 3 or second == 4 then "alt-enter" else "shift-enter"

                        _ ->
                            when parse_csi_2 bytes is
                                Ok { a: first, b: second, final } ->
                                    if first == 1 and second == 5 then
                                        when final is
                                            'A' -> "ctrl-up"
                                            'B' -> "ctrl-down"
                                            'C' -> "ctrl-right"
                                            'D' -> "ctrl-left"
                                            'H' -> "ctrl-home"
                                            'F' -> "ctrl-end"
                                            _ -> ""
                                    else if first == 1 and second == 3 then
                                        when final is
                                            'A' -> "alt-up"
                                            'B' -> "alt-down"
                                            'C' -> "alt-right"
                                            'D' -> "alt-left"
                                            _ -> ""
                                    else if first == 3 and second == 3 and final == '~' then
                                        "alt-delete"
                                    else if first == 5 and second == 5 and final == '~' then
                                        "ctrl-page-up"
                                    else if first == 6 and second == 5 and final == '~' then
                                        "ctrl-page-down"
                                    else if (final == 'u' or final == '~') and (first == 13 or first == 57414) and second >= 2 then
                                        if second == 3 or second == 4 then "alt-enter" else "shift-enter"
                                    else if final == 'u' and first == 9 and second == 2 then
                                        "shift-tab"
                                    else if final == 'u' and first == 112 and second == 6 then
                                        "shift-ctrl-p"
                                    else if final == 'u' and first == 45 and second == 5 then
                                        "ctrl--"
                                    else
                                        ""

                                Err _ -> ""
                else
                    ""

format_render_frame : Str, I64, I64, Bool -> Str
format_render_frame = |frame, row_arg, col_arg, visible|
    row = if row_arg < 1 then 1 else row_arg
    col = if col_arg < 1 then 1 else col_arg
    sync_begin = "\u(001b)[?2026h"
    sync_end = "\u(001b)[?2026l"
    cursor_hide = "\u(001b)[?25l"
    cursor_show = "\u(001b)[?25h"
    reset_style = "\u(001b)[0m"
    if visible then
        "${sync_begin}${cursor_hide}${frame}${reset_style}\u(001b)[${Num.to_str row};${Num.to_str col}H${cursor_show}${sync_end}"
    else
        "${sync_begin}${cursor_hide}${frame}${reset_style}${sync_end}"

expect escape_sequence_complete "[A" == Bool.true
expect escape_sequence_complete "[1;5" == Bool.false
expect escape_sequence_key "" == "escape"
expect escape_sequence_key "[1;5A" == "ctrl-up"
expect escape_sequence_key "[200~" == "paste-start"
expect escape_sequence_key "[<64;10;5M" == "wheel-up"
expect escape_sequence_key "[<73;10;5M" == "alt-wheel-down"
expect escape_sequence_key "[13;2u" == "shift-enter"
expect escape_sequence_key "[45;5u" == "ctrl--"
