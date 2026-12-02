module [
    cell_width,
    strip_ansi,
    visible_width,
    byte_index_for_width,
    pad_line,
    wrap_ansi,
]

import UnicodeWidth

esc_byte : U8
esc_byte = 0x1b

bel_byte : U8
bel_byte = 0x07

in_range : U32, U32, U32 -> Bool
in_range = |cp, lo, hi| cp >= lo and cp <= hi

is_control : U32 -> Bool
is_control = |cp|
    cp < 0x20 or in_range cp 0x7f 0x9f

is_regional_indicator : U32 -> Bool
is_regional_indicator = |cp| in_range cp 0x1f1e6 0x1f1ff

is_emoji_modifier : U32 -> Bool
is_emoji_modifier = |cp| in_range cp 0x1f3fb 0x1f3ff

is_indic_linker : U32 -> Bool
is_indic_linker = |cp|
    when cp is
        0x094d
        | 0x09cd
        | 0x0acd
        | 0x0b4d
        | 0x0c4d
        | 0x0d4d
        | 0x1039
        | 0x17d2
        | 0x1a60
        | 0x1b44
        | 0x1bab
        | 0xa9c0
        | 0xaaf6
        | 0x10a3f
        | 0x11133
        | 0x113d0
        | 0x1193e
        | 0x11a47
        | 0x11a99
        | 0x11f42 -> Bool.true

        _ -> Bool.false

is_indic_consonant : U32 -> Bool
is_indic_consonant = |cp|
    if cp < 0x0915 or cp > 0x11f33 then
        Bool.false
    else
        in_range cp 0x0915 0x0939
        or in_range cp 0x0958 0x095f
        or in_range cp 0x0978 0x097f
        or in_range cp 0x0995 0x09a8
        or in_range cp 0x09aa 0x09b0
        or cp
        == 0x09b2
        or in_range cp 0x09b6 0x09b9
        or in_range cp 0x09dc 0x09dd
        or cp
        == 0x09df
        or in_range cp 0x09f0 0x09f1
        or in_range cp 0x0a95 0x0aa8
        or in_range cp 0x0aaa 0x0ab0
        or in_range cp 0x0ab2 0x0ab3
        or in_range cp 0x0ab5 0x0ab9
        or cp
        == 0x0af9
        or in_range cp 0x0b15 0x0b28
        or in_range cp 0x0b2a 0x0b30
        or in_range cp 0x0b32 0x0b33
        or in_range cp 0x0b35 0x0b39
        or in_range cp 0x0b5c 0x0b5d
        or cp
        == 0x0b5f
        or cp
        == 0x0b71
        or in_range cp 0x0c15 0x0c28
        or in_range cp 0x0c2a 0x0c39
        or in_range cp 0x0c58 0x0c5a
        or in_range cp 0x0d15 0x0d3a
        or in_range cp 0x1000 0x102a
        or cp
        == 0x103f
        or in_range cp 0x1050 0x1055
        or in_range cp 0x105a 0x105d
        or cp
        == 0x1061
        or in_range cp 0x1065 0x1066
        or in_range cp 0x106e 0x1070
        or in_range cp 0x1075 0x1081
        or cp
        == 0x108e
        or in_range cp 0x1780 0x17b3
        or in_range cp 0x1a20 0x1a54
        or in_range cp 0x1b0b 0x1b0c
        or in_range cp 0x1b13 0x1b33
        or in_range cp 0x1b45 0x1b4c
        or in_range cp 0x1b83 0x1ba0
        or in_range cp 0x1bae 0x1baf
        or in_range cp 0x1bbb 0x1bbd
        or in_range cp 0xa989 0xa98b
        or in_range cp 0xa98f 0xa9b2
        or in_range cp 0xa9e0 0xa9e4
        or in_range cp 0xa9e7 0xa9ef
        or in_range cp 0xa9fa 0xa9fe
        or in_range cp 0xaa60 0xaa6f
        or in_range cp 0xaa71 0xaa73
        or cp
        == 0xaa7a
        or in_range cp 0xaa7e 0xaa7f
        or in_range cp 0xaae0 0xaaea
        or in_range cp 0xabc0 0xabda
        or cp
        == 0x10a00
        or in_range cp 0x10a10 0x10a13
        or in_range cp 0x10a15 0x10a17
        or in_range cp 0x10a19 0x10a35
        or in_range cp 0x11103 0x11126
        or cp
        == 0x11144
        or cp
        == 0x11147
        or in_range cp 0x11380 0x11389
        or cp
        == 0x1138b
        or cp
        == 0x1138e
        or in_range cp 0x11390 0x113b5
        or in_range cp 0x11900 0x11906
        or cp
        == 0x11909
        or in_range cp 0x1190c 0x11913
        or in_range cp 0x11915 0x11916
        or in_range cp 0x11918 0x1192f
        or cp
        == 0x11a00
        or in_range cp 0x11a0b 0x11a32
        or cp
        == 0x11a50
        or in_range cp 0x11a5c 0x11a83
        or in_range cp 0x11f04 0x11f10
        or in_range cp 0x11f12 0x11f33

