use crate::abort::{AbortSignal, SigintGuard};
use std::collections::VecDeque;
use std::env;
use std::ffi::{CStr, CString, c_char, c_int, c_long, c_void};
use std::path::Path;
use std::ptr;
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::thread::{self, JoinHandle};
use std::time::Duration;

const PSI_CA_BUNDLE_FILE: &str = env!("PSI_CA_BUNDLE_FILE");
const PSI_LIBCURL_PATH: &str = env!("PSI_LIBCURL_PATH");

const HTTP_BUFFERED_MAX_BYTES: usize = 16 * 1024 * 1024;
const HTTP_STREAM_TOTAL_MAX_BYTES: usize = 64 * 1024 * 1024;
const HTTP_STREAM_QUEUE_MAX_BYTES: usize = 4 * 1024 * 1024;

const HTTP_LOW_SPEED_LIMIT: c_long = 1;
const HTTP_CONNECT_TIMEOUT_DEFAULT_MS: i64 = 15_000;
const HTTP_IDLE_TIMEOUT_DEFAULT_MS: i64 = 300_000;
const HTTP_TCP_KEEPIDLE_SECS: c_long = 30;
const HTTP_TCP_KEEPINTVL_SECS: c_long = 15;

// Verified against libcurl 8.22.0 headers.
const CURL_GLOBAL_DEFAULT: c_long = 3;
const CURL_ERROR_SIZE: usize = 256;
const CURLE_OK: c_int = 0;
const CURLE_OUT_OF_MEMORY: c_int = 27;
const CURLSHE_OK: c_int = 0;

const CURLSHOPT_SHARE: c_int = 1;
const CURLSHOPT_LOCKFUNC: c_int = 3;
const CURLSHOPT_UNLOCKFUNC: c_int = 4;
const CURLSHOPT_USERDATA: c_int = 5;
const CURL_LOCK_DATA_SSL_SESSION: c_int = 4;
const CURL_LOCK_DATA_CONNECT: c_int = 5;
const CURL_LOCK_DATA_LAST: usize = 8;

const CURLOPT_URL: c_int = 10002;
const CURLOPT_HTTPHEADER: c_int = 10023;
const CURLOPT_POST: c_int = 47;
const CURLOPT_POSTFIELDS: c_int = 10015;
const CURLOPT_POSTFIELDSIZE: c_int = 60;
const CURLOPT_ERRORBUFFER: c_int = 10010;
const CURLOPT_SHARE: c_int = 10100;
const CURLOPT_CAINFO: c_int = 10065;
const CURLOPT_CONNECTTIMEOUT_MS: c_int = 156;
const CURLOPT_TCP_KEEPALIVE: c_int = 213;
const CURLOPT_TCP_KEEPIDLE: c_int = 214;
const CURLOPT_TCP_KEEPINTVL: c_int = 215;
const CURLOPT_LOW_SPEED_LIMIT: c_int = 19;
const CURLOPT_LOW_SPEED_TIME: c_int = 20;
const CURLOPT_TIMEOUT_MS: c_int = 155;
const CURLOPT_WRITEFUNCTION: c_int = 20011;
const CURLOPT_WRITEDATA: c_int = 10001;
const CURLOPT_NOPROGRESS: c_int = 43;
const CURLOPT_XFERINFOFUNCTION: c_int = 20219;
const CURLOPT_XFERINFODATA: c_int = 10057;
const CURLINFO_RESPONSE_CODE: c_int = 2_097_154;

type WriteFn = unsafe extern "C" fn(*mut c_void, usize, usize, *mut c_void) -> usize;
type XferInfoFn = unsafe extern "C" fn(*mut c_void, i64, i64, i64, i64) -> c_int;
type ShareLockFn = unsafe extern "C" fn(*mut c_void, c_int, c_int, *mut c_void);
type ShareUnlockFn = unsafe extern "C" fn(*mut c_void, c_int, *mut c_void);

