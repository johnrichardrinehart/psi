#![allow(non_camel_case_types, non_snake_case, dead_code)]

use std::ffi::{CStr, CString, c_char, c_double, c_int, c_longlong, c_ulonglong, c_void};
use std::ptr;

#[repr(C)]
pub struct lua_State {
    _opaque: [u8; 0],
}

pub type lua_Integer = c_longlong;
pub type lua_Unsigned = c_ulonglong;
pub type lua_Number = c_double;
pub type lua_KContext = isize;
pub type lua_CFunction = unsafe extern "C" fn(L: *mut lua_State) -> c_int;
pub type lua_KFunction =
    unsafe extern "C" fn(L: *mut lua_State, status: c_int, ctx: lua_KContext) -> c_int;

// Lua 5.5.0 constants (verified against lua.h).
pub const LUA_MULTRET: c_int = -1;
pub const LUA_REGISTRYINDEX: c_int = -(c_int::MAX / 2 + 1000);
pub const LUA_OK: c_int = 0;

pub const LUA_TNONE: c_int = -1;
pub const LUA_TNIL: c_int = 0;
pub const LUA_TBOOLEAN: c_int = 1;
pub const LUA_TLIGHTUSERDATA: c_int = 2;
pub const LUA_TNUMBER: c_int = 3;
pub const LUA_TSTRING: c_int = 4;
pub const LUA_TTABLE: c_int = 5;
pub const LUA_TFUNCTION: c_int = 6;
pub const LUA_TUSERDATA: c_int = 7;
pub const LUA_TTHREAD: c_int = 8;

pub const LUA_NOREF: c_int = -2;

unsafe extern "C" {
    pub fn luaL_newstate() -> *mut lua_State;
    pub fn lua_close(L: *mut lua_State);
    pub fn luaL_openselectedlibs(L: *mut lua_State, load: c_int, preload: c_int);

    pub fn lua_absindex(L: *mut lua_State, idx: c_int) -> c_int;
    pub fn lua_gettop(L: *mut lua_State) -> c_int;
    pub fn lua_settop(L: *mut lua_State, idx: c_int);
    pub fn lua_pushvalue(L: *mut lua_State, idx: c_int);
    pub fn lua_rotate(L: *mut lua_State, idx: c_int, n: c_int);
    pub fn lua_checkstack(L: *mut lua_State, n: c_int) -> c_int;

    pub fn lua_type(L: *mut lua_State, idx: c_int) -> c_int;
    pub fn lua_isinteger(L: *mut lua_State, idx: c_int) -> c_int;
    pub fn lua_tonumberx(L: *mut lua_State, idx: c_int, isnum: *mut c_int) -> lua_Number;
    pub fn lua_tointegerx(L: *mut lua_State, idx: c_int, isnum: *mut c_int) -> lua_Integer;
    pub fn lua_toboolean(L: *mut lua_State, idx: c_int) -> c_int;
    pub fn lua_tolstring(L: *mut lua_State, idx: c_int, len: *mut usize) -> *const c_char;
    pub fn lua_rawlen(L: *mut lua_State, idx: c_int) -> lua_Unsigned;
    pub fn lua_touserdata(L: *mut lua_State, idx: c_int) -> *mut c_void;

    pub fn lua_pushnil(L: *mut lua_State);
    pub fn lua_pushnumber(L: *mut lua_State, n: lua_Number);
    pub fn lua_pushinteger(L: *mut lua_State, n: lua_Integer);
    pub fn lua_pushlstring(L: *mut lua_State, s: *const c_char, len: usize) -> *const c_char;
    pub fn lua_pushstring(L: *mut lua_State, s: *const c_char) -> *const c_char;
    pub fn lua_pushcclosure(L: *mut lua_State, f: lua_CFunction, n: c_int);
    pub fn lua_pushboolean(L: *mut lua_State, b: c_int);
    pub fn lua_pushlightuserdata(L: *mut lua_State, p: *mut c_void);

    pub fn lua_getglobal(L: *mut lua_State, name: *const c_char) -> c_int;
    pub fn lua_getfield(L: *mut lua_State, idx: c_int, k: *const c_char) -> c_int;
    pub fn lua_rawgeti(L: *mut lua_State, idx: c_int, n: lua_Integer) -> c_int;
    pub fn lua_createtable(L: *mut lua_State, narr: c_int, nrec: c_int);
    pub fn lua_newuserdatauv(L: *mut lua_State, sz: usize, nuvalue: c_int) -> *mut c_void;
    pub fn lua_getmetatable(L: *mut lua_State, objindex: c_int) -> c_int;

    pub fn lua_setglobal(L: *mut lua_State, name: *const c_char);
    #[allow(dead_code)]
    pub fn lua_settable(L: *mut lua_State, idx: c_int);
    pub fn lua_setfield(L: *mut lua_State, idx: c_int, k: *const c_char);
    pub fn lua_rawset(L: *mut lua_State, idx: c_int);
    pub fn lua_rawseti(L: *mut lua_State, idx: c_int, n: lua_Integer);
    pub fn lua_setmetatable(L: *mut lua_State, objindex: c_int) -> c_int;

    pub fn lua_pcallk(
        L: *mut lua_State,
        nargs: c_int,
        nresults: c_int,
        errfunc: c_int,
        ctx: lua_KContext,
        k: Option<lua_KFunction>,
    ) -> c_int;
    pub fn lua_error(L: *mut lua_State) -> !;
    pub fn lua_next(L: *mut lua_State, idx: c_int) -> c_int;

    pub fn luaL_checklstring(L: *mut lua_State, arg: c_int, l: *mut usize) -> *const c_char;
    pub fn luaL_optlstring(
        L: *mut lua_State,
        arg: c_int,
        def: *const c_char,
        l: *mut usize,
    ) -> *const c_char;
    pub fn luaL_checkinteger(L: *mut lua_State, arg: c_int) -> lua_Integer;
    pub fn luaL_optinteger(L: *mut lua_State, arg: c_int, def: lua_Integer) -> lua_Integer;
    pub fn luaL_checktype(L: *mut lua_State, arg: c_int, t: c_int);
    pub fn luaL_newmetatable(L: *mut lua_State, tname: *const c_char) -> c_int;
    pub fn luaL_setmetatable(L: *mut lua_State, tname: *const c_char);
    pub fn luaL_checkudata(L: *mut lua_State, ud: c_int, tname: *const c_char) -> *mut c_void;
    pub fn luaL_ref(L: *mut lua_State, t: c_int) -> c_int;
    pub fn luaL_unref(L: *mut lua_State, t: c_int, r: c_int);
    pub fn luaL_loadfilex(L: *mut lua_State, filename: *const c_char, mode: *const c_char)
    -> c_int;
    pub fn luaL_loadbufferx(
        L: *mut lua_State,
        buff: *const c_char,
        sz: usize,
        name: *const c_char,
        mode: *const c_char,
    ) -> c_int;
}

