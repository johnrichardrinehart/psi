const std = @import("std");
const build_options = @import("build_options");
const c = @import("lua_c.zig").c;
const AbortSignal = @import("abort.zig").AbortSignal;

const HTTP_BUFFERED_MAX_BYTES: usize = 16 * 1024 * 1024;
const HTTP_STREAM_TOTAL_MAX_BYTES: usize = 64 * 1024 * 1024;
const HTTP_STREAM_QUEUE_MAX_BYTES: usize = 4 * 1024 * 1024;

const HTTP_LOW_SPEED_LIMIT: c_long = 1;
const HTTP_CONNECT_TIMEOUT_DEFAULT_MS: c_long = 15000;
const HTTP_IDLE_TIMEOUT_DEFAULT_MS: c_long = 300000;
const HTTP_TCP_KEEPIDLE_SECS: c_long = 30;
const HTTP_TCP_KEEPINTVL_SECS: c_long = 15;

const RTLD_LAZY: c_int = 1;

extern "c" fn dlopen(filename: ?[*:0]const u8, flags: c_int) ?*anyopaque;
extern "c" fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
extern "c" fn pthread_mutex_init(m: *std.c.pthread_mutex_t, attr: ?*const anyopaque) c_int;
extern "c" fn pthread_mutex_destroy(m: *std.c.pthread_mutex_t) c_int;
extern "c" fn pthread_mutex_lock(m: *std.c.pthread_mutex_t) c_int;
extern "c" fn pthread_mutex_unlock(m: *std.c.pthread_mutex_t) c_int;
extern "c" fn pthread_cond_init(cv: *std.c.pthread_cond_t, attr: ?*const anyopaque) c_int;
extern "c" fn pthread_cond_destroy(cv: *std.c.pthread_cond_t) c_int;
extern "c" fn pthread_cond_signal(cv: *std.c.pthread_cond_t) c_int;
extern "c" fn pthread_cond_broadcast(cv: *std.c.pthread_cond_t) c_int;
extern "c" fn pthread_cond_wait(cv: *std.c.pthread_cond_t, m: *std.c.pthread_mutex_t) c_int;
extern "c" fn pthread_cond_timedwait(cv: *std.c.pthread_cond_t, m: *std.c.pthread_mutex_t, abstime: *const std.c.timespec) c_int;
extern "c" fn gettimeofday(tv: *Timeval, tz: ?*anyopaque) c_int;

const Timeval = extern struct {
    tv_sec: c_long,
    tv_usec: c_long,
};

