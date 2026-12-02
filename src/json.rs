#![allow(non_snake_case)]

use crate::lua_ffi::*;
use std::borrow::Cow;
use std::collections::HashSet;
use std::ffi::{CString, c_int, c_void};
use std::fmt::Write as _;

pub const JSON_DEPTH_MAX: usize = 1000;
pub static JSON_NULL_SENTINEL: u8 = 0;

pub fn json_null_ptr() -> *mut c_void {
    &JSON_NULL_SENTINEL as *const u8 as *mut c_void
}

unsafe fn table_is_array(L: *mut lua_State, idx: c_int) -> bool {
    unsafe {
        let idx = lua_absindex(L, idx);
        if lua_getmetatable(L, idx) != 0 {
            lua_get_field_str(L, -1, c"__jsontype");
            if lua_type(L, -1) == LUA_TSTRING {
                let tag = lua_to_bytes(L, -1);
                let is_arr = tag == Some(b"array");
                let is_obj = tag == Some(b"object");
                lua_pop(L, 2);
                if is_arr {
                    return true;
                }
                if is_obj {
                    return false;
                }
            } else {
                lua_pop(L, 2);
            }
        }

        let mut count: lua_Integer = 0;
        lua_pushnil(L);
        while lua_next(L, idx) != 0 {
            if lua_type(L, -2) == LUA_TSTRING {
                lua_pop(L, 2);
                return false;
            }
            count += 1;
            lua_pop(L, 1);
        }
        if count == 0 {
            return false;
        }
        for i in 1..=count {
            lua_rawgeti(L, idx, i);
            let nil = lua_isnil(L, -1);
            lua_pop(L, 1);
            if nil {
                return false;
            }
        }
        true
    }
}

fn push_escaped_str(out: &mut String, text: &str) {
    let bytes = text.as_bytes();
    let mut start = 0;
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if b >= 0x20 && b != b'"' && b != b'\\' {
            i += 1;
            continue;
        }
        if i > start {
            out.push_str(&text[start..i]);
        }
        match b {
            b'"' => out.push_str("\\\""),
            b'\\' => out.push_str("\\\\"),
            0x08 => out.push_str("\\b"),
            0x0c => out.push_str("\\f"),
            b'\n' => out.push_str("\\n"),
            b'\r' => out.push_str("\\r"),
            b'\t' => out.push_str("\\t"),
            c => {
                let _ = write!(out, "\\u{:04x}", c);
            }
        }
        i += 1;
        start = i;
    }
    if start < bytes.len() {
        out.push_str(&text[start..]);
    }
}

fn push_escaped_json_string(out: &mut String, bytes: &[u8]) {
    out.push('"');
    match std::str::from_utf8(bytes) {
        Ok(text) => push_escaped_str(out, text),
        Err(_) => {
            let lossy = String::from_utf8_lossy(bytes);
            push_escaped_str(out, &lossy);
        }
    }
    out.push('"');
}