cell_width : U32 -> I32
cell_width = |cp|
    if cp > 0x10ffff then
        1
    else
        w = UnicodeWidth.wcwidth cp
        if w < 0 then 0 else w

codepoint_width : U32 -> I64
codepoint_width = |cp|
    if cp == 0x09 then
        3
    else if cp > 0x10ffff then
        1
    else if is_control cp then
        0
    else
        w = UnicodeWidth.wcwidth cp
        if w <= 0 then
            0
        else if w >= 2 then
            2
        else
            1

is_zero_width_cluster_modifier : U32 -> Bool
is_zero_width_cluster_modifier = |cp|
    if cp == 0x200d or cp > 0x10ffff or is_control cp then
        Bool.false
    else
        is_emoji_modifier cp or UnicodeWidth.wcwidth cp == 0

byte_at : List U8, U64 -> U8
byte_at = |bytes, i| Result.with_default (List.get bytes i) 0

read_escape : List U8, U64, U64 -> Result U64 [NotEscape]
read_escape = |bytes, len, i|
    if i >= len or byte_at bytes i != esc_byte then
        Err NotEscape
    else if i + 1 >= len then
        Ok (i + 1)
    else
        next_byte = byte_at bytes (i + 1)
        if next_byte == '[' then
            scan_csi = |j|
                if j >= len then
                    len
                else
                    b = byte_at bytes j
                    if b >= 0x40 and b <= 0x7e then
                        j + 1
                    else
                        scan_csi (j + 1)
            Ok (scan_csi (i + 2))
        else if next_byte == ']' or next_byte == '_' then
            scan_osc = |j|
                if j >= len then
                    len
                else
                    b = byte_at bytes j
                    if b == bel_byte then
                        j + 1
                    else if b == esc_byte and j + 1 < len and byte_at bytes (j + 1) == '\\' then
                        j + 2
                    else
                        scan_osc (j + 1)
            Ok (scan_osc (i + 2))
        else
            Ok (i + 2)

hard_newline_end : List U8, U64, U64 -> Result U64 [NotNewline]
hard_newline_end = |bytes, len, i|
    if i >= len then
        Err NotNewline
    else
        b = byte_at bytes i
        if b == 0x0d then
            next =
                if i + 1 < len and byte_at bytes (i + 1) == 0x0a then
                    i + 2
                else
                    i + 1
            Ok next
        else if b == 0x0a then
            Ok (i + 1)
        else
            Err NotNewline

is_cont : U8 -> Bool
is_cont = |b| b >= 0x80 and b <= 0xbf