/// Dynamically loaded libcurl API table.
/// Loaded lazily on the first HTTP request so startup (--version, --eval, TUI)
/// never loads libcurl, libmbedtls, or zlib through ld.so.
const CurlApi = struct {
    global_init: *const fn (c_long) callconv(.c) c.CURLcode,
    share_init: *const fn () callconv(.c) ?*c.CURLSH,
    share_setopt: *const fn (?*c.CURLSH, c.CURLSHoption, ...) callconv(.c) c.CURLSHcode,
    share_cleanup: *const fn (?*c.CURLSH) callconv(.c) c.CURLSHcode,
    easy_init: *const fn () callconv(.c) ?*c.CURL,
    easy_setopt: *const fn (?*c.CURL, c.CURLoption, ...) callconv(.c) c.CURLcode,
    easy_perform: *const fn (?*c.CURL) callconv(.c) c.CURLcode,
    easy_getinfo: *const fn (?*c.CURL, c.CURLINFO, ...) callconv(.c) c.CURLcode,
    easy_cleanup: *const fn (?*c.CURL) callconv(.c) void,
    easy_strerror: *const fn (c.CURLcode) callconv(.c) [*:0]const u8,
    slist_append: *const fn (?*c.struct_curl_slist, [*:0]const u8) callconv(.c) ?*c.struct_curl_slist,
    slist_free_all: *const fn (?*c.struct_curl_slist) callconv(.c) void,

    fn loadSym(comptime T: type, handle: *anyopaque, name: [:0]const u8) ?T {
        const ptr = dlsym(handle, name.ptr) orelse return null;
        return @ptrCast(@alignCast(ptr));
    }

    fn load() ?CurlApi {
        @branchHint(.cold);
        var handle: ?*anyopaque = null;
        if (build_options.curl_soname.len > 0) {
            const soname: [:0]const u8 = build_options.curl_soname;
            handle = dlopen(soname.ptr, RTLD_LAZY);
        }
        if (handle == null) {
            handle = dlopen("libcurl.so.4", RTLD_LAZY) orelse dlopen("libcurl.dylib", RTLD_LAZY);
        }
        const h = handle orelse return null;
        return .{
            .global_init = loadSym(*const fn (c_long) callconv(.c) c.CURLcode, h, "curl_global_init") orelse return null,
            .share_init = loadSym(*const fn () callconv(.c) ?*c.CURLSH, h, "curl_share_init") orelse return null,
            .share_setopt = loadSym(*const fn (?*c.CURLSH, c.CURLSHoption, ...) callconv(.c) c.CURLSHcode, h, "curl_share_setopt") orelse return null,
            .share_cleanup = loadSym(*const fn (?*c.CURLSH) callconv(.c) c.CURLSHcode, h, "curl_share_cleanup") orelse return null,
            .easy_init = loadSym(*const fn () callconv(.c) ?*c.CURL, h, "curl_easy_init") orelse return null,
            .easy_setopt = loadSym(*const fn (?*c.CURL, c.CURLoption, ...) callconv(.c) c.CURLcode, h, "curl_easy_setopt") orelse return null,
            .easy_perform = loadSym(*const fn (?*c.CURL) callconv(.c) c.CURLcode, h, "curl_easy_perform") orelse return null,
            .easy_getinfo = loadSym(*const fn (?*c.CURL, c.CURLINFO, ...) callconv(.c) c.CURLcode, h, "curl_easy_getinfo") orelse return null,
            .easy_cleanup = loadSym(*const fn (?*c.CURL) callconv(.c) void, h, "curl_easy_cleanup") orelse return null,
            .easy_strerror = loadSym(*const fn (c.CURLcode) callconv(.c) [*:0]const u8, h, "curl_easy_strerror") orelse return null,
            .slist_append = loadSym(*const fn (?*c.struct_curl_slist, [*:0]const u8) callconv(.c) ?*c.struct_curl_slist, h, "curl_slist_append") orelse return null,
            .slist_free_all = loadSym(*const fn (?*c.struct_curl_slist) callconv(.c) void, h, "curl_slist_free_all") orelse return null,
        };
    }
};

var g_init_lock: std.c.pthread_mutex_t = .{};
var g_initialized: bool = false;
var g_init_ok: bool = false;
var g_curl: ?CurlApi = null;
var g_share: ?*c.CURLSH = null;
var g_share_locks: [c.CURL_LOCK_DATA_LAST]std.c.pthread_mutex_t = [_]std.c.pthread_mutex_t{.{}} ** c.CURL_LOCK_DATA_LAST;

var g_tls_resolved: bool = false;
var g_tls_bundle_path: ?[:0]u8 = null;

fn shareLockCb(_: ?*c.CURL, data: c.curl_lock_data, _: c.curl_lock_access, _: ?*anyopaque) callconv(.c) void {
    const idx: usize = @intCast(data);
    if (idx < g_share_locks.len) {
        _ = pthread_mutex_lock(&g_share_locks[idx]);
    }
}

fn shareUnlockCb(_: ?*c.CURL, data: c.curl_lock_data, _: ?*anyopaque) callconv(.c) void {
    const idx: usize = @intCast(data);
    if (idx < g_share_locks.len) {
        _ = pthread_mutex_unlock(&g_share_locks[idx]);
    }
}

