namespace psi_json;

import ffi;
import std;

let DEPTH_MAX: i32 = 1000;

let LUA_TNIL:           i32 = 0;
let LUA_TBOOLEAN:       i32 = 1;
let LUA_TLIGHTUSERDATA: i32 = 2;
let LUA_TNUMBER:        i32 = 3;
let LUA_TSTRING:        i32 = 4;
let LUA_TTABLE:         i32 = 5;

extern fn psi_lua_absindex(L: u64, idx: i32) -> i32;
extern fn psi_lua_gettop(L: u64) -> i32;
extern fn psi_lua_settop(L: u64, idx: i32);
extern fn psi_lua_pop(L: u64, n: i32);
extern fn psi_lua_type(L: u64, idx: i32) -> i32;
extern fn psi_lua_checkstack(L: u64, extra: i32) -> i32;
extern fn psi_lua_toboolean(L: u64, idx: i32) -> i32;
extern fn psi_lua_isinteger(L: u64, idx: i32) -> i32;
extern fn psi_lua_tointeger(L: u64, idx: i32) -> i64;
extern fn psi_lua_tonumber(L: u64, idx: i32) -> f64;
extern fn psi_lua_tolstring_ptr(L: u64, idx: i32, out_len: i64&) -> u64;
extern fn psi_lua_rawlen(L: u64, idx: i32) -> i64;
extern fn psi_lua_rawgeti(L: u64, idx: i32, n: i64) -> i32;
extern fn psi_lua_rawseti(L: u64, idx: i32, n: i64);
extern fn psi_lua_rawset(L: u64, idx: i32);
extern fn psi_lua_rawget(L: u64, idx: i32) -> i32;
extern fn psi_lua_pushnil(L: u64);
extern fn psi_lua_pushboolean(L: u64, b: i32);
extern fn psi_lua_pushinteger(L: u64, v: i64);
extern fn psi_lua_pushnumber(L: u64, v: f64);
extern fn psi_lua_pushlstring(L: u64, s: const u8[:]);
extern fn psi_lua_pushvalue(L: u64, idx: i32);
extern fn psi_lua_push_json_null(L: u64);
extern fn psi_lua_newtable(L: u64);
extern fn psi_lua_next(L: u64, idx: i32) -> i32;
extern fn psi_lua_getmetatable(L: u64, idx: i32) -> i32;
extern fn psi_lua_setmetatable(L: u64, idx: i32) -> i32;
extern fn psi_lua_getfield(L: u64, idx: i32, name: const u8[:]) -> i32;
extern fn psi_lua_setfield(L: u64, idx: i32, name: const u8[:]);
extern fn psi_lua_mark_array(L: u64);
extern fn psi_c_format_f64_ptr(val: f64, out_len: i64&) -> u64;
extern fn psi_c_parse_f64(s: const u8[:], out: f64&) -> bool;

fn view_lua_str(L: u64, idx: i32) -> const u8[:] {
    var len: i64 = 0;
    let p = psi_lua_tolstring_ptr(L, idx, len);
    return ffi::view_bytes(p, len);
}

fn format_f64_into(val: f64, out: u8[>..]&) {
    // Non-finite (NaN / +/-Inf) serializes as JSON null.
    if val != val || val > 1.7976931348623157e308 || val < -1.7976931348623157e308 {
        out.append("null");
        return;
    }
    if val >= -9007199254740991.0 && val <= 9007199254740991.0 {
        let iv = val as! i64;
        if iv == val {
            append_i64(iv, out);
            return;
        }
    }
    append_f64(val, out);
}

var enc_out:      u8[>..];
var dec_scratch:  u8[>..];
var idx_type_buf: u8[>..];
var idx_ts_buf:   u8[>..];
var idx_has_type: bool = false;
var idx_has_ts:   bool = false;

fn bytes_eq(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len {
        return false;
    }
    for i in a.len {
        if a[i] != b[i] {
            return false;
        }
    }
    return true;
}