decode_utf8 : List U8, U64, U64 -> { cp : U32, next_i : U64 }
decode_utf8 = |bytes, len, i|
    if i >= len then
        { cp: 0, next_i: i }
    else
        b1 = byte_at bytes i
        if b1 < 0x80 then
            { cp: Num.to_u32 b1, next_i: i + 1 }
        else
            b2 = if i + 1 < len then byte_at bytes (i + 1) else 0
            b3 = if i + 2 < len then byte_at bytes (i + 2) else 0
            b4 = if i + 3 < len then byte_at bytes (i + 3) else 0
            if b1 >= 0xc2 and b1 <= 0xdf and is_cont b2 then
                cp = Num.to_u32 (b1 - 0xc0) * 0x40 + Num.to_u32 (b2 - 0x80)
                { cp, next_i: i + 2 }
            else if b1 >= 0xe0 and b1 <= 0xef and is_cont b2 and is_cont b3 then
                cp =
                    Num.to_u32 (b1 - 0xe0)
                    * 0x1000
                    + Num.to_u32 (b2 - 0x80)
                    * 0x40
                    + Num.to_u32 (b3 - 0x80)
                { cp, next_i: i + 3 }
            else if b1 >= 0xf0 and b1 <= 0xf4 and is_cont b2 and is_cont b3 and is_cont b4 then
                cp =
                    Num.to_u32 (b1 - 0xf0)
                    * 0x40000
                    + Num.to_u32 (b2 - 0x80)
                    * 0x1000
                    + Num.to_u32 (b3 - 0x80)
                    * 0x40
                    + Num.to_u32 (b4 - 0x80)
                { cp, next_i: i + 4 }
            else
                { cp: Num.to_u32 b1, next_i: i + 1 }

next_cluster : List U8, U64, U64 -> { next_i : U64, width : I64 }
next_cluster = |bytes, len, start|
    first = decode_utf8 bytes len start
    cp = first.cp
    cluster_is_indic = is_indic_consonant cp
    init =
        if is_regional_indicator cp then
            second = decode_utf8 bytes len first.next_i
            if is_regional_indicator second.cp then
                { i: second.next_i, width: 2 }
            else
                { i: first.next_i, width: 2 }
        else
            { i: first.next_i, width: codepoint_width cp }

    loop = |i, width, indic_chain_valid, indic_linker_pending, saw_zwj|
        if i >= len then
            { next_i: i, width }
        else
            nxt = decode_utf8 bytes len i
            ncp = nxt.cp
            if indic_chain_valid and is_indic_linker ncp then
                loop nxt.next_i width indic_chain_valid Bool.true saw_zwj
            else if ncp == 0x200c then
                loop nxt.next_i width Bool.false Bool.false Bool.false
            else if is_zero_width_cluster_modifier ncp then
                loop nxt.next_i width indic_chain_valid indic_linker_pending saw_zwj
            else if ncp == 0x200d then
                next_zwj = if !cluster_is_indic then Bool.true else saw_zwj
                loop nxt.next_i width indic_chain_valid indic_linker_pending next_zwj
            else if indic_chain_valid and indic_linker_pending and is_indic_consonant ncp then
                loop nxt.next_i (width + codepoint_width ncp) indic_chain_valid Bool.false saw_zwj
            else if saw_zwj then
                nw = codepoint_width ncp
                w1 = if nw > width then nw else width
                w2 = if w1 < 2 then 2 else w1
                loop nxt.next_i w2 indic_chain_valid indic_linker_pending Bool.false
            else
                { next_i: i, width }

    loop init.i init.width cluster_is_indic Bool.false Bool.false

find_special : List U8, U64, U64 -> U64
find_special = |bytes, len, i|
    if i >= len then
        len
    else
        b = byte_at bytes i
        if b >= 0x20 and b <= 0x7e then
            find_special bytes len (i + 1)
        else
            i

find_ascii_word_end : List U8, U64, U64 -> U64
find_ascii_word_end = |bytes, len, i|
    if i >= len then
        len
    else
        b = byte_at bytes i
        if b > 0x20 and b <= 0x7e then
            find_ascii_word_end bytes len (i + 1)
        else
            i

find_esc : List U8, U64, U64 -> U64
find_esc = |bytes, len, i|
    if i >= len then
        len
    else if byte_at bytes i == esc_byte then
        i
    else
        find_esc bytes len (i + 1)