unsafe fn encode_value(L: *mut lua_State, idx: c_int, depth: usize, out: &mut String) -> bool {
    if depth == 0 {
        return false;
    }
    unsafe {
        let idx = lua_absindex(L, idx);
        match lua_type(L, idx) {
            LUA_TSTRING => {
                let bytes = lua_to_bytes(L, idx).unwrap_or(&[]);
                push_escaped_json_string(out, bytes);
                true
            }
            LUA_TBOOLEAN => {
                out.push_str(if lua_toboolean(L, idx) != 0 {
                    "true"
                } else {
                    "false"
                });
                true
            }
            LUA_TNUMBER => {
                if lua_isinteger(L, idx) != 0 {
                    let _ = write!(out, "{}", lua_tointeger(L, idx));
                } else {
                    let n = lua_tonumber(L, idx);
                    if n.is_finite() {
                        if n == 0.0 {
                            out.push('0');
                        } else {
                            let _ = write!(out, "{n}");
                        }
                    } else {
                        out.push_str("null");
                    }
                }
                true
            }
            LUA_TNIL => {
                out.push_str("null");
                true
            }
            LUA_TTABLE => {
                if lua_checkstack(L, 8) == 0 {
                    return false;
                }
                if table_is_array(L, idx) {
                    out.push('[');
                    let n = lua_rawlen(L, idx) as lua_Integer;
                    for i in 1..=n {
                        if i > 1 {
                            out.push(',');
                        }
                        lua_rawgeti(L, idx, i);
                        let ok = encode_value(L, -1, depth - 1, out);
                        lua_pop(L, 1);
                        if !ok {
                            return false;
                        }
                    }
                    out.push(']');
                    return true;
                }

                out.push('{');
                let mut seen: Option<HashSet<Vec<u8>>> = None;
                let mut first = true;

                // Emit keys in __jsonorder first when present on metatable.
                if lua_getmetatable(L, idx) != 0 {
                    lua_get_field_str(L, -1, c"__jsonorder");
                    if lua_istable(L, -1) {
                        let order_idx = lua_gettop(L);
                        let n = lua_rawlen(L, order_idx) as lua_Integer;
                        let seen_set = seen.insert(HashSet::with_capacity(n as usize));
                        for i in 1..=n {
                            lua_rawgeti(L, order_idx, i);
                            if lua_type(L, -1) == LUA_TSTRING
                                && let Some(kbytes) = lua_to_bytes(L, -1)
                            {
                                let kvec = kbytes.to_vec();
                                if !seen_set.contains(&kvec)
                                    && let Ok(ckey) = CString::new(kbytes)
                                {
                                    lua_getfield(L, idx, ckey.as_ptr());
                                    if !lua_isnil(L, -1) {
                                        if !first {
                                            out.push(',');
                                        }
                                        first = false;
                                        push_escaped_json_string(out, kbytes);
                                        out.push(':');
                                        let ok = encode_value(L, -1, depth - 1, out);
                                        lua_pop(L, 1);
                                        if !ok {
                                            lua_pop(L, 3);
                                            return false;
                                        }
                                        seen_set.insert(kvec);
                                    } else {
                                        lua_pop(L, 1);
                                    }
                                }
                            }
                            lua_pop(L, 1);
                        }
                    }
                    lua_pop(L, 2);
                }

                lua_pushnil(L);
                while lua_next(L, idx) != 0 {
                    if lua_type(L, -2) == LUA_TSTRING
                        && let Some(kbytes) = lua_to_bytes(L, -2)
                        && kbytes != b"__kind"
                        && kbytes != b"__jsontype"
                        && seen.as_ref().is_none_or(|s| !s.contains(kbytes))
                    {
                        if !first {
                            out.push(',');
                        }
                        first = false;
                        push_escaped_json_string(out, kbytes);
                        out.push(':');
                        if !encode_value(L, -1, depth - 1, out) {
                            lua_pop(L, 2);
                            return false;
                        }
                    }
                    lua_pop(L, 1);
                }
                out.push('}');
                true
            }
            _ => {
                out.push_str("null");
                true
            }
        }
    }
}

pub unsafe fn lfn_json_encode(L: *mut lua_State) -> c_int {
    unsafe {
        if lua_gettop(L) < 1 || lua_isnil(L, 1) {
            lua_push_str(L, "null");
            return 1;
        }
        let mut out = String::with_capacity(128);
        if !encode_value(L, 1, JSON_DEPTH_MAX, &mut out) {
            lua_raise_error(
                L,
                "failed to encode value as JSON (cyclic or too deeply nested)",
            );
        }
        lua_push_str(L, &out);
        1
    }
}

struct Parser<'a> {
    src: &'a [u8],
    pos: usize,
}

impl<'a> Parser<'a> {
    fn new(src: &'a [u8]) -> Self {
        Self { src, pos: 0 }
    }

    fn skip_ws(&mut self) {
        while self.pos < self.src.len()
            && matches!(self.src[self.pos], b' ' | b'\t' | b'\r' | b'\n')
        {
            self.pos += 1;
        }
    }

    fn peek(&self) -> Option<u8> {
        self.src.get(self.pos).copied()
    }

    fn parse_hex4(&mut self) -> Result<u16, ()> {
        if self.pos + 4 > self.src.len() {
            return Err(());
        }
        let mut val: u16 = 0;
        for _ in 0..4 {
            let b = self.src[self.pos];
            self.pos += 1;
            let digit = match b {
                b'0'..=b'9' => (b - b'0') as u16,
                b'a'..=b'f' => (b - b'a' + 10) as u16,
                b'A'..=b'F' => (b - b'A' + 10) as u16,
                _ => return Err(()),
            };
            val = (val << 4) | digit;
        }
        Ok(val)
    }

    fn parse_string(&mut self) -> Result<Cow<'a, str>, ()> {
        if self.peek() != Some(b'"') {
            return Err(());
        }
        self.pos += 1;
        let start = self.pos;