type CurlGlobalInitFn = unsafe extern "C" fn(c_long) -> c_int;
type CurlEasyInitFn = unsafe extern "C" fn() -> *mut c_void;
type CurlEasyCleanupFn = unsafe extern "C" fn(*mut c_void);
type CurlEasyPerformFn = unsafe extern "C" fn(*mut c_void) -> c_int;
type CurlEasyStrerrorFn = unsafe extern "C" fn(c_int) -> *const c_char;
type CurlEasySetoptFn = unsafe extern "C" fn(*mut c_void, c_int, ...) -> c_int;
type CurlEasyGetinfoFn = unsafe extern "C" fn(*mut c_void, c_int, ...) -> c_int;
type CurlSlistAppendFn = unsafe extern "C" fn(*mut c_void, *const c_char) -> *mut c_void;
type CurlSlistFreeAllFn = unsafe extern "C" fn(*mut c_void);
type CurlShareInitFn = unsafe extern "C" fn() -> *mut c_void;
type CurlShareCleanupFn = unsafe extern "C" fn(*mut c_void) -> c_int;
type CurlShareSetoptFn = unsafe extern "C" fn(*mut c_void, c_int, ...) -> c_int;

#[derive(Clone, Copy)]
struct CurlApi {
    global_init: CurlGlobalInitFn,
    easy_init: CurlEasyInitFn,
    easy_cleanup: CurlEasyCleanupFn,
    easy_perform: CurlEasyPerformFn,
    easy_strerror: CurlEasyStrerrorFn,
    easy_setopt: CurlEasySetoptFn,
    easy_getinfo: CurlEasyGetinfoFn,
    slist_append: CurlSlistAppendFn,
    slist_free_all: CurlSlistFreeAllFn,
    share_init: CurlShareInitFn,
    share_cleanup: CurlShareCleanupFn,
    share_setopt: CurlShareSetoptFn,
}

struct CurlRuntime {
    api: CurlApi,
    share: usize, // CURLSH* stored as usize for Sync
}

static CURL_RUNTIME: OnceLock<Result<CurlRuntime, String>> = OnceLock::new();
static CA_BUNDLE_PATH: OnceLock<Option<CString>> = OnceLock::new();

#[cold]
unsafe fn load_sym<T: Copy>(handle: *mut c_void, name: &CStr) -> Result<T, String> {
    let sym = unsafe { libc::dlsym(handle, name.as_ptr()) };
    if sym.is_null() {
        return Err(format!("libcurl missing symbol {}", name.to_string_lossy()));
    }
    Ok(unsafe { std::mem::transmute_copy(&sym) })
}

#[cold]
fn dlopen_libcurl() -> Result<CurlApi, String> {
    let mut candidates: Vec<&str> = Vec::with_capacity(3);
    if !PSI_LIBCURL_PATH.is_empty() {
        candidates.push(PSI_LIBCURL_PATH);
    }
    #[cfg(target_os = "macos")]
    candidates.push("libcurl.4.dylib");
    #[cfg(not(target_os = "macos"))]
    candidates.push("libcurl.so.4");

    let mut handle: *mut c_void = ptr::null_mut();
    let mut last_err = String::new();
    for path in candidates {
        let Ok(cpath) = CString::new(path) else {
            continue;
        };
        let h = unsafe { libc::dlopen(cpath.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL) };
        if !h.is_null() {
            handle = h;
            break;
        }
        let err_ptr = unsafe { libc::dlerror() };
        if !err_ptr.is_null() {
            last_err = unsafe { CStr::from_ptr(err_ptr) }
                .to_string_lossy()
                .into_owned();
        }
    }
    if handle.is_null() {
        return Err(if last_err.is_empty() {
            format!("failed to dlopen libcurl ({PSI_LIBCURL_PATH})")
        } else {
            format!("failed to dlopen libcurl: {last_err}")
        });
    }

    unsafe {
        Ok(CurlApi {
            global_init: load_sym(handle, c"curl_global_init")?,
            easy_init: load_sym(handle, c"curl_easy_init")?,
            easy_cleanup: load_sym(handle, c"curl_easy_cleanup")?,
            easy_perform: load_sym(handle, c"curl_easy_perform")?,
            easy_strerror: load_sym(handle, c"curl_easy_strerror")?,
            easy_setopt: load_sym(handle, c"curl_easy_setopt")?,
            easy_getinfo: load_sym(handle, c"curl_easy_getinfo")?,
            slist_append: load_sym(handle, c"curl_slist_append")?,
            slist_free_all: load_sym(handle, c"curl_slist_free_all")?,
            share_init: load_sym(handle, c"curl_share_init")?,
            share_cleanup: load_sym(handle, c"curl_share_cleanup")?,
            share_setopt: load_sym(handle, c"curl_share_setopt")?,
        })
    }
}