strip_ansi : Str -> Str
strip_ansi = |text|
    bytes = Str.to_utf8 text
    len = List.len bytes
    first_esc = find_esc bytes len 0
    if first_esc == len then
        text
    else
        init = List.sublist bytes { start: 0, len: first_esc }
        loop = |i, acc|
            if i >= len then
                Str.from_utf8_lossy acc
            else
                when read_escape bytes len i is
                    Ok next_i -> loop next_i acc
                    Err _ ->
                        next_esc = find_esc bytes len i
                        span = List.sublist bytes { start: i, len: next_esc - i }
                        loop next_esc (List.concat acc span)
        loop first_esc init

visible_width : Str -> I64
visible_width = |text|
    bytes = Str.to_utf8 text
    len = List.len bytes
    loop = |i, width|
        if i >= len then
            width
        else
            b = byte_at bytes i
            if b >= 0x20 and b <= 0x7e then
                next_special = find_special bytes len (i + 1)
                loop next_special (width + Num.to_i64 (next_special - i))
            else
                when read_escape bytes len i is
                    Ok next_i -> loop next_i width
                    Err _ ->
                        c = next_cluster bytes len i
                        loop c.next_i (width + c.width)
    loop 0 0

byte_index_for_width : Str, I64, I64, I64 -> I64
byte_index_for_width = |text, width_arg, start_arg, finish_arg|
    bytes = Str.to_utf8 text
    total_len = List.len bytes
    end_len =
        if finish_arg < 0 or Num.to_u64 finish_arg > total_len then
            total_len
        else
            Num.to_u64 finish_arg
    start_u =
        if start_arg < 0 then
            0
        else if Num.to_u64 start_arg > end_len then
            end_len
        else
            Num.to_u64 start_arg
    width = if width_arg < 0 then 0 else width_arg
    if width <= 0 then
        Num.to_i64 start_u
    else
        loop = |i, seen|
            if i >= end_len then
                Num.to_i64 end_len
            else
                b = byte_at bytes i
                if b >= 0x20 and b <= 0x7e then
                    next_special = find_special bytes end_len (i + 1)
                    avail = Num.to_i64 (next_special - i)
                    rem = width - seen
                    if avail > rem then
                        Num.to_i64 i + rem
                    else
                        loop next_special (seen + avail)
                else
                    when read_escape bytes end_len i is
                        Ok next_i -> loop next_i seen
                        Err _ ->
                            c = next_cluster bytes end_len i
                            if seen + c.width > width then
                                Num.to_i64 i
                            else
                                loop c.next_i (seen + c.width)
        loop start_u 0

pad_line : Str, I64 -> Str
pad_line = |text, width_arg|
    width = if width_arg < 1 then 1 else width_arg
    vis = visible_width text
    if width <= vis then
        text
    else
        spaces = Num.to_u64 (width - vis)
        Str.concat text (Str.repeat " " spaces)

# ---- ANSI-preserving word wrap ----

sgr_resets : List U8 -> Bool
sgr_resets = |seq|
    len = List.len seq
    if len < 3 or byte_at seq 0 != esc_byte or byte_at seq 1 != '[' or byte_at seq (len - 1) != 'm' then
        Bool.false
    else if len == 3 then
        Bool.true
    else
        loop = |i, val, saw|
            if i + 1 >= len then
                saw and val == 0
            else
                ch = byte_at seq i
                if ch >= '0' and ch <= '9' then
                    loop (i + 1) (val * 10 + Num.to_i64 (ch - '0')) Bool.true
                else if saw and val == 0 then
                    Bool.true
                else
                    loop (i + 1) 0 Bool.false
        loop 2 0 Bool.false

parse_sgr_value : List U8, U64 -> { saw : Bool, value : I64, next_i : U64 }
parse_sgr_value = |seq, start|
    len = List.len seq
    loop = |i, parsed, saw|
        if i + 1 >= len then
            { saw, value: if saw then parsed else 0, next_i: i }
        else
            ch = byte_at seq i
            if ch < '0' or ch > '9' then
                { saw, value: if saw then parsed else 0, next_i: i }
            else
                loop (i + 1) (parsed * 10 + Num.to_i64 (ch - '0')) Bool.true
    loop start 0 Bool.false