        // Fast path: scan for closing quote without escapes.
        let mut p = start;
        while p < self.src.len() {
            let b = self.src[p];
            if b == b'"' {
                let slice = &self.src[start..p];
                self.pos = p + 1;
                if let Ok(valid) = std::str::from_utf8(slice) {
                    return Ok(Cow::Borrowed(valid));
                }
                return Ok(Cow::Owned(String::from_utf8_lossy(slice).into_owned()));
            }
            if b == b'\\' {
                break;
            }
            if b < 0x20 {
                return Err(());
            }
            p += 1;
        }
        if p >= self.src.len() {
            return Err(());
        }

        // Slow path: string contains escape sequences.
        let mut out = String::with_capacity((p - start).saturating_add(16));
        if p > start {
            match std::str::from_utf8(&self.src[start..p]) {
                Ok(valid) => out.push_str(valid),
                Err(_) => out.push_str(&String::from_utf8_lossy(&self.src[start..p])),
            }
        }
        self.pos = p;

        while self.pos < self.src.len() {
            let b = self.src[self.pos];
            if b == b'"' {
                self.pos += 1;
                return Ok(Cow::Owned(out));
            }
            if b < 0x20 {
                return Err(());
            }
            if b == b'\\' {
                self.pos += 1;
                if self.pos >= self.src.len() {
                    return Err(());
                }
                let esc = self.src[self.pos];
                self.pos += 1;
                match esc {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'b' => out.push('\x08'),
                    b'f' => out.push('\x0c'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    b'u' => {
                        let code = self.parse_hex4()?;
                        if (0xd800..=0xdbff).contains(&code) {
                            if self.pos + 2 <= self.src.len()
                                && self.src[self.pos] == b'\\'
                                && self.src[self.pos + 1] == b'u'
                            {
                                self.pos += 2;
                                let low = self.parse_hex4()?;
                                if !(0xdc00..=0xdfff).contains(&low) {
                                    return Err(());
                                }
                                let cp = 0x10000
                                    + (((code as u32 - 0xd800) << 10) | (low as u32 - 0xdc00));
                                out.push(char::from_u32(cp).ok_or(())?);
                            } else {
                                return Err(());
                            }
                        } else if (0xdc00..=0xdfff).contains(&code) {
                            return Err(());
                        } else {
                            out.push(char::from_u32(code as u32).ok_or(())?);
                        }
                    }
                    _ => return Err(()),
                }
            } else {
                let run_start = self.pos;
                self.pos += 1;
                while self.pos < self.src.len() {
                    let c = self.src[self.pos];
                    if c < 0x20 || c == b'"' || c == b'\\' {
                        break;
                    }
                    self.pos += 1;
                }
                let chunk = &self.src[run_start..self.pos];
                match std::str::from_utf8(chunk) {
                    Ok(valid) => out.push_str(valid),
                    Err(_) => out.push_str(&String::from_utf8_lossy(chunk)),
                }
            }
        }
        Err(())
    }