#[inline]
pub unsafe fn luaL_openlibs(L: *mut lua_State) {
    unsafe { luaL_openselectedlibs(L, !0, 0) }
}

#[inline]
pub unsafe fn lua_getextraspace(L: *mut lua_State) -> *mut c_void {
    unsafe { (L as *mut u8).sub(std::mem::size_of::<*mut c_void>()) as *mut c_void }
}

#[inline]
pub unsafe fn lua_pop(L: *mut lua_State, n: c_int) {
    unsafe { lua_settop(L, -n - 1) }
}

#[inline]
pub unsafe fn lua_newtable(L: *mut lua_State) {
    unsafe { lua_createtable(L, 0, 0) }
}

#[inline]
pub unsafe fn lua_pushcfunction(L: *mut lua_State, f: lua_CFunction) {
    unsafe { lua_pushcclosure(L, f, 0) }
}

#[inline]
pub unsafe fn lua_pcall(L: *mut lua_State, nargs: c_int, nresults: c_int, errfunc: c_int) -> c_int {
    unsafe { lua_pcallk(L, nargs, nresults, errfunc, 0, None) }
}

#[inline]
pub unsafe fn lua_remove(L: *mut lua_State, idx: c_int) {
    unsafe {
        lua_rotate(L, idx, -1);
        lua_pop(L, 1);
    }
}

#[inline]
pub unsafe fn lua_tonumber(L: *mut lua_State, idx: c_int) -> lua_Number {
    unsafe { lua_tonumberx(L, idx, ptr::null_mut()) }
}

#[inline]
pub unsafe fn lua_tointeger(L: *mut lua_State, idx: c_int) -> lua_Integer {
    unsafe { lua_tointegerx(L, idx, ptr::null_mut()) }
}

#[inline]
pub unsafe fn lua_isnil(L: *mut lua_State, idx: c_int) -> bool {
    unsafe { lua_type(L, idx) == LUA_TNIL }
}

