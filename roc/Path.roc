module [
    is_abs_path,
    join,
    expand,
    resolve,
    parent_directory,
]

is_ascii_alpha : U8 -> Bool
is_ascii_alpha = |b|
    (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z')

is_sep : U8 -> Bool
is_sep = |b| b == '/' or b == '\\'

is_abs_path : Str -> Bool
is_abs_path = |path|
    bytes = Str.to_utf8 path
    when List.get bytes 0 is
        Err _ -> Bool.false
        Ok b0 ->
            if b0 == '/' then
                Bool.true
            else if is_ascii_alpha b0 then
                b1 = Result.with_default (List.get bytes 1) 0
                b2 = Result.with_default (List.get bytes 2) 0
                b1 == ':' and is_sep b2
            else
                Bool.false

join : Str, Str -> Str
join = |base, name|
    if Str.is_empty base or is_abs_path name or base == "." then
        name
    else if Str.is_empty name then
        base
    else
        base_bytes = Str.to_utf8 base
        last_byte = Result.with_default (List.get base_bytes (List.len base_bytes - 1)) 0
        if is_sep last_byte then
            Str.concat base name
        else
            Str.concat base (Str.concat "/" name)

slice_str : List U8, U64, U64 -> Str
slice_str = |bytes, start, len|
    List.sublist bytes { start, len }
    |> Str.from_utf8_lossy

expand : Str, Str -> Str
expand = |path, home|
    bytes = Str.to_utf8 path
    start =
        when List.get bytes 0 is
            Ok b if b == '@' -> 1
            _ -> 0
    rest_len = List.len bytes - start
    rest = slice_str bytes start rest_len
    first = Result.with_default (List.get bytes start) 0
    second = Result.with_default (List.get bytes (start + 1)) 0
    if first != '~' or (rest_len > 1 and second != '/') then
        rest
    else if Str.is_empty home then
        rest
    else if rest_len == 1 then
        home
    else
        tail = slice_str bytes (start + 2) (List.len bytes - (start + 2))
        join home tail

resolve : Str, Str, Str -> Str
resolve = |path, home, cwd|
    expanded = expand path home
    if is_abs_path expanded then
        expanded
    else
        join cwd expanded

parent_directory : Str -> Str
parent_directory = |path|
    bytes = Str.to_utf8 path
    total = List.len bytes
    if total == 0 then
        "."
    else
        trim_trailing = |pos|
            if pos > 1 and is_sep (Result.with_default (List.get bytes (pos - 1)) 0) then
                trim_trailing (pos - 1)
            else
                pos
        find_sep = |i|
            if i > 0 and !(is_sep (Result.with_default (List.get bytes (i - 1)) 0)) then
                find_sep (i - 1)
            else
                i
        end = trim_trailing total
        sep_idx = find_sep end
        if sep_idx == 0 then
            "."
        else
            parent_end = trim_trailing sep_idx
            if parent_end == 1 and is_sep (Result.with_default (List.get bytes 0) 0) then
                "/"
            else
                slice_str bytes 0 parent_end

expect is_abs_path "/usr/bin" == Bool.true
expect is_abs_path "C:/Users" == Bool.true
expect is_abs_path "relative/path" == Bool.false
expect join "/a/b" "c" == "/a/b/c"
expect join "/a/b/" "c" == "/a/b/c"
expect join "." "c" == "c"
expect join "/a" "/b" == "/b"
expect expand "~/foo" "/home/u" == "/home/u/foo"
expect expand "@~/foo" "/home/u" == "/home/u/foo"
expect expand "~" "/home/u" == "/home/u"
expect expand "@rel/file" "/home/u" == "rel/file"
expect resolve "sub/file" "/home/u" "/work" == "/work/sub/file"
expect resolve "~/file" "/home/u" "/work" == "/home/u/file"
expect parent_directory "/a/b/c" == "/a/b"
expect parent_directory "/a/b/c///" == "/a/b"
expect parent_directory "/a" == "/"
expect parent_directory "/" == "/"
expect parent_directory "file.txt" == "."
expect parent_directory "" == "."
