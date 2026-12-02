#![allow(non_snake_case)]

use crate::lua_ffi::*;
use std::env;
use std::ffi::{CString, c_int};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::io::AsRawFd;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

const FILE_WRITE_MAX_BYTES: usize = 16 * 1024 * 1024;
const READ_FILE_MAX_BYTES: usize = 262_144;
const RANDOM_BYTES_MAX: i64 = 1_048_576;

pub const FILE_LOCK_MT: &std::ffi::CStr = c"psi.file_lock";

static ATOMIC_COUNTER: AtomicU64 = AtomicU64::new(0);

pub fn current_date() -> Option<String> {
    unsafe {
        let now = libc::time(std::ptr::null_mut());
        let mut lt: libc::tm = std::mem::zeroed();
        if libc::localtime_r(&now, &mut lt).is_null() {
            return None;
        }
        Some(format!(
            "{:04}-{:02}-{:02}",
            lt.tm_year + 1900,
            lt.tm_mon + 1,
            lt.tm_mday
        ))
    }
}

pub fn current_cwd() -> String {
    env::current_dir()
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_else(|_| ".".to_string())
}

fn is_abs_path(path: &str) -> bool {
    let bytes = path.as_bytes();
    if bytes.is_empty() {
        return false;
    }
    if bytes[0] == b'/' {
        return true;
    }
    bytes.len() >= 3
        && bytes[0].is_ascii_alphabetic()
        && bytes[1] == b':'
        && (bytes[2] == b'/' || bytes[2] == b'\\')
}

pub fn path_join(base: &str, name: &str) -> String {
    if base.is_empty() || is_abs_path(name) || base == "." {
        return name.to_string();
    }
    if name.is_empty() {
        return base.to_string();
    }
    let last = base.as_bytes()[base.len() - 1];
    if last == b'/' || last == b'\\' {
        format!("{base}{name}")
    } else {
        format!("{base}/{name}")
    }
}

pub fn path_expand(path: &str) -> String {
    let p = path.strip_prefix('@').unwrap_or(path);
    if !p.starts_with('~') {
        return p.to_string();
    }
    let after_tilde = &p[1..];
    if !after_tilde.is_empty() && !after_tilde.starts_with('/') {
        return p.to_string();
    }
    let Ok(home) = env::var("HOME") else {
        return p.to_string();
    };
    if home.is_empty() {
        return p.to_string();
    }
    if after_tilde.is_empty() {
        home
    } else {
        path_join(&home, &after_tilde[1..])
    }
}

pub fn path_resolve(path: &str) -> String {
    let expanded = path_expand(path);
    if is_abs_path(&expanded) {
        return expanded;
    }
    let cwd = current_cwd();
    path_join(&cwd, &expanded)
}

pub fn path_realpath(path: &str) -> Option<String> {
    let expanded = path_expand(path);
    fs::canonicalize(&expanded)
        .ok()
        .map(|p| p.to_string_lossy().into_owned())
}

pub fn parent_directory(path: &str) -> String {
    if path.is_empty() {
        return ".".to_string();
    }
    let bytes = path.as_bytes();
    let mut end = bytes.len();
    while end > 1 && (bytes[end - 1] == b'/' || bytes[end - 1] == b'\\') {
        end -= 1;
    }
    let mut i = end;
    while i > 0 && bytes[i - 1] != b'/' && bytes[i - 1] != b'\\' {
        i -= 1;
    }
    if i == 0 {
        return ".".to_string();
    }
    while i > 1 && (bytes[i - 1] == b'/' || bytes[i - 1] == b'\\') {
        i -= 1;
    }
    if i == 1 && (bytes[0] == b'/' || bytes[0] == b'\\') {
        return "/".to_string();
    }
    path[..i].to_string()
}

pub fn file_exists(path: &str) -> bool {
    !path.is_empty() && fs::metadata(path).is_ok()
}

fn file_is_regular(path: &str) -> bool {
    !path.is_empty() && fs::metadata(path).is_ok_and(|m| m.is_file())
}

fn mkdir_p_impl(path: &str) -> bool {
    if path.is_empty() {
        return false;
    }
    if let Ok(meta) = fs::metadata(path) {
        return meta.is_dir();
    }
    fs::create_dir_all(path).is_ok()
}