fn append_json_string(out: u8[>..]&, s: const u8[:]) {
    out.push('"');
    let n = s.len;
    var start: i64 = 0;
    while start < n {
        let rel = find_json_escape(s[start..n]);
        if rel < 0 {
            out.append(s[start..n]);
            break;
        }
        let i = start + rel;
        if i > start {
            out.append(s[start..i]);
        }
        let ch = s[i];
        if ch == '"' {
            out.append("\\\"");
        } else if ch == '\\' {
            out.append("\\\\");
        } else if ch == 0x08 {
            out.append("\\b");
        } else if ch == 0x0c {
            out.append("\\f");
        } else if ch == '\n' {
            out.append("\\n");
        } else if ch == '\r' {
            out.append("\\r");
        } else if ch == '\t' {
            out.append("\\t");
        } else {
            out.append("\\u00");
            out.push("0123456789abcdef"[(ch >> 4) as! i64]);
            out.push("0123456789abcdef"[(ch & 0x0f) as! i64]);
        }
        start = i + 1;
    }
    out.push('"');
}

fn table_is_array(L: u64, raw_idx: i32) -> bool {
    let idx = psi_lua_absindex(L, raw_idx);
    if psi_lua_getmetatable(L, idx) != 0 {
        let t = psi_lua_getfield(L, -1, "__jsontype");
        if t == LUA_TSTRING {
            let jsontype = view_lua_str(L, -1);
            let is_arr = bytes_eq(jsontype, "array");
            let is_obj = bytes_eq(jsontype, "object");
            psi_lua_pop(L, 2);
            if is_arr { return true; }
            if is_obj { return false; }
        } else {
            psi_lua_pop(L, 2);
        }
    }

    let rlen = psi_lua_rawlen(L, idx);
    var count:   i64 = 0;
    var max_int: i64 = 0;
    var all_pos_int = true;
    psi_lua_pushnil(L);
    while psi_lua_next(L, idx) != 0 {
        let kt = psi_lua_type(L, -2);
        if kt == LUA_TSTRING {
            psi_lua_pop(L, 2);
            return false;
        }
        if kt == LUA_TNUMBER && psi_lua_isinteger(L, -2) != 0 {
            let k = psi_lua_tointeger(L, -2);
            if k >= 1 {
                if k > max_int {
                    max_int = k;
                }
            } else {
                all_pos_int = false;
            }
        } else {
            all_pos_int = false;
        }
        count += 1;
        psi_lua_pop(L, 1);
    }
    if count == 0 {
        return false;
    }
    if all_pos_int && max_int == count && count == rlen {
        return true;
    }
    for i in 1..count + 1 {
        let vt = psi_lua_rawgeti(L, idx, i);
        psi_lua_pop(L, 1);
        if vt == LUA_TNIL {
            return false;
        }
    }
    return true;
}

