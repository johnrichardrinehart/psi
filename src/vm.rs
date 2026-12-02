#![allow(non_snake_case)]

use crate::abort::{AbortSignal, SigintGuard};
use crate::cli::{CliOptions, PSI_GIT_COMMIT, PSI_VERSION};
use crate::embedded;
use crate::fs_ops;
use crate::http::{self, HttpPollOutcome, HttpStream};
use crate::json;
use crate::lua_ffi::*;
use crate::process::{self, PollOutcome, ProcessHandle};
use crate::repl;
use crate::session::{MessageRole, Session};
use crate::tui::{self, TuiState};
use crate::tui_text;
use std::ffi::{CStr, CString, c_int};
use std::io::{self, Write};
use std::ptr;
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const PROCESS_HANDLE_MT: &CStr = c"psi.process_handle";
const HTTP_STREAM_MT: &CStr = c"psi.http_stream";

#[derive(Default)]
pub struct UsageStats {
    pub input: i64,
    pub output: i64,
    pub cache_read: i64,
    pub cache_write: i64,
    pub total: i64,
    pub context_window: i64,
}

pub struct HostContext {
    pub boot_file: Option<String>,
    pub session: *mut Session,
    pub abort_signal: AbortSignal,
    pub tui_active: bool,
    pub tui_state: TuiState,
    pub tui_tick_callback_ref: c_int,
    pub tui_tool_progress_callback_ref: c_int,
    pub usage: UsageStats,
}

unsafe fn host_ctx(L: *mut lua_State) -> &'static mut HostContext {
    unsafe {
        let slot = lua_getextraspace(L) as *mut *mut HostContext;
        &mut **slot
    }
}

unsafe fn require_tui(L: *mut lua_State) {
    unsafe {
        if !cfg!(feature = "tui") {
            lua_raise_error(L, "TUI support is not compiled in");
        }
        let host = host_ctx(L);
        if !host.tui_active {
            lua_raise_error(L, "TUI API is only available in --tui mode");
        }
    }
}

unsafe fn emit_tui_callback_error(L: *mut lua_State, label: &str, detail: &str) -> bool {
    unsafe {
        let host = host_ctx(L);
        if !host.tui_active {
            return false;
        }
        let message = format!("Lua error in {label}: {detail}");
        let top = lua_gettop(L);
        lua_getglobal(L, c"psi".as_ptr());
        if lua_type(L, -1) == LUA_TTABLE {
            lua_get_field_str(L, -1, c"notice");
            if lua_type(L, -1) == LUA_TTABLE {
                lua_get_field_str(L, -1, c"error");
                if lua_type(L, -1) == LUA_TFUNCTION {
                    lua_push_str(L, &message);
                    if lua_pcall(L, 1, 0, 0) == LUA_OK {
                        lua_settop(L, top);
                        return true;
                    }
                }
            }
        }
        lua_settop(L, top);
        false
    }
}

unsafe fn set_registry_callback(L: *mut lua_State, slot: &mut c_int, arg_index: c_int) {
    unsafe {
        if *slot != LUA_NOREF {
            luaL_unref(L, LUA_REGISTRYINDEX, *slot);
            *slot = LUA_NOREF;
        }
        if lua_isnil(L, arg_index) {
            return;
        }
        luaL_checktype(L, arg_index, LUA_TFUNCTION);
        lua_pushvalue(L, arg_index);
        *slot = luaL_ref(L, LUA_REGISTRYINDEX);
    }
}

// ------------------------------------------------------------------
// Lua FFI primitives
// ------------------------------------------------------------------

unsafe extern "C" fn lfn_version(L: *mut lua_State) -> c_int {
    unsafe {
        lua_push_str(L, PSI_VERSION);
        1
    }
}

unsafe extern "C" fn lfn_log(L: *mut lua_State) -> c_int {
    unsafe {
        let msg = lua_check_string(L, 1);
        let _ = writeln!(io::stderr(), "[psi] {msg}");
        0
    }
}

unsafe extern "C" fn lfn_cell_width(L: *mut lua_State) -> c_int {
    unsafe {
        let cp = luaL_checkinteger(L, 1);
        lua_pushinteger(L, tui_text::cell_width(cp));
        1
    }
}

unsafe extern "C" fn lfn_tui_text_strip_ansi(L: *mut lua_State) -> c_int {
    unsafe {
        let text = lua_opt_bytes(L, 1, b"");
        let stripped = tui_text::strip_ansi(text);
        lua_push_bytes(L, &stripped);
        1
    }
}

unsafe extern "C" fn lfn_tui_text_visible_width(L: *mut lua_State) -> c_int {
    unsafe {
        let text = lua_opt_bytes(L, 1, b"");
        lua_pushinteger(L, tui_text::visible_width(text) as lua_Integer);
        1
    }
}

unsafe extern "C" fn lfn_tui_text_byte_index_for_width(L: *mut lua_State) -> c_int {
    unsafe {
        let text = lua_opt_bytes(L, 1, b"");
        let width = luaL_optinteger(L, 2, 0).max(0) as usize;
        let start = luaL_optinteger(L, 3, 0).max(0) as usize;
        let finish_arg = luaL_optinteger(L, 4, text.len() as lua_Integer);
        let finish = if finish_arg < 0 || finish_arg as usize > text.len() {
            text.len()
        } else {
            finish_arg as usize
        };
        let idx = tui_text::byte_index_for_width(text, width, start, finish);
        lua_pushinteger(L, idx as lua_Integer);
        1
    }
}

unsafe extern "C" fn lfn_tui_text_pad_line(L: *mut lua_State) -> c_int {
    unsafe {
        let text = lua_opt_bytes(L, 1, b"");
        let width = luaL_optinteger(L, 2, 1).max(1) as usize;
        let padded = tui_text::pad_line(text, width);
        lua_push_bytes(L, &padded);
        1
    }
}

unsafe extern "C" fn lfn_tui_text_wrap_ansi(L: *mut lua_State) -> c_int {
    unsafe {
        let text = lua_opt_bytes(L, 1, b"");
        let width = luaL_optinteger(L, 2, 1).max(1) as usize;
        let mut preserve_whitespace = false;
        if lua_istable(L, 3) {
            lua_get_field_str(L, 3, c"preserve_whitespace");
            preserve_whitespace = lua_toboolean(L, -1) != 0;
            lua_pop(L, 1);
        }
        let lines = tui_text::wrap_ansi(text, width, preserve_whitespace);
        lua_createtable(L, lines.len() as c_int, 0);
        for (i, line) in lines.iter().enumerate() {
            lua_push_bytes(L, line);
            lua_rawseti(L, -2, (i + 1) as lua_Integer);
        }
        1
    }
}

// Wrappers for fs_ops
unsafe extern "C" fn lfn_read_file(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_read_file(L) }
}
unsafe extern "C" fn lfn_read_file_prefix(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_read_file_prefix(L) }
}
unsafe extern "C" fn lfn_read_file_limited(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_read_file_limited(L) }
}
unsafe extern "C" fn lfn_read_file_bytes(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_read_file_bytes(L) }
}
unsafe extern "C" fn lfn_read_file_slice(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_read_file_slice(L) }
}
unsafe extern "C" fn lfn_file_write(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_file_write(L) }
}
unsafe extern "C" fn lfn_file_write_secure(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_file_write_secure(L) }
}
unsafe extern "C" fn lfn_file_try_lock(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_file_try_lock(L) }
}
unsafe extern "C" fn lfn_file_write_atomic(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_file_write_atomic(L) }
}
unsafe extern "C" fn lfn_file_append(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_file_append(L, true) }
}
unsafe extern "C" fn lfn_file_append_nosync(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_file_append(L, false) }
}
unsafe extern "C" fn lfn_tempfile_path(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_tempfile_path(L) }
}
unsafe extern "C" fn lfn_random_bytes(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_random_bytes(L) }
}
unsafe extern "C" fn lfn_current_date(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_current_date(L) }
}
unsafe extern "C" fn lfn_cwd(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_cwd(L) }
}
unsafe extern "C" fn lfn_parent_directory(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_parent_directory(L) }
}
unsafe extern "C" fn lfn_path_join(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_path_join(L) }
}
unsafe extern "C" fn lfn_path_expand(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_path_expand(L) }
}
unsafe extern "C" fn lfn_path_resolve(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_path_resolve(L) }
}
unsafe extern "C" fn lfn_path_realpath(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_path_realpath(L) }
}
unsafe extern "C" fn lfn_file_exists(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_file_exists(L) }
}
unsafe extern "C" fn lfn_file_type(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_file_type(L) }
}
unsafe extern "C" fn lfn_file_mode(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_file_mode(L) }
}
unsafe extern "C" fn lfn_file_chmod(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_file_chmod(L) }
}
unsafe extern "C" fn lfn_list_dir(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_list_dir(L) }
}
unsafe extern "C" fn lfn_mkdir_p(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_mkdir_p(L) }
}
unsafe extern "C" fn lfn_mkdir_parent(L: *mut lua_State) -> c_int {
    unsafe { fs_ops::lfn_mkdir_parent(L) }
}