fn getCurlApi() ?*const CurlApi {
    if (globalInit()) {
        if (g_curl) |*api| return api;
    }
    return null;
}

pub fn globalInit() bool {
    _ = pthread_mutex_lock(&g_init_lock);
    defer _ = pthread_mutex_unlock(&g_init_lock);

    if (g_initialized) return g_init_ok;
    g_initialized = true;

    const api = CurlApi.load() orelse {
        g_init_ok = false;
        return false;
    };
    if (api.global_init(c.CURL_GLOBAL_DEFAULT) != c.CURLE_OK) {
        g_init_ok = false;
        return false;
    }
    g_curl = api;
    g_init_ok = true;

    for (&g_share_locks) |*mu| {
        if (pthread_mutex_init(mu, null) != 0) return true;
    }
    const share = api.share_init() orelse return true;
    if (api.share_setopt(share, c.CURLSHOPT_LOCKFUNC, @as(*const anyopaque, @ptrCast(&shareLockCb))) != c.CURLSHE_OK or
        api.share_setopt(share, c.CURLSHOPT_UNLOCKFUNC, @as(*const anyopaque, @ptrCast(&shareUnlockCb))) != c.CURLSHE_OK or
        api.share_setopt(share, c.CURLSHOPT_SHARE, @as(c_long, c.CURL_LOCK_DATA_SSL_SESSION)) != c.CURLSHE_OK or
        api.share_setopt(share, c.CURLSHOPT_SHARE, @as(c_long, c.CURL_LOCK_DATA_CONNECT)) != c.CURLSHE_OK)
    {
        _ = api.share_cleanup(share);
        return true;
    }
    g_share = share;
    return true;
}

fn pathReadable(path: ?[*:0]const u8) bool {
    const p = path orelse return false;
    if (p[0] == 0) return false;
    return access(p, 4) == 0; // R_OK == 4
}

fn resolveCaBundlePath() ?[*:0]const u8 {
    const env_names = [_][:0]const u8{
        "PSI_CA_BUNDLE",
        "CURL_CA_BUNDLE",
        "SSL_CERT_FILE",
        "NIX_SSL_CERT_FILE",
    };
    for (env_names) |name| {
        const val = getenv(name.ptr);
        if (pathReadable(val)) return val;
    }
    if (build_options.ca_bundle_file.len > 0) {
        const p: [:0]const u8 = build_options.ca_bundle_file;
        if (pathReadable(p.ptr)) return p.ptr;
    }
    return null;
}

fn configureTls(api: *const CurlApi, handle: *c.CURL) void {
    _ = pthread_mutex_lock(&g_init_lock);
    if (!g_tls_resolved) {
        g_tls_resolved = true;
        if (resolveCaBundlePath()) |p| {
            g_tls_bundle_path = std.heap.c_allocator.dupeZ(u8, std.mem.span(p)) catch null;
        }
    }
    const bundle = g_tls_bundle_path;
    _ = pthread_mutex_unlock(&g_init_lock);

    if (bundle) |b| {
        _ = api.easy_setopt(handle, c.CURLOPT_CAINFO, b.ptr);
    }
}

fn envLong(name: [:0]const u8, fallback: c_long) c_long {
    const raw = getenv(name.ptr) orelse return fallback;
    const s = std.mem.span(raw);
    if (s.len == 0) return fallback;
    var end: usize = 0;
    while (end < s.len and (s[end] == ' ' or s[end] == '\t')) : (end += 1) {}
    const start = end;
    if (end < s.len and (s[end] == '+' or s[end] == '-')) end += 1;
    const digits_start = end;
    while (end < s.len and s[end] >= '0' and s[end] <= '9') : (end += 1) {}
    if (end == digits_start) return fallback;
    const parsed = std.fmt.parseInt(c_long, s[start..end], 10) catch return fallback;
    if (parsed < 0) return fallback;
    return parsed;
}

fn ceilSeconds(ms: c_long) c_long {
    if (ms <= 0) return 0;
    return @divTrunc(ms + 999, 1000);
}