update_underline_flag : List U8, Bool -> Bool
update_underline_flag = |seq, current|
    len = List.len seq
    if len < 3 or byte_at seq 0 != esc_byte or byte_at seq 1 != '[' or byte_at seq (len - 1) != 'm' then
        current
    else if sgr_resets seq then
        Bool.false
    else
        skip_color_args = |i, rem|
            if rem <= 0 or i + 1 >= len then
                i
            else
                i0 = if byte_at seq i == ';' then i + 1 else i
                p = parse_sgr_value seq i0
                if !(p.saw) then
                    i0
                else
                    skip_color_args p.next_i (rem - 1)

        loop = |i, ul|
            if i + 1 >= len then
                ul
            else if byte_at seq i == ';' then
                loop (i + 1) ul
            else
                p = parse_sgr_value seq i
                if !(p.saw) then
                    loop (i + 1) ul
                else if p.value == 0 or p.value == 24 then
                    loop p.next_i Bool.false
                else if p.value == 4 then
                    loop p.next_i Bool.true
                else if p.value == 38 or p.value == 48 then
                    i0 = if p.next_i + 1 < len and byte_at seq p.next_i == ';' then p.next_i + 1 else p.next_i
                    pm = parse_sgr_value seq i0
                    if pm.saw then
                        rem = if pm.value == 5 then 1 else if pm.value == 2 then 3 else 0
                        loop (skip_color_args pm.next_i rem) ul
                    else
                        loop pm.next_i ul
                else
                    loop p.next_i ul

        loop 2 current

WrapState : {
    lines : List Str,
    line : List U8,
    line_width : I64,
    word : List U8,
    word_width : I64,
    pending_space : Bool,
    pending_space_width : I64,
    soft_wrapped : Bool,
    width : I64,
    active_underline : Bool,
    active_sgr : List U8,
    active_hyperlink : List U8,
    active_hyperlink_term : U8,
}

init_wrap : I64 -> WrapState
init_wrap = |width| {
    lines: [],
    line: [],
    line_width: 0,
    word: [],
    word_width: 0,
    pending_space: Bool.false,
    pending_space_width: 0,
    soft_wrapped: Bool.false,
    width,
    active_underline: Bool.false,
    active_sgr: [],
    active_hyperlink: [],
    active_hyperlink_term: 0,
}

update_active_osc8 : WrapState, List U8 -> WrapState
update_active_osc8 = |st, seq|
    len = List.len seq
    if
        len
        < 5
        or byte_at seq 0
        != esc_byte
        or byte_at seq 1
        != ']'
        or byte_at seq 2
        != '8'
        or byte_at seq 3
        != ';'
    then
        st
    else
        find_semi = |k|
            if k >= len or byte_at seq k == ';' then k else find_semi (k + 1)
        semi = find_semi 4
        if semi >= len then
            st
        else
            payload_start = semi + 1
            if byte_at seq (len - 1) == bel_byte then
                payload_end = len - 1
                if payload_end <= payload_start then
                    { st & active_hyperlink: [], active_hyperlink_term: 0 }
                else
                    { st & active_hyperlink: seq, active_hyperlink_term: bel_byte }
            else if len >= 2 and byte_at seq (len - 2) == esc_byte and byte_at seq (len - 1) == '\\' then
                payload_end = len - 2
                if payload_end <= payload_start then
                    { st & active_hyperlink: [], active_hyperlink_term: 0 }
                else
                    { st & active_hyperlink: seq, active_hyperlink_term: '\\' }
            else
                st

update_active_sgr : WrapState, List U8 -> WrapState
update_active_sgr = |st, seq|
    len = List.len seq
    if len < 3 or byte_at seq 0 != esc_byte or byte_at seq 1 != '[' or byte_at seq (len - 1) != 'm' then
        st
    else
        ul = update_underline_flag seq st.active_underline
        if sgr_resets seq then
            { st & active_underline: ul, active_sgr: [] }
        else
            { st & active_underline: ul, active_sgr: List.concat st.active_sgr seq }

update_active_escape : WrapState, List U8 -> WrapState
update_active_escape = |st, seq|
    if List.len seq >= 2 and byte_at seq 0 == esc_byte then
        b1 = byte_at seq 1
        if b1 == '[' then
            update_active_sgr st seq
        else if b1 == ']' then
            update_active_osc8 st seq
        else
            st
    else
        st