// JSON
unsafe extern "C" fn lfn_json_encode(L: *mut lua_State) -> c_int {
    unsafe { json::lfn_json_encode(L) }
}
unsafe extern "C" fn lfn_json_decode(L: *mut lua_State) -> c_int {
    unsafe { json::lfn_json_decode(L) }
}
unsafe extern "C" fn lfn_json_session_index(L: *mut lua_State) -> c_int {
    unsafe { json::lfn_json_session_index(L) }
}

// Session
unsafe fn get_session(L: *mut lua_State) -> Option<&'static mut Session> {
    unsafe {
        let ptr = host_ctx(L).session;
        if ptr.is_null() { None } else { Some(&mut *ptr) }
    }
}

unsafe extern "C" fn lfn_session_message_count(L: *mut lua_State) -> c_int {
    unsafe {
        let count = get_session(L).map_or(0, |s| s.count());
        lua_pushinteger(L, count as lua_Integer);
        1
    }
}

unsafe extern "C" fn lfn_session_append(L: *mut lua_State) -> c_int {
    unsafe {
        let role = lua_check_string(L, 1);
        let text = lua_check_string(L, 2);
        let data = if lua_type(L, 3) == LUA_TSTRING {
            lua_to_string_lossy(L, 3)
        } else {
            None
        };
        let estimate = if lua_type(L, 4) == LUA_TNUMBER {
            let v = lua_tointeger(L, 4);
            (v >= 0).then_some(v as usize)
        } else {
            None
        };
        if let Some(s) = get_session(L) {
            s.append(MessageRole::from_name(&role), text, data, estimate);
            lua_pushboolean(L, 1);
        } else {
            lua_pushboolean(L, 0);
        }
        1
    }
}

unsafe extern "C" fn lfn_session_clear(L: *mut lua_State) -> c_int {
    unsafe {
        if let Some(s) = get_session(L) {
            s.clear();
            lua_pushboolean(L, 1);
        } else {
            lua_pushboolean(L, 0);
        }
        1
    }
}

unsafe fn push_session_messages_range(L: *mut lua_State, start_1based: i64) -> c_int {
    unsafe {
        lua_newtable(L);
        lua_mark_array(L);
        let Some(s) = get_session(L) else {
            return 1;
        };
        let start = (start_1based.max(1) - 1) as usize;
        if start >= s.messages.len() {
            return 1;
        }
        for (out_idx, msg) in s.messages[start..].iter().enumerate() {
            lua_newtable(L);
            lua_push_str(L, msg.role.as_str());
            lua_set_field_str(L, -2, c"role");
            lua_push_str(L, &msg.text);
            lua_set_field_str(L, -2, c"text");
            if let Some(ref data) = msg.data_json {
                lua_push_str(L, data);
                lua_set_field_str(L, -2, c"data");
            }
            lua_rawseti(L, -2, (out_idx + 1) as lua_Integer);
        }
        1
    }
}

unsafe extern "C" fn lfn_session_messages(L: *mut lua_State) -> c_int {
    unsafe { push_session_messages_range(L, 1) }
}

unsafe extern "C" fn lfn_session_messages_from(L: *mut lua_State) -> c_int {
    unsafe {
        let start = luaL_optinteger(L, 1, 1);
        push_session_messages_range(L, start)
    }
}

unsafe extern "C" fn lfn_session_token_estimate_from(L: *mut lua_State) -> c_int {
    unsafe {
        let start = luaL_optinteger(L, 1, 1).max(1) as usize;
        let est = get_session(L).map_or(0, |s| s.token_estimate_from(start));
        lua_pushinteger(L, est as lua_Integer);
        1
    }
}

unsafe extern "C" fn lfn_session_keep_recent_by_tokens(L: *mut lua_State) -> c_int {
    unsafe {
        let target = luaL_optinteger(L, 1, 0).max(0) as usize;
        let keep = get_session(L).map_or(0, |s| s.keep_recent_by_tokens(target));
        lua_pushinteger(L, keep as lua_Integer);
        1
    }
}

unsafe extern "C" fn lfn_session_set_id(L: *mut lua_State) -> c_int {
    unsafe {
        let val = (lua_type(L, 1) == LUA_TSTRING)
            .then(|| lua_to_string_lossy(L, 1))
            .flatten();
        if let Some(s) = get_session(L) {
            s.id = val;
            lua_pushboolean(L, 1);
        } else {
            lua_pushboolean(L, 0);
        }
        1
    }
}

unsafe extern "C" fn lfn_session_set_path(L: *mut lua_State) -> c_int {
    unsafe {
        let val = (lua_type(L, 1) == LUA_TSTRING)
            .then(|| lua_to_string_lossy(L, 1))
            .flatten();
        if let Some(s) = get_session(L) {
            s.path = val;
            lua_pushboolean(L, 1);
        } else {
            lua_pushboolean(L, 0);
        }
        1
    }
}

unsafe extern "C" fn lfn_session_set_parent_id(L: *mut lua_State) -> c_int {
    unsafe {
        let val = (lua_type(L, 1) == LUA_TSTRING)
            .then(|| lua_to_string_lossy(L, 1))
            .flatten();
        if let Some(s) = get_session(L) {
            s.parent_id = val;
            lua_pushboolean(L, 1);
        } else {
            lua_pushboolean(L, 0);
        }
        1
    }
}

unsafe extern "C" fn lfn_session_id(L: *mut lua_State) -> c_int {
    unsafe {
        match get_session(L).and_then(|s| s.id.as_deref()) {
            Some(v) => lua_push_str(L, v),
            None => lua_pushnil(L),
        }
        1
    }
}

unsafe extern "C" fn lfn_session_path(L: *mut lua_State) -> c_int {
    unsafe {
        match get_session(L).and_then(|s| s.path.as_deref()) {
            Some(v) => lua_push_str(L, v),
            None => lua_pushnil(L),
        }
        1
    }
}

unsafe extern "C" fn lfn_session_parent_id(L: *mut lua_State) -> c_int {
    unsafe {
        match get_session(L).and_then(|s| s.parent_id.as_deref()) {
            Some(v) => lua_push_str(L, v),
            None => lua_pushnil(L),
        }
        1
    }
}

// Process primitives
unsafe fn collect_string_array(L: *mut lua_State, idx: c_int) -> Option<Vec<String>> {
    unsafe {
        luaL_checktype(L, idx, LUA_TTABLE);
        let n = lua_rawlen(L, idx) as lua_Integer;
        if n <= 0 {
            return None;
        }
        let mut out = Vec::with_capacity(n as usize);
        for i in 1..=n {
            lua_rawgeti(L, idx, i);
            let t = lua_type(L, -1);
            if t != LUA_TSTRING && t != LUA_TNUMBER {
                lua_pop(L, 1);
                return None;
            }
            let s = lua_to_string_lossy(L, -1).unwrap_or_default();
            lua_pop(L, 1);
            out.push(s);
        }
        Some(out)
    }
}

unsafe fn push_process_result(L: *mut lua_State, output: &[u8], status: i32, truncated: bool) {
    unsafe {
        lua_newtable(L);
        lua_push_bytes(L, output);
        lua_set_field_str(L, -2, c"output");
        lua_pushinteger(L, status as lua_Integer);
        lua_set_field_str(L, -2, c"status");
        lua_pushboolean(L, if truncated { 1 } else { 0 });
        lua_set_field_str(L, -2, c"truncated");
    }
}

unsafe extern "C" fn lfn_process_run(L: *mut lua_State) -> c_int {
    unsafe {
        let command = lua_check_string(L, 1);
        let abort = host_ctx(L).abort_signal.clone();
        match process::run_shell(&command, abort) {
            Ok(res) => {
                push_process_result(L, &res.output, res.exit_status, res.truncated);
                1
            }
            Err(()) => lua_raise_error(L, "failed to run shell command"),
        }
    }
}

unsafe extern "C" fn lfn_process_run_argv(L: *mut lua_State) -> c_int {
    unsafe {
        let Some(argv) = collect_string_array(L, 1) else {
            push_process_result(L, b"invalid argv", -1, false);
            return 1;
        };
        let abort = host_ctx(L).abort_signal.clone();
        match process::run_argv(&argv, abort) {
            Ok(res) => push_process_result(L, &res.output, res.exit_status, res.truncated),
            Err(()) => push_process_result(L, b"", -1, false),
        }
        1
    }
}