fn idleTimeoutSecs() c_long {
    const ms = envLong("PSI_HTTP_IDLE_TIMEOUT_MS", -1);
    if (ms >= 0) return ceilSeconds(ms);

    const raw = getenv("PSI_HTTP_IDLE_TIMEOUT") orelse return ceilSeconds(HTTP_IDLE_TIMEOUT_DEFAULT_MS);
    const s = std.mem.span(raw);
    if (s.len == 0) return ceilSeconds(HTTP_IDLE_TIMEOUT_DEFAULT_MS);
    const secs = std.fmt.parseInt(c_long, s, 10) catch return ceilSeconds(HTTP_IDLE_TIMEOUT_DEFAULT_MS);
    if (secs < 0) return ceilSeconds(HTTP_IDLE_TIMEOUT_DEFAULT_MS);
    return secs;
}

fn configureResilience(api: *const CurlApi, handle: *c.CURL) void {
    const connect_ms = envLong("PSI_HTTP_CONNECT_TIMEOUT_MS", HTTP_CONNECT_TIMEOUT_DEFAULT_MS);
    if (connect_ms > 0) {
        _ = api.easy_setopt(handle, c.CURLOPT_CONNECTTIMEOUT_MS, connect_ms);
    }

    _ = api.easy_setopt(handle, c.CURLOPT_TCP_KEEPALIVE, @as(c_long, 1));
    _ = api.easy_setopt(handle, c.CURLOPT_TCP_KEEPIDLE, HTTP_TCP_KEEPIDLE_SECS);
    _ = api.easy_setopt(handle, c.CURLOPT_TCP_KEEPINTVL, HTTP_TCP_KEEPINTVL_SECS);

    const idle_secs = idleTimeoutSecs();
    if (idle_secs > 0) {
        _ = api.easy_setopt(handle, c.CURLOPT_LOW_SPEED_LIMIT, HTTP_LOW_SPEED_LIMIT);
        _ = api.easy_setopt(handle, c.CURLOPT_LOW_SPEED_TIME, idle_secs);
    }

    const total_ms = envLong("PSI_HTTP_TOTAL_TIMEOUT_MS", 0);
    if (total_ms > 0) {
        _ = api.easy_setopt(handle, c.CURLOPT_TIMEOUT_MS, total_ms);
    }
}

fn xferinfoCb(
    clientp: ?*anyopaque,
    _: c.curl_off_t,
    _: c.curl_off_t,
    _: c.curl_off_t,
    _: c.curl_off_t,
) callconv(.c) c_int {
    const sig: ?*const AbortSignal = if (clientp) |p| @ptrCast(@alignCast(p)) else null;
    return if (AbortSignal.isTriggered(sig)) 1 else 0;
}

fn slistAppendSafe(api: *const CurlApi, list: *?*c.struct_curl_slist, line: [*:0]const u8) bool {
    const next = api.slist_append(list.*, line) orelse return false;
    list.* = next;
    return true;
}

const BufferedWriter = struct {
    alloc: std.mem.Allocator,
    data: std.ArrayList(u8) = .empty,
    too_large: bool = false,
};

fn bufferedWriteCb(contents: ?*anyopaque, size: usize, nmemb: usize, userp: ?*anyopaque) callconv(.c) usize {
    const buf: *BufferedWriter = @ptrCast(@alignCast(userp orelse return 0));
    const total = std.math.mul(usize, size, nmemb) catch {
        @branchHint(.cold);
        buf.too_large = true;
        return 0;
    };
    if (total > HTTP_BUFFERED_MAX_BYTES or buf.data.items.len > HTTP_BUFFERED_MAX_BYTES - total) {
        @branchHint(.cold);
        buf.too_large = true;
        return 0;
    }
    const ptr: [*]const u8 = @ptrCast(contents orelse return 0);
    buf.data.appendSlice(buf.alloc, ptr[0..total]) catch return 0;
    return total;
}