fn mkdir_parent_impl(path: &str) -> bool {
    let parent = parent_directory(path);
    if parent == "." || parent == "/" {
        return true;
    }
    mkdir_p_impl(&parent)
}

fn file_write_atomic_impl(path: &str, content: &[u8], mode: u32) -> bool {
    if content.len() > FILE_WRITE_MAX_BYTES {
        return false;
    }
    let pid = std::process::id();
    let ts = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let seq = ATOMIC_COUNTER.fetch_add(1, Ordering::Relaxed) + 1;
    let tmp_path = format!("{path}.psi-tmp-{pid}-{ts}-{seq}");

    let mut file = match OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(mode)
        .open(&tmp_path)
    {
        Ok(f) => f,
        Err(_) => return false,
    };

    if !content.is_empty() && file.write_all(content).is_err() {
        drop(file);
        let _ = fs::remove_file(&tmp_path);
        return false;
    }
    if let Err(e) = file.sync_all()
        && e.raw_os_error() != Some(libc::EINVAL)
    {
        drop(file);
        let _ = fs::remove_file(&tmp_path);
        return false;
    }
    drop(file);

    if fs::rename(&tmp_path, path).is_err() {
        let _ = fs::remove_file(&tmp_path);
        return false;
    }

    // Best-effort fsync of parent directory.
    if let Some(parent) = Path::new(path).parent() {
        let dir_path = if parent.as_os_str().is_empty() {
            Path::new(".")
        } else {
            parent
        };
        if let Ok(dir) = File::open(dir_path) {
            let _ = dir.sync_all();
        }
    }
    true
}

pub unsafe fn lfn_read_file(L: *mut lua_State) -> c_int {
    unsafe {
        let path = lua_check_string(L, 1);
        if !file_is_regular(&path) {
            lua_pushnil(L);
            return 1;
        }
        let Ok(meta) = fs::metadata(&path) else {
            lua_pushnil(L);
            return 1;
        };
        if meta.len() > READ_FILE_MAX_BYTES as u64 {
            lua_pushnil(L);
            return 1;
        }
        match fs::read(&path) {
            Ok(bytes) if bytes.len() <= READ_FILE_MAX_BYTES => lua_push_bytes(L, &bytes),
            _ => lua_pushnil(L),
        }
        1
    }
}