#[repr(C)]
struct ProcessUserdata {
    handle: *mut ProcessHandle,
}

unsafe extern "C" fn lfn_process_gc(L: *mut lua_State) -> c_int {
    unsafe {
        let ud = luaL_checkudata(L, 1, PROCESS_HANDLE_MT.as_ptr()) as *mut ProcessUserdata;
        if !ud.is_null() && !(*ud).handle.is_null() {
            let mut boxed = Box::from_raw((*ud).handle);
            (*ud).handle = ptr::null_mut();
            boxed.terminate();
            let _ = boxed.finish();
        }
        0
    }
}

unsafe fn push_process_userdata(L: *mut lua_State, h: ProcessHandle) -> c_int {
    unsafe {
        let ud = lua_newuserdata(L, std::mem::size_of::<ProcessUserdata>()) as *mut ProcessUserdata;
        (*ud).handle = Box::into_raw(Box::new(h));
        luaL_setmetatable(L, PROCESS_HANDLE_MT.as_ptr());
        1
    }
}

unsafe extern "C" fn lfn_process_begin(L: *mut lua_State) -> c_int {
    unsafe {
        let command = lua_check_string(L, 1);
        let abort = host_ctx(L).abort_signal.clone();
        match ProcessHandle::begin_shell(&command, abort) {
            Ok(h) => push_process_userdata(L, h),
            Err(()) => {
                lua_pushnil(L);
                lua_push_str(L, "failed to spawn shell");
                2
            }
        }
    }
}

unsafe extern "C" fn lfn_process_begin_argv(L: *mut lua_State) -> c_int {
    unsafe {
        let Some(argv) = collect_string_array(L, 1) else {
            lua_pushnil(L);
            lua_push_str(L, "invalid argv");
            return 2;
        };
        let abort = host_ctx(L).abort_signal.clone();
        match ProcessHandle::begin_argv(&argv, abort) {
            Ok(h) => push_process_userdata(L, h),
            Err(()) => {
                lua_pushnil(L);
                lua_push_str(L, "failed to spawn process");
                2
            }
        }
    }
}

#[cfg(feature = "mcp")]
unsafe extern "C" fn lfn_process_begin_stdio_argv(L: *mut lua_State) -> c_int {
    unsafe {
        let Some(argv) = collect_string_array(L, 1) else {
            lua_pushnil(L);
            lua_push_str(L, "invalid argv");
            return 2;
        };
        let env_pairs = if lua_istable(L, 2) {
            collect_string_array(L, 2).unwrap_or_default()
        } else {
            Vec::new()
        };
        let abort = host_ctx(L).abort_signal.clone();
        match ProcessHandle::begin_stdio_argv(&argv, &env_pairs, abort) {
            Ok(h) => push_process_userdata(L, h),
            Err(()) => {
                lua_pushnil(L);
                lua_push_str(L, "failed to spawn stdio process");
                2
            }
        }
    }
}

#[cfg(feature = "mcp")]
unsafe extern "C" fn lfn_process_write(L: *mut lua_State) -> c_int {
    unsafe {
        let ud = luaL_checkudata(L, 1, PROCESS_HANDLE_MT.as_ptr()) as *mut ProcessUserdata;
        if (*ud).handle.is_null() {
            lua_pushnil(L);
            lua_push_str(L, "process_write: handle already finished");
            return 2;
        }
        let data = lua_check_bytes(L, 2);
        if (*(*ud).handle).write_all(data).is_err() {
            lua_pushnil(L);
            lua_push_str(L, "process_write failed");
            return 2;
        }
        lua_pushboolean(L, 1);
        1
    }
}

#[cfg(feature = "mcp")]
unsafe extern "C" fn lfn_process_try_write(L: *mut lua_State) -> c_int {
    unsafe {
        let ud = luaL_checkudata(L, 1, PROCESS_HANDLE_MT.as_ptr()) as *mut ProcessUserdata;
        if (*ud).handle.is_null() {
            lua_pushnil(L);
            lua_push_str(L, "process_try_write: handle already finished");
            return 2;
        }
        let data = lua_check_bytes(L, 2);
        match (*(*ud).handle).try_write(data) {
            Ok(n) => {
                lua_pushinteger(L, n as lua_Integer);
                1
            }
            Err(()) => {
                lua_pushnil(L);
                lua_push_str(L, "process_try_write failed");
                2
            }
        }
    }
}

#[cfg(feature = "mcp")]
unsafe extern "C" fn lfn_process_close_stdin(L: *mut lua_State) -> c_int {
    unsafe {
        let ud = luaL_checkudata(L, 1, PROCESS_HANDLE_MT.as_ptr()) as *mut ProcessUserdata;
        if !(*ud).handle.is_null() {
            (*(*ud).handle).close_stdin();
        }
        lua_pushboolean(L, 1);
        1
    }
}

#[cfg(feature = "mcp")]
unsafe extern "C" fn lfn_process_terminate(L: *mut lua_State) -> c_int {
    unsafe {
        let ud = luaL_checkudata(L, 1, PROCESS_HANDLE_MT.as_ptr()) as *mut ProcessUserdata;
        if !(*ud).handle.is_null() {
            (*(*ud).handle).terminate();
        }
        lua_pushboolean(L, 1);
        1
    }
}

unsafe extern "C" fn lfn_process_poll(L: *mut lua_State) -> c_int {
    unsafe {
        let ud = luaL_checkudata(L, 1, PROCESS_HANDLE_MT.as_ptr()) as *mut ProcessUserdata;
        if (*ud).handle.is_null() {
            lua_raise_error(L, "process_poll: handle already finished");
        }
        let timeout_ms = luaL_optinteger(L, 2, 0) as i32;
        match (*(*ud).handle).poll(timeout_ms) {
            PollOutcome::Chunk(bytes) => {
                lua_push_bytes(L, &bytes);
                lua_pushboolean(L, 0);
            }
            PollOutcome::Timeout => {
                lua_pushnil(L);
                lua_pushboolean(L, 0);
            }
            PollOutcome::Done => {
                lua_pushnil(L);
                lua_pushboolean(L, 1);
            }
        }
        2
    }
}

unsafe extern "C" fn lfn_process_finish(L: *mut lua_State) -> c_int {
    unsafe {
        let ud = luaL_checkudata(L, 1, PROCESS_HANDLE_MT.as_ptr()) as *mut ProcessUserdata;
        if (*ud).handle.is_null() {
            push_process_result(L, b"", -1, false);
            return 1;
        }
        let boxed = Box::from_raw((*ud).handle);
        (*ud).handle = ptr::null_mut();
        let res = boxed.finish();
        push_process_result(L, &res.output, res.exit_status, res.truncated);
        1
    }
}

// HTTP primitives
unsafe fn collect_headers(L: *mut lua_State, idx: c_int) -> Vec<String> {
    unsafe {
        let idx = lua_absindex(L, idx);
        let len = lua_rawlen(L, idx) as lua_Integer;
        let mut out = Vec::with_capacity(len.max(0) as usize);
        for i in 1..=len {
            lua_rawgeti(L, idx, i);
            out.push(lua_to_string_lossy(L, -1).unwrap_or_default());
            lua_pop(L, 1);
        }
        out
    }
}

#[repr(C)]
struct HttpStreamUserdata {
    stream: *mut HttpStream,
}

unsafe extern "C" fn lfn_http_stream_gc(L: *mut lua_State) -> c_int {
    unsafe {
        let ud = luaL_checkudata(L, 1, HTTP_STREAM_MT.as_ptr()) as *mut HttpStreamUserdata;
        if !ud.is_null() && !(*ud).stream.is_null() {
            let boxed = Box::from_raw((*ud).stream);
            (*ud).stream = ptr::null_mut();
            let _ = boxed.finish();
        }
        0
    }
}

unsafe extern "C" fn lfn_http_stream_begin(L: *mut lua_State) -> c_int {
    unsafe {
        let url = lua_check_string(L, 1);
        luaL_checktype(L, 2, LUA_TTABLE);
        let body = lua_check_bytes(L, 3).to_vec();
        let headers = collect_headers(L, 2);
        let abort = host_ctx(L).abort_signal.clone();
        match HttpStream::begin(url, headers, body, abort) {
            Ok(stream) => {
                let ud = lua_newuserdata(L, std::mem::size_of::<HttpStreamUserdata>())
                    as *mut HttpStreamUserdata;
                (*ud).stream = Box::into_raw(Box::new(stream));
                luaL_setmetatable(L, HTTP_STREAM_MT.as_ptr());
                1
            }
            Err(()) => {
                lua_pushnil(L);
                lua_push_str(L, "failed to start http stream");
                2
            }
        }
    }
}