    fn parse_number(&mut self) -> Result<(bool, i64, f64), ()> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos += 1;
        }
        match self.peek() {
            Some(b'0') => self.pos += 1,
            Some(b'1'..=b'9') => {
                self.pos += 1;
                while matches!(self.peek(), Some(b'0'..=b'9')) {
                    self.pos += 1;
                }
            }
            _ => return Err(()),
        }
        let mut is_float = false;
        if self.peek() == Some(b'.') {
            is_float = true;
            self.pos += 1;
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err(());
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            is_float = true;
            self.pos += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos += 1;
            }
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err(());
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
        }
        let slice = std::str::from_utf8(&self.src[start..self.pos]).map_err(|_| ())?;
        if !is_float && let Ok(i) = slice.parse::<i64>() {
            return Ok((true, i, i as f64));
        }
        let f: f64 = slice.parse().map_err(|_| ())?;
        if f.is_finite() && f >= (i64::MIN as f64) && f <= (i64::MAX as f64) {
            let i = f as i64;
            if (i as f64) == f {
                return Ok((true, i, f));
            }
        }
        Ok((false, 0, f))
    }

    fn skip_value(&mut self, depth: usize) -> Result<(), ()> {
        if depth == 0 {
            return Err(());
        }
        self.skip_ws();
        match self.peek().ok_or(())? {
            b'"' => {
                let _ = self.parse_string()?;
                Ok(())
            }
            b'{' => {
                self.pos += 1;
                self.skip_ws();
                if self.peek() == Some(b'}') {
                    self.pos += 1;
                    return Ok(());
                }
                loop {
                    self.skip_ws();
                    let _ = self.parse_string()?;
                    self.skip_ws();
                    if self.peek() != Some(b':') {
                        return Err(());
                    }
                    self.pos += 1;
                    self.skip_value(depth - 1)?;
                    self.skip_ws();
                    match self.peek() {
                        Some(b',') => self.pos += 1,
                        Some(b'}') => {
                            self.pos += 1;
                            return Ok(());
                        }
                        _ => return Err(()),
                    }
                }
            }
            b'[' => {
                self.pos += 1;
                self.skip_ws();
                if self.peek() == Some(b']') {
                    self.pos += 1;
                    return Ok(());
                }
                loop {
                    self.skip_value(depth - 1)?;
                    self.skip_ws();
                    match self.peek() {
                        Some(b',') => self.pos += 1,
                        Some(b']') => {
                            self.pos += 1;
                            return Ok(());
                        }
                        _ => return Err(()),
                    }
                }
            }
            b't' if self.src[self.pos..].starts_with(b"true") => {
                self.pos += 4;
                Ok(())
            }
            b'f' if self.src[self.pos..].starts_with(b"false") => {
                self.pos += 5;
                Ok(())
            }
            b'n' if self.src[self.pos..].starts_with(b"null") => {
                self.pos += 4;
                Ok(())
            }
            b'-' | b'0'..=b'9' => {
                let _ = self.parse_number()?;
                Ok(())
            }
            _ => Err(()),
        }
    }

    unsafe fn parse_into_lua(
        &mut self,
        L: *mut lua_State,
        preserve: bool,
        depth: usize,
    ) -> Result<(), &'static str> {
        if depth == 0 {
            return Err("invalid JSON");
        }
        unsafe {
            if lua_checkstack(L, 8) == 0 {
                return Err("JSON nesting exceeds Lua stack capacity");
            }
            self.skip_ws();
            let b = self.peek().ok_or("invalid JSON")?;
            match b {
                b'{' => {
                    self.pos += 1;
                    lua_newtable(L);
                    let obj_idx = lua_gettop(L);
                    let mut order_idx = 0;
                    let mut n: lua_Integer = 1;
                    if preserve {
                        lua_newtable(L);
                        order_idx = lua_gettop(L);
                    }
                    self.skip_ws();
                    if self.peek() == Some(b'}') {
                        self.pos += 1;
                    } else {
                        loop {
                            self.skip_ws();
                            let key = self.parse_string().map_err(|_| "invalid JSON")?;
                            self.skip_ws();
                            if self.peek() != Some(b':') {
                                return Err("invalid JSON");
                            }
                            self.pos += 1;
                            lua_push_str(L, &key);
                            if preserve {
                                lua_pushvalue(L, -1);
                                lua_rawseti(L, order_idx, n);
                                n += 1;
                            }
                            self.parse_into_lua(L, preserve, depth - 1)?;
                            lua_rawset(L, obj_idx);
                            self.skip_ws();
                            match self.peek() {
                                Some(b',') => self.pos += 1,
                                Some(b'}') => {
                                    self.pos += 1;
                                    break;
                                }
                                _ => return Err("invalid JSON"),
                            }
                        }
                    }
                    if preserve {
                        lua_newtable(L);
                        lua_push_str(L, "object");
                        lua_set_field_str(L, -2, c"__jsontype");
                        lua_pushvalue(L, order_idx);
                        lua_set_field_str(L, -2, c"__jsonorder");
                        lua_setmetatable(L, obj_idx);
                        lua_pop(L, 1);
                    }
                    Ok(())
                }
                b'[' => {
                    self.pos += 1;
                    lua_newtable(L);
                    lua_mark_array(L);
                    let arr_idx = lua_gettop(L);
                    let mut idx: lua_Integer = 1;
                    self.skip_ws();
                    if self.peek() == Some(b']') {
                        self.pos += 1;
                    } else {
                        loop {
                            self.parse_into_lua(L, preserve, depth - 1)?;
                            lua_rawseti(L, arr_idx, idx);
                            idx += 1;
                            self.skip_ws();
                            match self.peek() {
                                Some(b',') => self.pos += 1,
                                Some(b']') => {
                                    self.pos += 1;
                                    break;
                                }
                                _ => return Err("invalid JSON"),
                            }
                        }
                    }
                    Ok(())
                }
                b'"' => {
                    let s = self.parse_string().map_err(|_| "invalid JSON")?;
                    lua_push_str(L, &s);
                    Ok(())
                }
                b't' if self.src[self.pos..].starts_with(b"true") => {
                    self.pos += 4;
                    lua_pushboolean(L, 1);
                    Ok(())
                }
                b'f' if self.src[self.pos..].starts_with(b"false") => {
                    self.pos += 5;
                    lua_pushboolean(L, 0);
                    Ok(())
                }
                b'n' if self.src[self.pos..].starts_with(b"null") => {
                    self.pos += 4;
                    if preserve {
                        lua_pushlightuserdata(L, json_null_ptr());
                    } else {
                        lua_pushnil(L);
                    }
                    Ok(())
                }
                b'-' | b'0'..=b'9' => {
                    let (is_int, iv, fv) = self.parse_number().map_err(|_| "invalid JSON")?;
                    if is_int {
                        lua_pushinteger(L, iv);
                    } else {
                        lua_pushnumber(L, fv);
                    }
                    Ok(())
                }
                _ => Err("invalid JSON"),
            }
        }
    }
}