pub unsafe fn lfn_read_file_prefix(L: *mut lua_State) -> c_int {
    unsafe {
        let path = lua_check_string(L, 1);
        let req = luaL_optinteger(L, 2, 32).clamp(0, READ_FILE_MAX_BYTES as lua_Integer) as usize;
        let Ok(mut f) = File::open(&path) else {
            lua_pushnil(L);
            return 1;
        };
        let mut buf = vec![0u8; req];
        let mut total = 0usize;
        while total < req {
            match f.read(&mut buf[total..]) {
                Ok(0) => break,
                Ok(n) => total += n,
                Err(ref e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(_) => break,
            }
        }
        lua_push_bytes(L, &buf[..total]);
        1
    }
}

pub unsafe fn lfn_read_file_limited(L: *mut lua_State) -> c_int {
    unsafe {
        let path = lua_check_string(L, 1);
        let mut max_req = luaL_optinteger(L, 2, READ_FILE_MAX_BYTES as lua_Integer);
        if max_req <= 0 {
            max_req = READ_FILE_MAX_BYTES as lua_Integer;
        }
        if max_req > FILE_WRITE_MAX_BYTES as lua_Integer {
            max_req = FILE_WRITE_MAX_BYTES as lua_Integer;
        }
        let max_bytes = max_req as usize;
        let Ok(mut f) = File::open(&path) else {
            lua_pushnil(L);
            return 1;
        };
        let Ok(size) = f.seek(SeekFrom::End(0)) else {
            lua_pushnil(L);
            return 1;
        };
        if size > max_bytes as u64 || f.seek(SeekFrom::Start(0)).is_err() {
            lua_pushnil(L);
            return 1;
        }
        let mut buf = vec![0u8; size as usize];
        if f.read_exact(&mut buf).is_err() {
            lua_pushnil(L);
            return 1;
        }
        lua_push_bytes(L, &buf);
        1
    }
}

pub unsafe fn lfn_read_file_bytes(L: *mut lua_State) -> c_int {
    unsafe {
        let path = lua_check_string(L, 1);
        let mut offset = luaL_optinteger(L, 2, 0).max(0) as u64;
        let mut limit = luaL_optinteger(L, 3, 4096);
        if limit <= 0 {
            limit = 1;
        }
        if limit > READ_FILE_MAX_BYTES as lua_Integer {
            limit = READ_FILE_MAX_BYTES as lua_Integer;
        }
        let Ok(mut f) = File::open(&path) else {
            lua_pushnil(L);
            return 1;
        };
        let Ok(size) = f.seek(SeekFrom::End(0)) else {
            lua_pushnil(L);
            return 1;
        };
        if offset > size {
            offset = size;
        }
        if f.seek(SeekFrom::Start(offset)).is_err() {
            lua_pushnil(L);
            return 1;
        }
        let want = (limit as u64).min(size - offset) as usize;
        let mut buf = vec![0u8; want];
        if f.read_exact(&mut buf).is_err() {
            lua_pushnil(L);
            return 1;
        }

        lua_newtable(L);
        lua_push_bytes(L, &buf);
        lua_set_field_str(L, -2, c"bytes");
        lua_pushinteger(L, offset as lua_Integer);
        lua_set_field_str(L, -2, c"offset");
        lua_pushinteger(L, want as lua_Integer);
        lua_set_field_str(L, -2, c"limit");
        lua_pushinteger(L, size as lua_Integer);
        lua_set_field_str(L, -2, c"total_bytes");
        if offset + (want as u64) < size {
            lua_pushinteger(L, (offset + want as u64) as lua_Integer);
            lua_set_field_str(L, -2, c"next_offset");
            lua_pushboolean(L, 1);
        } else {
            lua_pushnil(L);
            lua_set_field_str(L, -2, c"next_offset");
            lua_pushboolean(L, 0);
        }
        lua_set_field_str(L, -2, c"truncated");
        1
    }
}

pub unsafe fn lfn_read_file_slice(L: *mut lua_State) -> c_int {
    unsafe {
        let path = lua_check_string(L, 1);
        let offset = luaL_optinteger(L, 2, 0).max(0);
        let limit = luaL_optinteger(L, 3, 2000).max(1);
        let mut max_bytes = luaL_optinteger(L, 4, READ_FILE_MAX_BYTES as lua_Integer);
        if max_bytes <= 0 || max_bytes > FILE_WRITE_MAX_BYTES as lua_Integer {
            max_bytes = READ_FILE_MAX_BYTES as lua_Integer;
        }
        let max_bytes = max_bytes as usize;

        if !file_is_regular(&path) {
            lua_pushnil(L);
            return 1;
        }
        let Ok(mut f) = File::open(&path) else {
            lua_pushnil(L);
            return 1;
        };

        let mut out = Vec::with_capacity(4096);
        let mut read_buf = [0u8; 65536];
        let mut line: i64 = 0;
        let mut total_lines: i64 = 0;
        let mut saw_any = false;
        let mut last_was_nl = false;
        let mut truncated = false;

        loop {
            let n = match f.read(&mut read_buf) {
                Ok(0) => break,
                Ok(n) => n,
                Err(ref e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(_) => {
                    lua_pushnil(L);
                    return 1;
                }
            };
            saw_any = true;
            let mut pos = 0usize;
            while pos < n {
                let rem = n - pos;
                let base = read_buf.as_ptr().add(pos);
                let nl = libc::memchr(base as *const libc::c_void, b'\n' as c_int, rem);
                let (span, has_nl) = if !nl.is_null() {
                    ((nl as usize) - (base as usize) + 1, true)
                } else {
                    (rem, false)
                };
                if line >= offset && (line - offset) < limit && !truncated {
                    let mut want = span;
                    if out.len() >= max_bytes {
                        truncated = true;
                        want = 0;
                    } else if want > max_bytes - out.len() {
                        truncated = true;
                        want = max_bytes - out.len();
                    }
                    if want > 0 {
                        out.extend_from_slice(&read_buf[pos..pos + want]);
                    }
                }
                pos += span;
                if has_nl {
                    total_lines += 1;
                    line += 1;
                }
            }
            last_was_nl = read_buf[n - 1] == b'\n';
        }
        if saw_any && !last_was_nl {
            total_lines += 1;
        }
        while out.last() == Some(&b'\n') {
            out.pop();
        }

        lua_newtable(L);
        lua_push_bytes(L, &out);
        lua_set_field_str(L, -2, c"text");
        lua_pushinteger(L, total_lines);
        lua_set_field_str(L, -2, c"total_lines");
        lua_pushinteger(L, offset);
        lua_set_field_str(L, -2, c"offset");
        lua_pushinteger(L, limit);
        lua_set_field_str(L, -2, c"limit");
        if offset < total_lines && limit < total_lines - offset {
            lua_pushinteger(L, offset + limit);
            lua_set_field_str(L, -2, c"next_offset");
            lua_pushboolean(L, 1);
        } else {
            lua_pushnil(L);
            lua_set_field_str(L, -2, c"next_offset");
            lua_pushboolean(L, if truncated { 1 } else { 0 });
        }
        lua_set_field_str(L, -2, c"truncated");
        lua_pushboolean(L, if truncated { 1 } else { 0 });
        lua_set_field_str(L, -2, c"truncated_bytes");
        1
    }
}

pub unsafe fn lfn_file_write(L: *mut lua_State) -> c_int {
    unsafe {
        let path = lua_check_string(L, 1);
        let content = lua_check_bytes(L, 2);
        if content.len() > FILE_WRITE_MAX_BYTES {
            lua_pushboolean(L, 0);
            return 1;
        }
        let ok = fs::write(&path, content).is_ok();
        lua_pushboolean(L, if ok { 1 } else { 0 });
        1
    }
}

pub unsafe fn lfn_file_write_atomic(L: *mut lua_State) -> c_int {
    unsafe {
        let path = lua_check_string(L, 1);
        let content = lua_check_bytes(L, 2);
        let mode = luaL_optinteger(L, 3, 0o644) as u32;
        let ok = file_write_atomic_impl(&path, content, mode);
        lua_pushboolean(L, if ok { 1 } else { 0 });
        1
    }
}

pub unsafe fn lfn_file_write_secure(L: *mut lua_State) -> c_int {
    unsafe {
        let path = lua_check_string(L, 1);
        let content = lua_check_bytes(L, 2);
        let ok = file_write_atomic_impl(&path, content, 0o600);
        lua_pushboolean(L, if ok { 1 } else { 0 });
        1
    }
}

pub unsafe extern "C" fn lfn_file_lock_close(L: *mut lua_State) -> c_int {
    unsafe {
        let fd_ptr = luaL_checkudata(L, 1, FILE_LOCK_MT.as_ptr()) as *mut c_int;
        if !fd_ptr.is_null() && *fd_ptr >= 0 {
            libc::close(*fd_ptr);
            *fd_ptr = -1;
        }
        0
    }
}

pub unsafe fn lfn_file_try_lock(L: *mut lua_State) -> c_int {
    unsafe {
        let path = lua_check_string(L, 1);
        let handle = lua_newuserdata(L, std::mem::size_of::<c_int>()) as *mut c_int;
        *handle = -1;
        luaL_setmetatable(L, FILE_LOCK_MT.as_ptr());

        let Ok(cpath) = CString::new(path) else {
            lua_pushnil(L);
            lua_push_str(L, "could not acquire file lock");
            return 2;
        };
        let flags =
            libc::O_RDWR | libc::O_CREAT | libc::O_NONBLOCK | libc::O_NOFOLLOW | libc::O_CLOEXEC;
        let fd = libc::open(cpath.as_ptr(), flags, 0o600);
        if fd < 0 {
            lua_pushnil(L);
            lua_push_str(L, "could not acquire file lock");
            return 2;
        }
        let mut st: libc::stat = std::mem::zeroed();
        if libc::fstat(fd, &mut st) != 0 || (st.st_mode & libc::S_IFMT) != libc::S_IFREG {
            libc::close(fd);
            lua_pushnil(L);
            lua_push_str(L, "could not acquire file lock");
            return 2;
        }
        if libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) < 0 {
            libc::close(fd);
            lua_pushnil(L);
            lua_push_str(L, "could not acquire file lock");
            return 2;
        }
        if libc::flock(fd, libc::LOCK_EX | libc::LOCK_NB) == 0 {
            *handle = fd;
            return 1;
        }
        let err = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
        libc::close(fd);
        if err == libc::EWOULDBLOCK || err == libc::EAGAIN {
            lua_pushnil(L);
            lua_push_str(L, "busy");
            return 2;
        }
        lua_pushnil(L);
        lua_push_str(L, "could not acquire file lock");
        2
    }
}

fn file_append_impl(path: &str, content: &[u8], mode: Option<u32>, do_sync: bool) -> bool {
    if content.len() > FILE_WRITE_MAX_BYTES {
        return false;
    }
    let mut file = if let Some(m) = mode {
        match OpenOptions::new()
            .create_new(true)
            .append(true)
            .mode(m)
            .open(path)
        {
            Ok(f) => {
                unsafe {
                    libc::fchmod(f.as_raw_fd(), m as libc::mode_t);
                }
                f
            }
            Err(ref e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                match OpenOptions::new().append(true).open(path) {
                    Ok(f) => f,
                    Err(_) => return false,
                }
            }
            Err(_) => return false,
        }
    } else {
        match OpenOptions::new().create(true).append(true).open(path) {
            Ok(f) => f,
            Err(_) => return false,
        }
    };

    if !content.is_empty() && file.write_all(content).is_err() {
        return false;
    }
    if file.flush().is_err() {
        return false;
    }
    if do_sync
        && let Err(e) = file.sync_all()
        && e.raw_os_error() != Some(libc::EINVAL)
    {
        return false;
    }
    true
}

pub unsafe fn lfn_file_append(L: *mut lua_State, do_sync: bool) -> c_int {
    unsafe {
        let path = lua_check_string(L, 1);
        let content = lua_check_bytes(L, 2);
        let mode = if lua_gettop(L) >= 3 && !lua_isnil(L, 3) {
            Some(luaL_checkinteger(L, 3) as u32)
        } else {
            None
        };
        let ok = file_append_impl(&path, content, mode, do_sync);
        lua_pushboolean(L, if ok { 1 } else { 0 });
        1
    }
}

pub unsafe fn lfn_tempfile_path(L: *mut lua_State) -> c_int {
    unsafe {
        let prefix = lua_opt_string(L, 1, "psi-bash-");
        let tmpdir = env::var("TMPDIR")
            .ok()
            .filter(|s| !s.is_empty())
            .or_else(|| env::var("TEMP").ok().filter(|s| !s.is_empty()))
            .or_else(|| env::var("TMP").ok().filter(|s| !s.is_empty()))
            .unwrap_or_else(|| "/tmp".to_string());

        let mut safe_prefix = String::new();
        for ch in prefix.chars() {
            if safe_prefix.len() >= 63 {
                break;
            }
            if ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_' | '.') {
                safe_prefix.push(ch);
            }
        }
        if safe_prefix.is_empty() {
            safe_prefix.push_str("psi-");
        }

        let tmpl = format!("{tmpdir}/{safe_prefix}XXXXXX");
        let Ok(c_tmpl) = CString::new(tmpl) else {
            lua_pushnil(L);
            return 1;
        };
        let mut buf = c_tmpl.into_bytes_with_nul();
        let fd = libc::mkstemp(buf.as_mut_ptr() as *mut libc::c_char);
        if fd < 0 {
            lua_pushnil(L);
            return 1;
        }
        libc::fchmod(fd, 0o600);
        if libc::close(fd) != 0 {
            libc::unlink(buf.as_ptr() as *const libc::c_char);
            lua_pushnil(L);
            return 1;
        }
        buf.pop(); // drop trailing NUL
        lua_push_bytes(L, &buf);
        1
    }
}