unsafe extern "C" fn lfn_http_stream_poll(L: *mut lua_State) -> c_int {
    unsafe {
        let ud = luaL_checkudata(L, 1, HTTP_STREAM_MT.as_ptr()) as *mut HttpStreamUserdata;
        if (*ud).stream.is_null() {
            lua_raise_error(L, "http_stream_poll: handle already finished");
        }
        let timeout_ms = luaL_optinteger(L, 2, 0) as i32;
        match (*(*ud).stream).poll(timeout_ms) {
            HttpPollOutcome::Chunk(bytes) => {
                lua_push_bytes(L, &bytes);
                lua_pushboolean(L, 0);
            }
            HttpPollOutcome::Timeout => {
                lua_pushnil(L);
                lua_pushboolean(L, 0);
            }
            HttpPollOutcome::Done => {
                lua_pushnil(L);
                lua_pushboolean(L, 1);
            }
        }
        2
    }
}

unsafe extern "C" fn lfn_http_stream_finish(L: *mut lua_State) -> c_int {
    unsafe {
        let ud = luaL_checkudata(L, 1, HTTP_STREAM_MT.as_ptr()) as *mut HttpStreamUserdata;
        if (*ud).stream.is_null() {
            lua_pushinteger(L, 0);
            return 1;
        }
        let boxed = Box::from_raw((*ud).stream);
        (*ud).stream = ptr::null_mut();
        let (status, err) = boxed.finish();
        lua_pushinteger(L, status);
        if status < 0
            && let Some(msg) = err
        {
            lua_push_str(L, &msg);
            return 2;
        }
        1
    }
}

unsafe fn run_http_buffered(L: *mut lua_State, url: &str, body: Option<&[u8]>) -> c_int {
    unsafe {
        let headers = collect_headers(L, 2);
        let abort = host_ctx(L).abort_signal.clone();
        match http::http_request(url, &headers, body, &abort) {
            Ok((status, bytes)) => {
                lua_pushinteger(L, status);
                lua_push_bytes(L, &bytes);
                2
            }
            Err(msg) => {
                lua_pushnil(L);
                lua_push_str(L, &msg);
                2
            }
        }
    }
}

unsafe extern "C" fn lfn_http_post(L: *mut lua_State) -> c_int {
    unsafe {
        let url = lua_check_string(L, 1);
        luaL_checktype(L, 2, LUA_TTABLE);
        let body = lua_check_bytes(L, 3).to_vec();
        run_http_buffered(L, &url, Some(&body))
    }
}

unsafe extern "C" fn lfn_http_get(L: *mut lua_State) -> c_int {
    unsafe {
        let url = lua_check_string(L, 1);
        luaL_checktype(L, 2, LUA_TTABLE);
        run_http_buffered(L, &url, None)
    }
}

// Abort / usage / embedded / runtime_info
unsafe extern "C" fn lfn_is_aborted(L: *mut lua_State) -> c_int {
    unsafe {
        let triggered = SigintGuard::sync_sigint(&host_ctx(L).abort_signal);
        lua_pushboolean(L, if triggered { 1 } else { 0 });
        1
    }
}

unsafe extern "C" fn lfn_abort_trigger(L: *mut lua_State) -> c_int {
    unsafe {
        host_ctx(L).abort_signal.trigger();
        0
    }
}

unsafe extern "C" fn lfn_abort_reset(L: *mut lua_State) -> c_int {
    unsafe {
        crate::abort::clear_sigint();
        host_ctx(L).abort_signal.reset();
        0
    }
}

unsafe extern "C" fn lfn_set_usage(L: *mut lua_State) -> c_int {
    unsafe {
        let usage = &mut host_ctx(L).usage;
        usage.input = luaL_optinteger(L, 1, 0);
        usage.output = luaL_optinteger(L, 2, 0);
        usage.cache_read = luaL_optinteger(L, 3, 0);
        usage.cache_write = luaL_optinteger(L, 4, 0);
        usage.total = luaL_optinteger(L, 5, 0);
        usage.context_window = luaL_optinteger(L, 6, 0);
        0
    }
}

unsafe extern "C" fn lfn_embedded_doc(L: *mut lua_State) -> c_int {
    unsafe {
        let name = lua_check_string(L, 1);
        if let Some(entry) = embedded::find_doc(&name)
            && let Some(bytes) = embedded::inflate(entry)
        {
            lua_push_bytes(L, &bytes);
            return 1;
        }
        lua_pushnil(L);
        1
    }
}

unsafe extern "C" fn lfn_embedded_doc_names(L: *mut lua_State) -> c_int {
    unsafe {
        lua_newtable(L);
        for (i, name) in embedded::doc_names().enumerate() {
            lua_push_str(L, name);
            lua_rawseti(L, -2, (i + 1) as lua_Integer);
        }
        1
    }
}

unsafe extern "C" fn lfn_embedded_source(L: *mut lua_State) -> c_int {
    unsafe {
        let name = lua_check_string(L, 1);
        if let Some(entry) = embedded::find_lua(&name)
            && let Some(bytes) = embedded::inflate(entry)
        {
            lua_push_bytes(L, &bytes);
            return 1;
        }
        lua_pushnil(L);
        1
    }
}

unsafe extern "C" fn lfn_embedded_source_names(L: *mut lua_State) -> c_int {
    unsafe {
        lua_newtable(L);
        for (i, name) in embedded::lua_names().enumerate() {
            lua_push_str(L, name);
            lua_rawseti(L, -2, (i + 1) as lua_Integer);
        }
        1
    }
}

unsafe extern "C" fn lfn_runtime_info(L: *mut lua_State) -> c_int {
    unsafe {
        let date = fs_ops::current_date().unwrap_or_else(|| "1970-01-01".to_string());
        let cwd = fs_ops::current_cwd();
        let host = host_ctx(L);

        lua_newtable(L);

        lua_push_str(L, PSI_VERSION);
        lua_set_field_str(L, -2, c"version");
        lua_push_str(L, PSI_GIT_COMMIT);
        lua_set_field_str(L, -2, c"git-commit");
        match host.boot_file.as_deref() {
            Some(bf) => lua_push_str(L, bf),
            None => lua_pushnil(L),
        }
        lua_set_field_str(L, -2, c"boot-file");
        lua_push_str(L, &date);
        lua_set_field_str(L, -2, c"current-date");
        lua_push_str(L, &cwd);
        lua_set_field_str(L, -2, c"current-working-directory");

        let ansi = cfg!(feature = "ansi");
        let color = ansi && cfg!(feature = "color");
        let mcp = cfg!(feature = "mcp");
        let editline = cfg!(feature = "repl-editline");
        let tui = ansi && cfg!(feature = "tui");
        let ghostty = cfg!(feature = "ghostty-vt");

        lua_pushboolean(L, if ansi { 1 } else { 0 });
        lua_set_field_str(L, -2, c"ansi");
        lua_pushboolean(L, if color { 1 } else { 0 });
        lua_set_field_str(L, -2, c"color");
        lua_pushboolean(L, if mcp { 1 } else { 0 });
        lua_set_field_str(L, -2, c"mcp");
        lua_pushboolean(L, if editline { 1 } else { 0 });
        lua_set_field_str(L, -2, c"repl-editline");
        lua_pushboolean(L, if tui { 1 } else { 0 });
        lua_set_field_str(L, -2, c"tui");
        lua_pushboolean(L, if ghostty { 1 } else { 0 });
        lua_set_field_str(L, -2, c"ghostty-vt");
        lua_pushboolean(
            L,
            if embedded::has_precompiled_bytecode() {
                1
            } else {
                0
            },
        );
        lua_set_field_str(L, -2, c"lua-bytecode");

        let count = get_session(L).map_or(0, |s| s.count());
        lua_pushinteger(L, count as lua_Integer);
        lua_set_field_str(L, -2, c"session-message-count");

        // Collect all live function keys on the `psi` global table.
        lua_newtable(L);
        lua_mark_array(L);
        let mut next_idx: lua_Integer = 1;
        lua_getglobal(L, c"psi".as_ptr());
        if lua_type(L, -1) == LUA_TTABLE {
            lua_pushnil(L);
            while lua_next(L, -2) != 0 {
                if lua_type(L, -2) == LUA_TSTRING && lua_type(L, -1) == LUA_TFUNCTION {
                    lua_pushvalue(L, -2);
                    lua_rawseti(L, -5, next_idx);
                    next_idx += 1;
                }
                lua_pop(L, 1);
            }
        }
        lua_pop(L, 1);
        lua_set_field_str(L, -2, c"primitives");
        1
    }
}