update_active_from_bytes : WrapState, List U8 -> WrapState
update_active_from_bytes = |st0, bytes|
    len = List.len bytes
    loop = |i, st|
        if i >= len then
            st
        else
            when read_escape bytes len i is
                Ok next_i ->
                    seq = List.sublist bytes { start: i, len: next_i - i }
                    loop next_i (update_active_escape st seq)

                Err _ -> loop (i + 1) st
    loop 0 st0

underline_off_bytes : List U8
underline_off_bytes = [0x1b, '[', '2', '4', 'm']

osc8_close_bel_bytes : List U8
osc8_close_bel_bytes = [0x1b, ']', '8', ';', ';', 0x07]

osc8_close_st_bytes : List U8
osc8_close_st_bytes = [0x1b, ']', '8', ';', ';', 0x1b, '\\']

push_line : WrapState, Bool -> WrapState
push_line = |st, final_line|
    line1 =
        if !final_line and List.len st.line > 0 and st.active_underline then
            List.concat st.line underline_off_bytes
        else
            st.line
    line2 =
        if !final_line and List.len st.line > 0 and List.len st.active_hyperlink > 0 then
            closer = if st.active_hyperlink_term == bel_byte then osc8_close_bel_bytes else osc8_close_st_bytes
            List.concat line1 closer
        else
            line1
    lines1 = List.append st.lines (Str.from_utf8_lossy line2)
    next_line0 =
        if !final_line and List.len st.active_sgr > 0 then
            st.active_sgr
        else
            []
    next_line1 =
        if !final_line and List.len st.active_hyperlink > 0 then
            List.concat next_line0 st.active_hyperlink
        else
            next_line0
    { st & lines: lines1, line: next_line1 }

append_piece : WrapState, List U8, I64 -> WrapState
append_piece = |st, piece, piece_width|
    if piece_width == 0 then
        { st & line: List.concat st.line piece }
    else
        st1 =
            if st.line_width > 0 and st.line_width + piece_width > st.width then
                pushed = push_line st Bool.false
                { pushed & line_width: 0, soft_wrapped: Bool.true }
            else
                st
        { st1 &
            line: List.concat st1.line piece,
            line_width: st1.line_width + piece_width,
            soft_wrapped: Bool.false,
        }

append_spaces : List U8, I64 -> List U8
append_spaces = |buf, count|
    if count <= 0 then
        buf
    else
        List.concat buf (List.repeat ' ' (Num.to_u64 count))

break_long_word : List U8, U64, U64, WrapState -> WrapState
break_long_word = |word_bytes, word_len, j, st|
    if j >= word_len then
        st
    else
        when read_escape word_bytes word_len j is
            Ok next_j ->
                seq = List.sublist word_bytes { start: j, len: next_j - j }
                st_a = { st & line: List.concat st.line seq }
                break_long_word word_bytes word_len next_j (update_active_escape st_a seq)

            Err _ ->
                c = next_cluster word_bytes word_len j
                piece = List.sublist word_bytes { start: j, len: c.next_i - j }
                break_long_word word_bytes word_len c.next_i (append_piece st piece c.width)

flush_word : WrapState -> WrapState
flush_word = |st0|
    if List.len st0.word == 0 then
        st0
    else
        st_sp =
            if st0.pending_space then
                sp_w = if st0.pending_space_width > 0 then st0.pending_space_width else 1
                if st0.line_width == 0 and st0.soft_wrapped then
                    st0
                else if st0.line_width > 0 and st0.line_width + sp_w + st0.word_width > st0.width then
                    pushed = push_line st0 Bool.false
                    { pushed & line_width: 0, soft_wrapped: Bool.true }
                else
                    { st0 &
                        line: append_spaces st0.line sp_w,
                        line_width: st0.line_width + sp_w,
                    }
            else
                st0
        st1 = { st_sp & pending_space: Bool.false, pending_space_width: 0 }
        word_bytes = st1.word
        word_len = List.len word_bytes
        st2 =
            if st1.word_width <= st1.width then
                appended = append_piece st1 word_bytes st1.word_width
                update_active_from_bytes appended word_bytes
            else
                break_long_word word_bytes word_len 0 st1
        { st2 & word: [], word_width: 0 }