recursive fn encode_value(L: u64, raw_idx: i32, depth: i32) -> bool {
    if depth <= 0 {
        return false;
    }
    let idx = psi_lua_absindex(L, raw_idx);
    let t = psi_lua_type(L, idx);

    if t == LUA_TSTRING {
        append_json_string(enc_out, view_lua_str(L, idx));
        return true;
    }
    if t == LUA_TBOOLEAN {
        enc_out.append(if psi_lua_toboolean(L, idx) != 0 { "true" } else { "false" });
        return true;
    }
    if t == LUA_TNUMBER {
        if psi_lua_isinteger(L, idx) != 0 {
            append_i64(psi_lua_tointeger(L, idx), enc_out);
        } else {
            format_f64_into(psi_lua_tonumber(L, idx), enc_out);
        }
        return true;
    }
    if t == LUA_TNIL {
        enc_out.append("null");
        return true;
    }
    if t == LUA_TTABLE {
        if psi_lua_checkstack(L, 10) == 0 {
            return false;
        }
        if table_is_array(L, idx) {
            enc_out.push('[');
            let n = psi_lua_rawlen(L, idx);
            for i in 1..n + 1 {
                if i > 1 {
                    enc_out.push(',');
                }
                let _ = psi_lua_rawgeti(L, idx, i);
                if !encode_value(L, -1, depth - 1) {
                    psi_lua_pop(L, 1);
                    return false;
                }
                psi_lua_pop(L, 1);
            }
            enc_out.push(']');
            return true;
        }

        enc_out.push('{');
        var first = true;
        var has_seen_tbl = false;
        var seen_idx: i32 = 0;

        if psi_lua_getmetatable(L, idx) != 0 {
            let ot = psi_lua_getfield(L, -1, "__jsonorder");
            if ot == LUA_TTABLE {
                let order_idx = psi_lua_gettop(L);
                psi_lua_newtable(L);
                seen_idx = psi_lua_gettop(L);
                has_seen_tbl = true;
                let n = psi_lua_rawlen(L, order_idx);
                for i in 1..n + 1 {
                    let kt = psi_lua_rawgeti(L, order_idx, i);
                    if kt == LUA_TSTRING {
                        // Check if already emitted in seen_idx
                        psi_lua_pushvalue(L, -1);
                        let st = psi_lua_rawget(L, seen_idx);
                        psi_lua_pop(L, 1);
                        if st == LUA_TNIL {
                            // Fetch value from table idx using key on stack
                            psi_lua_pushvalue(L, -1);
                            let vt = psi_lua_rawget(L, idx);
                            if vt != LUA_TNIL {
                                if !first {
                                    enc_out.push(',');
                                }
                                first = false;
                                append_json_string(enc_out, view_lua_str(L, -2));
                                enc_out.push(':');
                                if !encode_value(L, -1, depth - 1) {
                                    psi_lua_pop(L, 5);
                                    return false;
                                }
                                // seen[key] = true
                                psi_lua_pushvalue(L, -2);
                                psi_lua_pushboolean(L, 1);
                                psi_lua_rawset(L, seen_idx);
                            }
                            psi_lua_pop(L, 1);
                        }
                    }
                    psi_lua_pop(L, 1);
                }
                // Keep seen_idx alive on stack, pop mt and order_idx by swapping or just keep all 3 until done
            } else {
                psi_lua_pop(L, 2);
            }
        }

        psi_lua_pushnil(L);
        while psi_lua_next(L, idx) != 0 {
            if psi_lua_type(L, -2) == LUA_TSTRING {
                var skip = false;
                if has_seen_tbl {
                    psi_lua_pushvalue(L, -2);
                    let st = psi_lua_rawget(L, seen_idx);
                    psi_lua_pop(L, 1);
                    if st != LUA_TNIL {
                        skip = true;
                    }
                }
                if !skip {
                    let key_s = view_lua_str(L, -2);
                    if !bytes_eq(key_s, "__kind") && !bytes_eq(key_s, "__jsontype") {
                        if !first {
                            enc_out.push(',');
                        }
                        first = false;
                        append_json_string(enc_out, key_s);
                        enc_out.push(':');
                        if !encode_value(L, -1, depth - 1) {
                            psi_lua_pop(L, 2);
                            if has_seen_tbl {
                                psi_lua_pop(L, 3);
                            }
                            return false;
                        }
                    }
                }
            }
            psi_lua_pop(L, 1);
        }

        if has_seen_tbl {
            psi_lua_pop(L, 3); // mt, order_idx, seen_idx
        }
        enc_out.push('}');
        return true;
    }

    enc_out.append("null");
    return true;
}

fn encode_lua_to_json(L: u64, idx: i32) -> bool {
    enc_out.clear();
    return encode_value(L, idx, DEPTH_MAX);
}

// --- Direct-to-Lua RFC 8259 JSON parser (zero intermediate AST) ---

fn skip_ws(src: const u8[:], pos: i64&) {
    while pos < src.len {
        let ch = src[pos];
        if ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' {
            pos += 1;
        } else {
            break;
        }
    }
}