// REPL / stdout / time / scheduler
unsafe extern "C" fn lfn_readline(L: *mut lua_State) -> c_int {
    unsafe {
        let prompt = if lua_type(L, 1) == LUA_TSTRING {
            lua_to_string_lossy(L, 1).unwrap_or_default()
        } else {
            String::new()
        };
        match repl::readline(&prompt) {
            Some(line) => lua_push_str(L, &line),
            None => lua_pushnil(L),
        }
        1
    }
}

unsafe extern "C" fn lfn_add_history(L: *mut lua_State) -> c_int {
    unsafe {
        if lua_type(L, 1) == LUA_TSTRING
            && let Some(line) = lua_to_string_lossy(L, 1)
        {
            repl::add_history(&line);
        }
        0
    }
}

unsafe extern "C" fn lfn_stdout_write(L: *mut lua_State) -> c_int {
    unsafe {
        if lua_type(L, 1) == LUA_TSTRING
            && let Some(bytes) = lua_to_bytes(L, 1)
            && !bytes.is_empty()
        {
            let mut out = io::stdout().lock();
            let _ = out.write_all(bytes);
            let _ = out.flush();
        }
        0
    }
}

unsafe extern "C" fn lfn_stdout_is_tty(L: *mut lua_State) -> c_int {
    unsafe {
        lua_pushboolean(
            L,
            if libc::isatty(libc::STDOUT_FILENO) != 0 {
                1
            } else {
                0
            },
        );
        1
    }
}

unsafe extern "C" fn lfn_sleep_ms(L: *mut lua_State) -> c_int {
    unsafe {
        let ms = luaL_optinteger(L, 1, 0);
        if ms > 0 {
            let clamped = ms.min(3_600_000) as u64;
            thread::sleep(Duration::from_millis(clamped));
        }
        0
    }
}

unsafe extern "C" fn lfn_time_ms(L: *mut lua_State) -> c_int {
    unsafe {
        let ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as lua_Integer)
            .unwrap_or(0);
        lua_pushinteger(L, ms);
        1
    }
}

unsafe extern "C" fn lfn_host_tick(L: *mut lua_State) -> c_int {
    unsafe {
        let cb_ref = host_ctx(L).tui_tick_callback_ref;
        if cb_ref != LUA_NOREF {
            lua_rawgeti(L, LUA_REGISTRYINDEX, cb_ref as lua_Integer);
            if lua_pcall(L, 0, 0, 0) != LUA_OK {
                let detail = lua_to_string_lossy(L, -1).unwrap_or_else(|| "<unknown>".to_string());
                if !emit_tui_callback_error(L, "psi.tui_set_tick_handler", &detail) {
                    eprintln!("Lua error in psi.tui_set_tick_handler: {detail}");
                }
                lua_pop(L, 1);
            }
        }
        0
    }
}

unsafe extern "C" fn lfn_tool_progress(L: *mut lua_State) -> c_int {
    unsafe {
        let tool_id = if lua_type(L, 1) == LUA_TSTRING {
            lua_to_bytes(L, 1).unwrap_or(b"").to_vec()
        } else {
            Vec::new()
        };
        let chunk = if lua_type(L, 2) == LUA_TSTRING {
            lua_to_bytes(L, 2).unwrap_or(b"").to_vec()
        } else {
            return 0;
        };
        if chunk.is_empty() {
            return 0;
        }
        let cb_ref = host_ctx(L).tui_tool_progress_callback_ref;
        if cb_ref != LUA_NOREF {
            lua_rawgeti(L, LUA_REGISTRYINDEX, cb_ref as lua_Integer);
            lua_push_bytes(L, &tool_id);
            lua_push_bytes(L, &chunk);
            if lua_pcall(L, 2, 0, 0) != LUA_OK {
                let detail = lua_to_string_lossy(L, -1).unwrap_or_else(|| "<unknown>".to_string());
                if !emit_tui_callback_error(L, "psi.tui_set_tool_progress_handler", &detail) {
                    eprintln!("Lua error in psi.tui_set_tool_progress_handler: {detail}");
                }
                lua_pop(L, 1);
            }
        }
        0
    }
}

unsafe extern "C" fn lfn_tool_call(L: *mut lua_State) -> c_int {
    unsafe {
        let _ = lua_check_bytes(L, 1);
        luaL_checktype(L, 2, LUA_TTABLE);
        lua_getglobal(L, c"psi".as_ptr());
        lua_get_field_str(L, -1, c"tools");
        lua_get_field_str(L, -1, c"dispatch_alist");
        lua_pushvalue(L, 1);
        lua_pushvalue(L, 2);
        if lua_pcall(L, 2, 1, 0) != LUA_OK {
            lua_error(L);
        }
        lua_remove(L, -2);
        lua_remove(L, -2);
        1
    }
}

// TUI primitives
unsafe extern "C" fn lfn_tui_size(L: *mut lua_State) -> c_int {
    unsafe {
        require_tui(L);
        let (width, height) = tui::terminal_size();
        lua_newtable(L);
        lua_pushinteger(L, width);
        lua_set_field_str(L, -2, c"width");
        lua_pushinteger(L, height);
        lua_set_field_str(L, -2, c"height");
        1
    }
}

unsafe extern "C" fn lfn_tui_poll_key(L: *mut lua_State) -> c_int {
    unsafe {
        require_tui(L);
        let timeout_ms = luaL_optinteger(L, 1, -1) as i32;
        let state = &mut host_ctx(L).tui_state;
        match state.poll_key(timeout_ms) {
            Some(ev) => {
                lua_newtable(L);
                lua_push_str(L, &ev.key);
                lua_set_field_str(L, -2, c"key");
                if let Some(ref text) = ev.text
                    && !text.is_empty()
                {
                    lua_push_bytes(L, text);
                    lua_set_field_str(L, -2, c"text");
                }
                1
            }
            None => {
                lua_pushnil(L);
                1
            }
        }
    }
}

unsafe extern "C" fn lfn_tui_clear(L: *mut lua_State) -> c_int {
    unsafe {
        require_tui(L);
        let force = lua_toboolean(L, 1) != 0;
        host_ctx(L).tui_state.clear(force);
        0
    }
}

unsafe extern "C" fn lfn_tui_draw_raw_line(L: *mut lua_State) -> c_int {
    unsafe {
        require_tui(L);
        let row = luaL_checkinteger(L, 1);
        let text = if lua_type(L, 2) == LUA_TSTRING {
            lua_to_bytes(L, 2).unwrap_or(b"").to_vec()
        } else {
            Vec::new()
        };
        host_ctx(L).tui_state.draw_raw_line(row, &text);
        0
    }
}

unsafe extern "C" fn lfn_tui_render_frame(L: *mut lua_State) -> c_int {
    unsafe {
        require_tui(L);
        let frame = if lua_type(L, 1) == LUA_TSTRING {
            lua_to_bytes(L, 1).unwrap_or(b"").to_vec()
        } else {
            Vec::new()
        };
        let row = luaL_optinteger(L, 2, 1);
        let col = luaL_optinteger(L, 3, 1);
        let visible = lua_toboolean(L, 4) != 0;
        host_ctx(L)
            .tui_state
            .render_frame(&frame, row, col, visible);
        0
    }
}

unsafe extern "C" fn lfn_tui_render_lines(L: *mut lua_State) -> c_int {
    unsafe {
        require_tui(L);
        luaL_checktype(L, 1, LUA_TTABLE);
        let count = lua_rawlen(L, 1) as lua_Integer;
        let cursor_row = luaL_optinteger(L, 2, 1);
        let cursor_col = luaL_optinteger(L, 3, 1);
        let cursor_visible = lua_toboolean(L, 4) != 0;
        let force_full = lua_toboolean(L, 5) != 0;
        let top = luaL_optinteger(L, 6, 1);

        let mut lines = Vec::with_capacity(count.max(1) as usize);
        if count == 0 {
            lines.push(Vec::new());
        } else {
            for i in 1..=count {
                lua_rawgeti(L, 1, i);
                let line = if lua_type(L, -1) == LUA_TSTRING {
                    lua_to_bytes(L, -1).unwrap_or(b"").to_vec()
                } else {
                    Vec::new()
                };
                lua_pop(L, 1);
                lines.push(line);
            }
        }
        host_ctx(L).tui_state.render_lines(
            lines,
            cursor_row,
            cursor_col,
            cursor_visible,
            force_full,
            top,
        );
        0
    }
}