wrap_preserve : WrapState, List U8 -> WrapState
wrap_preserve = |st0, bytes|
    len = List.len bytes
    loop = |i, st|
        if i >= len then
            st
        else
            when read_escape bytes len i is
                Ok next_i ->
                    seq = List.sublist bytes { start: i, len: next_i - i }
                    st_a = { st & line: List.concat st.line seq }
                    loop next_i (update_active_escape st_a seq)

                Err _ ->
                    when hard_newline_end bytes len i is
                        Ok next_i ->
                            pushed = push_line st Bool.false
                            loop next_i { pushed & line_width: 0 }

                        Err _ ->
                            c = next_cluster bytes len i
                            piece = List.sublist bytes { start: i, len: c.next_i - i }
                            loop c.next_i (append_piece st piece c.width)
    loop 0 st0

wrap_normal : WrapState, List U8 -> WrapState
wrap_normal = |st0, bytes|
    len = List.len bytes
    loop = |i, st|
        if i >= len then
            flush_word st
        else
            when read_escape bytes len i is
                Ok next_i ->
                    seq = List.sublist bytes { start: i, len: next_i - i }
                    loop next_i { st & word: List.concat st.word seq }

                Err _ ->
                    when hard_newline_end bytes len i is
                        Ok next_i ->
                            flushed = flush_word st
                            pushed = push_line flushed Bool.false
                            loop
                                next_i
                                { pushed &
                                    line_width: 0,
                                    pending_space: Bool.false,
                                    pending_space_width: 0,
                                    soft_wrapped: Bool.false,
                                }

                        Err _ ->
                            b = byte_at bytes i
                            if b == ' ' or b == '\t' then
                                c = next_cluster bytes len i
                                flushed = flush_word st
                                add_w = if c.width > 0 then c.width else 1
                                loop
                                    c.next_i
                                    { flushed &
                                        pending_space: Bool.true,
                                        pending_space_width: flushed.pending_space_width + add_w,
                                    }
                            else if b > 0x20 and b <= 0x7e then
                                word_end = find_ascii_word_end bytes len (i + 1)
                                span = List.sublist bytes { start: i, len: word_end - i }
                                loop
                                    word_end
                                    { st &
                                        word: List.concat st.word span,
                                        word_width: st.word_width + Num.to_i64 (word_end - i),
                                    }
                            else
                                c = next_cluster bytes len i
                                piece = List.sublist bytes { start: i, len: c.next_i - i }
                                loop
                                    c.next_i
                                    { st &
                                        word: List.concat st.word piece,
                                        word_width: st.word_width + c.width,
                                    }
    loop 0 st0

wrap_ansi : Str, I64, Bool -> List Str
wrap_ansi = |text, width_arg, preserve_whitespace|
    width = if width_arg < 1 then 1 else width_arg
    bytes = Str.to_utf8 text
    len = List.len bytes
    if Num.to_i64 len <= width and find_special bytes len 0 == len then
        [text]
    else
        st0 = init_wrap width
        st1 =
            if preserve_whitespace then
                wrap_preserve st0 bytes
            else
                wrap_normal st0 bytes
        st2 =
            if List.len st1.line > 0 or List.len st1.lines == 0 then
                push_line st1 Bool.true
            else
                st1
        st2.lines

expect cell_width 0x41 == 1
expect cell_width 0x4e2d == 2
expect strip_ansi "\u(001b)[31mhello\u(001b)[0m" == "hello"
expect visible_width "\u(001b)[31mhello\u(001b)[0m" == 5
expect visible_width "中文" == 4
expect pad_line "hi" 5 == "hi   "
expect wrap_ansi "hello world" 6 Bool.false == ["hello", "world"]
expect wrap_ansi "\u(001b)[31mhello world\u(001b)[0m" 6 Bool.false == ["\u(001b)[31mhello", "\u(001b)[31mworld\u(001b)[0m"]