fn parse_hex4(src: const u8[:], pos: i64&) -> u32, bool {
    if pos + 4 > src.len {
        return 0, false;
    }
    var val: u32 = 0;
    for k in 4 {
        let ch = src[pos + k];
        var d: u32 = 0;
        if ch >= '0' && ch <= '9' {
            d = ch - '0';
        } else if ch >= 'a' && ch <= 'f' {
            d = ch - 'a' + 10;
        } else if ch >= 'A' && ch <= 'F' {
            d = ch - 'A' + 10;
        } else {
            return 0, false;
        }
        val = (val << 4) | d;
    }
    pos += 4;
    return val, true;
}

fn append_utf8(out: u8[>..]&, cp: u32) -> bool {
    if cp <= 0x7f {
        out.push(cp as! u8);
        return true;
    }
    if cp <= 0x7ff {
        out.push((0xc0 | (cp >> 6)) as! u8);
        out.push((0x80 | (cp & 0x3f)) as! u8);
        return true;
    }
    if cp <= 0xffff {
        out.push((0xe0 | (cp >> 12)) as! u8);
        out.push((0x80 | ((cp >> 6) & 0x3f)) as! u8);
        out.push((0x80 | (cp & 0x3f)) as! u8);
        return true;
    }
    if cp <= 0x10ffff {
        out.push((0xf0 | (cp >> 18)) as! u8);
        out.push((0x80 | ((cp >> 12) & 0x3f)) as! u8);
        out.push((0x80 | ((cp >> 6) & 0x3f)) as! u8);
        out.push((0x80 | (cp & 0x3f)) as! u8);
        return true;
    }
    return false;
}

fn find_next_special(src: const u8[:], start: i64) -> i64 {
    let rel = find_json_escape(src[start..src.len]);
    return if rel >= 0 { start + rel } else { src.len };
}

// Parses a JSON string starting at src[pos] == '"'.
// Returns (used_scratch, start_in_src, end_in_src, ok).
// If used_scratch is false, the slice is src[start_in_src..end_in_src] (zero copy!).
// If used_scratch is true, the decoded bytes are in dec_scratch.
fn parse_string_token(src: const u8[:], pos: i64&) -> bool, i64, i64, bool {
    if pos >= src.len || src[pos] != '"' {
        return false, 0, 0, false;
    }
    pos += 1;
    let start = pos;
    let i = find_next_special(src, start);
    if i >= src.len {
        return false, 0, 0, false;
    }
    let hit = src[i];
    if hit == '"' {
        pos = i + 1;
        return false, start, i, true;
    }
    if hit < 0x20 {
        return false, 0, 0, false;
    }

    dec_scratch.clear();
    if i > start {
        dec_scratch.append(src[start..i]);
    }
    pos = i;

    while pos < src.len {
        let next_spec = find_next_special(src, pos);
        if next_spec > pos {
            dec_scratch.append(src[pos..next_spec]);
            pos = next_spec;
        }
        if pos >= src.len {
            return false, 0, 0, false;
        }
        let ch = src[pos];
        pos += 1;
        if ch == '"' {
            return true, 0, 0, true;
        }
        if ch != '\\' {
            return false, 0, 0, false;
        }
        if pos >= src.len {
            return false, 0, 0, false;
        }
        let esc = src[pos];
        pos += 1;
        if esc == '"' { dec_scratch.push('"'); }
        else if esc == '\\' { dec_scratch.push('\\'); }
        else if esc == '/' { dec_scratch.push('/'); }
        else if esc == 'b' { dec_scratch.push(0x08); }
        else if esc == 'f' { dec_scratch.push(0x0c); }
        else if esc == 'n' { dec_scratch.push('\n'); }
        else if esc == 'r' { dec_scratch.push('\r'); }
        else if esc == 't' { dec_scratch.push('\t'); }
        else if esc == 'u' {
            let cu1, ok1 = parse_hex4(src, pos);
            if !ok1 { return false, 0, 0, false; }
            var cp = cu1;
            if cu1 >= 0xd800 && cu1 <= 0xdbff {
                if pos + 2 > src.len || src[pos] != '\\' || src[pos + 1] != 'u' {
                    return false, 0, 0, false;
                }
                pos += 2;
                let cu2, ok2 = parse_hex4(src, pos);
                if !ok2 || cu2 < 0xdc00 || cu2 > 0xdfff {
                    return false, 0, 0, false;
                }
                cp = 0x10000 + (((cu1 - 0xd800) << 10) | (cu2 - 0xdc00));
            } else if cu1 >= 0xdc00 && cu1 <= 0xdfff {
                return false, 0, 0, false;
            }
            if !append_utf8(dec_scratch, cp) {
                return false, 0, 0, false;
            }
        } else {
            return false, 0, 0, false;
        }
    }
    return false, 0, 0, false;
}