pub const BufferedResult = union(enum) {
    ok: struct {
        status_code: c_long,
        body: []u8,
    },
    err: []u8,
};

pub fn requestBuffered(
    alloc: std.mem.Allocator,
    url: [:0]const u8,
    headers: []const [:0]const u8,
    body: ?[]const u8,
    abort_signal: ?*const AbortSignal,
) BufferedResult {
    const api = getCurlApi() orelse {
        @branchHint(.cold);
        return .{ .err = alloc.dupe(u8, "http init failed") catch &.{} };
    };
    const curl = api.easy_init() orelse {
        @branchHint(.cold);
        return .{ .err = alloc.dupe(u8, "curl_easy_init failed") catch &.{} };
    };
    defer api.easy_cleanup(curl);

    if (g_share) |sh| {
        _ = api.easy_setopt(curl, c.CURLOPT_SHARE, sh);
    }

    var slist: ?*c.struct_curl_slist = null;
    defer if (slist != null) api.slist_free_all(slist);
    for (headers) |hdr| {
        if (!slistAppendSafe(api, &slist, hdr.ptr)) {
            @branchHint(.cold);
            return .{ .err = alloc.dupe(u8, "failed to append header") catch &.{} };
        }
    }

    var errbuf: [c.CURL_ERROR_SIZE]u8 = [_]u8{0} ** c.CURL_ERROR_SIZE;
    _ = api.easy_setopt(curl, c.CURLOPT_URL, url.ptr);
    _ = api.easy_setopt(curl, c.CURLOPT_ERRORBUFFER, &errbuf);
    configureTls(api, curl);
    configureResilience(api, curl);
    _ = api.easy_setopt(curl, c.CURLOPT_HTTPHEADER, slist);
    if (body) |b| {
        _ = api.easy_setopt(curl, c.CURLOPT_POST, @as(c_long, 1));
        _ = api.easy_setopt(curl, c.CURLOPT_POSTFIELDS, b.ptr);
        _ = api.easy_setopt(curl, c.CURLOPT_POSTFIELDSIZE, @as(c_long, @intCast(b.len)));
    }
    _ = api.easy_setopt(curl, c.CURLOPT_NOPROGRESS, @as(c_long, 0));
    _ = api.easy_setopt(curl, c.CURLOPT_XFERINFOFUNCTION, @as(*const anyopaque, @ptrCast(&xferinfoCb)));
    _ = api.easy_setopt(curl, c.CURLOPT_XFERINFODATA, @as(?*anyopaque, @constCast(abort_signal)));

    var writer: BufferedWriter = .{ .alloc = alloc };
    _ = api.easy_setopt(curl, c.CURLOPT_WRITEFUNCTION, @as(*const anyopaque, @ptrCast(&bufferedWriteCb)));
    _ = api.easy_setopt(curl, c.CURLOPT_WRITEDATA, @as(*anyopaque, @ptrCast(&writer)));

    const code = api.easy_perform(curl);
    var status_code: c_long = 0;
    if (code == c.CURLE_OK) {
        _ = api.easy_getinfo(curl, c.CURLINFO_RESPONSE_CODE, &status_code);
    }

    if (code != c.CURLE_OK) {
        @branchHint(.cold);
        writer.data.deinit(alloc);
        const msg: []const u8 = if (writer.too_large)
            "HTTP response exceeded byte limit"
        else if (errbuf[0] != 0)
            std.mem.sliceTo(&errbuf, 0)
        else
            std.mem.span(api.easy_strerror(code));
        return .{ .err = alloc.dupe(u8, msg) catch &.{} };
    }

    const out = writer.data.toOwnedSlice(alloc) catch {
        @branchHint(.cold);
        writer.data.deinit(alloc);
        return .{ .err = alloc.dupe(u8, "out of memory") catch &.{} };
    };
    return .{ .ok = .{ .status_code = status_code, .body = out } };
}