unsafe extern "C" fn share_lock_cb(
    _handle: *mut c_void,
    data: c_int,
    _access: c_int,
    userptr: *mut c_void,
) {
    if data >= 0 && (data as usize) < CURL_LOCK_DATA_LAST {
        let locks = userptr as *mut libc::pthread_mutex_t;
        unsafe {
            libc::pthread_mutex_lock(locks.add(data as usize));
        }
    }
}

unsafe extern "C" fn share_unlock_cb(_handle: *mut c_void, data: c_int, userptr: *mut c_void) {
    if data >= 0 && (data as usize) < CURL_LOCK_DATA_LAST {
        let locks = userptr as *mut libc::pthread_mutex_t;
        unsafe {
            libc::pthread_mutex_unlock(locks.add(data as usize));
        }
    }
}

fn ensure_curl_runtime() -> Result<&'static CurlRuntime, String> {
    let res = CURL_RUNTIME.get_or_init(|| {
        let api = dlopen_libcurl()?;
        unsafe {
            if (api.global_init)(CURL_GLOBAL_DEFAULT) != CURLE_OK {
                return Err("curl_global_init failed".to_string());
            }
            let mut locks: [libc::pthread_mutex_t; CURL_LOCK_DATA_LAST] =
                [libc::PTHREAD_MUTEX_INITIALIZER; CURL_LOCK_DATA_LAST];
            for lock in &mut locks {
                let _ = libc::pthread_mutex_init(lock, ptr::null());
            }
            let boxed = Box::new(locks);
            let locks_ptr = Box::into_raw(boxed) as *mut libc::pthread_mutex_t;
            let share_ptr = (api.share_init)();
            let share = if !share_ptr.is_null() {
                let ok =
                    (api.share_setopt)(share_ptr, CURLSHOPT_LOCKFUNC, share_lock_cb as ShareLockFn)
                        == CURLSHE_OK
                        && (api.share_setopt)(
                            share_ptr,
                            CURLSHOPT_UNLOCKFUNC,
                            share_unlock_cb as ShareUnlockFn,
                        ) == CURLSHE_OK
                        && (api.share_setopt)(
                            share_ptr,
                            CURLSHOPT_USERDATA,
                            locks_ptr as *mut c_void,
                        ) == CURLSHE_OK
                        && (api.share_setopt)(
                            share_ptr,
                            CURLSHOPT_SHARE,
                            CURL_LOCK_DATA_SSL_SESSION,
                        ) == CURLSHE_OK
                        && (api.share_setopt)(share_ptr, CURLSHOPT_SHARE, CURL_LOCK_DATA_CONNECT)
                            == CURLSHE_OK;
                if ok {
                    share_ptr as usize
                } else {
                    (api.share_cleanup)(share_ptr);
                    0
                }
            } else {
                0
            };
            Ok(CurlRuntime { api, share })
        }
    });
    match res {
        Ok(rt) => Ok(rt),
        Err(msg) => Err(msg.clone()),
    }
}