pub unsafe fn lfn_json_decode(L: *mut lua_State) -> c_int {
    unsafe {
        let bytes = lua_check_bytes(L, 1);
        if bytes.is_empty() {
            lua_pushnil(L);
            return 1;
        }
        let preserve = lua_toboolean(L, 2) != 0;
        let top = lua_gettop(L);
        let mut parser = Parser::new(bytes);
        let res = parser.parse_into_lua(L, preserve, JSON_DEPTH_MAX);
        if let Err(msg) = res {
            lua_settop(L, top);
            lua_raise_error(L, msg);
        }
        parser.skip_ws();
        if parser.pos != parser.src.len() {
            lua_settop(L, top);
            lua_raise_error(L, "invalid JSON");
        }
        1
    }
}

pub fn extract_session_index(bytes: &[u8]) -> Option<(Option<String>, Option<String>)> {
    let mut p = Parser::new(bytes);
    p.skip_ws();
    if p.peek() != Some(b'{') {
        return None;
    }
    p.pos += 1;
    p.skip_ws();
    let mut ty: Option<String> = None;
    let mut ts: Option<String> = None;
    if p.peek() == Some(b'}') {
        p.pos += 1;
    } else {
        loop {
            p.skip_ws();
            let key = p.parse_string().ok()?;
            p.skip_ws();
            if p.peek() != Some(b':') {
                return None;
            }
            p.pos += 1;
            p.skip_ws();
            if key == "type" && p.peek() == Some(b'"') {
                ty = Some(p.parse_string().ok()?.into_owned());
            } else if key == "timestamp" && p.peek() == Some(b'"') {
                ts = Some(p.parse_string().ok()?.into_owned());
            } else {
                p.skip_value(JSON_DEPTH_MAX).ok()?;
            }
            p.skip_ws();
            match p.peek() {
                Some(b',') => p.pos += 1,
                Some(b'}') => {
                    p.pos += 1;
                    break;
                }
                _ => return None,
            }
        }
    }
    p.skip_ws();
    if p.pos != p.src.len() {
        return None;
    }
    Some((ty, ts))
}

pub unsafe fn lfn_json_session_index(L: *mut lua_State) -> c_int {
    unsafe {
        let bytes = lua_check_bytes(L, 1);
        let Some((ty, ts)) = extract_session_index(bytes) else {
            return 0;
        };
        lua_pushboolean(L, 1);
        match ty {
            Some(s) => lua_push_str(L, &s),
            None => lua_pushnil(L),
        }
        match ts {
            Some(s) => lua_push_str(L, &s),
            None => lua_pushnil(L),
        }
        3
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn session_index_extracts_type_and_timestamp() {
        let line = br#"{"type":"message","timestamp":"2026-12-02T00:00:00Z","nested":{"a":[1,2]}}"#;
        assert_eq!(
            extract_session_index(line),
            Some((
                Some("message".to_string()),
                Some("2026-12-02T00:00:00Z".to_string())
            ))
        );
        assert_eq!(extract_session_index(b"[1,2,3]"), None);
        assert_eq!(extract_session_index(b"{invalid"), None);
    }

    #[test]
    fn parser_decodes_surrogate_pair() {
        let mut p = Parser::new(br#""\uD83D\uDE00""#);
        assert_eq!(p.parse_string().unwrap(), "😀");
    }
}