// ------------------------------------------------------------------
// Async HTTP streaming (helper thread + mutex/condvar chunk queue)
// ------------------------------------------------------------------

const ChunkNode = struct {
    data: []u8,
    next: ?*ChunkNode = null,
};

pub const StreamPollResult = union(enum) {
    chunk: []u8,
    timeout,
    done,
};

pub const HttpStream = struct {
    alloc: std.mem.Allocator,
    api: *const CurlApi,
    thread: ?std.Thread = null,
    url: [:0]u8,
    headers: ?*c.struct_curl_slist = null,
    body: []u8,
    abort_signal: ?*const AbortSignal = null,

    mu: std.c.pthread_mutex_t = .{},
    cond: std.c.pthread_cond_t = .{},
    queue_head: ?*ChunkNode = null,
    queue_tail: ?*ChunkNode = null,
    queue_bytes: usize = 0,
    total_bytes: usize = 0,

    done: bool = false,
    http_status: c_long = 0,
    curl_code: c.CURLcode = c.CURLE_OK,
    curl_error: [c.CURL_ERROR_SIZE]u8 = [_]u8{0} ** c.CURL_ERROR_SIZE,
    write_failed: bool = false,

    fn wouldExceedLimits(self: *const HttpStream, len: usize) bool {
        if (len > HTTP_STREAM_TOTAL_MAX_BYTES) return true;
        if (self.total_bytes > HTTP_STREAM_TOTAL_MAX_BYTES - len) return true;
        if (len > HTTP_STREAM_QUEUE_MAX_BYTES) return true;
        if (self.queue_bytes > HTTP_STREAM_QUEUE_MAX_BYTES - len) return true;
        return false;
    }

    fn markWriteFail(self: *HttpStream) void {
        @branchHint(.cold);
        _ = pthread_mutex_lock(&self.mu);
        self.write_failed = true;
        _ = pthread_cond_broadcast(&self.cond);
        _ = pthread_mutex_unlock(&self.mu);
    }

    fn queuePush(self: *HttpStream, slice: []const u8) bool {
        if (slice.len == 0) return true;

        _ = pthread_mutex_lock(&self.mu);
        if (self.write_failed or self.wouldExceedLimits(slice.len)) {
            self.write_failed = true;
            _ = pthread_cond_broadcast(&self.cond);
            _ = pthread_mutex_unlock(&self.mu);
            return false;
        }
        self.total_bytes += slice.len;
        self.queue_bytes += slice.len;
        _ = pthread_mutex_unlock(&self.mu);

        const node = self.alloc.create(ChunkNode) catch {
            self.markWriteFail();
            return false;
        };
        const copy = self.alloc.dupe(u8, slice) catch {
            self.alloc.destroy(node);
            self.markWriteFail();
            return false;
        };
        node.* = .{ .data = copy, .next = null };

        _ = pthread_mutex_lock(&self.mu);
        if (self.queue_tail) |tail| {
            tail.next = node;
        } else {
            self.queue_head = node;
        }
        self.queue_tail = node;
        _ = pthread_cond_signal(&self.cond);
        _ = pthread_mutex_unlock(&self.mu);
        return true;
    }

    fn detachLocked(self: *HttpStream) ?*ChunkNode {
        const head = self.queue_head;
        self.queue_head = null;
        self.queue_tail = null;
        self.queue_bytes = 0;
        return head;
    }

    fn freeNodeList(alloc: std.mem.Allocator, head: ?*ChunkNode) void {
        var cur = head;
        while (cur) |node| {
            const next = node.next;
            alloc.free(node.data);
            alloc.destroy(node);
            cur = next;
        }
    }

    fn streamWriteCb(data: ?*anyopaque, size: usize, nmemb: usize, userdata: ?*anyopaque) callconv(.c) usize {
        const h: *HttpStream = @ptrCast(@alignCast(userdata orelse return 0));
        const total = std.math.mul(usize, size, nmemb) catch {
            h.markWriteFail();
            return 0;
        };
        const ptr: [*]const u8 = @ptrCast(data orelse return 0);
        if (!h.queuePush(ptr[0..total])) return 0;
        return total;
    }

    fn workerThread(self: *HttpStream) void {
        const api = self.api;
        const curl = api.easy_init() orelse {
            _ = pthread_mutex_lock(&self.mu);
            self.curl_code = c.CURLE_OUT_OF_MEMORY;
            self.done = true;
            _ = pthread_cond_broadcast(&self.cond);
            _ = pthread_mutex_unlock(&self.mu);
            return;
        };

        _ = api.easy_setopt(curl, c.CURLOPT_URL, self.url.ptr);
        _ = api.easy_setopt(curl, c.CURLOPT_HTTPHEADER, self.headers);
        _ = api.easy_setopt(curl, c.CURLOPT_POST, @as(c_long, 1));
        _ = api.easy_setopt(curl, c.CURLOPT_POSTFIELDS, self.body.ptr);
        _ = api.easy_setopt(curl, c.CURLOPT_POSTFIELDSIZE, @as(c_long, @intCast(self.body.len)));
        self.curl_error[0] = 0;
        _ = api.easy_setopt(curl, c.CURLOPT_ERRORBUFFER, &self.curl_error);
        if (g_share) |sh| {
            _ = api.easy_setopt(curl, c.CURLOPT_SHARE, sh);
        }
        configureTls(api, curl);
        configureResilience(api, curl);
        _ = api.easy_setopt(curl, c.CURLOPT_WRITEFUNCTION, @as(*const anyopaque, @ptrCast(&streamWriteCb)));
        _ = api.easy_setopt(curl, c.CURLOPT_WRITEDATA, @as(*anyopaque, @ptrCast(self)));
        _ = api.easy_setopt(curl, c.CURLOPT_NOPROGRESS, @as(c_long, 0));
        _ = api.easy_setopt(curl, c.CURLOPT_XFERINFOFUNCTION, @as(*const anyopaque, @ptrCast(&xferinfoCb)));
        _ = api.easy_setopt(curl, c.CURLOPT_XFERINFODATA, @as(?*anyopaque, @constCast(self.abort_signal)));

        const code = api.easy_perform(curl);
        var status: c_long = 0;
        if (code == c.CURLE_OK) {
            _ = api.easy_getinfo(curl, c.CURLINFO_RESPONSE_CODE, &status);
        }
        api.easy_cleanup(curl);

        _ = pthread_mutex_lock(&self.mu);
        self.curl_code = code;
        self.http_status = status;
        self.done = true;
        _ = pthread_cond_broadcast(&self.cond);
        _ = pthread_mutex_unlock(&self.mu);
    }

    pub fn begin(
        alloc: std.mem.Allocator,
        url: []const u8,
        headers: []const [:0]const u8,
        body: []const u8,
        abort_signal: ?*const AbortSignal,
    ) !*HttpStream {
        const api = getCurlApi() orelse return error.HttpInitFailed;

        const h = try alloc.create(HttpStream);
        errdefer alloc.destroy(h);

        const url_z = try alloc.dupeZ(u8, url);
        errdefer alloc.free(url_z);

        const body_copy = try alloc.dupe(u8, body);
        errdefer alloc.free(body_copy);

        h.* = .{
            .alloc = alloc,
            .api = api,
            .url = url_z,
            .body = body_copy,
            .abort_signal = abort_signal,
        };
        errdefer if (h.headers != null) api.slist_free_all(h.headers);

        for (headers) |hdr| {
            if (!slistAppendSafe(api, &h.headers, hdr.ptr)) return error.HeaderFailed;
        }

        if (pthread_mutex_init(&h.mu, null) != 0) return error.MutexInitFailed;
        errdefer _ = pthread_mutex_destroy(&h.mu);

        if (pthread_cond_init(&h.cond, null) != 0) return error.CondInitFailed;
        errdefer _ = pthread_cond_destroy(&h.cond);

        h.thread = try std.Thread.spawn(.{}, workerThread, .{h});
        return h;
    }

    pub fn poll(self: *HttpStream, timeout_ms: i32) StreamPollResult {
        _ = pthread_mutex_lock(&self.mu);
        if (self.queue_head == null and !self.done and timeout_ms != 0) {
            if (timeout_ms < 0) {
                _ = pthread_cond_wait(&self.cond, &self.mu);
            } else {
                var now: Timeval = .{ .tv_sec = 0, .tv_usec = 0 };
                _ = gettimeofday(&now, null);
                var sec: i64 = @as(i64, now.tv_sec) + @divTrunc(@as(i64, timeout_ms), 1000);
                var nsec: i64 = @as(i64, now.tv_usec) * 1000 + @rem(@as(i64, timeout_ms), 1000) * 1_000_000;
                if (nsec >= 1_000_000_000) {
                    sec += 1;
                    nsec -= 1_000_000_000;
                }
                const ts: std.c.timespec = .{
                    .sec = @intCast(sec),
                    .nsec = @intCast(nsec),
                };
                _ = pthread_cond_timedwait(&self.cond, &self.mu, &ts);
            }
        }

        const head = self.detachLocked();
        const is_done = self.done;
        _ = pthread_mutex_unlock(&self.mu);

        if (head) |first| {
            if (first.next == null) {
                const data = first.data;
                self.alloc.destroy(first);
                return .{ .chunk = data };
            }
            var total: usize = 0;
            var cur: ?*ChunkNode = first;
            while (cur) |node| {
                total += node.data.len;
                cur = node.next;
            }
            const joined = self.alloc.alloc(u8, total) catch {
                @branchHint(.cold);
                const data = first.data;
                const rest = first.next;
                const rest_bytes = total - data.len;
                self.alloc.destroy(first);
                if (rest) |r| {
                    var tail = r;
                    while (tail.next) |n| tail = n;
                    _ = pthread_mutex_lock(&self.mu);
                    tail.next = self.queue_head;
                    self.queue_head = r;
                    if (self.queue_tail == null) self.queue_tail = tail;
                    self.queue_bytes += rest_bytes;
                    _ = pthread_mutex_unlock(&self.mu);
                }
                return .{ .chunk = data };
            };
            var off: usize = 0;
            cur = first;
            while (cur) |node| {
                const next = node.next;
                @memcpy(joined[off .. off + node.data.len], node.data);
                off += node.data.len;
                self.alloc.free(node.data);
                self.alloc.destroy(node);
                cur = next;
            }
            return .{ .chunk = joined };
        }
        return if (is_done) .done else .timeout;
    }

    pub const FinishResult = struct {
        status: c_long,
        error_msg: ?[]u8,
    };

    pub fn finish(self: *HttpStream, want_error: bool) FinishResult {
        if (self.thread) |th| {
            th.join();
            self.thread = null;
        }
        const api = self.api;
        const status = self.http_status;
        const code = self.curl_code;
        var err_msg: ?[]u8 = null;
        if (code != c.CURLE_OK and want_error) {
            const msg: []const u8 = if (self.curl_error[0] != 0)
                std.mem.sliceTo(&self.curl_error, 0)
            else
                std.mem.span(api.easy_strerror(code));
            err_msg = self.alloc.dupe(u8, msg) catch null;
        }

        const alloc = self.alloc;
        freeNodeList(alloc, self.detachLocked());
        _ = pthread_cond_destroy(&self.cond);
        _ = pthread_mutex_destroy(&self.mu);
        if (self.headers != null) api.slist_free_all(self.headers);
        alloc.free(self.url);
        alloc.free(self.body);
        alloc.destroy(self);

        return .{
            .status = if (code == c.CURLE_OK) status else -1,
            .error_msg = err_msg,
        };
    }
};
