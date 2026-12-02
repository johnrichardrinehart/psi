module [
    estimate_tokens,
    calibrate_tokens,
    role_from_name,
    role_name,
    json_session_index,
    shell_quote,
]

estimate_tokens : Str -> U64
estimate_tokens = |text|
    n = List.len (Str.to_utf8 text)
    if n == 0 then
        0
    else
        (n + 3) // 4

calibrate_tokens : U64 -> U64
calibrate_tokens = |pi_tokens|
    max_u64 = Num.max_u64
    if pi_tokens > (max_u64 - 199) // 221 then
        max_u64
    else
        (221 * pi_tokens + 199) // 200

role_from_name : Str -> U32
role_from_name = |name|
    when name is
        "user" -> 0
        "assistant" -> 1
        "tool-call" -> 2
        "tool-result" -> 3
        "branch-summary" -> 5
        "compaction-summary" -> 6
        _ -> 4

role_name : U32 -> Str
role_name = |role|
    when role is
        0 -> "user"
        1 -> "assistant"
        2 -> "tool-call"
        3 -> "tool-result"
        4 -> "custom"
        5 -> "branch-summary"
        6 -> "compaction-summary"
        _ -> "unknown"

shell_quote : Str -> Str
shell_quote = |text|
    bytes = Str.to_utf8 text
    out = List.walk bytes ['\''] |acc, b|
        if b == '\'' then
            acc
            |> List.append '\''
            |> List.append '\\'
            |> List.append '\''
            |> List.append '\''
        else
            List.append acc b
    List.append out '\''
    |> Str.from_utf8_lossy

# Minimal JSON object scanner for session listing metadata (`type` and `timestamp`
# top-level string fields), avoiding full JSON AST allocation.
# Returns:
#   "0" if input is not a valid top-level JSON object
#   "1\n<has_type>\n<type>\n<has_ts>\n<timestamp>" if valid JSON object
is_ws : U8 -> Bool
is_ws = |b| b == ' ' or b == '\t' or b == '\n' or b == '\r'

skip_ws : List U8, U64 -> U64
skip_ws = |bytes, i|
    if i < List.len bytes and is_ws (Result.with_default (List.get bytes i) 0) then
        skip_ws bytes (i + 1)
    else
        i

hex_val : U8 -> Result U32 [BadHex]
hex_val = |b|
    if b >= '0' and b <= '9' then
        Ok (Num.to_u32 (b - '0'))
    else if b >= 'a' and b <= 'f' then
        Ok (Num.to_u32 (b - 'a' + 10))
    else if b >= 'A' and b <= 'F' then
        Ok (Num.to_u32 (b - 'A' + 10))
    else
        Err BadHex