fn parse_i64_json(s: const u8[:]) -> i64, bool {
    if s.len == 0 {
        return 0, false;
    }
    var i: i64 = 0;
    var neg = false;
    if s[0] == '-' {
        neg = true;
        i = 1;
        if i >= s.len { return 0, false; }
    }
    var acc: u64 = 0;
    let max_pos: u64 = 9223372036854775807;
    let max_neg: u64 = 9223372036854775808;
    let limit = if neg { max_neg } else { max_pos };
    while i < s.len {
        let ch = s[i];
        if ch < '0' || ch > '9' { return 0, false; }
        let d = (ch - '0') as! u64;
        if acc > (limit - d) / 10 { return 0, false; }
        acc = acc * 10 + d;
        i += 1;
    }
    if neg {
        if acc == max_neg {
            return -9223372036854775807 - 1, true;
        }
        return -(acc as! i64), true;
    }
    return acc as! i64, true;
}

fn scan_number_span(src: const u8[:], pos: i64&) -> i64, bool, bool {
    let start = pos;
    var is_float = false;
    if pos < src.len && src[pos] == '-' {
        pos += 1;
    }
    if pos >= src.len {
        return start, false, false;
    }
    if src[pos] == '0' {
        pos += 1;
    } else if src[pos] >= '1' && src[pos] <= '9' {
        while pos < src.len && src[pos] >= '0' && src[pos] <= '9' {
            pos += 1;
        }
    } else {
        return start, false, false;
    }
    if pos < src.len && src[pos] == '.' {
        is_float = true;
        pos += 1;
        let frac_start = pos;
        while pos < src.len && src[pos] >= '0' && src[pos] <= '9' {
            pos += 1;
        }
        if pos == frac_start {
            return start, false, false;
        }
    }
    if pos < src.len && (src[pos] == 'e' || src[pos] == 'E') {
        is_float = true;
        pos += 1;
        if pos < src.len && (src[pos] == '+' || src[pos] == '-') {
            pos += 1;
        }
        let exp_start = pos;
        while pos < src.len && src[pos] >= '0' && src[pos] <= '9' {
            pos += 1;
        }
        if pos == exp_start {
            return start, false, false;
        }
    }
    return start, is_float, true;
}

fn parse_number(src: const u8[:], pos: i64&, L: u64) -> bool {
    let start, is_float, ok = scan_number_span(src, pos);
    if !ok {
        return false;
    }
    let slice = src[start..pos];
    if !is_float {
        let iv, iok = parse_i64_json(slice);
        if iok {
            psi_lua_pushinteger(L, iv);
            return true;
        }
    }
    var d: f64 = 0.0;
    if !psi_c_parse_f64(slice, d) {
        return false;
    }
    if d == d && d >= -9223372036854775808.0 && d < 9223372036854775808.0 {
        let iv = d as! i64;
        if d == iv {
            psi_lua_pushinteger(L, iv);
            return true;
        }
    }
    psi_lua_pushnumber(L, d);
    return true;
}