fn resolve_ca_bundle() -> Option<&'static CStr> {
    CA_BUNDLE_PATH
        .get_or_init(|| {
            for key in [
                "PSI_CA_BUNDLE",
                "CURL_CA_BUNDLE",
                "SSL_CERT_FILE",
                "NIX_SSL_CERT_FILE",
            ] {
                if let Ok(val) = env::var(key)
                    && !val.is_empty()
                    && Path::new(&val).is_file()
                    && let Ok(cs) = CString::new(val)
                {
                    return Some(cs);
                }
            }
            if !PSI_CA_BUNDLE_FILE.is_empty()
                && Path::new(PSI_CA_BUNDLE_FILE).is_file()
                && let Ok(cs) = CString::new(PSI_CA_BUNDLE_FILE)
            {
                return Some(cs);
            }
            None
        })
        .as_deref()
}

fn env_i64(name: &str, fallback: i64) -> i64 {
    let Ok(val) = env::var(name) else {
        return fallback;
    };
    if val.is_empty() {
        return fallback;
    }
    match val.trim().parse::<i64>() {
        Ok(v) if v >= 0 => v,
        _ => fallback,
    }
}

fn idle_timeout_secs() -> i64 {
    let ms = env_i64("PSI_HTTP_IDLE_TIMEOUT_MS", -1);
    if ms >= 0 {
        return if ms == 0 { 0 } else { (ms + 999) / 1000 };
    }
    if let Ok(val) = env::var("PSI_HTTP_IDLE_TIMEOUT")
        && !val.is_empty()
        && let Ok(secs) = val.parse::<i64>()
        && secs >= 0
    {
        return secs;
    }
    (HTTP_IDLE_TIMEOUT_DEFAULT_MS + 999) / 1000
}

unsafe fn configure_tls_and_resilience(api: &CurlApi, curl: *mut c_void) {
    unsafe {
        if let Some(ca) = resolve_ca_bundle() {
            (api.easy_setopt)(curl, CURLOPT_CAINFO, ca.as_ptr());
        }
        let connect_ms = env_i64(
            "PSI_HTTP_CONNECT_TIMEOUT_MS",
            HTTP_CONNECT_TIMEOUT_DEFAULT_MS,
        );
        if connect_ms > 0 {
            (api.easy_setopt)(curl, CURLOPT_CONNECTTIMEOUT_MS, connect_ms as c_long);
        }
        (api.easy_setopt)(curl, CURLOPT_TCP_KEEPALIVE, 1 as c_long);
        (api.easy_setopt)(curl, CURLOPT_TCP_KEEPIDLE, HTTP_TCP_KEEPIDLE_SECS);
        (api.easy_setopt)(curl, CURLOPT_TCP_KEEPINTVL, HTTP_TCP_KEEPINTVL_SECS);
        let idle = idle_timeout_secs();
        if idle > 0 {
            (api.easy_setopt)(curl, CURLOPT_LOW_SPEED_LIMIT, HTTP_LOW_SPEED_LIMIT);
            (api.easy_setopt)(curl, CURLOPT_LOW_SPEED_TIME, idle as c_long);
        }
        let total_ms = env_i64("PSI_HTTP_TOTAL_TIMEOUT_MS", 0);
        if total_ms > 0 {
            (api.easy_setopt)(curl, CURLOPT_TIMEOUT_MS, total_ms as c_long);
        }
    }
}

unsafe extern "C" fn xferinfo_cb(
    clientp: *mut c_void,
    _dltotal: i64,
    _dlnow: i64,
    _ultotal: i64,
    _ulnow: i64,
) -> c_int {
    if clientp.is_null() {
        return 0;
    }
    let sig = unsafe { &*(clientp as *const AbortSignal) };
    if SigintGuard::sync_sigint(sig) { 1 } else { 0 }
}

#[cold]
fn curl_error_string(api: &CurlApi, code: c_int, errbuf: &[c_char; CURL_ERROR_SIZE]) -> String {
    if errbuf[0] != 0 {
        return unsafe { CStr::from_ptr(errbuf.as_ptr()) }
            .to_string_lossy()
            .into_owned();
    }
    unsafe { CStr::from_ptr((api.easy_strerror)(code)) }
        .to_string_lossy()
        .into_owned()
}