#[inline]
pub unsafe fn lua_istable(L: *mut lua_State, idx: c_int) -> bool {
    unsafe { lua_type(L, idx) == LUA_TTABLE }
}

#[inline]
pub unsafe fn lua_newuserdata(L: *mut lua_State, sz: usize) -> *mut c_void {
    unsafe { lua_newuserdatauv(L, sz, 1) }
}

#[inline]
pub unsafe fn lua_push_bytes(L: *mut lua_State, bytes: &[u8]) {
    unsafe {
        lua_pushlstring(L, bytes.as_ptr() as *const c_char, bytes.len());
    }
}

#[inline]
pub unsafe fn lua_push_str(L: *mut lua_State, s: &str) {
    unsafe { lua_push_bytes(L, s.as_bytes()) }
}

#[inline]
pub unsafe fn lua_set_field_str(L: *mut lua_State, idx: c_int, key: &CStr) {
    unsafe { lua_setfield(L, idx, key.as_ptr()) }
}

#[inline]
pub unsafe fn lua_get_field_str(L: *mut lua_State, idx: c_int, key: &CStr) -> c_int {
    unsafe { lua_getfield(L, idx, key.as_ptr()) }
}

#[cold]
#[inline(never)]
pub unsafe fn lua_raise_error(L: *mut lua_State, msg: &str) -> ! {
    unsafe {
        lua_push_str(L, msg);
        lua_error(L)
    }
}

pub unsafe fn lua_to_bytes<'a>(L: *mut lua_State, idx: c_int) -> Option<&'a [u8]> {
    let mut len = 0usize;
    let p = unsafe { lua_tolstring(L, idx, &mut len) };
    if p.is_null() {
        None
    } else {
        Some(unsafe { std::slice::from_raw_parts(p as *const u8, len) })
    }
}

pub unsafe fn lua_to_string_lossy(L: *mut lua_State, idx: c_int) -> Option<String> {
    unsafe { lua_to_bytes(L, idx) }.map(|b| String::from_utf8_lossy(b).into_owned())
}

pub unsafe fn lua_check_bytes<'a>(L: *mut lua_State, arg: c_int) -> &'a [u8] {
    let mut len = 0usize;
    let p = unsafe { luaL_checklstring(L, arg, &mut len) };
    if p.is_null() || len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(p as *const u8, len) }
    }
}

pub unsafe fn lua_check_string(L: *mut lua_State, arg: c_int) -> String {
    String::from_utf8_lossy(unsafe { lua_check_bytes(L, arg) }).into_owned()
}

pub unsafe fn lua_opt_bytes(L: *mut lua_State, arg: c_int, def: &[u8]) -> &[u8] {
    unsafe {
        if lua_type(L, arg) <= LUA_TNIL {
            return def;
        }
        let mut len = 0usize;
        let p = luaL_checklstring(L, arg, &mut len);
        if p.is_null() || len == 0 {
            &[]
        } else {
            std::slice::from_raw_parts(p as *const u8, len)
        }
    }
}

pub unsafe fn lua_opt_string(L: *mut lua_State, arg: c_int, def: &str) -> String {
    String::from_utf8_lossy(unsafe { lua_opt_bytes(L, arg, def.as_bytes()) }).into_owned()
}

pub unsafe fn lua_mark_array(L: *mut lua_State) {
    unsafe {
        lua_newtable(L);
        lua_push_str(L, "array");
        lua_set_field_str(L, -2, c"__jsontype");
        lua_setmetatable(L, -2);
    }
}

pub unsafe fn lua_load_buffer(L: *mut lua_State, bytes: &[u8], name: &str) -> c_int {
    let cname = CString::new(name).unwrap_or_else(|_| CString::new("=chunk").unwrap());
    unsafe {
        luaL_loadbufferx(
            L,
            bytes.as_ptr() as *const c_char,
            bytes.len(),
            cname.as_ptr(),
            ptr::null(),
        )
    }
}

#[inline]
pub unsafe fn lua_load_bytecode(L: *mut lua_State, bytes: &[u8], name: &str) -> c_int {
    let cname = CString::new(name).unwrap_or_else(|_| CString::new("=chunk").unwrap());
    unsafe {
        luaL_loadbufferx(
            L,
            bytes.as_ptr() as *const c_char,
            bytes.len(),
            cname.as_ptr(),
            c"b".as_ptr(),
        )
    }
}