pub unsafe fn lfn_random_bytes(L: *mut lua_State) -> c_int {
    unsafe {
        let req = luaL_checkinteger(L, 1);
        if !(0..=RANDOM_BYTES_MAX).contains(&req) {
            lua_pushnil(L);
            lua_push_str(L, "invalid byte count");
            return 2;
        }
        let len = req as usize;
        if len == 0 {
            lua_push_str(L, "");
            return 1;
        }
        let Ok(mut f) = File::open("/dev/urandom") else {
            lua_pushnil(L);
            lua_push_str(L, "secure random source unavailable");
            return 2;
        };
        let mut buf = vec![0u8; len];
        if f.read_exact(&mut buf).is_err() {
            lua_pushnil(L);
            lua_push_str(L, "secure random source unavailable");
            return 2;
        }
        lua_push_bytes(L, &buf);
        1
    }
}

pub unsafe fn lfn_current_date(L: *mut lua_State) -> c_int {
    unsafe {
        match current_date() {
            Some(s) => lua_push_str(L, &s),
            None => lua_pushnil(L),
        }
        1
    }
}

pub unsafe fn lfn_cwd(L: *mut lua_State) -> c_int {
    unsafe {
        lua_push_str(L, &current_cwd());
        1
    }
}

pub unsafe fn lfn_parent_directory(L: *mut lua_State) -> c_int {
    unsafe {
        let p = lua_check_string(L, 1);
        lua_push_str(L, &parent_directory(&p));
        1
    }
}