struct BufferedBody {
    data: Vec<u8>,
    too_large: bool,
}

unsafe extern "C" fn buffered_write_cb(
    contents: *mut c_void,
    size: usize,
    nmemb: usize,
    userp: *mut c_void,
) -> usize {
    let Some(total) = size.checked_mul(nmemb) else {
        return 0;
    };
    let buf = unsafe { &mut *(userp as *mut BufferedBody) };
    if total > HTTP_BUFFERED_MAX_BYTES || buf.data.len() > HTTP_BUFFERED_MAX_BYTES - total {
        buf.too_large = true;
        return 0;
    }
    if total > 0 {
        let slice = unsafe { std::slice::from_raw_parts(contents as *const u8, total) };
        buf.data.extend_from_slice(slice);
    }
    total
}

pub fn http_request(
    url: &str,
    headers: &[String],
    body: Option<&[u8]>,
    abort_signal: &AbortSignal,
) -> Result<(i64, Vec<u8>), String> {
    let rt = ensure_curl_runtime()?;
    let api = &rt.api;
    let share = rt.share as *mut c_void;
    let c_url = CString::new(url).map_err(|_| "invalid URL".to_string())?;
    let curl = unsafe { (api.easy_init)() };
    if curl.is_null() {
        return Err("curl_easy_init failed".to_string());
    }

    let mut slist: *mut c_void = ptr::null_mut();
    for h in headers {
        let Ok(ch) = CString::new(h.as_str()) else {
            continue;
        };
        let next = unsafe { (api.slist_append)(slist, ch.as_ptr()) };
        if next.is_null() {
            unsafe {
                (api.slist_free_all)(slist);
                (api.easy_cleanup)(curl);
            }
            return Err("out of memory".to_string());
        }
        slist = next;
    }

    let mut errbuf = [0 as c_char; CURL_ERROR_SIZE];
    let mut response = BufferedBody {
        data: Vec::new(),
        too_large: false,
    };

    unsafe {
        if !share.is_null() {
            (api.easy_setopt)(curl, CURLOPT_SHARE, share);
        }
        (api.easy_setopt)(curl, CURLOPT_URL, c_url.as_ptr());
        (api.easy_setopt)(curl, CURLOPT_ERRORBUFFER, errbuf.as_mut_ptr());
        configure_tls_and_resilience(api, curl);
        (api.easy_setopt)(curl, CURLOPT_HTTPHEADER, slist);
        if let Some(b) = body {
            (api.easy_setopt)(curl, CURLOPT_POST, 1 as c_long);
            (api.easy_setopt)(curl, CURLOPT_POSTFIELDS, b.as_ptr() as *const c_void);
            (api.easy_setopt)(curl, CURLOPT_POSTFIELDSIZE, b.len() as c_long);
        }
        (api.easy_setopt)(curl, CURLOPT_WRITEFUNCTION, buffered_write_cb as WriteFn);
        (api.easy_setopt)(
            curl,
            CURLOPT_WRITEDATA,
            &mut response as *mut BufferedBody as *mut c_void,
        );
        (api.easy_setopt)(curl, CURLOPT_NOPROGRESS, 0 as c_long);
        (api.easy_setopt)(curl, CURLOPT_XFERINFOFUNCTION, xferinfo_cb as XferInfoFn);
        (api.easy_setopt)(
            curl,
            CURLOPT_XFERINFODATA,
            abort_signal as *const AbortSignal as *mut c_void,
        );
    }

    let code = unsafe { (api.easy_perform)(curl) };
    let mut status_code: c_long = 0;
    if code == CURLE_OK {
        unsafe {
            (api.easy_getinfo)(curl, CURLINFO_RESPONSE_CODE, &mut status_code);
        }
    }
    unsafe {
        (api.slist_free_all)(slist);
        (api.easy_cleanup)(curl);
    }

    if code != CURLE_OK {
        if response.too_large {
            return Err("HTTP response exceeded byte limit".to_string());
        }
        return Err(curl_error_string(api, code, &errbuf));
    }
    Ok((status_code as i64, response.data))
}