unsafe extern "C" fn lfn_tui_set_cursor(L: *mut lua_State) -> c_int {
    unsafe {
        require_tui(L);
        let row = luaL_optinteger(L, 1, 1);
        let col = luaL_optinteger(L, 2, 1);
        let visible = lua_toboolean(L, 3) != 0;
        host_ctx(L).tui_state.set_cursor(row, col, visible);
        0
    }
}

unsafe extern "C" fn lfn_tui_refresh(L: *mut lua_State) -> c_int {
    unsafe {
        require_tui(L);
        host_ctx(L).tui_state.refresh();
        0
    }
}

unsafe extern "C" fn lfn_tui_suspend(L: *mut lua_State) -> c_int {
    unsafe {
        require_tui(L);
        let state = &mut host_ctx(L).tui_state;
        if !tui::suspend_process(state) {
            lua_raise_error(L, "failed to restore TUI terminal ownership after suspend");
        }
        0
    }
}

unsafe extern "C" fn lfn_tui_external_editor(L: *mut lua_State) -> c_int {
    unsafe {
        require_tui(L);
        let path = lua_check_string(L, 1);
        let editor = lua_check_string(L, 2);
        let state = &mut host_ctx(L).tui_state;
        match tui::run_external_editor(state, &path, &editor) {
            Ok(status) => {
                lua_pushinteger(L, status as lua_Integer);
                1
            }
            Err(msg) if msg.starts_with("No editor") => {
                lua_pushnil(L);
                lua_push_str(L, msg);
                2
            }
            Err(msg) => lua_raise_error(L, msg),
        }
    }
}

unsafe extern "C" fn lfn_tui_write(L: *mut lua_State) -> c_int {
    unsafe {
        require_tui(L);
        if lua_type(L, 1) == LUA_TSTRING
            && let Some(bytes) = lua_to_bytes(L, 1)
        {
            tui::write_terminal(bytes);
        }
        0
    }
}

unsafe extern "C" fn lfn_tui_set_alt_screen_active(L: *mut lua_State) -> c_int {
    unsafe {
        require_tui(L);
        tui::set_alt_screen_active(lua_toboolean(L, 1) != 0);
        0
    }
}

unsafe extern "C" fn lfn_tui_set_tick_handler(L: *mut lua_State) -> c_int {
    unsafe {
        require_tui(L);
        lua_settop(L, 1);
        let slot = &mut host_ctx(L).tui_tick_callback_ref;
        set_registry_callback(L, slot, 1);
        0
    }
}

unsafe extern "C" fn lfn_tui_set_tool_progress_handler(L: *mut lua_State) -> c_int {
    unsafe {
        require_tui(L);
        lua_settop(L, 1);
        let slot = &mut host_ctx(L).tui_tool_progress_callback_ref;
        set_registry_callback(L, slot, 1);
        0
    }
}

// ------------------------------------------------------------------
// Embedded module searcher
// ------------------------------------------------------------------

unsafe extern "C" fn embedded_searcher(L: *mut lua_State) -> c_int {
    unsafe {
        let name = lua_check_string(L, 1);
        if let Some(bc) = embedded::find_lua_bytecode(&name) {
            let rc = lua_load_bytecode(L, bc, &name);
            if rc != LUA_OK {
                lua_error(L);
            }
            return 1;
        }
        if let Some(entry) = embedded::find_lua(&name) {
            let Some(bytes) = embedded::inflate(entry) else {
                lua_raise_error(L, &format!("inflate failed for {name}"));
            };
            let rc = lua_load_buffer(L, &bytes, entry.name);
            if rc != LUA_OK {
                lua_error(L);
            }
            return 1;
        }
        lua_push_str(L, &format!("\n\tno embedded psi module '{name}'"));
        1
    }
}

// ------------------------------------------------------------------
// VM registration & lifecycle
// ------------------------------------------------------------------

unsafe fn register_gc_mt(L: *mut lua_State, name: &CStr, gc_fn: lua_CFunction) {
    unsafe {
        if luaL_newmetatable(L, name.as_ptr()) != 0 {
            lua_pushcfunction(L, gc_fn);
            lua_set_field_str(L, -2, c"__gc");
        }
        lua_pop(L, 1);
    }
}

unsafe fn reg(L: *mut lua_State, name: &CStr, f: lua_CFunction) {
    unsafe {
        lua_pushcfunction(L, f);
        lua_setfield(L, -2, name.as_ptr());
    }
}

unsafe fn reg_doc(L: *mut lua_State, name: &CStr, f: lua_CFunction, doc: &str) {
    unsafe {
        lua_pushcfunction(L, f);
        lua_setfield(L, -2, name.as_ptr());
        lua_get_field_str(L, -1, c"__doc_host");
        lua_push_str(L, doc);
        lua_setfield(L, -2, name.as_ptr());
        lua_pop(L, 1);
    }
}