pub unsafe fn lfn_path_join(L: *mut lua_State) -> c_int {
    unsafe {
        let base = lua_check_string(L, 1);
        let name = lua_check_string(L, 2);
        lua_push_str(L, &path_join(&base, &name));
        1
    }
}

pub unsafe fn lfn_path_expand(L: *mut lua_State) -> c_int {
    unsafe {
        let p = lua_check_string(L, 1);
        lua_push_str(L, &path_expand(&p));
        1
    }
}

pub unsafe fn lfn_path_resolve(L: *mut lua_State) -> c_int {
    unsafe {
        let p = lua_check_string(L, 1);
        lua_push_str(L, &path_resolve(&p));
        1
    }
}

pub unsafe fn lfn_path_realpath(L: *mut lua_State) -> c_int {
    unsafe {
        let p = lua_check_string(L, 1);
        match path_realpath(&p) {
            Some(r) => lua_push_str(L, &r),
            None => lua_pushnil(L),
        }
        1
    }
}

pub unsafe fn lfn_file_exists(L: *mut lua_State) -> c_int {
    unsafe {
        let p = lua_check_string(L, 1);
        lua_pushboolean(L, if file_exists(&p) { 1 } else { 0 });
        1
    }
}

pub unsafe fn lfn_file_type(L: *mut lua_State) -> c_int {
    unsafe {
        let p = lua_check_string(L, 1);
        if p.is_empty() {
            lua_pushnil(L);
            return 1;
        }
        match fs::metadata(&p) {
            Ok(m) if m.is_dir() => lua_push_str(L, "directory"),
            Ok(m) if m.is_file() => lua_push_str(L, "file"),
            Ok(_) => lua_push_str(L, "other"),
            Err(_) => lua_pushnil(L),
        }
        1
    }
}