recursive fn parse_value(src: const u8[:], pos: i64&, L: u64, preserve: bool, depth: i32) -> bool {
    if depth <= 0 || psi_lua_checkstack(L, 8) == 0 {
        return false;
    }
    skip_ws(src, pos);
    if pos >= src.len {
        return false;
    }
    let ch = src[pos];
    if ch == '{' {
        pos += 1;
        psi_lua_newtable(L);
        let obj_idx = psi_lua_gettop(L);
        var order_idx: i32 = 0;
        var order_n:   i64 = 1;
        if preserve {
            psi_lua_newtable(L);
            order_idx = psi_lua_gettop(L);
        }
        skip_ws(src, pos);
        if pos < src.len && src[pos] == '}' {
            pos += 1;
        } else {
            loop {
                skip_ws(src, pos);
                let used_s, s0, s1, sok = parse_string_token(src, pos);
                if !sok { return false; }
                if used_s {
                    psi_lua_pushlstring(L, dec_scratch);
                } else {
                    psi_lua_pushlstring(L, src[s0..s1]);
                }
                skip_ws(src, pos);
                if pos >= src.len || src[pos] != ':' { return false; }
                pos += 1;
                if !parse_value(src, pos, L, preserve, depth - 1) { return false; }
                if preserve {
                    psi_lua_pushvalue(L, -2);
                    psi_lua_rawseti(L, order_idx, order_n);
                    order_n += 1;
                }
                psi_lua_rawset(L, obj_idx);

                skip_ws(src, pos);
                if pos >= src.len { return false; }
                if src[pos] == ',' {
                    pos += 1;
                    continue;
                }
                if src[pos] == '}' {
                    pos += 1;
                    break;
                }
                return false;
            }
        }
        if preserve {
            psi_lua_newtable(L);
            psi_lua_pushlstring(L, "object");
            psi_lua_setfield(L, -2, "__jsontype");
            psi_lua_pushvalue(L, order_idx);
            psi_lua_setfield(L, -2, "__jsonorder");
            let _ = psi_lua_setmetatable(L, obj_idx);
            psi_lua_pop(L, 1);
        }
        return true;
    }
    if ch == '[' {
        pos += 1;
        psi_lua_newtable(L);
        psi_lua_mark_array(L);
        var arr_n: i64 = 1;
        skip_ws(src, pos);
        if pos < src.len && src[pos] == ']' {
            pos += 1;
        } else {
            loop {
                if !parse_value(src, pos, L, preserve, depth - 1) { return false; }
                psi_lua_rawseti(L, -2, arr_n);
                arr_n += 1;
                skip_ws(src, pos);
                if pos >= src.len { return false; }
                if src[pos] == ',' {
                    pos += 1;
                    continue;
                }
                if src[pos] == ']' {
                    pos += 1;
                    break;
                }
                return false;
            }
        }
        return true;
    }
    if ch == '"' {
        let used_s, s0, s1, sok = parse_string_token(src, pos);
        if !sok { return false; }
        if used_s {
            psi_lua_pushlstring(L, dec_scratch);
        } else {
            psi_lua_pushlstring(L, src[s0..s1]);
        }
        return true;
    }
    if ch == 't' {
        if pos + 4 <= src.len && bytes_eq(src[pos..pos + 4], "true") {
            pos += 4;
            psi_lua_pushboolean(L, 1);
            return true;
        }
        return false;
    }
    if ch == 'f' {
        if pos + 5 <= src.len && bytes_eq(src[pos..pos + 5], "false") {
            pos += 5;
            psi_lua_pushboolean(L, 0);
            return true;
        }
        return false;
    }
    if ch == 'n' {
        if pos + 4 <= src.len && bytes_eq(src[pos..pos + 4], "null") {
            pos += 4;
            if preserve {
                psi_lua_push_json_null(L);
            } else {
                psi_lua_pushnil(L);
            }
            return true;
        }
        return false;
    }
    if ch == '-' || (ch >= '0' && ch <= '9') {
        return parse_number(src, pos, L);
    }
    return false;
}