struct StreamShared {
    queue: VecDeque<Vec<u8>>,
    queue_bytes: usize,
    total_bytes: usize,
    write_failed: bool,
    done: bool,
    http_status: i64,
    curl_code: c_int,
    error_message: Option<String>,
}

struct StreamState {
    mu: Mutex<StreamShared>,
    cond: Condvar,
}

unsafe extern "C" fn stream_write_cb(
    data: *mut c_void,
    size: usize,
    nmemb: usize,
    userdata: *mut c_void,
) -> usize {
    let state = unsafe { &*(userdata as *const StreamState) };
    let Some(total) = size.checked_mul(nmemb) else {
        let mut g = state.mu.lock().unwrap();
        g.write_failed = true;
        state.cond.notify_all();
        return 0;
    };
    if total == 0 {
        return 0;
    }

    {
        let mut g = state.mu.lock().unwrap();
        if g.write_failed
            || total > HTTP_STREAM_TOTAL_MAX_BYTES
            || g.total_bytes > HTTP_STREAM_TOTAL_MAX_BYTES - total
            || total > HTTP_STREAM_QUEUE_MAX_BYTES
            || g.queue_bytes > HTTP_STREAM_QUEUE_MAX_BYTES - total
        {
            g.write_failed = true;
            state.cond.notify_all();
            return 0;
        }
        g.total_bytes += total;
        g.queue_bytes += total;
    }

    let slice = unsafe { std::slice::from_raw_parts(data as *const u8, total) };
    let chunk = slice.to_vec();

    let mut g = state.mu.lock().unwrap();
    g.queue.push_back(chunk);
    state.cond.notify_one();
    total
}

pub enum HttpPollOutcome {
    Chunk(Vec<u8>),
    Timeout,
    Done,
}

pub struct HttpStream {
    state: Arc<StreamState>,
    thread: Option<JoinHandle<()>>,
}