append_utf8 : List U8, U32 -> List U8
append_utf8 = |acc, cp|
    if cp < 0x80 then
        List.append acc (Num.to_u8 cp)
    else if cp < 0x800 then
        acc
        |> List.append (Num.to_u8 (0xc0 + (cp // 0x40)))
        |> List.append (Num.to_u8 (0x80 + (cp % 0x40)))
    else if cp < 0x10000 then
        acc
        |> List.append (Num.to_u8 (0xe0 + (cp // 0x1000)))
        |> List.append (Num.to_u8 (0x80 + ((cp // 0x40) % 0x40)))
        |> List.append (Num.to_u8 (0x80 + (cp % 0x40)))
    else
        acc
        |> List.append (Num.to_u8 (0xf0 + (cp // 0x40000)))
        |> List.append (Num.to_u8 (0x80 + ((cp // 0x1000) % 0x40)))
        |> List.append (Num.to_u8 (0x80 + ((cp // 0x40) % 0x40)))
        |> List.append (Num.to_u8 (0x80 + (cp % 0x40)))

parse_hex4 : List U8, U64 -> Result U32 [BadHex]
parse_hex4 = |bytes, i|
    if i + 4 > List.len bytes then
        Err BadHex
    else
        d0 = hex_val? (Result.with_default (List.get bytes i) 0)
        d1 = hex_val? (Result.with_default (List.get bytes (i + 1)) 0)
        d2 = hex_val? (Result.with_default (List.get bytes (i + 2)) 0)
        d3 = hex_val? (Result.with_default (List.get bytes (i + 3)) 0)
        Ok (d0 * 4096 + d1 * 256 + d2 * 16 + d3)

find_json_str_end : List U8, U64, U64 -> Result U64 [NeedsSlow, Invalid]
find_json_str_end = |bytes, n, i|
    if i >= n then
        Err Invalid
    else
        b = Result.with_default (List.get bytes i) 0
        if b == '"' then
            Ok i
        else if b == '\\' then
            Err NeedsSlow
        else if b < 0x20 then
            Err Invalid
        else
            find_json_str_end bytes n (i + 1)

parse_json_string : List U8, U64 -> Result { str : Str, next : U64 } [Invalid]
parse_json_string = |bytes, start|
    n = List.len bytes
    if start >= n or Result.with_default (List.get bytes start) 0 != '"' then
        Err Invalid
    else
        when find_json_str_end bytes n (start + 1) is
            Ok end_idx ->
                str =
                    List.sublist bytes { start: start + 1, len: end_idx - (start + 1) }
                    |> Str.from_utf8_lossy
                Ok { str, next: end_idx + 1 }

            Err Invalid -> Err Invalid
            Err NeedsSlow ->
                step = |i, acc|
                    if i >= n then
                        Err Invalid
                    else
                        b = Result.with_default (List.get bytes i) 0
                        if b == '"' then
                            Ok { str: Str.from_utf8_lossy acc, next: i + 1 }
                        else if b < 0x20 then
                            Err Invalid
                        else if b == '\\' then
                            if i + 1 >= n then
                                Err Invalid
                            else
                                esc = Result.with_default (List.get bytes (i + 1)) 0
                                when esc is
                                    '"' -> step (i + 2) (List.append acc '"')
                                    '\\' -> step (i + 2) (List.append acc '\\')
                                    '/' -> step (i + 2) (List.append acc '/')
                                    'b' -> step (i + 2) (List.append acc 0x08)
                                    'f' -> step (i + 2) (List.append acc 0x0c)
                                    'n' -> step (i + 2) (List.append acc '\n')
                                    'r' -> step (i + 2) (List.append acc '\r')
                                    't' -> step (i + 2) (List.append acc '\t')
                                    'u' ->
                                        when parse_hex4 bytes (i + 2) is
                                            Err _ -> Err Invalid
                                            Ok cp ->
                                                if cp >= 0xd800 and cp <= 0xdbff and i + 12 <= n then
                                                    b_sl = Result.with_default (List.get bytes (i + 6)) 0
                                                    b_u = Result.with_default (List.get bytes (i + 7)) 0
                                                    if b_sl == '\\' and b_u == 'u' then
                                                        when parse_hex4 bytes (i + 8) is
                                                            Ok low if low >= 0xdc00 and low <= 0xdfff ->
                                                                full = 0x10000 + (cp - 0xd800) * 0x400 + (low - 0xdc00)
                                                                step (i + 12) (append_utf8 acc full)

                                                            _ -> step (i + 6) (append_utf8 acc cp)
                                                    else
                                                        step (i + 6) (append_utf8 acc cp)
                                                else
                                                    step (i + 6) (append_utf8 acc cp)

                                    _ -> Err Invalid
                        else
                            step (i + 1) (List.append acc b)
                step (start + 1) []

skip_json_value : List U8, U64 -> Result U64 [Invalid]
skip_json_value = |bytes, start|
    i = skip_ws bytes start
    n = List.len bytes
    if i >= n then
        Err Invalid
    else
        b = Result.with_default (List.get bytes i) 0
        if b == '"' then
            when parse_json_string bytes i is
                Ok { next } -> Ok next
                Err _ -> Err Invalid
        else if b == '{' then
            skip_json_object bytes (i + 1)
        else if b == '[' then
            skip_json_array bytes (i + 1)
        else if b == 't' then
            if
                i
                + 4
                <= n
                and Result.with_default (List.get bytes (i + 1)) 0
                == 'r'
                and Result.with_default (List.get bytes (i + 2)) 0
                == 'u'
                and Result.with_default (List.get bytes (i + 3)) 0
                == 'e'
            then
                Ok (i + 4)
            else
                Err Invalid
        else if b == 'f' then
            if
                i
                + 5
                <= n
                and Result.with_default (List.get bytes (i + 1)) 0
                == 'a'
                and Result.with_default (List.get bytes (i + 2)) 0
                == 'l'
                and Result.with_default (List.get bytes (i + 3)) 0
                == 's'
                and Result.with_default (List.get bytes (i + 4)) 0
                == 'e'
            then
                Ok (i + 5)
            else
                Err Invalid
        else if b == 'n' then
            if
                i
                + 4
                <= n
                and Result.with_default (List.get bytes (i + 1)) 0
                == 'u'
                and Result.with_default (List.get bytes (i + 2)) 0
                == 'l'
                and Result.with_default (List.get bytes (i + 3)) 0
                == 'l'
            then
                Ok (i + 4)
            else
                Err Invalid
        else if b == '-' or (b >= '0' and b <= '9') then
            skip_json_number bytes i
        else
            Err Invalid

skip_json_number : List U8, U64 -> Result U64 [Invalid]
skip_json_number = |bytes, start|
    n = List.len bytes
    i0 = if start < n and Result.with_default (List.get bytes start) 0 == '-' then start + 1 else start
    if i0 >= n then
        Err Invalid
    else
        first = Result.with_default (List.get bytes i0) 0
        if first < '0' or first > '9' then
            Err Invalid
        else
            scan_digits = |k|
                if k < n then
                    c = Result.with_default (List.get bytes k) 0
                    if c >= '0' and c <= '9' then scan_digits (k + 1) else k
                else
                    k
            i1 = scan_digits (i0 + 1)
            i2 =
                if i1 < n and Result.with_default (List.get bytes i1) 0 == '.' then
                    scan_digits (i1 + 1)
                else
                    i1
            i3 =
                if i2 < n then
                    c = Result.with_default (List.get bytes i2) 0
                    if c == 'e' or c == 'E' then
                        i_sign =
                            if i2 + 1 < n then
                                s = Result.with_default (List.get bytes (i2 + 1)) 0
                                if s == '+' or s == '-' then i2 + 2 else i2 + 1
                            else
                                i2 + 1
                        scan_digits i_sign
                    else
                        i2
                else
                    i2
            Ok i3

skip_json_array : List U8, U64 -> Result U64 [Invalid]
skip_json_array = |bytes, start|
    i0 = skip_ws bytes start
    n = List.len bytes
    if i0 >= n then
        Err Invalid
    else if Result.with_default (List.get bytes i0) 0 == ']' then
        Ok (i0 + 1)
    else
        loop = |i|
            when skip_json_value bytes i is
                Err _ -> Err Invalid
                Ok after_val ->
                    i1 = skip_ws bytes after_val
                    if i1 >= n then
                        Err Invalid
                    else
                        c = Result.with_default (List.get bytes i1) 0
                        if c == ',' then
                            loop (i1 + 1)
                        else if c == ']' then
                            Ok (i1 + 1)
                        else
                            Err Invalid
        loop i0

skip_json_object : List U8, U64 -> Result U64 [Invalid]
skip_json_object = |bytes, start|
    i0 = skip_ws bytes start
    n = List.len bytes
    if i0 >= n then
        Err Invalid
    else if Result.with_default (List.get bytes i0) 0 == '}' then
        Ok (i0 + 1)
    else
        loop = |i|
            ik = skip_ws bytes i
            when parse_json_string bytes ik is
                Err _ -> Err Invalid
                Ok { next: after_key } ->
                    ic = skip_ws bytes after_key
                    if ic >= n or Result.with_default (List.get bytes ic) 0 != ':' then
                        Err Invalid
                    else
                        when skip_json_value bytes (ic + 1) is
                            Err _ -> Err Invalid
                            Ok after_val ->
                                i1 = skip_ws bytes after_val
                                if i1 >= n then
                                    Err Invalid
                                else
                                    c = Result.with_default (List.get bytes i1) 0
                                    if c == ',' then
                                        loop (i1 + 1)
                                    else if c == '}' then
                                        Ok (i1 + 1)
                                    else
                                        Err Invalid
        loop i0

json_session_index : Str -> Str
json_session_index = |text|
    bytes = Str.to_utf8 text
    n = List.len bytes
    i0 = skip_ws bytes 0
    if i0 >= n or Result.with_default (List.get bytes i0) 0 != '{' then
        "0"
    else
        i1 = skip_ws bytes (i0 + 1)
        if i1 >= n then
            "0"
        else if Result.with_default (List.get bytes i1) 0 == '}' then
            "1\n0\n\n0\n"
        else
            loop = |i, has_t, t_val, has_ts, ts_val|
                ik = skip_ws bytes i
                when parse_json_string bytes ik is
                    Err _ -> "0"
                    Ok { str: key, next: after_key } ->
                        ic = skip_ws bytes after_key
                        if ic >= n or Result.with_default (List.get bytes ic) 0 != ':' then
                            "0"
                        else
                            iv = skip_ws bytes (ic + 1)
                            next_state =
                                if key == "type" then
                                    if iv < n and Result.with_default (List.get bytes iv) 0 == '"' then
                                        when parse_json_string bytes iv is
                                            Ok { str: v, next } -> Ok { next, has_t: Bool.true, t_val: v, has_ts, ts_val }
                                            Err _ -> Err Invalid
                                    else
                                        when skip_json_value bytes iv is
                                            Ok next -> Ok { next, has_t: Bool.false, t_val: "", has_ts, ts_val }
                                            Err _ -> Err Invalid
                                else if key == "timestamp" then
                                    if iv < n and Result.with_default (List.get bytes iv) 0 == '"' then
                                        when parse_json_string bytes iv is
                                            Ok { str: v, next } -> Ok { next, has_t, t_val, has_ts: Bool.true, ts_val: v }
                                            Err _ -> Err Invalid
                                    else
                                        when skip_json_value bytes iv is
                                            Ok next -> Ok { next, has_t, t_val, has_ts: Bool.false, ts_val: "" }
                                            Err _ -> Err Invalid
                                else
                                    when skip_json_value bytes iv is
                                        Ok next -> Ok { next, has_t, t_val, has_ts, ts_val }
                                        Err _ -> Err Invalid
                            when next_state is
                                Err _ -> "0"
                                Ok st ->
                                    inext = skip_ws bytes st.next
                                    if inext >= n then
                                        "0"
                                    else
                                        c = Result.with_default (List.get bytes inext) 0
                                        if c == ',' then
                                            loop (inext + 1) st.has_t st.t_val st.has_ts st.ts_val
                                        else if c == '}' then
                                            ht = if st.has_t then "1" else "0"
                                            hts = if st.has_ts then "1" else "0"
                                            t_len = Num.to_str (List.len (Str.to_utf8 st.t_val))
                                            ts_len = Num.to_str (List.len (Str.to_utf8 st.ts_val))
                                            "1\n${ht}:${t_len}:${st.t_val}\n${hts}:${ts_len}:${st.ts_val}"
                                        else
                                            "0"
            loop i1 Bool.false "" Bool.false ""

expect estimate_tokens "" == 0
expect estimate_tokens "abcd" == 1
expect estimate_tokens "abcde" == 2
expect calibrate_tokens 100 == 111
expect role_from_name "user" == 0
expect role_name 2 == "tool-call"
expect shell_quote "a'b" == "'a'\\''b'"
expect json_session_index "{\"type\":\"message\",\"timestamp\":\"2026-01-01T00:00:00Z\",\"nested\":{\"type\":\"ignored\"}}" == "1\n1:7:message\n1:20:2026-01-01T00:00:00Z"
expect json_session_index "[1,2,3]" == "0"