unsafe fn register_psi_table(L: *mut lua_State) {
    unsafe {
        register_gc_mt(L, HTTP_STREAM_MT, lfn_http_stream_gc);
        register_gc_mt(L, PROCESS_HANDLE_MT, lfn_process_gc);
        register_gc_mt(L, fs_ops::FILE_LOCK_MT, fs_ops::lfn_file_lock_close);
        lua_getfield(L, LUA_REGISTRYINDEX, fs_ops::FILE_LOCK_MT.as_ptr());
        lua_pushcfunction(L, fs_ops::lfn_file_lock_close);
        lua_set_field_str(L, -2, c"__close");
        lua_pop(L, 1);

        lua_newtable(L);
        lua_pushlightuserdata(L, json::json_null_ptr());
        lua_set_field_str(L, -2, c"json_null");

        lua_newtable(L);
        lua_set_field_str(L, -2, c"__doc_host");

        reg_doc(L, c"version", lfn_version, "Return psi's version string.");
        reg_doc(
            L,
            c"log",
            lfn_log,
            "Write one diagnostic line to stderr (quarantined in the TUI debug log while active).",
        );
        reg(L, c"session_message_count", lfn_session_message_count);
        reg_doc(
            L,
            c"read_file",
            lfn_read_file,
            "Read a file off disk. Returns text on success, nil + error string on failure.",
        );
        reg_doc(
            L,
            c"read_file_prefix",
            lfn_read_file_prefix,
            "Read at most N bytes from the beginning of a file. Returns a binary string or nil.",
        );
        reg_doc(
            L,
            c"read_file_limited",
            lfn_read_file_limited,
            "Read a file only if it is at most N bytes. Returns a binary string or nil.",
        );
        reg_doc(
            L,
            c"read_file_bytes",
            lfn_read_file_bytes,
            "Read a byte range from a file. Returns bytes plus offset/size metadata.",
        );
        reg_doc(
            L,
            c"read_file_slice",
            lfn_read_file_slice,
            "Read a [offset, offset+limit) line range from a file without slurping the whole file. Returns text plus line/truncation metadata.",
        );
        reg_doc(
            L,
            c"file_write",
            lfn_file_write,
            "Write text to a file (truncating). Creates parent directories if needed.",
        );
        reg(L, c"file_write_secure", lfn_file_write_secure);
        reg(L, c"file_try_lock", lfn_file_try_lock);
        reg(L, c"file_write_atomic", lfn_file_write_atomic);
        reg_doc(
            L,
            c"file_append",
            lfn_file_append,
            "Append text to a file in 'ab' mode. Optional mode sets file permissions.",
        );
        reg_doc(
            L,
            c"file_append_nosync",
            lfn_file_append_nosync,
            "Append text to a file without fsync. For scratch/spill files that need no durability.",
        );
        reg_doc(
            L,
            c"tempfile_path",
            lfn_tempfile_path,
            "Return a temp path under $TMPDIR, $TEMP, $TMP, or /tmp; POSIX creates it 0600.",
        );
        reg_doc(
            L,
            c"random_bytes",
            lfn_random_bytes,
            "Return N bytes from the host secure random source, or nil plus an error.",
        );
        reg_doc(
            L,
            c"current_date",
            lfn_current_date,
            "Return the current date as 'YYYY-MM-DD' in the host's local timezone.",
        );
        reg_doc(
            L,
            c"cwd",
            lfn_cwd,
            "Return the host process's current working directory.",
        );
        reg_doc(
            L,
            c"parent_directory",
            lfn_parent_directory,
            "Return the parent directory of a path.",
        );
        reg_doc(
            L,
            c"path_join",
            lfn_path_join,
            "Join a base path and a name with the host's separator, normalizing duplicates.",
        );
        reg_doc(
            L,
            c"path_expand",
            lfn_path_expand,
            "Expand leading '~' and '@' in a path, returning the absolute form.",
        );
        reg_doc(
            L,
            c"path_resolve",
            lfn_path_resolve,
            "Anchor a relative path at the current working directory; absolute paths pass through.",
        );
        reg_doc(
            L,
            c"path_realpath",
            lfn_path_realpath,
            "Return the filesystem-canonical path, or nil when it cannot be resolved.",
        );
        reg_doc(
            L,
            c"file_exists",
            lfn_file_exists,
            "Return true when a path exists in the filesystem.",
        );
        reg_doc(
            L,
            c"file_type",
            lfn_file_type,
            "Return 'file', 'directory', 'other', or nil for the path's stat kind.",
        );
        reg_doc(
            L,
            c"file_mode",
            lfn_file_mode,
            "Return the path's permission bits as an integer, or nil on error/Windows.",
        );
        reg_doc(
            L,
            c"file_chmod",
            lfn_file_chmod,
            "Set a path's permission bits (masked to 0777); no-op false on Windows.",
        );
        reg_doc(
            L,
            c"list_dir",
            lfn_list_dir,
            "Return an array of names in a directory, excluding '.' and '..'.",
        );
        reg_doc(
            L,
            c"mkdir_p",
            lfn_mkdir_p,
            "Create a directory and any missing parents; succeeds if the path already exists.",
        );
        reg(L, c"mkdir_parent", lfn_mkdir_parent);
        reg_doc(
            L,
            c"runtime_info",
            lfn_runtime_info,
            "Return a table describing compiled-in capabilities (TUI, ANSI, COLOR, REPL_EDITLINE).",
        );
        reg_doc(
            L,
            c"cell_width",
            lfn_cell_width,
            "Return terminal display cell width for a Unicode codepoint.",
        );
        reg_doc(
            L,
            c"tui_text_strip_ansi",
            lfn_tui_text_strip_ansi,
            "Strip ANSI CSI/OSC terminal control sequences from text.",
        );
        reg_doc(
            L,
            c"tui_text_visible_width",
            lfn_tui_text_visible_width,
            "Return terminal display cell width for UTF-8 text, ignoring ANSI control sequences.",
        );
        reg_doc(
            L,
            c"tui_text_byte_index_for_width",
            lfn_tui_text_byte_index_for_width,
            "Return the byte length that fits within a terminal display cell width.",
        );
        reg_doc(
            L,
            c"tui_text_pad_line",
            lfn_tui_text_pad_line,
            "Pad text with spaces until it reaches a terminal display cell width.",
        );
        reg_doc(
            L,
            c"tui_text_wrap_ansi",
            lfn_tui_text_wrap_ansi,
            "Wrap styled terminal text to a display cell width while preserving SGR state.",
        );
        reg_doc(
            L,
            c"time_ms",
            lfn_time_ms,
            "Return a wall-clock millisecond timestamp (gettimeofday); useful for timings, but not guaranteed monotonic across system clock adjustments.",
        );
        reg(L, c"session_messages", lfn_session_messages);
        reg(L, c"session_messages_from", lfn_session_messages_from);
        reg(
            L,
            c"session_token_estimate_from",
            lfn_session_token_estimate_from,
        );
        reg(
            L,
            c"session_keep_recent_by_tokens",
            lfn_session_keep_recent_by_tokens,
        );
        reg(L, c"process_run", lfn_process_run);
        reg(L, c"process_run_argv", lfn_process_run_argv);
        reg(L, c"process_begin", lfn_process_begin);
        reg(L, c"process_begin_argv", lfn_process_begin_argv);
        #[cfg(feature = "mcp")]
        {
            reg(L, c"process_begin_stdio_argv", lfn_process_begin_stdio_argv);
            reg(L, c"process_write", lfn_process_write);
            reg(L, c"process_try_write", lfn_process_try_write);
            reg(L, c"process_close_stdin", lfn_process_close_stdin);
            reg(L, c"process_terminate", lfn_process_terminate);
        }
        reg(L, c"process_poll", lfn_process_poll);
        reg(L, c"process_finish", lfn_process_finish);
        reg(L, c"session_append", lfn_session_append);
        reg(L, c"session_clear", lfn_session_clear);
        reg(L, c"session_id", lfn_session_id);
        reg(L, c"session_parent_id", lfn_session_parent_id);
        reg(L, c"session_path", lfn_session_path);
        reg(L, c"session_set_id", lfn_session_set_id);
        reg(L, c"session_set_path", lfn_session_set_path);
        reg(L, c"session_set_parent_id", lfn_session_set_parent_id);
        reg_doc(
            L,
            c"is_aborted",
            lfn_is_aborted,
            "Return true when Ctrl-C/Ctrl-G has fired; long-running Lua should poll this.",
        );
        reg(L, c"abort_trigger", lfn_abort_trigger);
        reg(L, c"abort_reset", lfn_abort_reset);
        reg(L, c"set_usage", lfn_set_usage);
        reg_doc(
            L,
            c"embedded_doc",
            lfn_embedded_doc,
            "Return the bytes of a doc embedded into the binary (e.g. 'README.md').",
        );
        reg_doc(
            L,
            c"embedded_doc_names",
            lfn_embedded_doc_names,
            "Return the array of names available to psi.embedded_doc.",
        );
        reg_doc(
            L,
            c"embedded_source",
            lfn_embedded_source,
            "Return the raw Lua source of an embedded module (e.g. 'psi.render').",
        );
        reg(L, c"embedded_source_names", lfn_embedded_source_names);
        reg_doc(
            L,
            c"json_encode",
            lfn_json_encode,
            "Encode a Lua value as JSON. Tables with string keys become objects; numeric become arrays.",
        );
        reg(L, c"_json_session_index", lfn_json_session_index);
        reg_doc(
            L,
            c"json_decode",
            lfn_json_decode,
            "Decode JSON. Optional true preserves null as psi.json_null and object order. Invalid JSON raises an error.",
        );
        reg(L, c"http_post", lfn_http_post);
        reg(L, c"http_get", lfn_http_get);
        reg(L, c"http_stream_begin", lfn_http_stream_begin);
        reg(L, c"http_stream_poll", lfn_http_stream_poll);
        reg(L, c"http_stream_finish", lfn_http_stream_finish);
        reg_doc(
            L,
            c"tool_call",
            lfn_tool_call,
            "Dispatch a tool through the full before/after hook chain. Prefer this over calling tool.impl directly, which skips hook processing.",
        );
        reg_doc(
            L,
            c"readline",
            lfn_readline,
            "Prompt for one line of input via libedit (when REPL_EDITLINE=1) or fgets fallback. Returns nil on EOF.",
        );
        reg(L, c"add_history", lfn_add_history);
        reg(L, c"stdout_write", lfn_stdout_write);
        reg(L, c"stdout_is_tty", lfn_stdout_is_tty);
        reg(L, c"sleep_ms", lfn_sleep_ms);
        reg(L, c"host_tick", lfn_host_tick);
        reg(L, c"tool_progress", lfn_tool_progress);
        reg(L, c"tui_size", lfn_tui_size);
        reg(L, c"tui_poll_key", lfn_tui_poll_key);
        reg(L, c"tui_clear", lfn_tui_clear);
        reg(L, c"tui_draw_line", lfn_tui_draw_raw_line);
        reg(L, c"tui_draw_raw_line", lfn_tui_draw_raw_line);
        reg(L, c"tui_render_frame", lfn_tui_render_frame);
        reg(L, c"tui_render_lines", lfn_tui_render_lines);
        reg(L, c"tui_set_cursor", lfn_tui_set_cursor);
        reg(L, c"tui_refresh", lfn_tui_refresh);
        reg(L, c"tui_suspend", lfn_tui_suspend);
        reg(L, c"tui_external_editor", lfn_tui_external_editor);
        reg(L, c"tui_write", lfn_tui_write);
        reg(
            L,
            c"tui_set_alt_screen_active",
            lfn_tui_set_alt_screen_active,
        );
        reg(L, c"tui_set_tick_handler", lfn_tui_set_tick_handler);
        reg(
            L,
            c"tui_set_tool_progress_handler",
            lfn_tui_set_tool_progress_handler,
        );

        lua_setglobal(L, c"psi".as_ptr());
    }
}

unsafe fn register_embedded_searcher(L: *mut lua_State) {
    unsafe {
        lua_getglobal(L, c"package".as_ptr());
        lua_get_field_str(L, -1, c"searchers");
        let n = lua_rawlen(L, -1) as lua_Integer;
        for i in (2..=n).rev() {
            lua_rawgeti(L, -1, i);
            lua_rawseti(L, -2, i + 1);
        }
        lua_pushcfunction(L, embedded_searcher);
        lua_rawseti(L, -2, 2);
        lua_pop(L, 2);
    }
}