impl HttpStream {
    pub fn begin(
        url: String,
        headers: Vec<String>,
        body: Vec<u8>,
        abort_signal: AbortSignal,
    ) -> Result<Self, ()> {
        let rt = ensure_curl_runtime().map_err(|_| ())?;
        let api = rt.api;
        let share_usize = rt.share;
        let c_url = CString::new(url).map_err(|_| ())?;
        let c_headers: Vec<CString> = headers
            .into_iter()
            .filter_map(|h| CString::new(h).ok())
            .collect();

        let state = Arc::new(StreamState {
            mu: Mutex::new(StreamShared {
                queue: VecDeque::new(),
                queue_bytes: 0,
                total_bytes: 0,
                write_failed: false,
                done: false,
                http_status: 0,
                curl_code: CURLE_OK,
                error_message: None,
            }),
            cond: Condvar::new(),
        });

        let state_bg = Arc::clone(&state);
        let handle = thread::Builder::new()
            .spawn(move || unsafe {
                let curl = (api.easy_init)();
                if curl.is_null() {
                    let mut g = state_bg.mu.lock().unwrap();
                    g.curl_code = CURLE_OUT_OF_MEMORY;
                    g.done = true;
                    state_bg.cond.notify_all();
                    return;
                }

                let mut slist: *mut c_void = ptr::null_mut();
                for ch in &c_headers {
                    let next = (api.slist_append)(slist, ch.as_ptr());
                    if next.is_null() {
                        (api.slist_free_all)(slist);
                        (api.easy_cleanup)(curl);
                        let mut g = state_bg.mu.lock().unwrap();
                        g.curl_code = CURLE_OUT_OF_MEMORY;
                        g.done = true;
                        state_bg.cond.notify_all();
                        return;
                    }
                    slist = next;
                }

                let mut errbuf = [0 as c_char; CURL_ERROR_SIZE];
                (api.easy_setopt)(curl, CURLOPT_URL, c_url.as_ptr());
                (api.easy_setopt)(curl, CURLOPT_HTTPHEADER, slist);
                (api.easy_setopt)(curl, CURLOPT_POST, 1 as c_long);
                (api.easy_setopt)(curl, CURLOPT_POSTFIELDS, body.as_ptr() as *const c_void);
                (api.easy_setopt)(curl, CURLOPT_POSTFIELDSIZE, body.len() as c_long);
                (api.easy_setopt)(curl, CURLOPT_ERRORBUFFER, errbuf.as_mut_ptr());
                if share_usize != 0 {
                    (api.easy_setopt)(curl, CURLOPT_SHARE, share_usize as *mut c_void);
                }
                configure_tls_and_resilience(&api, curl);
                (api.easy_setopt)(curl, CURLOPT_WRITEFUNCTION, stream_write_cb as WriteFn);
                (api.easy_setopt)(
                    curl,
                    CURLOPT_WRITEDATA,
                    Arc::as_ptr(&state_bg) as *mut c_void,
                );
                (api.easy_setopt)(curl, CURLOPT_NOPROGRESS, 0 as c_long);
                (api.easy_setopt)(curl, CURLOPT_XFERINFOFUNCTION, xferinfo_cb as XferInfoFn);
                (api.easy_setopt)(
                    curl,
                    CURLOPT_XFERINFODATA,
                    &abort_signal as *const AbortSignal as *mut c_void,
                );

                let code = (api.easy_perform)(curl);
                let mut status: c_long = 0;
                if code == CURLE_OK {
                    (api.easy_getinfo)(curl, CURLINFO_RESPONSE_CODE, &mut status);
                }
                (api.slist_free_all)(slist);
                (api.easy_cleanup)(curl);

                let err_msg = if code != CURLE_OK {
                    Some(curl_error_string(&api, code, &errbuf))
                } else {
                    None
                };

                let mut g = state_bg.mu.lock().unwrap();
                g.curl_code = code;
                g.http_status = status as i64;
                g.error_message = err_msg;
                g.done = true;
                state_bg.cond.notify_all();
            })
            .map_err(|_| ())?;

        Ok(Self {
            state,
            thread: Some(handle),
        })
    }

    pub fn poll(&self, timeout_ms: i32) -> HttpPollOutcome {
        let mut g = self.state.mu.lock().unwrap();
        if g.queue.is_empty() && !g.done && timeout_ms != 0 {
            if timeout_ms < 0 {
                while g.queue.is_empty() && !g.done {
                    g = self.state.cond.wait(g).unwrap();
                }
            } else {
                let (next, _) = self
                    .state
                    .cond
                    .wait_timeout(g, Duration::from_millis(timeout_ms as u64))
                    .unwrap();
                g = next;
            }
        }

        if !g.queue.is_empty() {
            let mut drained = VecDeque::new();
            std::mem::swap(&mut drained, &mut g.queue);
            g.queue_bytes = 0;
            drop(g);
            if drained.len() == 1 {
                return HttpPollOutcome::Chunk(drained.pop_front().unwrap());
            }
            let total: usize = drained.iter().map(|c| c.len()).sum();
            let mut joined = Vec::with_capacity(total);
            for chunk in drained {
                joined.extend_from_slice(&chunk);
            }
            return HttpPollOutcome::Chunk(joined);
        }

        if g.done {
            HttpPollOutcome::Done
        } else {
            HttpPollOutcome::Timeout
        }
    }

    pub fn finish(mut self) -> (i64, Option<String>) {
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
        let g = self.state.mu.lock().unwrap();
        if g.curl_code == CURLE_OK {
            (g.http_status, None)
        } else {
            (-1, g.error_message.clone())
        }
    }
}

impl Drop for HttpStream {
    fn drop(&mut self) {
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}