recursive fn skip_value(src: const u8[:], pos: i64&, depth: i32) -> bool {
    if depth <= 0 {
        return false;
    }
    skip_ws(src, pos);
    if pos >= src.len {
        return false;
    }
    let ch = src[pos];
    if ch == '{' {
        pos += 1;
        skip_ws(src, pos);
        if pos < src.len && src[pos] == '}' {
            pos += 1;
            return true;
        }
        loop {
            skip_ws(src, pos);
            let _, _, _, sok = parse_string_token(src, pos);
            if !sok { return false; }
            skip_ws(src, pos);
            if pos >= src.len || src[pos] != ':' { return false; }
            pos += 1;
            if !skip_value(src, pos, depth - 1) { return false; }
            skip_ws(src, pos);
            if pos >= src.len { return false; }
            if src[pos] == ',' {
                pos += 1;
                continue;
            }
            if src[pos] == '}' {
                pos += 1;
                return true;
            }
            return false;
        }
    }
    if ch == '[' {
        pos += 1;
        skip_ws(src, pos);
        if pos < src.len && src[pos] == ']' {
            pos += 1;
            return true;
        }
        loop {
            if !skip_value(src, pos, depth - 1) { return false; }
            skip_ws(src, pos);
            if pos >= src.len { return false; }
            if src[pos] == ',' {
                pos += 1;
                continue;
            }
            if src[pos] == ']' {
                pos += 1;
                return true;
            }
            return false;
        }
    }
    if ch == '"' {
        let _, _, _, sok = parse_string_token(src, pos);
        return sok;
    }
    if ch == 't' {
        if pos + 4 <= src.len && bytes_eq(src[pos..pos + 4], "true") {
            pos += 4;
            return true;
        }
        return false;
    }
    if ch == 'f' {
        if pos + 5 <= src.len && bytes_eq(src[pos..pos + 5], "false") {
            pos += 5;
            return true;
        }
        return false;
    }
    if ch == 'n' {
        if pos + 4 <= src.len && bytes_eq(src[pos..pos + 4], "null") {
            pos += 4;
            return true;
        }
        return false;
    }
    if ch == '-' || (ch >= '0' && ch <= '9') {
        let _, _, ok = scan_number_span(src, pos);
        return ok;
    }
    return false;
}

fn decode_json_to_lua(L: u64, src: const u8[:], preserve: bool) -> bool {
    let top = psi_lua_gettop(L);
    var pos: i64 = 0;
    if !parse_value(src, pos, L, preserve, DEPTH_MAX) {
        psi_lua_settop(L, top);
        return false;
    }
    return true;
}

fn parse_session_index(src: const u8[:]) -> bool {
    idx_type_buf.clear();
    idx_ts_buf.clear();
    idx_has_type = false;
    idx_has_ts = false;

    var pos: i64 = 0;
    skip_ws(src, pos);
    if pos >= src.len || src[pos] != '{' {
        return false;
    }
    pos += 1;
    skip_ws(src, pos);
    if pos < src.len && src[pos] == '}' {
        return true;
    }

    loop {
        skip_ws(src, pos);
        let used_s, s0, s1, sok = parse_string_token(src, pos);
        if !sok { return false; }
        let want_type = if used_s { bytes_eq(dec_scratch, "type") } else { bytes_eq(src[s0..s1], "type") };
        let want_ts = if used_s { bytes_eq(dec_scratch, "timestamp") } else { bytes_eq(src[s0..s1], "timestamp") };

        skip_ws(src, pos);
        if pos >= src.len || src[pos] != ':' { return false; }
        pos += 1;
        skip_ws(src, pos);

        if (want_type || want_ts) && pos < src.len && src[pos] == '"' {
            let v_used, v0, v1, vok = parse_string_token(src, pos);
            if !vok { return false; }
            if want_type {
                idx_type_buf.clear();
                if v_used { idx_type_buf.append(dec_scratch); } else { idx_type_buf.append(src[v0..v1]); }
                idx_has_type = true;
            } else {
                idx_ts_buf.clear();
                if v_used { idx_ts_buf.append(dec_scratch); } else { idx_ts_buf.append(src[v0..v1]); }
                idx_has_ts = true;
            }
        } else {
            if want_type {
                idx_type_buf.clear();
                idx_has_type = false;
            } else if want_ts {
                idx_ts_buf.clear();
                idx_has_ts = false;
            }
            if !skip_value(src, pos, DEPTH_MAX) { return false; }
        }

        skip_ws(src, pos);
        if pos >= src.len { return false; }
        if src[pos] == ',' {
            pos += 1;
            continue;
        }
        if src[pos] == '}' {
            return true;
        }
        return false;
    }
}