unsafe fn apply_package_path(L: *mut lua_State, boot_file: Option<&str>) {
    let Some(bf) = boot_file.filter(|s| !s.is_empty()) else {
        return;
    };
    let parent = fs_ops::parent_directory(bf);
    let path = format!("{parent}/?.lua;{parent}/?/init.lua");
    unsafe {
        lua_getglobal(L, c"package".as_ptr());
        lua_push_str(L, &path);
        lua_set_field_str(L, -2, c"path");
        lua_pop(L, 1);
    }
}

pub struct PsiVm {
    L: *mut lua_State,
    host: Box<HostContext>,
}

impl PsiVm {
    pub fn init(
        boot_file: Option<&str>,
        load_extensions: bool,
        interactive: bool,
        trust_override: Option<bool>,
    ) -> Result<Self, ()> {
        let L = unsafe { luaL_newstate() };
        if L.is_null() {
            return Err(());
        }

        let mut host = Box::new(HostContext {
            boot_file: boot_file.map(|s| s.to_string()),
            session: ptr::null_mut(),
            abort_signal: AbortSignal::new(),
            tui_active: false,
            tui_state: TuiState::new(),
            tui_tick_callback_ref: LUA_NOREF,
            tui_tool_progress_callback_ref: LUA_NOREF,
            usage: UsageStats::default(),
        });

        unsafe {
            luaL_openlibs(L);
            let slot = lua_getextraspace(L) as *mut *mut HostContext;
            *slot = &mut *host as *mut HostContext;

            apply_package_path(L, boot_file);
            register_embedded_searcher(L);
            register_psi_table(L);

            lua_getglobal(L, c"psi".as_ptr());
            lua_pushboolean(L, if load_extensions { 1 } else { 0 });
            lua_set_field_str(L, -2, c"load_user_extensions");
            lua_pushboolean(L, if interactive { 1 } else { 0 });
            lua_set_field_str(L, -2, c"interactive");
            match trust_override {
                Some(v) => lua_pushboolean(L, if v { 1 } else { 0 }),
                None => lua_pushnil(L),
            }
            lua_set_field_str(L, -2, c"trust_override");
            lua_pop(L, 1);

            if let Some(bf) = boot_file
                && !bf.is_empty()
                && fs_ops::file_exists(bf)
            {
                let Ok(cbf) = CString::new(bf) else {
                    lua_close(L);
                    return Err(());
                };
                if luaL_loadfilex(L, cbf.as_ptr(), ptr::null()) != LUA_OK
                    || lua_pcall(L, 0, LUA_MULTRET, 0) != LUA_OK
                {
                    let err = lua_to_string_lossy(L, -1).unwrap_or_default();
                    eprintln!("failed to load Lua bootstrap: {bf}\n{err}");
                    lua_close(L);
                    return Err(());
                }
            } else if let Some(bc) = embedded::find_lua_bytecode("boot") {
                if lua_load_bytecode(L, bc, "=boot") != LUA_OK || lua_pcall(L, 0, 0, 0) != LUA_OK {
                    let err = lua_to_string_lossy(L, -1).unwrap_or_default();
                    eprintln!("psi: embedded boot failed: {err}");
                    lua_close(L);
                    return Err(());
                }
            } else {
                let Some(boot) = embedded::find_lua("boot") else {
                    eprintln!("psi: no embedded boot module compiled in");
                    lua_close(L);
                    return Err(());
                };
                let Some(bytes) = embedded::inflate(boot) else {
                    lua_close(L);
                    return Err(());
                };
                if lua_load_buffer(L, &bytes, "=boot") != LUA_OK || lua_pcall(L, 0, 0, 0) != LUA_OK
                {
                    let err = lua_to_string_lossy(L, -1).unwrap_or_default();
                    eprintln!("psi: embedded boot failed: {err}");
                    lua_close(L);
                    return Err(());
                }
            }
        }

        Ok(Self { L, host })
    }

    pub fn bind_session(&mut self, session: &mut Session) {
        self.host.session = session as *mut Session;
    }

    pub fn set_abort_signal(&mut self, signal: AbortSignal) {
        self.host.abort_signal = signal;
    }

    pub fn set_tui_active(&mut self, active: bool) {
        self.host.tui_active = active;
    }

    pub fn run_lua_mode(&mut self, mode: &str, options: &CliOptions) -> bool {
        unsafe {
            lua_getglobal(self.L, c"psi".as_ptr());
            if lua_isnil(self.L, -1) {
                lua_pop(self.L, 1);
                eprintln!("undefined Lua procedure: psi.modes.run");
                return false;
            }
            lua_get_field_str(self.L, -1, c"modes");
            lua_remove(self.L, -2);
            if lua_isnil(self.L, -1) {
                lua_pop(self.L, 1);
                eprintln!("undefined Lua procedure: psi.modes.run");
                return false;
            }
            lua_get_field_str(self.L, -1, c"run");
            lua_remove(self.L, -2);
            if lua_isnil(self.L, -1) {
                lua_pop(self.L, 1);
                eprintln!("undefined Lua procedure: psi.modes.run");
                return false;
            }

            lua_newtable(self.L);
            lua_push_str(self.L, mode);
            lua_set_field_str(self.L, -2, c"mode");
            if let Some(ref payload) = options.payload {
                lua_push_str(self.L, payload);
                lua_set_field_str(self.L, -2, c"payload");
            }
            if let Some(ref sf) = options.session_file {
                lua_push_str(self.L, sf);
                lua_set_field_str(self.L, -2, c"session_file");
            }
            if options.resume {
                lua_pushboolean(self.L, 1);
                lua_set_field_str(self.L, -2, c"resume");
            }
            lua_pushboolean(self.L, if options.no_session { 1 } else { 0 });
            lua_set_field_str(self.L, -2, c"no_session");
            if options.continue_recent {
                lua_pushboolean(self.L, 1);
                lua_set_field_str(self.L, -2, c"continue_recent");
            }
            lua_pushboolean(self.L, if options.load_extensions { 1 } else { 0 });
            lua_set_field_str(self.L, -2, c"load_extensions");
            if let Some(ref model) = options.model {
                lua_push_str(self.L, model);
                lua_set_field_str(self.L, -2, c"model");
            }
            if let Some(ref thinking) = options.thinking_level {
                lua_push_str(self.L, thinking);
                lua_set_field_str(self.L, -2, c"thinking_level");
            }
            if let Some(ref layout) = options.layout_mode {
                lua_push_str(self.L, layout);
                lua_set_field_str(self.L, -2, c"layout_mode");
            }
            if let Some(ref pt) = options.prompt_template_file {
                lua_push_str(self.L, pt);
                lua_set_field_str(self.L, -2, c"prompt_template_file");
            }
            if options.no_context_files {
                lua_pushboolean(self.L, 1);
                lua_set_field_str(self.L, -2, c"no_context_files");
            }
            if options.no_prompt_templates {
                lua_pushboolean(self.L, 1);
                lua_set_field_str(self.L, -2, c"no_prompt_templates");
            }
            if options.max_tokens > 0 {
                lua_pushinteger(self.L, options.max_tokens);
                lua_set_field_str(self.L, -2, c"max_tokens");
            }
            lua_pushinteger(self.L, options.keep_recent);
            lua_set_field_str(self.L, -2, c"keep_recent");

            if lua_pcall(self.L, 1, 1, 0) != LUA_OK {
                let err = lua_to_string_lossy(self.L, -1).unwrap_or_else(|| "<unknown>".into());
                eprintln!("Lua error in psi.modes.run: {err}");
                lua_pop(self.L, 1);
                return false;
            }
            let ok = lua_toboolean(self.L, -1) != 0;
            lua_pop(self.L, 1);
            ok
        }
    }
}

impl Drop for PsiVm {
    fn drop(&mut self) {
        if !self.L.is_null() {
            unsafe {
                self.host.tui_state.reset_render_cache();
                self.host.tui_state.reset_input_state();
                if self.host.tui_tick_callback_ref != LUA_NOREF {
                    luaL_unref(self.L, LUA_REGISTRYINDEX, self.host.tui_tick_callback_ref);
                    self.host.tui_tick_callback_ref = LUA_NOREF;
                }
                if self.host.tui_tool_progress_callback_ref != LUA_NOREF {
                    luaL_unref(
                        self.L,
                        LUA_REGISTRYINDEX,
                        self.host.tui_tool_progress_callback_ref,
                    );
                    self.host.tui_tool_progress_callback_ref = LUA_NOREF;
                }
                let slot = lua_getextraspace(self.L) as *mut *mut HostContext;
                *slot = ptr::null_mut();
                lua_close(self.L);
            }
            self.L = ptr::null_mut();
            self.host.session = ptr::null_mut();
        }
    }
}