pub unsafe fn lfn_file_mode(L: *mut lua_State) -> c_int {
    unsafe {
        let p = lua_check_string(L, 1);
        match fs::metadata(&p) {
            Ok(m) => lua_pushinteger(L, (m.mode() & 0o777) as lua_Integer),
            Err(_) => lua_pushnil(L),
        }
        1
    }
}

pub unsafe fn lfn_file_chmod(L: *mut lua_State) -> c_int {
    unsafe {
        let p = lua_check_string(L, 1);
        let mode = (luaL_checkinteger(L, 2) as u32) & 0o777;
        let ok = fs::set_permissions(&p, fs::Permissions::from_mode(mode)).is_ok();
        lua_pushboolean(L, if ok { 1 } else { 0 });
        1
    }
}

pub unsafe fn lfn_list_dir(L: *mut lua_State) -> c_int {
    unsafe {
        let p = lua_check_string(L, 1);
        let Ok(entries) = fs::read_dir(&p) else {
            lua_pushnil(L);
            return 1;
        };
        lua_newtable(L);
        let mut idx: lua_Integer = 1;
        for entry in entries.flatten() {
            let name = entry.file_name();
            let bytes = name.as_bytes();
            if bytes == b"." || bytes == b".." {
                continue;
            }
            lua_push_bytes(L, bytes);
            lua_rawseti(L, -2, idx);
            idx += 1;
        }
        lua_mark_array(L);
        1
    }
}

pub unsafe fn lfn_mkdir_p(L: *mut lua_State) -> c_int {
    unsafe {
        let p = lua_check_string(L, 1);
        lua_pushboolean(L, if mkdir_p_impl(&p) { 1 } else { 0 });
        1
    }
}

pub unsafe fn lfn_mkdir_parent(L: *mut lua_State) -> c_int {
    unsafe {
        let p = lua_check_string(L, 1);
        lua_pushboolean(L, if mkdir_parent_impl(&p) { 1 } else { 0 });
        1
    }
}
