/* psi Lua 5.5 VM and C++23 host FFI bridge. */

#include "psi/vm.hpp"

#include <algorithm>
#include <cctype>
#include <cerrno>
#include <climits>
#include <csignal>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <dirent.h>
#include <fcntl.h>
#include <ghostty/vt.h>
#include <limits>
#include <lua.hpp>
#include <string_view>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#if PSI_ENABLE_TUI
#include <poll.h>
#include <sys/ioctl.h>
#include <termios.h>
#endif

#include "psi/abort.hpp"
#include "psi/agent_runtime.hpp"
#include "psi/common.hpp"
#include "psi/embedded_data.hpp"
#include "psi/host_ops.hpp"
#include "psi/http_async.hpp"
#include "psi/http_buffered.hpp"
#include "psi/json.hpp"
#include "psi/message.hpp"
#include "psi/process.hpp"
#include "psi/random.hpp"
#include "psi/repl_line_editor.hpp"
#include "psi/runtime.hpp"
#include "psi/session.hpp"
#include "psi/simd.hpp"
#include "psi/wcwidth.hpp"

#ifndef PSI_ENABLE_TUI
#define PSI_ENABLE_TUI 0
#endif
#ifndef PSI_ENABLE_ANSI
#define PSI_ENABLE_ANSI 0
#endif
#ifndef PSI_ENABLE_COLOR
#define PSI_ENABLE_COLOR 0
#endif
#ifndef PSI_ENABLE_MCP
#define PSI_ENABLE_MCP 0
#endif
#ifndef PSI_ENABLE_REPL_EDITLINE
#define PSI_ENABLE_REPL_EDITLINE 0
#endif

namespace {

constexpr lua_Integer kRandomBytesMax = 1048576;
constexpr long kFileWriteMaxBytes = 16777216L;
constexpr long kReadFileMaxBytes = 262144L;
constexpr int kVmNoRef = -2;

#define PSI_VM_HOST(L) (*static_cast<psi_host_context **>(lua_getextraspace(L)))

/* ------------------------------------------------------------------
 * OS-level helpers
 * ------------------------------------------------------------------ */

char *current_date() {
    char buffer[32];
    const time_t now = std::time(nullptr);
    const struct tm *lt = std::localtime(&now);
    if (lt == nullptr) [[unlikely]] {
        return nullptr;
    }
    std::snprintf(
        buffer, sizeof(buffer), "%04d-%02d-%02d", lt->tm_year + 1900, lt->tm_mon + 1, lt->tm_mday);
    return psi_strdup(buffer);
}

char *current_cwd() {
    size_t size = 256u;
    for (;;) {
        auto *buf = static_cast<char *>(std::malloc(size));
        if (buf == nullptr) [[unlikely]] {
            return nullptr;
        }
        if (getcwd(buf, size) != nullptr) {
            return buf;
        }
        std::free(buf);
        if (size >= 8192u) {
            return psi_strdup(".");
        }
        size *= 2u;
    }
}

bool is_abs_path(const char *path) noexcept {
    if (path == nullptr || path[0] == '\0') {
        return false;
    }
    if (path[0] == '/') {
        return true;
    }
    if (std::isalpha(static_cast<unsigned char>(path[0])) && path[1] == ':' &&
        (path[2] == '/' || path[2] == '\\')) {
        return true;
    }
    return false;
}

char *path_join(const char *base, const char *name) {
    if (name == nullptr) {
        return base != nullptr ? psi_strdup(base) : nullptr;
    }
    if (base == nullptr || base[0] == '\0' || is_abs_path(name) || std::strcmp(base, ".") == 0) {
        return psi_strdup(name);
    }
    if (name[0] == '\0') {
        return psi_strdup(base);
    }
    const size_t base_len = std::strlen(base);
    const size_t name_len = std::strlen(name);
    const size_t need_sep = (base[base_len - 1u] == '/' || base[base_len - 1u] == '\\') ? 0u : 1u;
    if (base_len > std::numeric_limits<size_t>::max() - need_sep ||
        name_len > std::numeric_limits<size_t>::max() - base_len - need_sep - 1u) [[unlikely]] {
        return nullptr;
    }
    auto *out = static_cast<char *>(std::malloc(base_len + need_sep + name_len + 1u));
    if (out == nullptr) [[unlikely]] {
        return nullptr;
    }
    std::memcpy(out, base, base_len);
    if (need_sep != 0u) {
        out[base_len] = '/';
    }
    std::memcpy(out + base_len + need_sep, name, name_len + 1u);
    return out;
}

char *expand_path(const char *path) {
    if (path == nullptr) {
        return nullptr;
    }
    const char *p = path;
    if (p[0] == '@') {
        ++p;
    }
    if (p[0] != '~' || (p[1] != '\0' && p[1] != '/')) {
        return psi_strdup(p);
    }
    const char *home = std::getenv("HOME");
    if (home == nullptr || home[0] == '\0') {
        return psi_strdup(p);
    }
    if (p[1] == '\0') {
        return psi_strdup(home);
    }
    return path_join(home, p + 2);
}

char *resolve_path(const char *path) {
    char *expanded = expand_path(path);
    if (expanded == nullptr) {
        return nullptr;
    }
    if (is_abs_path(expanded)) {
        return expanded;
    }
    char *cwd = current_cwd();
    if (cwd == nullptr) {
        std::free(expanded);
        return nullptr;
    }
    char *out = path_join(cwd, expanded);
    std::free(cwd);
    std::free(expanded);
    return out;
}

char *canonical_realpath(const char *path) {
    char *expanded = expand_path(path);
    if (expanded == nullptr) {
        return nullptr;
    }
    char *resolved = realpath(expanded, nullptr);
    std::free(expanded);
    return resolved;
}

char *parent_directory(const char *path) {
    if (path == nullptr || path[0] == '\0') {
        return psi_strdup(".");
    }
    size_t end = std::strlen(path);
    while (end > 1u && (path[end - 1u] == '/' || path[end - 1u] == '\\')) {
        --end;
    }
    size_t i = end;
    while (i > 0u && path[i - 1u] != '/' && path[i - 1u] != '\\') {
        --i;
    }
    if (i == 0u) {
        return psi_strdup(".");
    }
    while (i > 1u && (path[i - 1u] == '/' || path[i - 1u] == '\\')) {
        --i;
    }
    if (i == 1u && (path[0] == '/' || path[0] == '\\')) {
        return psi_strdup("/");
    }
    return psi_strdup_n(path, i);
}

bool file_exists(const char *path) noexcept {
    if (path == nullptr || path[0] == '\0') {
        return false;
    }
    struct stat st{};
    return stat(path, &st) == 0;
}

bool file_is_regular(const char *path) noexcept {
    if (path == nullptr || path[0] == '\0') {
        return false;
    }
    struct stat st{};
    return stat(path, &st) == 0 && S_ISREG(st.st_mode);
}

const char *file_type_name(const char *path) noexcept {
    if (path == nullptr || path[0] == '\0') {
        return nullptr;
    }
    struct stat st{};
    if (stat(path, &st) != 0) {
        return nullptr;
    }
    if (S_ISDIR(st.st_mode)) {
        return "directory";
    }
    if (S_ISREG(st.st_mode)) {
        return "file";
    }
    return "other";
}

int mkdir_one(const char *path) noexcept {
    if (path == nullptr || path[0] == '\0') {
        return PSI_STATUS_ERROR;
    }
    struct stat st{};
    if (stat(path, &st) == 0) {
        return S_ISDIR(st.st_mode) ? PSI_STATUS_OK : PSI_STATUS_ERROR;
    }
    if (mkdir(path, 0777) == 0) {
        return PSI_STATUS_OK;
    }
    if (errno == EEXIST && stat(path, &st) == 0 && S_ISDIR(st.st_mode)) {
        return PSI_STATUS_OK;
    }
    return PSI_STATUS_ERROR;
}

int mkdir_p(const char *path) {
    if (path == nullptr || path[0] == '\0') {
        return PSI_STATUS_ERROR;
    }
    char *buf = psi_strdup(path);
    if (buf == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    int status = PSI_STATUS_OK;
    size_t n = std::strlen(buf);
    while (n > 1u && (buf[n - 1u] == '/' || buf[n - 1u] == '\\')) {
        buf[--n] = '\0';
    }
    size_t i = (buf[0] == '/' || buf[0] == '\\') ? 1u : 0u;
    for (; i < n; ++i) {
        if (buf[i] == '/' || buf[i] == '\\') {
            const char sep = buf[i];
            buf[i] = '\0';
            if (buf[0] != '\0' && mkdir_one(buf) != PSI_STATUS_OK) {
                status = PSI_STATUS_ERROR;
                break;
            }
            buf[i] = sep;
            while (i + 1u < n && (buf[i + 1u] == '/' || buf[i + 1u] == '\\')) {
                ++i;
            }
        }
    }
    if (status == PSI_STATUS_OK && mkdir_one(buf) != PSI_STATUS_OK) {
        status = PSI_STATUS_ERROR;
    }
    std::free(buf);
    return status;
}

int mkdir_parent(const char *path) {
    char *parent = parent_directory(path);
    if (parent == nullptr) {
        return PSI_STATUS_ERROR;
    }
    if (std::strcmp(parent, ".") == 0 || std::strcmp(parent, "/") == 0) {
        std::free(parent);
        return PSI_STATUS_OK;
    }
    const int status = mkdir_p(parent);
    std::free(parent);
    return status;
}

/* ------------------------------------------------------------------
 * TUI host helpers
 * ------------------------------------------------------------------ */

#if PSI_ENABLE_TUI

constexpr size_t kTuiKeyNameMax = 32u;
constexpr size_t kTuiKeyTextMax = 8u;
constexpr size_t kTuiEscapeSeqMax = 64u;
constexpr int kTuiDefaultWidth = 80;
constexpr int kTuiDefaultHeight = 24;
constexpr int kTuiFirstCell = 1;
constexpr int kTuiPollInfiniteMs = -1;
constexpr int kTuiPollMaxMs = 3600000;
constexpr int kTuiEscapeInitialTimeoutMs = 25;
constexpr int kTuiEscapeContinueTimeoutMs = 5;
constexpr int kTuiUtf8ContinueTimeoutMs = 25;

constexpr char kTuiSyncBegin[] = "\033[?2026h";
constexpr char kTuiSyncEnd[] = "\033[?2026l";
constexpr char kTuiCursorHide[] = "\033[?25l";
constexpr char kTuiCursorShow[] = "\033[?25h";
constexpr char kTuiResetStyle[] = "\033[0m";
constexpr char kTuiClearLine[] = "\033[2K";
constexpr char kTuiCloseOsc8[] = "\033]8;;\a";
constexpr char kTuiClearScreen[] = "\033[2J\033[3J\033[H";

struct TuiKeyEvent {
    char key_name[kTuiKeyNameMax]{};
    char text[kTuiKeyTextMax]{};
};

void copy_truncated(char *dest, size_t dest_size, const char *src) noexcept {
    if (dest == nullptr || dest_size == 0u) {
        return;
    }
    if (src == nullptr) {
        dest[0] = '\0';
        return;
    }
    size_t length = std::strlen(src);
    if (length >= dest_size) {
        length = dest_size - 1u;
    }
    std::memcpy(dest, src, length);
    dest[length] = '\0';
}

int require_tui(lua_State *L) {
    const psi_host_context *host = PSI_VM_HOST(L);
    const psi_vm *vm = host != nullptr ? host->vm : nullptr;
    if (vm == nullptr || !vm->tui_active) [[unlikely]] {
        return luaL_error(L, "TUI API is only available in --tui mode");
    }
    return 0;
}

void set_registry_callback(lua_State *L, int *ref_slot, int arg_index) {
    if (ref_slot == nullptr) {
        lua_pop(L, 1);
        return;
    }
    if (*ref_slot != kVmNoRef) {
        luaL_unref(L, LUA_REGISTRYINDEX, *ref_slot);
        *ref_slot = kVmNoRef;
    }
    if (lua_isnil(L, arg_index)) {
        return;
    }
    luaL_checktype(L, arg_index, LUA_TFUNCTION);
    lua_pushvalue(L, arg_index);
    *ref_slot = luaL_ref(L, LUA_REGISTRYINDEX);
}

#endif

PSI_COLD int emit_tui_callback_error(lua_State *L, const char *label, const char *detail) {
    const psi_host_context *host = PSI_VM_HOST(L);
    const psi_vm *vm = host != nullptr ? host->vm : nullptr;
    if (vm == nullptr || !vm->tui_active) {
        return 0;
    }
    char message[2048];
    std::snprintf(message, sizeof(message), "Lua error in %s: %s", label,
        detail != nullptr ? detail : "<unknown>");
    const int stack_top = lua_gettop(L);
    lua_getglobal(L, "psi");
    if (lua_type(L, -1) == LUA_TTABLE) {
        lua_getfield(L, -1, "notice");
        if (lua_type(L, -1) == LUA_TTABLE) {
            lua_getfield(L, -1, "error");
            if (lua_type(L, -1) == LUA_TFUNCTION) {
                lua_pushstring(L, message);
                if (lua_pcall(L, 1, 0, 0) == LUA_OK) {
                    lua_settop(L, stack_top);
                    return 1;
                }
            }
        }
    }
    lua_settop(L, stack_top);
    return 0;
}

void invoke_registry_callback0(lua_State *L, int ref, const char *label) {
    if (ref == kVmNoRef) {
        return;
    }
    lua_rawgeti(L, LUA_REGISTRYINDEX, ref);
    if (lua_pcall(L, 0, 0, 0) != LUA_OK) [[unlikely]] {
        const char *detail = lua_tostring(L, -1);
        if (!emit_tui_callback_error(L, label, detail)) {
            std::fprintf(stderr, "Lua error in %s: %s\n", label, detail);
        }
        lua_pop(L, 1);
    }
}

void invoke_registry_callback2(lua_State *L, int ref, const char *label, const char *a,
    size_t a_len, const char *b, size_t b_len) {
    if (ref == kVmNoRef) {
        return;
    }
    lua_rawgeti(L, LUA_REGISTRYINDEX, ref);
    lua_pushlstring(L, a != nullptr ? a : "", a_len);
    lua_pushlstring(L, b != nullptr ? b : "", b_len);
    if (lua_pcall(L, 2, 0, 0) != LUA_OK) [[unlikely]] {
        const char *detail = lua_tostring(L, -1);
        if (!emit_tui_callback_error(L, label, detail)) {
            std::fprintf(stderr, "Lua error in %s: %s\n", label, detail);
        }
        lua_pop(L, 1);
    }
}

#if PSI_ENABLE_TUI

bool g_tui_frame_active = false;
char **g_tui_previous_lines = nullptr;
size_t g_tui_previous_line_count = 0u;
long g_tui_previous_top = kTuiFirstCell;
long g_tui_previous_cursor_row = 0;
long g_tui_previous_cursor_col = 0;
int g_tui_previous_cursor_visible = 0;
bool g_tui_discard_escape_final = false;
unsigned char g_tui_input_buf[4096];
size_t g_tui_input_pos = 0u;
size_t g_tui_input_len = 0u;
bool g_tui_in_paste = false;

void tui_reset_input_state() noexcept {
    g_tui_input_pos = 0u;
    g_tui_input_len = 0u;
    g_tui_in_paste = false;
    g_tui_discard_escape_final = false;
}

void tui_reset_render_cache() noexcept {
    if (g_tui_previous_lines != nullptr) {
        for (size_t i = 0u; i < g_tui_previous_line_count; ++i) {
            std::free(g_tui_previous_lines[i]);
        }
        std::free(g_tui_previous_lines);
    }
    g_tui_previous_lines = nullptr;
    g_tui_previous_line_count = 0u;
    g_tui_previous_top = kTuiFirstCell;
    g_tui_previous_cursor_row = 0;
    g_tui_previous_cursor_col = 0;
    g_tui_previous_cursor_visible = 0;
}

bool tui_fill_input(int timeout_ms) noexcept {
    if (g_tui_input_pos < g_tui_input_len) {
        return true;
    }
    struct pollfd pfd{};
    pfd.fd = STDIN_FILENO;
    pfd.events = POLLIN;
    pfd.revents = 0;
    const int result = poll(&pfd, 1, timeout_ms);
    if (result <= 0 || (pfd.revents & POLLIN) == 0) {
        return false;
    }
    const ssize_t n = read(STDIN_FILENO, g_tui_input_buf, sizeof(g_tui_input_buf));
    if (n <= 0) {
        return false;
    }
    g_tui_input_pos = 0u;
    g_tui_input_len = static_cast<size_t>(n);
    return true;
}

int tui_read_byte(int timeout_ms) noexcept {
    if (!tui_fill_input(timeout_ms)) {
        return -1;
    }
    return static_cast<int>(g_tui_input_buf[g_tui_input_pos++]);
}

void tui_write(const char *text) noexcept {
    if (text != nullptr) {
        psi_tui_write_terminal(text, std::strlen(text));
    }
}

void tui_printf(const char *format, ...) {
    char stack_buffer[1024];
    va_list args;
    va_start(args, format);
    const int length = std::vsnprintf(stack_buffer, sizeof(stack_buffer), format, args);
    va_end(args);
    if (length < 0) [[unlikely]] {
        return;
    }
    if (static_cast<size_t>(length) < sizeof(stack_buffer)) {
        psi_tui_write_terminal(stack_buffer, static_cast<size_t>(length));
        return;
    }
    auto *buffer = static_cast<char *>(std::malloc(static_cast<size_t>(length) + 1u));
    if (buffer == nullptr) [[unlikely]] {
        return;
    }
    va_start(args, format);
    std::vsnprintf(buffer, static_cast<size_t>(length) + 1u, format, args);
    va_end(args);
    psi_tui_write_terminal(buffer, static_cast<size_t>(length));
    std::free(buffer);
}

void tui_write_frame_line_text(const char *text) {
    const char *chunk = text != nullptr ? text : "";
    const char *cursor = chunk;
    while (*cursor != '\0') {
        if (*cursor == '\r' || *cursor == '\n') {
            if (cursor > chunk) {
                psi_tui_write_terminal(chunk, static_cast<size_t>(cursor - chunk));
            }
            psi_tui_write_terminal(" ", 1u);
            if (*cursor == '\r' && cursor[1] == '\n') {
                ++cursor;
            }
            ++cursor;
            chunk = cursor;
        } else {
            ++cursor;
        }
    }
    if (cursor > chunk) {
        psi_tui_write_terminal(chunk, static_cast<size_t>(cursor - chunk));
    }
}

void tui_draw_raw_line(long row, const char *text) {
    tui_printf("\033[%ld;%dH%s", row, kTuiFirstCell, kTuiClearLine);
    tui_write_frame_line_text(text);
    tui_write(kTuiResetStyle);
}

void tui_draw_frame_line(long row, const char *text) {
    tui_printf("\033[%ld;%dH%s", row, kTuiFirstCell, kTuiClearLine);
    tui_write_frame_line_text(text);
    tui_write(kTuiResetStyle);
    tui_write(kTuiCloseOsc8);
}

bool tui_is_csi_final(int ch) noexcept {
    return ch >= 0x40 && ch <= 0x7e;
}

bool tui_is_orphan_escape_final(int ch) noexcept {
    return ch == '~' || (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z');
}

bool tui_escape_sequence_complete(const char *buffer, size_t length) noexcept {
    if (buffer == nullptr || length == 0u) {
        return true;
    }
    if (buffer[0] == '[') {
        for (size_t i = 1u; i < length; ++i) {
            if (tui_is_csi_final(static_cast<unsigned char>(buffer[i]))) {
                return true;
            }
        }
        return false;
    }
    if (buffer[0] == 'O') {
        return length >= 2u;
    }
    return true;
}

int tui_suspend() {
    if (psi_tui_suspend_terminal() != PSI_STATUS_OK) {
        return PSI_STATUS_ERROR;
    }
    struct sigaction dfl{};
    struct sigaction prev{};
    dfl.sa_handler = SIG_DFL;
    sigemptyset(&dfl.sa_mask);
    sigaction(SIGTSTP, &dfl, &prev);
    sigset_t mask{};
    sigset_t prev_mask{};
    sigemptyset(&mask);
    sigaddset(&mask, SIGTSTP);
    sigprocmask(SIG_UNBLOCK, &mask, &prev_mask);
    kill(getpid(), SIGTSTP);
    sigprocmask(SIG_SETMASK, &prev_mask, nullptr);
    sigaction(SIGTSTP, &prev, nullptr);
    tui_reset_input_state();
    return psi_tui_resume_terminal();
}

int tui_collect_escape_sequence(char *buffer, size_t buffer_size) noexcept {
    if (buffer == nullptr || buffer_size == 0u) {
        return 0;
    }
    size_t length = 0u;
    buffer[0] = '\0';
    int timeout_ms = kTuiEscapeInitialTimeoutMs;
    for (;;) {
        const int ch = tui_read_byte(timeout_ms);
        if (ch < 0 || length + 1u >= buffer_size) {
            break;
        }
        buffer[length++] = static_cast<char>(ch);
        buffer[length] = '\0';
        if (tui_escape_sequence_complete(buffer, length)) {
            break;
        }
        timeout_ms = kTuiEscapeContinueTimeoutMs;
    }
    return static_cast<int>(length);
}

const char *tui_escape_sequence_key(const char *sequence) {
    if (sequence == nullptr || sequence[0] == '\0') {
        return "escape";
    }
    const std::string_view sv(sequence);
    if (sv == "b" || sv == "B") {
        return "alt-b";
    }
    if (sv == "f" || sv == "F") {
        return "alt-f";
    }
    if (sv == "d" || sv == "D") {
        return "alt-d";
    }
    if (sv == "y" || sv == "Y") {
        return "alt-y";
    }
    if (sv == "\b" || sv == "\177") {
        return "alt-backspace";
    }
    if (sv == "\r" || sv == "\n") {
        return "alt-enter";
    }
    if (sv == "[A" || sv == "OA") {
        return "up";
    }
    if (sv == "[B" || sv == "OB") {
        return "down";
    }
    if (sv == "[C" || sv == "OC") {
        return "right";
    }
    if (sv == "[D" || sv == "OD") {
        return "left";
    }
    if (sv == "[Z") {
        return "shift-tab";
    }
    if (sv == "[H" || sv == "OH" || sv == "[1~" || sv == "[7~") {
        return "home";
    }
    if (sv == "[F" || sv == "OF" || sv == "[4~" || sv == "[8~") {
        return "end";
    }
    if (sv == "[3~") {
        return "delete";
    }
    if (sv == "[200~") {
        return "paste-start";
    }
    if (sv == "[201~") {
        return "paste-end";
    }
    if (sv == "[5~") {
        return "page-up";
    }
    if (sv == "[6~") {
        return "page-down";
    }

    unsigned int first = 0u;
    unsigned int second = 0u;
    unsigned int third = 0u;
    unsigned int button = 0u;
    unsigned int column = 0u;
    unsigned int row = 0u;
    char final_ch = '\0';

    if (std::sscanf(sequence, "[%u;%u%c", &first, &second, &final_ch) == 3) {
        if (first == 1u && second == 5u) {
            if (final_ch == 'A') {
                return "ctrl-up";
            }
            if (final_ch == 'B') {
                return "ctrl-down";
            }
            if (final_ch == 'C') {
                return "ctrl-right";
            }
            if (final_ch == 'D') {
                return "ctrl-left";
            }
            if (final_ch == 'H') {
                return "ctrl-home";
            }
            if (final_ch == 'F') {
                return "ctrl-end";
            }
        }
        if (first == 1u && second == 3u) {
            if (final_ch == 'A') {
                return "alt-up";
            }
            if (final_ch == 'B') {
                return "alt-down";
            }
            if (final_ch == 'C') {
                return "alt-right";
            }
            if (final_ch == 'D') {
                return "alt-left";
            }
        }
        if (first == 3u && second == 3u && final_ch == '~') {
            return "alt-delete";
        }
        if (first == 5u && second == 5u && final_ch == '~') {
            return "ctrl-page-up";
        }
        if (first == 6u && second == 5u && final_ch == '~') {
            return "ctrl-page-down";
        }
        if ((final_ch == 'u' || final_ch == '~') && (first == 13u || first == 57414u) &&
            second >= 2u) {
            return (second == 3u || second == 4u) ? "alt-enter" : "shift-enter";
        }
        if (final_ch == 'u' && first == 9u && second == 2u) {
            return "shift-tab";
        }
        if (final_ch == 'u' && first == 112u && second == 6u) {
            return "shift-ctrl-p";
        }
        if (final_ch == 'u' && first == 45u && second == 5u) {
            return "ctrl--";
        }
    }
    if (std::sscanf(sequence, "[<%u;%u;%u%c", &button, &column, &row, &final_ch) == 4 &&
        (final_ch == 'M' || final_ch == 'm')) {
        PSI_UNUSED(column);
        PSI_UNUSED(row);
        if (final_ch == 'M' && (button & 64u) != 0u) {
            if ((button & 3u) == 0u) {
                return (button & 8u) != 0u ? "alt-wheel-up" : "wheel-up";
            }
            if ((button & 3u) == 1u) {
                return (button & 8u) != 0u ? "alt-wheel-down" : "wheel-down";
            }
        }
        return nullptr;
    }
    if (std::sscanf(sequence, "[%u;%u;%u%c", &first, &second, &third, &final_ch) == 4 &&
        final_ch == '~' && first == 27u && third == 13u && second >= 2u) {
        return (second == 3u || second == 4u) ? "alt-enter" : "shift-enter";
    }
    return nullptr;
}

size_t tui_utf8_tail_len(unsigned int lead) noexcept {
    if (lead < 0xc2u || lead > 0xf4u) {
        return 0u;
    }
    if (lead <= 0xdfu) {
        return 1u;
    }
    if (lead <= 0xefu) {
        return 2u;
    }
    return 3u;
}

bool tui_read_utf8_tail(unsigned int lead, char *out, size_t out_size) noexcept {
    const size_t expected = tui_utf8_tail_len(lead);
    if (out == nullptr || out_size < 5u || expected == 0u) {
        return false;
    }
    out[0] = static_cast<char>(lead);
    for (size_t i = 1u; i <= expected; ++i) {
        const int ch = tui_read_byte(kTuiUtf8ContinueTimeoutMs);
        if (ch < 0 || ((static_cast<unsigned int>(ch)) & 0xc0u) != 0x80u) {
            return false;
        }
        out[i] = static_cast<char>(ch);
    }
    out[expected + 1u] = '\0';
    return true;
}

bool tui_normalize_key(int ch, TuiKeyEvent *event) {
    if (event == nullptr) {
        return false;
    }
    *event = TuiKeyEvent{};

    if (g_tui_discard_escape_final && tui_is_orphan_escape_final(ch)) {
        g_tui_discard_escape_final = false;
        return false;
    }
    g_tui_discard_escape_final = false;

    if (ch == 27) {
        char sequence[kTuiEscapeSeqMax];
        tui_collect_escape_sequence(sequence, sizeof(sequence));
        if (!tui_escape_sequence_complete(sequence, std::strlen(sequence))) {
            g_tui_discard_escape_final = true;
            return false;
        }
        const char *key_name = tui_escape_sequence_key(sequence);
        if (key_name == nullptr) {
            return false;
        }
        copy_truncated(event->key_name, sizeof(event->key_name), key_name);
        return true;
    }
    if (ch == 127 || ch == 8) {
        copy_truncated(event->key_name, sizeof(event->key_name), "backspace");
        return true;
    }
    if (ch == '\t') {
        copy_truncated(event->key_name, sizeof(event->key_name), "tab");
        event->text[0] = '\t';
        event->text[1] = '\0';
        return true;
    }
    if (ch == '\r' || ch == '\n') {
        copy_truncated(event->key_name, sizeof(event->key_name), ch == '\n' ? "ctrl-j" : "enter");
        event->text[0] = static_cast<char>(ch);
        event->text[1] = '\0';
        return true;
    }
    if (ch == 31) {
        copy_truncated(event->key_name, sizeof(event->key_name), "ctrl--");
        return true;
    }
    if (ch >= 1 && ch <= 26) {
        char ctrl_name[7] = {'c', 't', 'r', 'l', '-', static_cast<char>('a' + ch - 1), '\0'};
        copy_truncated(event->key_name, sizeof(event->key_name), ctrl_name);
        return true;
    }
    if (ch >= 0xc2) {
        if (!tui_read_utf8_tail(static_cast<unsigned int>(ch), event->text, sizeof(event->text))) {
            return false;
        }
        copy_truncated(event->key_name, sizeof(event->key_name), "text");
        return true;
    }
    if (std::isprint(ch)) {
        copy_truncated(event->key_name, sizeof(event->key_name), "text");
        event->text[0] = static_cast<char>(ch);
        event->text[1] = '\0';
        return true;
    }
    return false;
}

#endif

/* ------------------------------------------------------------------
 * Terminal text primitives (libghostty-vt + ARMv8 NEON / x86_64 SIMD)
 * ------------------------------------------------------------------ */

constexpr size_t kTextBuilderInitialCap = 64u;
constexpr uint32_t kUnicodeMax = 0x10ffffu;
constexpr char kUnderlineOff[] = "\033[24m";
constexpr char kOsc8CloseBel[] = "\033]8;;\a";
constexpr char kOsc8CloseSt[] = "\033]8;;\033\\";

struct TextBuilder {
    char *data = nullptr;
    size_t len = 0u;
    size_t cap = 0u;
    lua_Alloc allocf = nullptr;
    void *alloc_ud = nullptr;

    void init(lua_State *L) noexcept {
        data = nullptr;
        len = 0u;
        cap = 0u;
        allocf = lua_getallocf(L, &alloc_ud);
    }

    void destroy() noexcept {
        if (data != nullptr && allocf != nullptr) {
            allocf(alloc_ud, data, cap, 0u);
        }
        data = nullptr;
        len = 0u;
        cap = 0u;
    }

    void clear() noexcept {
        len = 0u;
        if (data != nullptr) {
            data[0] = '\0';
        }
    }

    bool reserve(size_t extra) noexcept {
        if (extra > std::numeric_limits<size_t>::max() - len) [[unlikely]] {
            return false;
        }
        const size_t needed = len + extra + 1u;
        if (needed <= cap && data != nullptr) [[likely]] {
            return true;
        }
        size_t next_cap = cap == 0u ? kTextBuilderInitialCap : cap;
        while (next_cap < needed) {
            if (next_cap > std::numeric_limits<size_t>::max() / 2u) {
                next_cap = needed;
                break;
            }
            next_cap *= 2u;
        }
        if (allocf == nullptr) [[unlikely]] {
            return false;
        }
        auto *next = static_cast<char *>(allocf(alloc_ud, data, cap, next_cap));
        if (next == nullptr) [[unlikely]] {
            return false;
        }
        data = next;
        cap = next_cap;
        return true;
    }

    bool append(const char *text, size_t n) noexcept {
        if (n == 0u) {
            return true;
        }
        if (!reserve(n)) [[unlikely]] {
            return false;
        }
        std::memcpy(data + len, text, n);
        len += n;
        data[len] = '\0';
        return true;
    }

    bool append_char(char ch) noexcept {
        return append(&ch, 1u);
    }
};

struct TextWrapContext {
    lua_State *L = nullptr;
    GhosttySgrParser sgr_parser = nullptr;
    GhosttyOscParser osc_parser = nullptr;
    int table_index = 0;
    int line_count = 0;
    int line_width = 0;
    int word_width = 0;
    int pending_space = 0;
    int pending_space_width = 0;
    int soft_wrapped = 0;
    int width = 1;
    int active_underline = 0;
    int active_hyperlink_terminator = 0;
    TextBuilder line;
    TextBuilder word;
    TextBuilder active_sgr;
    TextBuilder active_hyperlink;
};

bool text_read_escape(const char *text, size_t len, size_t i, size_t *next_i) noexcept {
    if (i >= len || static_cast<unsigned char>(text[i]) != 0x1bu) {
        return false;
    }
    if (i + 1u >= len) {
        *next_i = i + 1u;
        return true;
    }
    const unsigned char next_byte = static_cast<unsigned char>(text[i + 1u]);
    if (next_byte == '[') {
        size_t j = i + 2u;
        while (j < len) {
            const unsigned char b = static_cast<unsigned char>(text[j]);
            if (b >= 0x40u && b <= 0x7eu) {
                *next_i = j + 1u;
                return true;
            }
            ++j;
        }
        *next_i = len;
        return true;
    }
    if (next_byte == ']' || next_byte == '_') {
        size_t j = i + 2u;
        while (j < len) {
            const unsigned char b = static_cast<unsigned char>(text[j]);
            if (b == 0x07u) {
                *next_i = j + 1u;
                return true;
            }
            if (b == 0x1bu && j + 1u < len && text[j + 1u] == '\\') {
                *next_i = j + 2u;
                return true;
            }
            ++j;
        }
        *next_i = len;
        return true;
    }
    *next_i = i + 2u;
    return true;
}

bool text_hard_newline_end(const char *text, size_t len, size_t i, size_t *next_i) noexcept {
    if (i >= len) {
        return false;
    }
    const unsigned char b = static_cast<unsigned char>(text[i]);
    if (b == '\r') {
        *next_i = i + 1u;
        if (*next_i < len && text[*next_i] == '\n') {
            *next_i += 1u;
        }
        return true;
    }
    if (b == '\n') {
        *next_i = i + 1u;
        return true;
    }
    return false;
}

uint32_t text_decode_utf8(const char *text, size_t len, size_t i, size_t *next_i) noexcept {
    if (i >= len) {
        *next_i = i;
        return 0u;
    }
    const unsigned char b1 = static_cast<unsigned char>(text[i]);
    if (b1 < 0x80u) [[likely]] {
        *next_i = i + 1u;
        return b1;
    }
    const unsigned char b2 = (i + 1u < len) ? static_cast<unsigned char>(text[i + 1u]) : 0u;
    const unsigned char b3 = (i + 2u < len) ? static_cast<unsigned char>(text[i + 2u]) : 0u;
    const unsigned char b4 = (i + 3u < len) ? static_cast<unsigned char>(text[i + 3u]) : 0u;
    if (b1 >= 0xc2u && b1 <= 0xdfu && b2 >= 0x80u && b2 <= 0xbfu) {
        *next_i = i + 2u;
        return ((static_cast<uint32_t>(b1) - 0xc0u) << 6) | (static_cast<uint32_t>(b2) - 0x80u);
    }
    if (b1 >= 0xe0u && b1 <= 0xefu && b2 >= 0x80u && b2 <= 0xbfu && b3 >= 0x80u && b3 <= 0xbfu) {
        *next_i = i + 3u;
        return ((static_cast<uint32_t>(b1) - 0xe0u) << 12) |
            ((static_cast<uint32_t>(b2) - 0x80u) << 6) | (static_cast<uint32_t>(b3) - 0x80u);
    }
    if (b1 >= 0xf0u && b1 <= 0xf4u && b2 >= 0x80u && b2 <= 0xbfu && b3 >= 0x80u && b3 <= 0xbfu &&
        b4 >= 0x80u && b4 <= 0xbfu) {
        *next_i = i + 4u;
        return ((static_cast<uint32_t>(b1) - 0xf0u) << 18) |
            ((static_cast<uint32_t>(b2) - 0x80u) << 12) |
            ((static_cast<uint32_t>(b3) - 0x80u) << 6) | (static_cast<uint32_t>(b4) - 0x80u);
    }
    *next_i = i + 1u;
    return b1;
}

constexpr bool in_range(uint32_t cp, uint32_t first, uint32_t last) noexcept {
    return cp >= first && cp <= last;
}

constexpr bool is_regional_indicator(uint32_t cp) noexcept {
    return in_range(cp, 0x1f1e6u, 0x1f1ffu);
}

constexpr bool is_emoji_modifier(uint32_t cp) noexcept {
    return in_range(cp, 0x1f3fbu, 0x1f3ffu);
}

constexpr bool is_indic_linker(uint32_t cp) noexcept {
    switch (cp) {
    case 0x094du:
    case 0x09cdu:
    case 0x0acdu:
    case 0x0b4du:
    case 0x0c4du:
    case 0x0d4du:
    case 0x1039u:
    case 0x17d2u:
    case 0x1a60u:
    case 0x1b44u:
    case 0x1babu:
    case 0xa9c0u:
    case 0xaaf6u:
    case 0x10a3fu:
    case 0x11133u:
    case 0x113d0u:
    case 0x1193eu:
    case 0x11a47u:
    case 0x11a99u:
    case 0x11f42u:
        return true;
    default:
        return false;
    }
}

constexpr bool is_indic_consonant(uint32_t cp) noexcept {
    if (cp < 0x0915u || cp > 0x11f33u) {
        return false;
    }
    return in_range(cp, 0x0915u, 0x0939u) || in_range(cp, 0x0958u, 0x095fu) ||
        in_range(cp, 0x0978u, 0x097fu) || in_range(cp, 0x0995u, 0x09a8u) ||
        in_range(cp, 0x09aau, 0x09b0u) || cp == 0x09b2u || in_range(cp, 0x09b6u, 0x09b9u) ||
        in_range(cp, 0x09dcu, 0x09ddu) || cp == 0x09dfu || in_range(cp, 0x09f0u, 0x09f1u) ||
        in_range(cp, 0x0a95u, 0x0aa8u) || in_range(cp, 0x0aaau, 0x0ab0u) ||
        in_range(cp, 0x0ab2u, 0x0ab3u) || in_range(cp, 0x0ab5u, 0x0ab9u) || cp == 0x0af9u ||
        in_range(cp, 0x0b15u, 0x0b28u) || in_range(cp, 0x0b2au, 0x0b30u) ||
        in_range(cp, 0x0b32u, 0x0b33u) || in_range(cp, 0x0b35u, 0x0b39u) ||
        in_range(cp, 0x0b5cu, 0x0b5du) || cp == 0x0b5fu || cp == 0x0b71u ||
        in_range(cp, 0x0c15u, 0x0c28u) || in_range(cp, 0x0c2au, 0x0c39u) ||
        in_range(cp, 0x0c58u, 0x0c5au) || in_range(cp, 0x0d15u, 0x0d3au) ||
        in_range(cp, 0x1000u, 0x102au) || cp == 0x103fu || in_range(cp, 0x1050u, 0x1055u) ||
        in_range(cp, 0x105au, 0x105du) || cp == 0x1061u || in_range(cp, 0x1065u, 0x1066u) ||
        in_range(cp, 0x106eu, 0x1070u) || in_range(cp, 0x1075u, 0x1081u) || cp == 0x108eu ||
        in_range(cp, 0x1780u, 0x17b3u) || in_range(cp, 0x1a20u, 0x1a54u) ||
        in_range(cp, 0x1b0bu, 0x1b0cu) || in_range(cp, 0x1b13u, 0x1b33u) ||
        in_range(cp, 0x1b45u, 0x1b4cu) || in_range(cp, 0x1b83u, 0x1ba0u) ||
        in_range(cp, 0x1baeu, 0x1bafu) || in_range(cp, 0x1bbbu, 0x1bbdu) ||
        in_range(cp, 0xa989u, 0xa98bu) || in_range(cp, 0xa98fu, 0xa9b2u) ||
        in_range(cp, 0xa9e0u, 0xa9e4u) || in_range(cp, 0xa9e7u, 0xa9efu) ||
        in_range(cp, 0xa9fau, 0xa9feu) || in_range(cp, 0xaa60u, 0xaa6fu) ||
        in_range(cp, 0xaa71u, 0xaa73u) || cp == 0xaa7au || in_range(cp, 0xaa7eu, 0xaa7fu) ||
        in_range(cp, 0xaae0u, 0xaaeau) || in_range(cp, 0xabc0u, 0xabdau) || cp == 0x10a00u ||
        in_range(cp, 0x10a10u, 0x10a13u) || in_range(cp, 0x10a15u, 0x10a17u) ||
        in_range(cp, 0x10a19u, 0x10a35u) || in_range(cp, 0x11103u, 0x11126u) || cp == 0x11144u ||
        cp == 0x11147u || in_range(cp, 0x11380u, 0x11389u) || cp == 0x1138bu || cp == 0x1138eu ||
        in_range(cp, 0x11390u, 0x113b5u) || in_range(cp, 0x11900u, 0x11906u) || cp == 0x11909u ||
        in_range(cp, 0x1190cu, 0x11913u) || in_range(cp, 0x11915u, 0x11916u) ||
        in_range(cp, 0x11918u, 0x1192fu) || cp == 0x11a00u || in_range(cp, 0x11a0bu, 0x11a32u) ||
        cp == 0x11a50u || in_range(cp, 0x11a5cu, 0x11a83u) || in_range(cp, 0x11f04u, 0x11f10u) ||
        in_range(cp, 0x11f12u, 0x11f33u);
}

constexpr bool is_control(uint32_t cp) noexcept {
    return cp < 0x20u || in_range(cp, 0x7fu, 0x9fu);
}

inline int text_codepoint_width(uint32_t cp) noexcept {
    if (cp == '\t') {
        return 3;
    }
    if (cp > kUnicodeMax) [[unlikely]] {
        return 1;
    }
    if (is_control(cp)) {
        return 0;
    }
    const uint8_t w = ghostty_unicode_codepoint_width(cp);
    return w >= 2u ? 2 : static_cast<int>(w);
}

inline bool is_zero_width_cluster_modifier(uint32_t cp) noexcept {
    if (cp == 0x200du || cp > kUnicodeMax || is_control(cp)) {
        return false;
    }
    return is_emoji_modifier(cp) || ghostty_unicode_codepoint_width(cp) == 0u;
}

void text_next_cluster(
    const char *text, size_t len, size_t i, size_t *next_i, int *cluster_width) noexcept {
    size_t after = i;
    const uint32_t cp = text_decode_utf8(text, len, i, &after);
    int width = text_codepoint_width(cp);
    const bool cluster_is_indic = is_indic_consonant(cp);
    bool indic_chain_valid = cluster_is_indic;
    bool indic_linker_pending = false;
    if (is_regional_indicator(cp)) {
        size_t after2 = after;
        width = 2;
        const uint32_t cp2 = text_decode_utf8(text, len, after, &after2);
        if (is_regional_indicator(cp2)) {
            after = after2;
        }
    }

    i = after;
    bool saw_zwj = false;
    while (i < len) {
        /* Fast exit when next byte is plain ASCII (cannot extend any cluster). */
        if (static_cast<unsigned char>(text[i]) < 0x80u) [[likely]] {
            break;
        }
        size_t next_after = i;
        const uint32_t next_cp = text_decode_utf8(text, len, i, &next_after);
        if (indic_chain_valid && is_indic_linker(next_cp)) {
            indic_linker_pending = true;
            i = next_after;
        } else if (next_cp == 0x200cu) {
            indic_chain_valid = false;
            indic_linker_pending = false;
            saw_zwj = false;
            i = next_after;
        } else if (is_zero_width_cluster_modifier(next_cp)) {
            i = next_after;
        } else if (next_cp == 0x200du) {
            if (!cluster_is_indic) {
                saw_zwj = true;
            }
            i = next_after;
        } else if (indic_chain_valid && indic_linker_pending && is_indic_consonant(next_cp)) {
            width += text_codepoint_width(next_cp);
            indic_linker_pending = false;
            i = next_after;
        } else if (saw_zwj) {
            const int next_width = text_codepoint_width(next_cp);
            if (next_width > width) {
                width = next_width;
            }
            if (width < 2) {
                width = 2;
            }
            saw_zwj = false;
            i = next_after;
        } else {
            break;
        }
    }
    *next_i = i;
    *cluster_width = width;
}

PSI_HOT int text_visible_width_bytes(const char *text, size_t len) noexcept {
    size_t i = 0u;
    int width = 0;
    while (i < len) {
        size_t ascii_run = psi::simd::scan_ascii_printable(text + i, len - i);
        if (ascii_run > 0u) [[likely]] {
            /* If followed by a non-ASCII byte, hand the last ASCII char to cluster logic
             * in case a combining mark or ZWJ follows. */
            if (i + ascii_run < len && static_cast<unsigned char>(text[i + ascii_run]) >= 0x80u) {
                --ascii_run;
            }
            width += static_cast<int>(ascii_run);
            i += ascii_run;
            if (i >= len) {
                break;
            }
        }
        size_t next_i = i;
        if (!text_read_escape(text, len, i, &next_i)) {
            int cluster_width = 0;
            text_next_cluster(text, len, i, &next_i, &cluster_width);
            width += cluster_width;
        }
        i = next_i;
    }
    return width;
}

/* Parse SGR parameters via reusable libghostty-vt GhosttySgrParser (supports ';' and ':'). */
bool text_update_active_sgr(TextWrapContext *ctx, const char *seq, size_t len) noexcept {
    if (len < 3u || static_cast<unsigned char>(seq[0]) != 0x1bu || seq[1] != '[' ||
        seq[len - 1u] != 'm') {
        return true;
    }
    if (len == 3u) {
        ctx->active_underline = 0;
        ctx->active_sgr.clear();
        return true;
    }

    uint16_t params[32];
    char seps[32];
    size_t count = 0u;
    size_t pos = 2u;
    const size_t body_end = len - 1u;

    while (pos <= body_end && count < PSI_ARRAY_SIZE(params)) {
        uint32_t val = 0u;
        while (pos < body_end && seq[pos] >= '0' && seq[pos] <= '9') {
            val = val * 10u + static_cast<uint32_t>(seq[pos] - '0');
            if (val > 65535u) {
                val = 65535u;
            }
            ++pos;
        }
        params[count] = static_cast<uint16_t>(val);
        char sep = ';';
        if (pos < body_end && (seq[pos] == ';' || seq[pos] == ':')) {
            sep = seq[pos++];
        }
        seps[count++] = sep;
        if (pos == body_end) {
            if (sep == ';' || sep == ':') {
                if (body_end > 2u && (seq[body_end - 1u] == ';' || seq[body_end - 1u] == ':') &&
                    count < PSI_ARRAY_SIZE(params)) {
                    params[count] = 0u;
                    seps[count++] = ';';
                }
            }
            break;
        }
    }

    bool saw_reset = false;
    bool attr_after_reset = false;
    if (ctx->sgr_parser != nullptr &&
        ghostty_sgr_set_params(ctx->sgr_parser, params, seps, count) == GHOSTTY_SUCCESS) {
        GhosttySgrAttribute attr{};
        while (ghostty_sgr_next(ctx->sgr_parser, &attr)) {
            if (attr.tag == GHOSTTY_SGR_ATTR_UNSET) {
                saw_reset = true;
                attr_after_reset = false;
                ctx->active_underline = 0;
            } else {
                if (saw_reset) {
                    attr_after_reset = true;
                }
                if (attr.tag == GHOSTTY_SGR_ATTR_UNDERLINE) {
                    ctx->active_underline =
                        (attr.value.underline != GHOSTTY_SGR_UNDERLINE_NONE) ? 1 : 0;
                }
            }
        }
    }

    if (saw_reset) {
        ctx->active_sgr.clear();
        if (!attr_after_reset) {
            return true;
        }
    }
    return ctx->active_sgr.append(seq, len);
}

/* Parse OSC 8 hyperlinks via reusable libghostty-vt GhosttyOscParser. */
bool text_update_active_osc8(TextWrapContext *ctx, const char *seq, size_t len) noexcept {
    if (len < 5u || static_cast<unsigned char>(seq[0]) != 0x1bu || seq[1] != ']') {
        return true;
    }

    size_t payload_end = 0u;
    uint8_t terminator = 0u;
    if (static_cast<unsigned char>(seq[len - 1u]) == 0x07u) {
        payload_end = len - 1u;
        terminator = 0x07u;
    } else if (static_cast<unsigned char>(seq[len - 2u]) == 0x1bu && seq[len - 1u] == '\\') {
        payload_end = len - 2u;
        terminator = 0x5cu;
    } else {
        return true;
    }

    if (ctx->osc_parser == nullptr) {
        return true;
    }
    ghostty_osc_reset(ctx->osc_parser);
    for (size_t i = 2u; i < payload_end; ++i) {
        ghostty_osc_next(ctx->osc_parser, static_cast<uint8_t>(seq[i]));
    }
    const GhosttyOscCommand cmd = ghostty_osc_end(ctx->osc_parser, terminator);
    const GhosttyOscCommandType kind = ghostty_osc_command_type(cmd);
    if (kind == GHOSTTY_OSC_COMMAND_HYPERLINK_END) {
        ctx->active_hyperlink.clear();
        ctx->active_hyperlink_terminator = 0;
        return true;
    }
    if (kind == GHOSTTY_OSC_COMMAND_HYPERLINK_START) {
        ctx->active_hyperlink_terminator = static_cast<int>(terminator);
        ctx->active_hyperlink.clear();
        return ctx->active_hyperlink.append(seq, len);
    }
    return true;
}

bool text_update_active_escape(TextWrapContext *ctx, const char *seq, size_t len) noexcept {
    if (len >= 2u && static_cast<unsigned char>(seq[0]) == 0x1bu && seq[1] == '[') {
        return text_update_active_sgr(ctx, seq, len);
    }
    if (len >= 2u && static_cast<unsigned char>(seq[0]) == 0x1bu && seq[1] == ']') {
        return text_update_active_osc8(ctx, seq, len);
    }
    return true;
}

bool text_update_active_from_text(TextWrapContext *ctx, const char *text, size_t len) noexcept {
    size_t i = 0u;
    while (i < len) {
        const size_t skip = psi::simd::find_byte(text + i, len - i, 0x1bu);
        i += skip;
        if (i >= len) {
            break;
        }
        size_t next_i = i;
        if (text_read_escape(text, len, i, &next_i)) {
            if (!text_update_active_escape(ctx, text + i, next_i - i)) {
                return false;
            }
        } else {
            next_i = i + 1u;
        }
        i = next_i;
    }
    return true;
}

bool text_wrap_push_line(TextWrapContext *ctx, bool final_line) {
    if (!final_line && ctx->line.len > 0u && ctx->active_underline != 0) {
        if (!ctx->line.append(kUnderlineOff, sizeof(kUnderlineOff) - 1u)) {
            return false;
        }
    }
    if (!final_line && ctx->line.len > 0u && ctx->active_hyperlink.len > 0u) {
        const bool is_bel = (ctx->active_hyperlink_terminator == 0x07);
        const char *close = is_bel ? kOsc8CloseBel : kOsc8CloseSt;
        const size_t close_len =
            is_bel ? (sizeof(kOsc8CloseBel) - 1u) : (sizeof(kOsc8CloseSt) - 1u);
        if (!ctx->line.append(close, close_len)) {
            return false;
        }
    }
    ctx->line_count++;
    lua_pushlstring(ctx->L, ctx->line.data != nullptr ? ctx->line.data : "", ctx->line.len);
    lua_rawseti(ctx->L, ctx->table_index, static_cast<lua_Integer>(ctx->line_count));
    ctx->line.clear();
    if (!final_line && ctx->active_sgr.len > 0u) {
        if (!ctx->line.append(ctx->active_sgr.data, ctx->active_sgr.len)) {
            return false;
        }
    }
    if (!final_line && ctx->active_hyperlink.len > 0u) {
        if (!ctx->line.append(ctx->active_hyperlink.data, ctx->active_hyperlink.len)) {
            return false;
        }
    }
    return true;
}

bool text_wrap_append_piece(
    TextWrapContext *ctx, const char *piece, size_t piece_len, int piece_width) {
    if (piece_width == 0) {
        return ctx->line.append(piece, piece_len);
    }
    if (ctx->line_width > 0 && ctx->line_width + piece_width > ctx->width) {
        if (!text_wrap_push_line(ctx, false)) {
            return false;
        }
        ctx->line_width = 0;
        ctx->soft_wrapped = 1;
    }
    if (!ctx->line.append(piece, piece_len)) {
        return false;
    }
    ctx->line_width += piece_width;
    ctx->soft_wrapped = 0;
    return true;
}

bool text_wrap_flush_word(TextWrapContext *ctx) {
    if (ctx->word.len == 0u) {
        return true;
    }
    if (ctx->pending_space != 0) {
        const int space_width = ctx->pending_space_width > 0 ? ctx->pending_space_width : 1;
        if (ctx->line_width == 0 && ctx->soft_wrapped != 0) {
            /* Drop leading whitespace on soft-wrapped continuation line. */
        } else if (ctx->line_width > 0 &&
            ctx->line_width + space_width + ctx->word_width > ctx->width) {
            if (!text_wrap_push_line(ctx, false)) {
                return false;
            }
            ctx->line_width = 0;
            ctx->soft_wrapped = 1;
        } else {
            for (int k = 0; k < space_width; ++k) {
                if (!ctx->line.append_char(' ')) {
                    return false;
                }
            }
            ctx->line_width += space_width;
        }
    }
    ctx->pending_space = 0;
    ctx->pending_space_width = 0;

    if (ctx->word_width <= ctx->width) {
        if (!text_wrap_append_piece(ctx, ctx->word.data, ctx->word.len, ctx->word_width) ||
            !text_update_active_from_text(ctx, ctx->word.data, ctx->word.len)) {
            return false;
        }
    } else {
        size_t j = 0u;
        while (j < ctx->word.len) {
            size_t next_j = j;
            if (text_read_escape(ctx->word.data, ctx->word.len, j, &next_j)) {
                if (!ctx->line.append(ctx->word.data + j, next_j - j) ||
                    !text_update_active_escape(ctx, ctx->word.data + j, next_j - j)) {
                    return false;
                }
            } else {
                int cluster_width = 0;
                text_next_cluster(ctx->word.data, ctx->word.len, j, &next_j, &cluster_width);
                if (!text_wrap_append_piece(ctx, ctx->word.data + j, next_j - j, cluster_width)) {
                    return false;
                }
            }
            j = next_j;
        }
    }

    ctx->word.clear();
    ctx->word_width = 0;
    return true;
}

bool text_wrap_preserve(TextWrapContext *ctx, const char *text, size_t len) {
    size_t i = 0u;
    while (i < len) {
        size_t next_i = i;
        if (text_read_escape(text, len, i, &next_i)) {
            if (!ctx->line.append(text + i, next_i - i) ||
                !text_update_active_escape(ctx, text + i, next_i - i)) {
                return false;
            }
        } else if (text_hard_newline_end(text, len, i, &next_i)) {
            if (!text_wrap_push_line(ctx, false)) {
                return false;
            }
            ctx->line_width = 0;
        } else {
            size_t ascii_run = psi::simd::scan_ascii_printable(text + i, len - i);
            if (ascii_run > 0u) [[likely]] {
                if (i + ascii_run < len &&
                    static_cast<unsigned char>(text[i + ascii_run]) >= 0x80u) {
                    --ascii_run;
                }
                const int avail = ctx->width - ctx->line_width;
                if (ascii_run > 0u && avail > 0) {
                    const size_t take = std::min(ascii_run, static_cast<size_t>(avail));
                    if (!text_wrap_append_piece(ctx, text + i, take, static_cast<int>(take))) {
                        return false;
                    }
                    i += take;
                    continue;
                }
            }
            int cluster_width = 0;
            text_next_cluster(text, len, i, &next_i, &cluster_width);
            if (!text_wrap_append_piece(ctx, text + i, next_i - i, cluster_width)) {
                return false;
            }
        }
        i = next_i;
    }
    return true;
}

/* ------------------------------------------------------------------
 * Lua FFI primitives
 * ------------------------------------------------------------------ */

int lfn_version(lua_State *L) {
    lua_pushliteral(L, PSI_VERSION);
    return 1;
}

int lfn_log(lua_State *L) {
    const char *msg = luaL_checkstring(L, 1);
    std::fprintf(stderr, "[psi] %s\n", msg);
    return 0;
}

int lfn_cell_width(lua_State *L) {
    const lua_Integer cp = luaL_checkinteger(L, 1);
    if (cp < 0 || cp > static_cast<lua_Integer>(kUnicodeMax)) [[unlikely]] {
        lua_pushinteger(L, 1);
        return 1;
    }
    const int width = psi_wcwidth(static_cast<int>(cp));
    lua_pushinteger(L, width < 0 ? 0 : width);
    return 1;
}

int lfn_paste_is_safe(lua_State *L) {
    size_t len = 0u;
    const char *text = luaL_optlstring(L, 1, "", &len);
    lua_pushboolean(L, ghostty_paste_is_safe(text, len) ? 1 : 0);
    return 1;
}

PSI_HOT int lfn_tui_text_strip_ansi(lua_State *L) {
    size_t len = 0u;
    const char *text = luaL_optlstring(L, 1, "", &len);
    const size_t first_esc = psi::simd::find_byte(text, len, 0x1bu);
    if (first_esc == len) [[likely]] {
        /* Fast path: no ESC bytes at all -> return original Lua string zero-copy. */
        lua_pushvalue(L, 1);
        if (lua_isnil(L, -1)) {
            lua_pop(L, 1);
            lua_pushliteral(L, "");
        }
        return 1;
    }

    luaL_Buffer buffer;
    luaL_buffinit(L, &buffer);
    if (first_esc > 0u) {
        luaL_addlstring(&buffer, text, first_esc);
    }
    size_t i = first_esc;
    while (i < len) {
        size_t next_i = i;
        if (text_read_escape(text, len, i, &next_i)) {
            i = next_i;
        } else {
            luaL_addchar(&buffer, text[i++]);
        }
        if (i < len) {
            const size_t run = psi::simd::find_byte(text + i, len - i, 0x1bu);
            if (run > 0u) {
                luaL_addlstring(&buffer, text + i, run);
                i += run;
            }
        }
    }
    luaL_pushresult(&buffer);
    return 1;
}

PSI_HOT int lfn_tui_text_visible_width(lua_State *L) {
    size_t len = 0u;
    const char *text = luaL_optlstring(L, 1, "", &len);
    lua_pushinteger(L, static_cast<lua_Integer>(text_visible_width_bytes(text, len)));
    return 1;
}

int lfn_tui_text_byte_index_for_width(lua_State *L) {
    size_t len = 0u;
    const char *text = luaL_optlstring(L, 1, "", &len);
    const lua_Integer width_arg = luaL_optinteger(L, 2, 0);
    const lua_Integer start = luaL_optinteger(L, 3, 0);
    lua_Integer finish = luaL_optinteger(L, 4, static_cast<lua_Integer>(len));
    if (finish < 0 || static_cast<size_t>(finish) > len) {
        finish = static_cast<lua_Integer>(len);
    }
    len = static_cast<size_t>(finish);
    size_t i = start < 0 ? 0u : static_cast<size_t>(start);
    if (i > len) {
        i = len;
    }
    const int width = width_arg < 0 ? 0 : static_cast<int>(width_arg);
    if (width <= 0) {
        lua_pushinteger(L, static_cast<lua_Integer>(i));
        return 1;
    }

    int seen = 0;
    while (i < len) {
        size_t ascii_run = psi::simd::scan_ascii_printable(text + i, len - i);
        if (ascii_run > 0u) [[likely]] {
            if (i + ascii_run < len && static_cast<unsigned char>(text[i + ascii_run]) >= 0x80u) {
                --ascii_run;
            }
            const int rem = width - seen;
            if (static_cast<size_t>(rem) <= ascii_run) {
                lua_pushinteger(L, static_cast<lua_Integer>(i + static_cast<size_t>(rem)));
                return 1;
            }
            seen += static_cast<int>(ascii_run);
            i += ascii_run;
            if (i >= len) {
                break;
            }
        }
        size_t next_i = i;
        if (!text_read_escape(text, len, i, &next_i)) {
            int cluster_width = 0;
            text_next_cluster(text, len, i, &next_i, &cluster_width);
            if (seen + cluster_width > width) {
                lua_pushinteger(L, static_cast<lua_Integer>(i));
                return 1;
            }
            seen += cluster_width;
        }
        i = next_i;
    }
    lua_pushinteger(L, static_cast<lua_Integer>(len));
    return 1;
}

int lfn_tui_text_pad_line(lua_State *L) {
    size_t len = 0u;
    const char *text = luaL_optlstring(L, 1, "", &len);
    const lua_Integer width_arg = luaL_optinteger(L, 2, 1);
    const int width = width_arg < 1 ? 1 : static_cast<int>(width_arg);
    const int visible_width = text_visible_width_bytes(text, len);
    int spaces = width > visible_width ? width - visible_width : 0;

    luaL_Buffer buffer;
    luaL_buffinit(L, &buffer);
    luaL_addlstring(&buffer, text, len);
    static constexpr char kSpaces[65] =
        "                                                                ";
    while (spaces > 0) {
        const int chunk = spaces > 64 ? 64 : spaces;
        luaL_addlstring(&buffer, kSpaces, static_cast<size_t>(chunk));
        spaces -= chunk;
    }
    luaL_pushresult(&buffer);
    return 1;
}

PSI_HOT int lfn_tui_text_wrap_ansi(lua_State *L) {
    size_t len = 0u;
    const char *text = luaL_optlstring(L, 1, "", &len);
    const lua_Integer width_arg = luaL_optinteger(L, 2, 1);
    const int width = width_arg < 1 ? 1 : static_cast<int>(width_arg);
    int preserve_whitespace = 0;
    if (lua_istable(L, 3)) {
        lua_getfield(L, 3, "preserve_whitespace");
        preserve_whitespace = lua_toboolean(L, -1);
        lua_pop(L, 1);
    }

    lua_newtable(L);
    const int table_index = lua_gettop(L);

    const psi_host_context *host = PSI_VM_HOST(L);
    psi_vm *vm = host != nullptr ? host->vm : nullptr;

    TextWrapContext wrap{};
    wrap.L = L;
    wrap.sgr_parser = vm != nullptr ? vm->sgr_parser : nullptr;
    wrap.osc_parser = vm != nullptr ? vm->osc_parser : nullptr;
    wrap.table_index = table_index;
    wrap.width = width;
    wrap.line.init(L);
    wrap.word.init(L);
    wrap.active_sgr.init(L);
    wrap.active_hyperlink.init(L);

    bool ok = true;
    if (preserve_whitespace != 0) {
        ok = text_wrap_preserve(&wrap, text, len);
    } else {
        size_t i = 0u;
        while (ok && i < len) {
            size_t word_run = psi::simd::scan_ascii_word(text + i, len - i);
            if (word_run > 0u) [[likely]] {
                if (i + word_run < len && static_cast<unsigned char>(text[i + word_run]) >= 0x80u) {
                    --word_run;
                }
                if (word_run > 0u) {
                    ok = wrap.word.append(text + i, word_run);
                    wrap.word_width += static_cast<int>(word_run);
                    i += word_run;
                    continue;
                }
            }

            size_t next_i = i;
            if (text_read_escape(text, len, i, &next_i)) {
                ok = wrap.word.append(text + i, next_i - i);
            } else if (text_hard_newline_end(text, len, i, &next_i)) {
                ok = text_wrap_flush_word(&wrap) && text_wrap_push_line(&wrap, false);
                wrap.line_width = 0;
                wrap.pending_space = 0;
                wrap.pending_space_width = 0;
                wrap.soft_wrapped = 0;
            } else if (text[i] == ' ' || text[i] == '\t') {
                int cluster_width = 0;
                text_next_cluster(text, len, i, &next_i, &cluster_width);
                ok = text_wrap_flush_word(&wrap);
                wrap.pending_space = 1;
                wrap.pending_space_width += cluster_width > 0 ? cluster_width : 1;
            } else {
                int cluster_width = 0;
                text_next_cluster(text, len, i, &next_i, &cluster_width);
                ok = wrap.word.append(text + i, next_i - i);
                wrap.word_width += cluster_width;
            }
            i = next_i;
        }
        if (ok) {
            ok = text_wrap_flush_word(&wrap);
        }
    }
    if (ok && (wrap.line.len > 0u || wrap.line_count == 0)) {
        ok = text_wrap_push_line(&wrap, true);
    }

    wrap.line.destroy();
    wrap.word.destroy();
    wrap.active_sgr.destroy();
    wrap.active_hyperlink.destroy();
    if (!ok) [[unlikely]] {
        return luaL_error(L, "out of memory");
    }
    return 1;
}

int lfn_session_message_count(lua_State *L) {
    const psi_host_context *host = PSI_VM_HOST(L);
    const psi_session *s = host != nullptr ? host->session : nullptr;
    lua_pushinteger(L, s != nullptr ? static_cast<lua_Integer>(s->count) : 0);
    return 1;
}

int lfn_read_file(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    if (!file_is_regular(path)) {
        lua_pushnil(L);
        return 1;
    }
    FILE *f = std::fopen(path, "rb");
    if (f == nullptr) {
        lua_pushnil(L);
        return 1;
    }
    if (std::fseek(f, 0L, SEEK_END) != 0) {
        std::fclose(f);
        lua_pushnil(L);
        return 1;
    }
    const long size = std::ftell(f);
    if (size < 0L || size > kReadFileMaxBytes || std::fseek(f, 0L, SEEK_SET) != 0) {
        std::fclose(f);
        lua_pushnil(L);
        return 1;
    }
    const size_t size_n = static_cast<size_t>(size);
    auto *buffer = static_cast<char *>(std::malloc(size_n + 1u));
    if (buffer == nullptr) [[unlikely]] {
        std::fclose(f);
        lua_pushnil(L);
        return 1;
    }
    const size_t read_n = std::fread(buffer, 1u, size_n, f);
    std::fclose(f);
    if (read_n != size_n) {
        std::free(buffer);
        lua_pushnil(L);
        return 1;
    }
    buffer[size_n] = '\0';
    lua_pushlstring(L, buffer, size_n);
    std::free(buffer);
    return 1;
}

int lfn_read_file_prefix(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    lua_Integer requested = luaL_optinteger(L, 2, 32);
    if (requested < 0) {
        requested = 0;
    }
    if (requested > kReadFileMaxBytes) {
        requested = kReadFileMaxBytes;
    }
    const size_t limit = static_cast<size_t>(requested);

    FILE *f = std::fopen(path, "rb");
    if (f == nullptr) {
        lua_pushnil(L);
        return 1;
    }
    auto *buffer = static_cast<char *>(std::malloc(limit + 1u));
    if (buffer == nullptr) [[unlikely]] {
        std::fclose(f);
        return luaL_error(L, "out of memory");
    }
    const size_t read_n = limit > 0u ? std::fread(buffer, 1u, limit, f) : 0u;
    std::fclose(f);
    buffer[read_n] = '\0';
    lua_pushlstring(L, buffer, read_n);
    std::free(buffer);
    return 1;
}

int lfn_read_file_limited(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    lua_Integer max_requested = luaL_optinteger(L, 2, kReadFileMaxBytes);
    if (max_requested <= 0) {
        max_requested = kReadFileMaxBytes;
    }
    if (max_requested > kFileWriteMaxBytes) {
        max_requested = kFileWriteMaxBytes;
    }
    const long max_bytes = static_cast<long>(max_requested);

    FILE *f = std::fopen(path, "rb");
    if (f == nullptr) {
        lua_pushnil(L);
        return 1;
    }
    if (std::fseek(f, 0L, SEEK_END) != 0) {
        std::fclose(f);
        lua_pushnil(L);
        return 1;
    }
    const long size = std::ftell(f);
    if (size < 0L || size > max_bytes || std::fseek(f, 0L, SEEK_SET) != 0) {
        std::fclose(f);
        lua_pushnil(L);
        return 1;
    }
    const size_t size_n = static_cast<size_t>(size);
    auto *buffer = static_cast<char *>(std::malloc(size_n + 1u));
    if (buffer == nullptr) [[unlikely]] {
        std::fclose(f);
        lua_pushnil(L);
        return 1;
    }
    const size_t read_n = std::fread(buffer, 1u, size_n, f);
    std::fclose(f);
    if (read_n != size_n) {
        std::free(buffer);
        lua_pushnil(L);
        return 1;
    }
    buffer[size_n] = '\0';
    lua_pushlstring(L, buffer, size_n);
    std::free(buffer);
    return 1;
}

int lfn_random_bytes(lua_State *L) {
    const lua_Integer requested = luaL_checkinteger(L, 1);
    if (requested < 0 || requested > kRandomBytesMax) {
        lua_pushnil(L);
        lua_pushliteral(L, "invalid byte count");
        return 2;
    }
    const size_t len = static_cast<size_t>(requested);
    if (len == 0u) {
        lua_pushliteral(L, "");
        return 1;
    }
    auto *buffer = static_cast<unsigned char *>(std::malloc(len));
    if (buffer == nullptr) [[unlikely]] {
        return luaL_error(L, "out of memory");
    }
    if (psi_random_bytes(buffer, len) != PSI_STATUS_OK) [[unlikely]] {
        std::free(buffer);
        lua_pushnil(L);
        lua_pushliteral(L, "secure random source unavailable");
        return 2;
    }
    lua_pushlstring(L, reinterpret_cast<const char *>(buffer), len);
    std::free(buffer);
    return 1;
}

int lfn_read_file_bytes(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    long offset = static_cast<long>(luaL_optinteger(L, 2, 0));
    long limit = static_cast<long>(luaL_optinteger(L, 3, 4096));
    if (offset < 0) {
        offset = 0;
    }
    if (limit <= 0) {
        limit = 1;
    }
    if (limit > kReadFileMaxBytes) {
        limit = kReadFileMaxBytes;
    }

    FILE *f = std::fopen(path, "rb");
    if (f == nullptr) {
        lua_pushnil(L);
        return 1;
    }
    if (std::fseek(f, 0L, SEEK_END) != 0) {
        std::fclose(f);
        lua_pushnil(L);
        return 1;
    }
    const long size = std::ftell(f);
    if (size < 0L) {
        std::fclose(f);
        lua_pushnil(L);
        return 1;
    }
    if (offset > size) {
        offset = size;
    }
    if (std::fseek(f, offset, SEEK_SET) != 0) {
        std::fclose(f);
        lua_pushnil(L);
        return 1;
    }
    if (limit > size - offset) {
        limit = size - offset;
    }
    const size_t limit_n = static_cast<size_t>(limit);
    auto *buffer = static_cast<char *>(std::malloc(limit_n + 1u));
    if (buffer == nullptr) [[unlikely]] {
        std::fclose(f);
        return luaL_error(L, "out of memory");
    }
    const size_t read_n = std::fread(buffer, 1u, limit_n, f);
    std::fclose(f);
    if (read_n != limit_n) {
        std::free(buffer);
        lua_pushnil(L);
        return 1;
    }
    buffer[limit_n] = '\0';

    lua_newtable(L);
    lua_pushlstring(L, buffer, limit_n);
    lua_setfield(L, -2, "bytes");
    lua_pushinteger(L, offset);
    lua_setfield(L, -2, "offset");
    lua_pushinteger(L, static_cast<lua_Integer>(limit_n));
    lua_setfield(L, -2, "limit");
    lua_pushinteger(L, size);
    lua_setfield(L, -2, "total_bytes");
    if (offset + limit < size) {
        lua_pushinteger(L, offset + limit);
        lua_setfield(L, -2, "next_offset");
        lua_pushboolean(L, 1);
    } else {
        lua_pushnil(L);
        lua_setfield(L, -2, "next_offset");
        lua_pushboolean(L, 0);
    }
    lua_setfield(L, -2, "truncated");
    std::free(buffer);
    return 1;
}

PSI_HOT int lfn_read_file_slice(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    long offset = static_cast<long>(luaL_optinteger(L, 2, 0));
    long limit = static_cast<long>(luaL_optinteger(L, 3, 2000));
    long max_bytes = static_cast<long>(luaL_optinteger(L, 4, kReadFileMaxBytes));
    if (offset < 0) {
        offset = 0;
    }
    if (limit <= 0) {
        limit = 1;
    }
    if (max_bytes <= 0 || max_bytes > kFileWriteMaxBytes) {
        max_bytes = kReadFileMaxBytes;
    }

    if (!file_is_regular(path)) {
        lua_pushnil(L);
        return 1;
    }
    FILE *f = std::fopen(path, "rb");
    if (f == nullptr) {
        lua_pushnil(L);
        return 1;
    }

    size_t cap = 4096u;
    auto *buffer = static_cast<char *>(std::malloc(cap));
    if (buffer == nullptr) [[unlikely]] {
        std::fclose(f);
        return luaL_error(L, "out of memory");
    }

    size_t len = 0u;
    long line = 0;
    long total_lines = 0;
    bool saw_any = false;
    bool last_was_nl = false;
    bool truncated = false;
    char read_buffer[16384];
    size_t read_count = 0u;

    while ((read_count = std::fread(read_buffer, 1u, sizeof(read_buffer), f)) > 0u) {
        saw_any = true;
        last_was_nl = (read_buffer[read_count - 1u] == '\n');

        /* Fast SIMD skip when entire block is after window or output is already truncated. */
        if (truncated || (line >= offset && line - offset >= limit)) {
            const long nls = static_cast<long>(psi::simd::count_newlines(read_buffer, read_count));
            total_lines += nls;
            line += nls;
            if (read_count < sizeof(read_buffer)) {
                break;
            }
            continue;
        }

        /* Fast SIMD skip when entire block precedes the requested offset. */
        if (line < offset) {
            const long nls = static_cast<long>(psi::simd::count_newlines(read_buffer, read_count));
            if (line + nls < offset) {
                total_lines += nls;
                line += nls;
                if (read_count < sizeof(read_buffer)) {
                    break;
                }
                continue;
            }
        }

        size_t pos = 0u;
        while (pos < read_count) {
            if (truncated || (line >= offset && line - offset >= limit)) {
                const long nls = static_cast<long>(
                    psi::simd::count_newlines(read_buffer + pos, read_count - pos));
                total_lines += nls;
                line += nls;
                break;
            }
            const size_t rel_nl = psi::simd::find_byte(read_buffer + pos, read_count - pos, '\n');
            const bool has_nl = (rel_nl < read_count - pos);
            const size_t span = has_nl ? (rel_nl + 1u) : (read_count - pos);
            if (line >= offset && line - offset < limit && !truncated) {
                size_t want = span;
                if (static_cast<long>(len) >= max_bytes) {
                    truncated = true;
                    want = 0u;
                } else if (want > static_cast<size_t>(max_bytes) - len) {
                    truncated = true;
                    want = static_cast<size_t>(max_bytes) - len;
                }
                if (want > 0u) {
                    if (len + want + 1u > cap) {
                        size_t next_cap = cap;
                        while (len + want + 1u > next_cap) {
                            next_cap *= 2u;
                        }
                        if (static_cast<long>(next_cap) > max_bytes + 1L) {
                            next_cap = static_cast<size_t>(max_bytes) + 1u;
                        }
                        auto *next = static_cast<char *>(std::realloc(buffer, next_cap));
                        if (next == nullptr) [[unlikely]] {
                            std::free(buffer);
                            std::fclose(f);
                            return luaL_error(L, "out of memory");
                        }
                        buffer = next;
                        cap = next_cap;
                    }
                    std::memcpy(buffer + len, read_buffer + pos, want);
                    len += want;
                }
            }
            pos += span;
            if (has_nl) {
                ++total_lines;
                ++line;
            }
        }
        if (read_count < sizeof(read_buffer)) {
            break;
        }
    }

    if (std::ferror(f)) [[unlikely]] {
        std::free(buffer);
        std::fclose(f);
        lua_pushnil(L);
        return 1;
    }
    std::fclose(f);
    if (saw_any && !last_was_nl) {
        ++total_lines;
    }
    while (len > 0u && buffer[len - 1u] == '\n') {
        --len;
    }
    buffer[len] = '\0';

    lua_newtable(L);
    lua_pushlstring(L, buffer, len);
    lua_setfield(L, -2, "text");
    lua_pushinteger(L, total_lines);
    lua_setfield(L, -2, "total_lines");
    lua_pushinteger(L, offset);
    lua_setfield(L, -2, "offset");
    lua_pushinteger(L, limit);
    lua_setfield(L, -2, "limit");
    if (offset < total_lines && limit < total_lines - offset) {
        lua_pushinteger(L, offset + limit);
        lua_setfield(L, -2, "next_offset");
        lua_pushboolean(L, 1);
    } else {
        lua_pushnil(L);
        lua_setfield(L, -2, "next_offset");
        lua_pushboolean(L, truncated ? 1 : 0);
    }
    lua_setfield(L, -2, "truncated");
    lua_pushboolean(L, truncated ? 1 : 0);
    lua_setfield(L, -2, "truncated_bytes");
    std::free(buffer);
    return 1;
}

int lfn_file_write(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    size_t len = 0u;
    const char *content = luaL_checklstring(L, 2, &len);
    if (static_cast<long>(len) > kFileWriteMaxBytes) {
        lua_pushboolean(L, 0);
        return 1;
    }
    FILE *f = std::fopen(path, "wb");
    if (f == nullptr) {
        lua_pushboolean(L, 0);
        return 1;
    }
    if (len > 0u && std::fwrite(content, 1u, len, f) != len) {
        std::fclose(f);
        lua_pushboolean(L, 0);
        return 1;
    }
    if (std::fclose(f) != 0) {
        lua_pushboolean(L, 0);
        return 1;
    }
    lua_pushboolean(L, 1);
    return 1;
}

int file_write_atomic(const char *path, const char *content, size_t len, mode_t mode) {
    static unsigned long atomic_counter = 0u;
    const long pid_l = static_cast<long>(getpid());
    const long ts = static_cast<long>(std::time(nullptr));
    ++atomic_counter;

    char tmp_path[1024];
    if (static_cast<size_t>(std::snprintf(tmp_path, sizeof(tmp_path), "%s.psi-tmp-%ld-%ld-%lu",
            path, pid_l, ts, atomic_counter)) >= sizeof(tmp_path)) {
        return PSI_STATUS_ERROR;
    }

    const int fd = open(tmp_path, O_WRONLY | O_CREAT | O_EXCL, mode);
    if (fd < 0) {
        return PSI_STATUS_ERROR;
    }

    size_t off = 0u;
    while (off < len) {
        const ssize_t n = write(fd, content + off, len - off);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            close(fd);
            unlink(tmp_path);
            return PSI_STATUS_ERROR;
        }
        off += static_cast<size_t>(n);
    }
    if (fsync(fd) != 0 && errno != EINVAL) {
        close(fd);
        unlink(tmp_path);
        return PSI_STATUS_ERROR;
    }
    if (close(fd) != 0) {
        unlink(tmp_path);
        return PSI_STATUS_ERROR;
    }
    if (std::rename(tmp_path, path) != 0) {
        unlink(tmp_path);
        return PSI_STATUS_ERROR;
    }

    const char *slash = std::strrchr(path, '/');
    if (slash != nullptr && slash != path) {
        char dir[1024];
        const size_t dlen = static_cast<size_t>(slash - path);
        if (dlen < sizeof(dir)) {
            std::memcpy(dir, path, dlen);
            dir[dlen] = '\0';
            if (const int dir_fd = open(dir, O_RDONLY); dir_fd >= 0) {
                (void)fsync(dir_fd);
                close(dir_fd);
            }
        }
    } else if (slash == path) {
        if (const int dir_fd = open("/", O_RDONLY); dir_fd >= 0) {
            (void)fsync(dir_fd);
            close(dir_fd);
        }
    }
    return PSI_STATUS_OK;
}

int lfn_atomic_write_impl(lua_State *L, mode_t mode) {
    const char *path = luaL_checkstring(L, 1);
    size_t len = 0u;
    const char *content = luaL_checklstring(L, 2, &len);
    if (static_cast<long>(len) > kFileWriteMaxBytes) {
        lua_pushboolean(L, 0);
        return 1;
    }
    lua_pushboolean(L, file_write_atomic(path, content, len, mode) == PSI_STATUS_OK);
    return 1;
}

int lfn_file_write_secure(lua_State *L) {
    return lfn_atomic_write_impl(L, 0600);
}

int lfn_file_write_atomic(lua_State *L) {
    const mode_t mode = static_cast<mode_t>(luaL_optinteger(L, 3, 0644));
    return lfn_atomic_write_impl(L, mode);
}

constexpr char kFileLockMt[] = "psi.file_lock";

int lfn_file_lock_close(lua_State *L) {
    auto *fd = static_cast<int *>(luaL_checkudata(L, 1, kFileLockMt));
    if (*fd >= 0) {
        close(*fd);
        *fd = -1;
    }
    return 0;
}

int lfn_file_try_lock(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    auto *handle = static_cast<int *>(lua_newuserdata(L, sizeof(int)));
    *handle = -1;
    luaL_setmetatable(L, kFileLockMt);

    int flags = O_RDWR | O_CREAT | O_NONBLOCK;
#ifdef O_NOFOLLOW
    flags |= O_NOFOLLOW;
#endif
#ifdef O_CLOEXEC
    flags |= O_CLOEXEC;
#endif
    const int fd = open(path, flags, 0600);
    if (fd < 0) {
        lua_pushnil(L);
        lua_pushliteral(L, "could not acquire file lock");
        return 2;
    }
    struct stat st{};
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) {
        close(fd);
        lua_pushnil(L);
        lua_pushliteral(L, "could not acquire file lock");
        return 2;
    }
    if (flock(fd, LOCK_EX | LOCK_NB) == 0) {
        *handle = fd;
        return 1;
    }
    const int lock_errno = errno;
    close(fd);
    if (lock_errno == EWOULDBLOCK || lock_errno == EAGAIN) {
        lua_pushnil(L);
        lua_pushliteral(L, "busy");
        return 2;
    }
    lua_pushnil(L);
    lua_pushliteral(L, "could not acquire file lock");
    return 2;
}

int file_append_mode(const char *path, const char *content, size_t len, mode_t mode, bool do_sync) {
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_EXCL, mode);
    if (fd >= 0) {
        (void)fchmod(fd, mode);
    } else if (errno == EEXIST) {
        fd = open(path, O_WRONLY | O_APPEND);
        if (fd < 0) {
            return PSI_STATUS_ERROR;
        }
    } else {
        return PSI_STATUS_ERROR;
    }

    size_t off = 0u;
    while (off < len) {
        const ssize_t n = write(fd, content + off, len - off);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            close(fd);
            return PSI_STATUS_ERROR;
        }
        off += static_cast<size_t>(n);
    }
    if (do_sync && fsync(fd) != 0 && errno != EINVAL) {
        close(fd);
        return PSI_STATUS_ERROR;
    }
    if (close(fd) != 0) {
        return PSI_STATUS_ERROR;
    }
    return PSI_STATUS_OK;
}

int lfn_file_append_impl(lua_State *L, bool do_sync) {
    const char *path = luaL_checkstring(L, 1);
    size_t len = 0u;
    const char *content = luaL_checklstring(L, 2, &len);
    if (static_cast<long>(len) > kFileWriteMaxBytes) {
        lua_pushboolean(L, 0);
        return 1;
    }
    if (lua_gettop(L) >= 3 && !lua_isnil(L, 3)) {
        const mode_t mode = static_cast<mode_t>(luaL_checkinteger(L, 3));
        lua_pushboolean(L, file_append_mode(path, content, len, mode, do_sync) == PSI_STATUS_OK);
        return 1;
    }
    FILE *f = std::fopen(path, "ab");
    if (f == nullptr) {
        lua_pushboolean(L, 0);
        return 1;
    }
    if ((len > 0u && std::fwrite(content, 1u, len, f) != len) || std::fflush(f) != 0) {
        std::fclose(f);
        lua_pushboolean(L, 0);
        return 1;
    }
    if (do_sync) {
        const int fd = fileno(f);
        if (fd >= 0 && fsync(fd) != 0 && errno != EINVAL) {
            std::fclose(f);
            lua_pushboolean(L, 0);
            return 1;
        }
    }
    if (std::fclose(f) != 0) {
        lua_pushboolean(L, 0);
        return 1;
    }
    lua_pushboolean(L, 1);
    return 1;
}

int lfn_file_append(lua_State *L) {
    return lfn_file_append_impl(L, true);
}

int lfn_file_append_nosync(lua_State *L) {
    return lfn_file_append_impl(L, false);
}

int lfn_tempfile_path(lua_State *L) {
    const char *prefix = luaL_optstring(L, 1, "psi-bash-");
    const char *tmpdir = std::getenv("TMPDIR");
    if (tmpdir == nullptr || *tmpdir == '\0') {
        tmpdir = std::getenv("TEMP");
    }
    if (tmpdir == nullptr || *tmpdir == '\0') {
        tmpdir = std::getenv("TMP");
    }
    if (tmpdir == nullptr || *tmpdir == '\0') {
        tmpdir = "/tmp";
    }

    char safe_prefix[64];
    size_t j = 0u;
    for (size_t i = 0u; prefix[i] != '\0' && j + 1u < sizeof(safe_prefix); ++i) {
        const unsigned char ch = static_cast<unsigned char>(prefix[i]);
        if (std::isalnum(ch) || ch == '-' || ch == '_' || ch == '.') {
            safe_prefix[j++] = static_cast<char>(ch);
        }
    }
    if (j == 0u) {
        std::memcpy(safe_prefix, "psi-", 5u);
        j = 4u;
    }
    safe_prefix[j] = '\0';

    char tmpl[1024];
    if (static_cast<size_t>(std::snprintf(
            tmpl, sizeof(tmpl), "%s/%sXXXXXX", tmpdir, safe_prefix)) >= sizeof(tmpl)) {
        lua_pushnil(L);
        return 1;
    }
    const int fd = mkstemp(tmpl);
    if (fd < 0) {
        lua_pushnil(L);
        return 1;
    }
    (void)fchmod(fd, 0600);
    if (close(fd) != 0) {
        unlink(tmpl);
        lua_pushnil(L);
        return 1;
    }
    lua_pushstring(L, tmpl);
    return 1;
}

void push_heap_string(lua_State *L, char *s) {
    if (s != nullptr) {
        lua_pushstring(L, s);
        std::free(s);
    } else {
        lua_pushnil(L);
    }
}

int lfn_current_date(lua_State *L) {
    push_heap_string(L, current_date());
    return 1;
}

int lfn_cwd(lua_State *L) {
    push_heap_string(L, current_cwd());
    return 1;
}

int lfn_parent_directory(lua_State *L) {
    push_heap_string(L, parent_directory(luaL_checkstring(L, 1)));
    return 1;
}

int lfn_path_join(lua_State *L) {
    const char *base = luaL_checkstring(L, 1);
    const char *name = luaL_checkstring(L, 2);
    push_heap_string(L, path_join(base, name));
    return 1;
}

int lfn_path_expand(lua_State *L) {
    push_heap_string(L, expand_path(luaL_checkstring(L, 1)));
    return 1;
}

int lfn_path_resolve(lua_State *L) {
    push_heap_string(L, resolve_path(luaL_checkstring(L, 1)));
    return 1;
}

int lfn_path_realpath(lua_State *L) {
    push_heap_string(L, canonical_realpath(luaL_checkstring(L, 1)));
    return 1;
}

int lfn_file_exists(lua_State *L) {
    lua_pushboolean(L, file_exists(luaL_checkstring(L, 1)) ? 1 : 0);
    return 1;
}

int lfn_file_type(lua_State *L) {
    const char *kind = file_type_name(luaL_checkstring(L, 1));
    if (kind == nullptr) {
        lua_pushnil(L);
    } else {
        lua_pushstring(L, kind);
    }
    return 1;
}

int lfn_file_mode(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    struct stat st{};
    if (stat(path, &st) != 0) {
        lua_pushnil(L);
    } else {
        lua_pushinteger(L, static_cast<lua_Integer>(st.st_mode & 0777));
    }
    return 1;
}

int lfn_file_chmod(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    const long mode = static_cast<long>(luaL_checkinteger(L, 2));
    lua_pushboolean(L, chmod(path, static_cast<mode_t>(mode & 0777)) == 0 ? 1 : 0);
    return 1;
}

int lfn_list_dir(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    DIR *dir = opendir(path);
    if (dir == nullptr) {
        lua_pushnil(L);
        return 1;
    }
    lua_newtable(L);
    int i = 1;
    struct dirent *entry = nullptr;
    while ((entry = readdir(dir)) != nullptr) {
        if (std::strcmp(entry->d_name, ".") == 0 || std::strcmp(entry->d_name, "..") == 0) {
            continue;
        }
        lua_pushstring(L, entry->d_name);
        lua_rawseti(L, -2, i++);
    }
    closedir(dir);
    psi::json::mark_array(L);
    return 1;
}

int lfn_mkdir_p(lua_State *L) {
    lua_pushboolean(L, mkdir_p(luaL_checkstring(L, 1)) == PSI_STATUS_OK ? 1 : 0);
    return 1;
}

int lfn_mkdir_parent(lua_State *L) {
    lua_pushboolean(L, mkdir_parent(luaL_checkstring(L, 1)) == PSI_STATUS_OK ? 1 : 0);
    return 1;
}

void process_progress_cb(void *userdata, const char *chunk, size_t len) {
    auto *host = static_cast<psi_host_context *>(userdata);
    if (host == nullptr || host->active_observer == nullptr ||
        host->active_observer->on_tool_progress == nullptr) {
        return;
    }
    host->active_observer->on_tool_progress(
        host->active_observer->userdata, host->active_tool_id, chunk, len);
}

int lfn_tool_progress(lua_State *L) {
    const char *tool_id = luaL_optstring(L, 1, nullptr);
    size_t chunk_len = 0u;
    const char *chunk = lua_type(L, 2) == LUA_TSTRING ? lua_tolstring(L, 2, &chunk_len) : nullptr;
    if (chunk == nullptr || chunk_len == 0u) {
        return 0;
    }

    psi_host_context *host = PSI_VM_HOST(L);
    if (host != nullptr && host->active_observer != nullptr &&
        host->active_observer->on_tool_progress != nullptr) {
        host->active_observer->on_tool_progress(
            host->active_observer->userdata, tool_id, chunk, chunk_len);
        return 0;
    }

    const psi_vm *vm = host != nullptr ? host->vm : nullptr;
    if (vm != nullptr) {
        invoke_registry_callback2(L, vm->tui_tool_progress_callback_ref,
            "psi.tui_set_tool_progress_handler", tool_id != nullptr ? tool_id : "",
            tool_id != nullptr ? std::strlen(tool_id) : 0u, chunk, chunk_len);
    }
    return 0;
}

char **argv_from_table(lua_State *L, int idx, int *argc_out) {
    luaL_checktype(L, idx, LUA_TTABLE);
    const lua_Integer n = static_cast<lua_Integer>(lua_rawlen(L, idx));
    if (n <= 0) {
        return nullptr;
    }
    for (lua_Integer i = 1; i <= n; ++i) {
        lua_rawgeti(L, idx, i);
        const int t = lua_type(L, -1);
        lua_pop(L, 1);
        if (t != LUA_TSTRING && t != LUA_TNUMBER) {
            return nullptr;
        }
    }
    auto **argv = static_cast<char **>(std::calloc(static_cast<size_t>(n) + 1u, sizeof(char *)));
    if (argv == nullptr) [[unlikely]] {
        return nullptr;
    }
    for (lua_Integer i = 1; i <= n; ++i) {
        lua_rawgeti(L, idx, i);
        const char *value = lua_tostring(L, -1);
        argv[i - 1] = value != nullptr ? psi_strdup(value) : nullptr;
        lua_pop(L, 1);
        if (argv[i - 1] == nullptr) [[unlikely]] {
            for (lua_Integer j = 0; j < i - 1; ++j) {
                std::free(argv[j]);
            }
            std::free(argv);
            return nullptr;
        }
    }
    argv[n] = nullptr;
    if (argc_out != nullptr) {
        *argc_out = static_cast<int>(n);
    }
    return argv;
}

void argv_free(char **argv) noexcept {
    if (argv == nullptr) {
        return;
    }
    for (int i = 0; argv[i] != nullptr; ++i) {
        std::free(argv[i]);
    }
    std::free(argv);
}

void push_process_result(lua_State *L, const char *output, int exit_status, int truncated) {
    lua_newtable(L);
    lua_pushstring(L, output != nullptr ? output : "");
    lua_setfield(L, -2, "output");
    lua_pushinteger(L, static_cast<lua_Integer>(exit_status));
    lua_setfield(L, -2, "status");
    lua_pushboolean(L, truncated != 0 ? 1 : 0);
    lua_setfield(L, -2, "truncated");
}

int lfn_process_run(lua_State *L) {
    const char *command = luaL_checkstring(L, 1);
    char *output = nullptr;
    int status = -1;
    int truncated = 0;
    psi_host_context *host = PSI_VM_HOST(L);
    psi_process_progress_cb on_chunk = nullptr;
    void *on_chunk_userdata = nullptr;

    if (host != nullptr && host->active_observer != nullptr &&
        host->active_observer->on_tool_progress != nullptr) {
        on_chunk = process_progress_cb;
        on_chunk_userdata = host;
    }

    if (psi_process_run_shell(command, &output, &status, &truncated, on_chunk, on_chunk_userdata,
            host != nullptr ? host->abort_signal : nullptr) != PSI_STATUS_OK) {
        std::free(output);
        return luaL_error(L, "failed to run shell command");
    }
    push_process_result(L, output, status, truncated);
    std::free(output);
    return 1;
}

int lfn_process_run_argv(lua_State *L) {
    const psi_host_context *host = PSI_VM_HOST(L);
    int argc = 0;
    char **argv = argv_from_table(L, 1, &argc);
    if (argv == nullptr || argc <= 0) {
        argv_free(argv);
        push_process_result(L, "invalid argv", -1, 0);
        return 1;
    }
    char *output = nullptr;
    int exit_status = -1;
    int truncated = 0;
    const int status = psi_process_run_argv(
        argv, &output, &exit_status, &truncated, host != nullptr ? host->abort_signal : nullptr);
    argv_free(argv);
    push_process_result(
        L, (status == PSI_STATUS_OK && output != nullptr) ? output : "", exit_status, truncated);
    std::free(output);
    return 1;
}

constexpr char kProcessHandleMt[] = "psi.process_handle";

psi_process_handle **process_ud_check(lua_State *L, int idx) {
    return static_cast<psi_process_handle **>(luaL_checkudata(L, idx, kProcessHandleMt));
}

int lfn_process_gc(lua_State *L) {
    psi_process_handle **ud = process_ud_check(L, 1);
    if (*ud != nullptr) {
        char *out = nullptr;
        int ex = -1;
        int tr = 0;
        psi_process_terminate(*ud);
        psi_process_finish(*ud, &out, &ex, &tr);
        std::free(out);
        *ud = nullptr;
    }
    return 0;
}

int lfn_process_begin(lua_State *L) {
    const char *command = luaL_checkstring(L, 1);
    const psi_host_context *host = PSI_VM_HOST(L);
    psi_process_handle *h = nullptr;
    if (psi_process_begin(command, host != nullptr ? host->abort_signal : nullptr, &h) !=
            PSI_STATUS_OK ||
        h == nullptr) {
        lua_pushnil(L);
        lua_pushliteral(L, "failed to spawn shell");
        return 2;
    }
    auto **ud =
        static_cast<psi_process_handle **>(lua_newuserdata(L, sizeof(psi_process_handle *)));
    *ud = h;
    luaL_setmetatable(L, kProcessHandleMt);
    return 1;
}

int lfn_process_begin_argv(lua_State *L) {
    const psi_host_context *host = PSI_VM_HOST(L);
    int argc = 0;
    char **argv = argv_from_table(L, 1, &argc);
    if (argv == nullptr || argc <= 0) {
        argv_free(argv);
        lua_pushnil(L);
        lua_pushliteral(L, "invalid argv");
        return 2;
    }
    psi_process_handle *h = nullptr;
    const int status =
        psi_process_begin_argv(argv, host != nullptr ? host->abort_signal : nullptr, &h);
    argv_free(argv);
    if (status != PSI_STATUS_OK || h == nullptr) {
        lua_pushnil(L);
        lua_pushliteral(L, "failed to spawn process");
        return 2;
    }
    auto **ud =
        static_cast<psi_process_handle **>(lua_newuserdata(L, sizeof(psi_process_handle *)));
    *ud = h;
    luaL_setmetatable(L, kProcessHandleMt);
    return 1;
}

#if PSI_ENABLE_MCP
int lfn_process_begin_stdio_argv(lua_State *L) {
    const psi_host_context *host = PSI_VM_HOST(L);
    int argc = 0;
    char **argv = argv_from_table(L, 1, &argc);
    if (argv == nullptr || argc <= 0) {
        argv_free(argv);
        lua_pushnil(L);
        lua_pushliteral(L, "invalid argv");
        return 2;
    }
    char **env_pairs = nullptr;
    int env_count = 0;
    if (lua_istable(L, 2)) {
        env_pairs = argv_from_table(L, 2, &env_count);
    }
    psi_process_handle *h = nullptr;
    const int status =
        psi_process_begin_stdio_argv(argv, const_cast<const char *const *>(env_pairs), env_count,
            host != nullptr ? host->abort_signal : nullptr, &h);
    argv_free(argv);
    argv_free(env_pairs);
    if (status != PSI_STATUS_OK || h == nullptr) {
        lua_pushnil(L);
        lua_pushliteral(L, "failed to spawn stdio process");
        return 2;
    }
    auto **ud =
        static_cast<psi_process_handle **>(lua_newuserdata(L, sizeof(psi_process_handle *)));
    *ud = h;
    luaL_setmetatable(L, kProcessHandleMt);
    return 1;
}

int lfn_process_write(lua_State *L) {
    psi_process_handle **ud = process_ud_check(L, 1);
    if (*ud == nullptr) {
        lua_pushnil(L);
        lua_pushliteral(L, "process_write: handle already finished");
        return 2;
    }
    size_t data_len = 0u;
    const char *data = luaL_checklstring(L, 2, &data_len);
    if (psi_process_write(*ud, data, data_len) != PSI_STATUS_OK) {
        lua_pushnil(L);
        lua_pushliteral(L, "process_write failed");
        return 2;
    }
    lua_pushboolean(L, 1);
    return 1;
}

int lfn_process_try_write(lua_State *L) {
    psi_process_handle **ud = process_ud_check(L, 1);
    if (*ud == nullptr) {
        lua_pushnil(L);
        lua_pushliteral(L, "process_try_write: handle already finished");
        return 2;
    }
    size_t data_len = 0u;
    const char *data = luaL_checklstring(L, 2, &data_len);
    size_t written = 0u;
    if (psi_process_try_write(*ud, data, data_len, &written) != PSI_STATUS_OK) {
        lua_pushnil(L);
        lua_pushliteral(L, "process_try_write failed");
        return 2;
    }
    lua_pushinteger(L, static_cast<lua_Integer>(written));
    return 1;
}

int lfn_process_close_stdin(lua_State *L) {
    psi_process_handle **ud = process_ud_check(L, 1);
    if (*ud == nullptr) {
        lua_pushboolean(L, 1);
        return 1;
    }
    if (psi_process_close_stdin(*ud) != PSI_STATUS_OK) {
        lua_pushnil(L);
        lua_pushliteral(L, "process_close_stdin failed");
        return 2;
    }
    lua_pushboolean(L, 1);
    return 1;
}

int lfn_process_terminate(lua_State *L) {
    psi_process_handle **ud = process_ud_check(L, 1);
    if (*ud == nullptr) {
        lua_pushboolean(L, 1);
        return 1;
    }
    if (psi_process_terminate(*ud) != PSI_STATUS_OK) {
        lua_pushnil(L);
        lua_pushliteral(L, "process_terminate failed");
        return 2;
    }
    lua_pushboolean(L, 1);
    return 1;
}
#endif

int lfn_process_poll(lua_State *L) {
    psi_process_handle **ud = process_ud_check(L, 1);
    if (*ud == nullptr) [[unlikely]] {
        return luaL_error(L, "process_poll: handle already finished");
    }
    const int timeout_ms = static_cast<int>(luaL_optinteger(L, 2, 0));
    char *chunk = nullptr;
    size_t chunk_len = 0u;
    const int result = psi_process_poll(*ud, timeout_ms, &chunk, &chunk_len);
    if (result == 1 && chunk != nullptr) {
        lua_pushlstring(L, chunk, chunk_len);
        std::free(chunk);
    } else {
        lua_pushnil(L);
    }
    lua_pushboolean(L, (result == 2 || result < 0) ? 1 : 0);
    return 2;
}

int lfn_process_finish(lua_State *L) {
    psi_process_handle **ud = process_ud_check(L, 1);
    psi_process_handle *h = *ud;
    if (h == nullptr) {
        push_process_result(L, "", -1, 0);
        return 1;
    }
    *ud = nullptr;
    char *output = nullptr;
    int status = -1;
    int truncated = 0;
    if (psi_process_finish(h, &output, &status, &truncated) != PSI_STATUS_OK) [[unlikely]] {
        std::free(output);
        return luaL_error(L, "process_finish failed");
    }
    push_process_result(L, output, status, truncated);
    std::free(output);
    return 1;
}

int lfn_session_append(lua_State *L) {
    const char *role = luaL_checkstring(L, 1);
    const char *text = luaL_checkstring(L, 2);
    const char *data = (lua_type(L, 3) == LUA_TSTRING) ? lua_tostring(L, 3) : nullptr;
    const lua_Integer estimate_arg = (lua_type(L, 4) == LUA_TNUMBER) ? lua_tointeger(L, 4) : -1;
    psi_host_context *host = PSI_VM_HOST(L);
    psi_session *s = host != nullptr ? host->session : nullptr;
    if (s == nullptr) {
        lua_pushboolean(L, 0);
        return 1;
    }
    const int status = (estimate_arg >= 0) ?
        psi_session_append_with_data_and_estimate(
            s, psi_session_role_from_name(role), text, data, static_cast<size_t>(estimate_arg)) :
        psi_session_append_with_data(s, psi_session_role_from_name(role), text, data);
    lua_pushboolean(L, status == PSI_STATUS_OK ? 1 : 0);
    return 1;
}

using SessionSetFn = int (*)(psi_session *, const char *);

int session_set_impl(lua_State *L, SessionSetFn fn) {
    psi_host_context *host = PSI_VM_HOST(L);
    psi_session *s = host != nullptr ? host->session : nullptr;
    const char *val = (lua_type(L, 1) == LUA_TSTRING) ? lua_tostring(L, 1) : nullptr;
    if (s == nullptr) {
        lua_pushboolean(L, 0);
        return 1;
    }
    lua_pushboolean(L, fn(s, val) == PSI_STATUS_OK ? 1 : 0);
    return 1;
}

int lfn_session_set_id(lua_State *L) {
    return session_set_impl(L, psi_session_set_id);
}

int lfn_session_set_path(lua_State *L) {
    return session_set_impl(L, psi_session_set_path);
}

int lfn_session_set_parent_id(lua_State *L) {
    return session_set_impl(L, psi_session_set_parent_id);
}

int session_get_string(lua_State *L, const char *val) {
    if (val == nullptr) {
        lua_pushnil(L);
    } else {
        lua_pushstring(L, val);
    }
    return 1;
}

int lfn_session_path(lua_State *L) {
    const psi_host_context *host = PSI_VM_HOST(L);
    return session_get_string(
        L, (host != nullptr && host->session != nullptr) ? host->session->path : nullptr);
}

int lfn_session_parent_id(lua_State *L) {
    const psi_host_context *host = PSI_VM_HOST(L);
    return session_get_string(
        L, (host != nullptr && host->session != nullptr) ? host->session->parent_id : nullptr);
}

int lfn_session_id(lua_State *L) {
    const psi_host_context *host = PSI_VM_HOST(L);
    return session_get_string(
        L, (host != nullptr && host->session != nullptr) ? host->session->id : nullptr);
}

int collect_headers(lua_State *L, int idx, char ***out, size_t *out_count) {
    idx = lua_absindex(L, idx);
    const lua_Integer len = static_cast<lua_Integer>(lua_rawlen(L, idx));
    if (len <= 0) {
        *out = nullptr;
        *out_count = 0u;
        return 0;
    }
    auto **headers = static_cast<char **>(std::malloc(sizeof(char *) * static_cast<size_t>(len)));
    if (headers == nullptr) [[unlikely]] {
        return -1;
    }
    for (lua_Integer i = 1; i <= len; ++i) {
        lua_rawgeti(L, idx, i);
        const char *value = lua_tostring(L, -1);
        headers[i - 1] = value != nullptr ? psi_strdup(value) : psi_strdup("");
        lua_pop(L, 1);
    }
    *out = headers;
    *out_count = static_cast<size_t>(len);
    return 0;
}

void free_headers(char **headers, size_t count) noexcept {
    if (headers == nullptr) {
        return;
    }
    for (size_t i = 0u; i < count; ++i) {
        std::free(headers[i]);
    }
    std::free(headers);
}

constexpr char kHttpStreamMt[] = "psi.http_stream";

struct HttpStreamUd {
    psi_http_stream *stream;
};

HttpStreamUd *http_stream_ud_check(lua_State *L, int idx) {
    return static_cast<HttpStreamUd *>(luaL_checkudata(L, idx, kHttpStreamMt));
}

int lfn_http_stream_gc(lua_State *L) {
    HttpStreamUd *ud = http_stream_ud_check(L, 1);
    psi_http_stream_finish_owned(&ud->stream, nullptr);
    return 0;
}

int lfn_http_stream_begin(lua_State *L) {
    const char *url = luaL_checkstring(L, 1);
    luaL_checktype(L, 2, LUA_TTABLE);
    size_t body_len = 0u;
    const char *body = luaL_checklstring(L, 3, &body_len);

    char **headers = nullptr;
    size_t header_count = 0u;
    if (collect_headers(L, 2, &headers, &header_count) != 0) [[unlikely]] {
        return luaL_error(L, "failed to collect headers");
    }

    const psi_host_context *host = PSI_VM_HOST(L);
    psi_http_stream *h = nullptr;
    const int status = psi_http_stream_begin(url, const_cast<const char *const *>(headers),
        header_count, body, body_len, host != nullptr ? host->abort_signal : nullptr, &h);
    free_headers(headers, header_count);

    if (status != PSI_STATUS_OK || h == nullptr) {
        lua_pushnil(L);
        lua_pushliteral(L, "failed to start http stream");
        return 2;
    }
    auto *ud = static_cast<HttpStreamUd *>(lua_newuserdata(L, sizeof(HttpStreamUd)));
    ud->stream = h;
    luaL_setmetatable(L, kHttpStreamMt);
    return 1;
}

int lfn_http_stream_poll(lua_State *L) {
    HttpStreamUd *ud = http_stream_ud_check(L, 1);
    if (ud->stream == nullptr) [[unlikely]] {
        return luaL_error(L, "http_stream_poll: handle already finished");
    }
    const int timeout_ms = static_cast<int>(luaL_optinteger(L, 2, 0));
    char *chunk = nullptr;
    size_t chunk_len = 0u;
    const int result = psi_http_stream_poll(ud->stream, timeout_ms, &chunk, &chunk_len);
    if (result == 1 && chunk != nullptr) {
        lua_pushlstring(L, chunk, chunk_len);
        std::free(chunk);
    } else {
        lua_pushnil(L);
    }
    lua_pushboolean(L, result == 2 ? 1 : 0);
    return 2;
}

int lfn_http_stream_finish(lua_State *L) {
    HttpStreamUd *ud = http_stream_ud_check(L, 1);
    char *error_message = nullptr;
    const long status = psi_http_stream_finish_owned(&ud->stream, &error_message);
    lua_pushinteger(L, static_cast<lua_Integer>(status));
    if (status < 0 && error_message != nullptr) {
        lua_pushstring(L, error_message);
        std::free(error_message);
        return 2;
    }
    return 1;
}

int http_request_impl(lua_State *L, const char *url, const char *body, size_t body_len) {
    char **headers = nullptr;
    size_t header_count = 0u;
    if (collect_headers(L, 2, &headers, &header_count) != 0) [[unlikely]] {
        return luaL_error(L, "failed to collect headers");
    }
    const psi_host_context *host = PSI_VM_HOST(L);
    long status_code = 0L;
    char *response = nullptr;
    size_t response_len = 0u;
    char *error_message = nullptr;
    const int status = psi_http_post(url, const_cast<const char *const *>(headers), header_count,
        body, body_len, host != nullptr ? host->abort_signal : nullptr, &status_code, &response,
        &response_len, &error_message);
    free_headers(headers, header_count);

    if (status != PSI_STATUS_OK) {
        std::free(response);
        lua_pushnil(L);
        lua_pushstring(L, error_message != nullptr ? error_message : "http request failed");
        std::free(error_message);
        return 2;
    }
    lua_pushinteger(L, status_code);
    if (response != nullptr) {
        lua_pushlstring(L, response, response_len);
    } else {
        lua_pushliteral(L, "");
    }
    std::free(response);
    return 2;
}

int lfn_http_post(lua_State *L) {
    const char *url = luaL_checkstring(L, 1);
    luaL_checktype(L, 2, LUA_TTABLE);
    size_t body_len = 0u;
    const char *body = luaL_checklstring(L, 3, &body_len);
    return http_request_impl(L, url, body, body_len);
}

int lfn_http_get(lua_State *L) {
    const char *url = luaL_checkstring(L, 1);
    luaL_checktype(L, 2, LUA_TTABLE);
    return http_request_impl(L, url, nullptr, 0u);
}

int lfn_is_aborted(lua_State *L) {
    const psi_host_context *host = PSI_VM_HOST(L);
    lua_pushboolean(
        L, (host != nullptr && psi_abort_signal_is_triggered(host->abort_signal)) ? 1 : 0);
    return 1;
}

int lfn_abort_trigger(lua_State *L) {
    psi_host_context *host = PSI_VM_HOST(L);
    if (host != nullptr) {
        psi_abort_signal_trigger(host->abort_signal);
    }
    return 0;
}

int lfn_abort_reset(lua_State *L) {
    psi_host_context *host = PSI_VM_HOST(L);
    if (host != nullptr) {
        psi_abort_signal_reset(host->abort_signal);
    }
    return 0;
}

int lfn_set_usage(lua_State *L) {
    psi_host_context *host = PSI_VM_HOST(L);
    if (host == nullptr) {
        return 0;
    }
    host->usage.input = static_cast<long>(luaL_optinteger(L, 1, 0));
    host->usage.output = static_cast<long>(luaL_optinteger(L, 2, 0));
    host->usage.cache_read = static_cast<long>(luaL_optinteger(L, 3, 0));
    host->usage.cache_write = static_cast<long>(luaL_optinteger(L, 4, 0));
    host->usage.total = static_cast<long>(luaL_optinteger(L, 5, 0));
    host->usage.context_window = static_cast<long>(luaL_optinteger(L, 6, 0));
    return 0;
}

/* Binary search over sorted embedded tables (O(log N), zero heap). */
const psi_embedded_data *embedded_find(
    const psi_embedded_data *table, size_t count, const char *name) noexcept {
    size_t lo = 0u;
    size_t hi = count;
    while (lo < hi) {
        const size_t mid = lo + (hi - lo) / 2u;
        const int cmp = std::strcmp(table[mid].name, name);
        if (cmp < 0) {
            lo = mid + 1u;
        } else if (cmp > 0) {
            hi = mid;
        } else {
            return &table[mid];
        }
    }
    return nullptr;
}

int lookup_embedded(lua_State *L, const psi_embedded_data *table, size_t count) {
    const char *name = luaL_checkstring(L, 1);
    const psi_embedded_data *e = embedded_find(table, count, name);
    if (e == nullptr || e->data == nullptr) {
        lua_pushnil(L);
        return 1;
    }
    lua_pushexternalstring(L, reinterpret_cast<const char *>(e->data), e->len, nullptr, nullptr);
    return 1;
}

int list_embedded_names(lua_State *L, const psi_embedded_data *table, size_t count) {
    lua_createtable(L, static_cast<int>(count), 0);
    for (size_t i = 0u; i < count; ++i) {
        lua_pushstring(L, table[i].name);
        lua_rawseti(L, -2, static_cast<lua_Integer>(i + 1u));
    }
    return 1;
}

int lfn_embedded_doc(lua_State *L) {
    return lookup_embedded(L, psi_embedded_docs_table, psi_embedded_docs_count);
}

int lfn_embedded_doc_names(lua_State *L) {
    return list_embedded_names(L, psi_embedded_docs_table, psi_embedded_docs_count);
}

int lfn_embedded_source(lua_State *L) {
    return lookup_embedded(L, psi_embedded_lua_table, psi_embedded_lua_count);
}

int lfn_embedded_source_names(lua_State *L) {
    return list_embedded_names(L, psi_embedded_lua_table, psi_embedded_lua_count);
}

int lfn_session_clear(lua_State *L) {
    psi_host_context *host = PSI_VM_HOST(L);
    psi_session *s = host != nullptr ? host->session : nullptr;
    if (s == nullptr) {
        lua_pushboolean(L, 0);
        return 1;
    }
    lua_pushboolean(L, psi_session_clear(s) == PSI_STATUS_OK ? 1 : 0);
    return 1;
}

int lfn_session_messages(lua_State *L) {
    const psi_host_context *host = PSI_VM_HOST(L);
    const psi_session *s = host != nullptr ? host->session : nullptr;
    lua_createtable(L, s != nullptr ? static_cast<int>(s->count) : 0, 0);
    psi::json::mark_array(L);
    if (s == nullptr) {
        return 1;
    }
    for (size_t i = 0u; i < s->count; ++i) {
        lua_createtable(L, 0, 3);
        lua_pushstring(L, psi_message_role_name(s->messages[i].role));
        lua_setfield(L, -2, "role");
        lua_pushstring(L, s->messages[i].text != nullptr ? s->messages[i].text : "");
        lua_setfield(L, -2, "text");
        if (s->messages[i].data_json != nullptr) {
            lua_pushstring(L, s->messages[i].data_json);
            lua_setfield(L, -2, "data");
        }
        lua_rawseti(L, -2, static_cast<lua_Integer>(i + 1u));
    }
    return 1;
}

int lfn_session_messages_from(lua_State *L) {
    const psi_host_context *host = PSI_VM_HOST(L);
    const psi_session *s = host != nullptr ? host->session : nullptr;
    lua_Integer start_arg = luaL_optinteger(L, 1, 1);
    lua_newtable(L);
    psi::json::mark_array(L);
    if (s == nullptr) {
        return 1;
    }
    if (start_arg < 1) {
        start_arg = 1;
    }
    const size_t start = static_cast<size_t>(start_arg - 1);
    if (start >= s->count) {
        return 1;
    }
    lua_Integer out_index = 1;
    for (size_t i = start; i < s->count; ++i) {
        lua_createtable(L, 0, 3);
        lua_pushstring(L, psi_message_role_name(s->messages[i].role));
        lua_setfield(L, -2, "role");
        lua_pushstring(L, s->messages[i].text != nullptr ? s->messages[i].text : "");
        lua_setfield(L, -2, "text");
        if (s->messages[i].data_json != nullptr) {
            lua_pushstring(L, s->messages[i].data_json);
            lua_setfield(L, -2, "data");
        }
        lua_rawseti(L, -2, out_index++);
    }
    return 1;
}

int lfn_session_token_estimate_from(lua_State *L) {
    const psi_host_context *host = PSI_VM_HOST(L);
    const psi_session *s = host != nullptr ? host->session : nullptr;
    lua_Integer start_arg = luaL_optinteger(L, 1, 1);
    if (s == nullptr) {
        lua_pushinteger(L, 0);
        return 1;
    }
    if (start_arg < 1) {
        start_arg = 1;
    }
    lua_pushinteger(L,
        static_cast<lua_Integer>(
            psi_session_token_estimate_from(s, static_cast<size_t>(start_arg))));
    return 1;
}

int lfn_session_keep_recent_by_tokens(lua_State *L) {
    const psi_host_context *host = PSI_VM_HOST(L);
    const psi_session *s = host != nullptr ? host->session : nullptr;
    const lua_Integer target_arg = luaL_optinteger(L, 1, 0);
    if (s == nullptr) {
        lua_pushinteger(L, 0);
        return 1;
    }
    const size_t target = target_arg < 0 ? 0u : static_cast<size_t>(target_arg);
    lua_pushinteger(L, static_cast<lua_Integer>(psi_session_keep_recent_by_tokens(s, target)));
    return 1;
}

int lfn_runtime_info(lua_State *L) {
    const psi_host_context *host = PSI_VM_HOST(L);
    char *date = current_date();
    char *cwd = current_cwd();
    if (date == nullptr || cwd == nullptr) [[unlikely]] {
        std::free(date);
        std::free(cwd);
        return luaL_error(L, "failed to collect runtime info");
    }

    lua_createtable(L, 0, 14);
    lua_pushliteral(L, PSI_VERSION);
    lua_setfield(L, -2, "version");
    lua_pushliteral(L, PSI_GIT_COMMIT);
    lua_setfield(L, -2, "git-commit");
    if (host != nullptr && host->vm != nullptr && host->vm->boot_file != nullptr) {
        lua_pushstring(L, host->vm->boot_file);
    } else {
        lua_pushnil(L);
    }
    lua_setfield(L, -2, "boot-file");
    lua_pushstring(L, date);
    lua_setfield(L, -2, "current-date");
    lua_pushstring(L, cwd);
    lua_setfield(L, -2, "current-working-directory");
    lua_pushboolean(L, PSI_ENABLE_ANSI ? 1 : 0);
    lua_setfield(L, -2, "ansi");
    lua_pushboolean(L, (PSI_ENABLE_ANSI && PSI_ENABLE_COLOR) ? 1 : 0);
    lua_setfield(L, -2, "color");
    lua_pushboolean(L, PSI_ENABLE_MCP ? 1 : 0);
    lua_setfield(L, -2, "mcp");
    lua_pushboolean(L, PSI_ENABLE_REPL_EDITLINE ? 1 : 0);
    lua_setfield(L, -2, "repl-editline");
    lua_pushboolean(L, PSI_ENABLE_TUI ? 1 : 0);
    lua_setfield(L, -2, "tui");
    lua_pushboolean(L, 1);
    lua_setfield(L, -2, "ghostty-vt");

    const psi_session *s = host != nullptr ? host->session : nullptr;
    lua_pushinteger(L, s != nullptr ? static_cast<lua_Integer>(s->count) : 0);
    lua_setfield(L, -2, "session-message-count");

    lua_newtable(L);
    psi::json::mark_array(L);
    lua_Integer next_idx = 1;
    lua_getglobal(L, "psi");
    if (lua_type(L, -1) == LUA_TTABLE) {
        lua_pushnil(L);
        while (lua_next(L, -2) != 0) {
            if (lua_type(L, -2) == LUA_TSTRING && lua_type(L, -1) == LUA_TFUNCTION) {
                lua_pushvalue(L, -2);
                lua_rawseti(L, -5, next_idx++);
            }
            lua_pop(L, 1);
        }
    }
    lua_pop(L, 1);
    lua_setfield(L, -2, "primitives");

    std::free(date);
    std::free(cwd);
    return 1;
}

int lfn_readline(lua_State *L) {
    const char *prompt = lua_type(L, 1) == LUA_TSTRING ? lua_tostring(L, 1) : "";
    auto line = psi::repl::readline(prompt);
    if (!line.has_value()) {
        lua_pushnil(L);
        return 1;
    }
    lua_pushlstring(L, line->data(), line->size());
    return 1;
}

int lfn_add_history(lua_State *L) {
    const char *line = lua_type(L, 1) == LUA_TSTRING ? lua_tostring(L, 1) : nullptr;
    psi::repl::add_history(line);
    return 0;
}

#if PSI_ENABLE_TUI

int lfn_tui_size(lua_State *L) {
    require_tui(L);
    struct winsize ws{};
    int height = kTuiDefaultHeight;
    int width = kTuiDefaultWidth;
    if (ioctl(STDIN_FILENO, TIOCGWINSZ, &ws) == 0) {
        if (ws.ws_col > 0) {
            width = static_cast<int>(ws.ws_col);
        }
        if (ws.ws_row > 0) {
            height = static_cast<int>(ws.ws_row);
        }
    }
    lua_createtable(L, 0, 2);
    lua_pushinteger(L, width);
    lua_setfield(L, -2, "width");
    lua_pushinteger(L, height);
    lua_setfield(L, -2, "height");
    return 1;
}

size_t tui_scan_paste_chunk(size_t start) noexcept {
    size_t cursor = start;
    while (cursor < g_tui_input_len) {
        const unsigned char b = g_tui_input_buf[cursor];
        if ((b >= 0x20u && b <= 0x7eu) || b == '\r' || b == '\n' || b == '\t') {
            ++cursor;
        } else if (b >= 0xc2u) {
            const size_t tail = tui_utf8_tail_len(b);
            if (tail == 0u || cursor + 1u + tail > g_tui_input_len) {
                break;
            }
            for (size_t k = 1u; k <= tail; ++k) {
                if ((static_cast<unsigned int>(g_tui_input_buf[cursor + k]) & 0xc0u) != 0x80u) {
                    return cursor;
                }
            }
            cursor += 1u + tail;
        } else {
            break;
        }
    }
    return cursor;
}

int lfn_tui_poll_key(lua_State *L) {
    require_tui(L);
    lua_Integer timeout_ms = luaL_optinteger(L, 1, kTuiPollInfiniteMs);
    if (timeout_ms < kTuiPollInfiniteMs) {
        timeout_ms = kTuiPollInfiniteMs;
    }
    if (timeout_ms > kTuiPollMaxMs) {
        timeout_ms = kTuiPollMaxMs;
    }
    if (g_tui_in_paste && !g_tui_discard_escape_final) {
        if (!tui_fill_input(static_cast<int>(timeout_ms))) {
            lua_pushnil(L);
            return 1;
        }
        const size_t start = g_tui_input_pos;
        const size_t cursor = tui_scan_paste_chunk(start);
        if (cursor > start) {
            g_tui_input_pos = cursor;
            lua_createtable(L, 0, 2);
            lua_pushliteral(L, "text");
            lua_setfield(L, -2, "key");
            lua_pushlstring(
                L, reinterpret_cast<const char *>(g_tui_input_buf + start), cursor - start);
            lua_setfield(L, -2, "text");
            return 1;
        }
    }

    const int ch = tui_read_byte(static_cast<int>(timeout_ms));
    if (ch < 0) {
        lua_pushnil(L);
        return 1;
    }
    TuiKeyEvent event{};
    if (!tui_normalize_key(ch, &event)) {
        lua_pushnil(L);
        return 1;
    }
    if (std::strcmp(event.key_name, "paste-start") == 0) {
        g_tui_in_paste = true;
    } else if (std::strcmp(event.key_name, "paste-end") == 0) {
        g_tui_in_paste = false;
    }

    lua_createtable(L, 0, 2);
    lua_pushstring(L, event.key_name);
    lua_setfield(L, -2, "key");
    if (event.text[0] != '\0') {
        lua_pushstring(L, event.text);
        lua_setfield(L, -2, "text");
    }
    return 1;
}

int lfn_tui_clear(lua_State *L) {
    const int force_physical_clear = lua_toboolean(L, 1);
    require_tui(L);
    if (force_physical_clear != 0) {
        tui_reset_render_cache();
        tui_write(kTuiClearScreen);
    }
    return 0;
}

int lfn_tui_draw_raw_line(lua_State *L) {
    lua_Integer row = luaL_checkinteger(L, 1);
    const char *text = lua_type(L, 2) == LUA_TSTRING ? lua_tostring(L, 2) : "";
    require_tui(L);
    if (row < kTuiFirstCell) {
        row = kTuiFirstCell;
    }
    tui_draw_raw_line(static_cast<long>(row), text);
    return 0;
}

int lfn_tui_draw_line(lua_State *L) {
    return lfn_tui_draw_raw_line(L);
}

int lfn_tui_render_frame(lua_State *L) {
    const char *frame = lua_type(L, 1) == LUA_TSTRING ? lua_tostring(L, 1) : "";
    lua_Integer row = luaL_optinteger(L, 2, kTuiFirstCell);
    lua_Integer col = luaL_optinteger(L, 3, kTuiFirstCell);
    const int visible = lua_toboolean(L, 4);
    require_tui(L);
    if (row < kTuiFirstCell) {
        row = kTuiFirstCell;
    }
    if (col < kTuiFirstCell) {
        col = kTuiFirstCell;
    }
    if (visible != 0) {
        tui_printf("%s%s%s%s\033[%ld;%ldH%s%s", kTuiSyncBegin, kTuiCursorHide, frame,
            kTuiResetStyle, static_cast<long>(row), static_cast<long>(col), kTuiCursorShow,
            kTuiSyncEnd);
    } else {
        tui_printf("%s%s%s%s%s", kTuiSyncBegin, kTuiCursorHide, frame, kTuiResetStyle, kTuiSyncEnd);
    }
    g_tui_frame_active = false;
    return 0;
}

int lfn_tui_render_lines(lua_State *L) {
    require_tui(L);
    luaL_checktype(L, 1, LUA_TTABLE);
    size_t line_count = static_cast<size_t>(lua_rawlen(L, 1));
    if (line_count == 0u) {
        line_count = 1u;
    }

    const lua_Integer cursor_row_arg = luaL_optinteger(L, 2, kTuiFirstCell);
    const lua_Integer cursor_col_arg = luaL_optinteger(L, 3, kTuiFirstCell);
    const int cursor_visible = lua_toboolean(L, 4);
    const int force_full = lua_toboolean(L, 5);
    const lua_Integer top_arg = luaL_optinteger(L, 6, kTuiFirstCell);
    long cursor_row =
        cursor_row_arg < kTuiFirstCell ? kTuiFirstCell : static_cast<long>(cursor_row_arg);
    const long cursor_col =
        cursor_col_arg < kTuiFirstCell ? kTuiFirstCell : static_cast<long>(cursor_col_arg);
    const long top = top_arg < kTuiFirstCell ? kTuiFirstCell : static_cast<long>(top_arg);
    if (cursor_row > static_cast<long>(line_count)) {
        cursor_row = static_cast<long>(line_count);
    }
    const long physical_cursor_row = top + cursor_row - kTuiFirstCell;

    char **prev_lines = g_tui_previous_lines;
    const bool reuse = (prev_lines != nullptr && g_tui_previous_line_count == line_count);
    char **next_lines = nullptr;
    unsigned char *changed = nullptr;
    bool lines_changed = false;

    if (reuse) {
        changed = static_cast<unsigned char *>(std::calloc(line_count, sizeof(unsigned char)));
        if (changed == nullptr) [[unlikely]] {
            return luaL_error(L, "out of memory");
        }
        for (size_t i = 0u; i < line_count; ++i) {
            lua_rawgeti(L, 1, static_cast<lua_Integer>(i + 1u));
            const char *line = lua_type(L, -1) == LUA_TSTRING ? lua_tostring(L, -1) : "";
            if (line == nullptr) {
                line = "";
            }
            if (std::strcmp(prev_lines[i], line) != 0) {
                char *copy = psi_strdup(line);
                if (copy == nullptr) [[unlikely]] {
                    std::free(changed);
                    return luaL_error(L, "out of memory");
                }
                std::free(prev_lines[i]);
                prev_lines[i] = copy;
                changed[i] = 1u;
                lines_changed = true;
            }
            lua_pop(L, 1);
        }
    } else {
        next_lines = static_cast<char **>(std::calloc(line_count, sizeof(char *)));
        if (next_lines == nullptr) [[unlikely]] {
            return luaL_error(L, "out of memory");
        }
        for (size_t i = 0u; i < line_count; ++i) {
            lua_rawgeti(L, 1, static_cast<lua_Integer>(i + 1u));
            const char *line = lua_type(L, -1) == LUA_TSTRING ? lua_tostring(L, -1) : "";
            next_lines[i] = psi_strdup(line != nullptr ? line : "");
            lua_pop(L, 1);
            if (next_lines[i] == nullptr) [[unlikely]] {
                for (size_t j = 0u; j < i; ++j) {
                    std::free(next_lines[j]);
                }
                std::free(next_lines);
                return luaL_error(L, "out of memory");
            }
        }
        lines_changed = true;
    }

    const bool full_redraw = (force_full != 0) || !reuse || (g_tui_previous_top != top);
    const bool cursor_changed = (g_tui_previous_cursor_row != cursor_row) ||
        (g_tui_previous_cursor_col != cursor_col) ||
        (g_tui_previous_cursor_visible != cursor_visible);
    if (full_redraw || cursor_changed || lines_changed) {
        tui_write(kTuiSyncBegin);
        tui_write(kTuiCursorHide);
        if (full_redraw && prev_lines != nullptr &&
            (g_tui_previous_top != top || g_tui_previous_line_count != line_count)) {
            for (size_t i = 0u; i < g_tui_previous_line_count; ++i) {
                tui_printf("\033[%ld;%dH%s", g_tui_previous_top + static_cast<long>(i),
                    kTuiFirstCell, kTuiClearLine);
            }
        }
        if (full_redraw) {
            for (size_t i = 0u; i < line_count; ++i) {
                tui_draw_frame_line(
                    top + static_cast<long>(i), reuse ? prev_lines[i] : next_lines[i]);
            }
        } else {
            for (size_t i = 0u; i < line_count; ++i) {
                if (changed[i] != 0u) {
                    tui_draw_frame_line(top + static_cast<long>(i), prev_lines[i]);
                }
            }
        }
        if (cursor_visible != 0) {
            tui_printf("\033[%ld;%ldH%s", physical_cursor_row, cursor_col, kTuiCursorShow);
        } else {
            tui_write(kTuiCursorHide);
        }
        tui_write(kTuiSyncEnd);
    }

    if (reuse) {
        std::free(changed);
    } else {
        tui_reset_render_cache();
        g_tui_previous_lines = next_lines;
        g_tui_previous_line_count = line_count;
    }
    g_tui_previous_top = top;
    g_tui_previous_cursor_row = cursor_row;
    g_tui_previous_cursor_col = cursor_col;
    g_tui_previous_cursor_visible = cursor_visible;
    g_tui_frame_active = false;
    return 0;
}

int lfn_tui_set_cursor(lua_State *L) {
    lua_Integer row = luaL_optinteger(L, 1, kTuiFirstCell);
    lua_Integer col = luaL_optinteger(L, 2, kTuiFirstCell);
    const int visible = lua_toboolean(L, 3);
    require_tui(L);
    if (row < kTuiFirstCell) {
        row = kTuiFirstCell;
    }
    if (col < kTuiFirstCell) {
        col = kTuiFirstCell;
    }
    if (visible == 0 && !g_tui_frame_active) {
        tui_write(kTuiSyncBegin);
        g_tui_frame_active = true;
    }
    tui_printf("%s\033[%ld;%ldH", visible != 0 ? kTuiCursorShow : kTuiCursorHide,
        static_cast<long>(row), static_cast<long>(col));
    return 0;
}

int lfn_tui_refresh(lua_State *L) {
    require_tui(L);
    if (g_tui_frame_active) {
        tui_write(kTuiSyncEnd);
        g_tui_frame_active = false;
    }
    return 0;
}

int lfn_tui_suspend(lua_State *L) {
    require_tui(L);
    if (tui_suspend() != PSI_STATUS_OK) [[unlikely]] {
        return luaL_error(L, "failed to restore TUI terminal ownership after suspend");
    }
    return 0;
}

char *shell_quote_arg(const char *text) {
    text = text != nullptr ? text : "";
    const size_t len = std::strlen(text);
    size_t extra = 2u;
    for (size_t i = 0u; i < len; ++i) {
        if (text[i] == '\'') {
            extra += 3u;
        }
    }
    auto *out = static_cast<char *>(std::malloc(len + extra + 1u));
    if (out == nullptr) [[unlikely]] {
        return nullptr;
    }
    size_t j = 0u;
    out[j++] = '\'';
    for (size_t i = 0u; i < len; ++i) {
        if (text[i] == '\'') {
            out[j++] = '\'';
            out[j++] = '\\';
            out[j++] = '\'';
            out[j++] = '\'';
        } else {
            out[j++] = text[i];
        }
    }
    out[j++] = '\'';
    out[j] = '\0';
    return out;
}

int lfn_tui_external_editor(lua_State *L) {
    require_tui(L);
    const char *path = luaL_checkstring(L, 1);
    const char *editor = luaL_checkstring(L, 2);
    if (editor == nullptr || editor[0] == '\0') {
        lua_pushnil(L);
        lua_pushliteral(L, "No editor configured. Set VISUAL or EDITOR.");
        return 2;
    }
    char *quoted_path = shell_quote_arg(path);
    if (quoted_path == nullptr) [[unlikely]] {
        lua_pushnil(L);
        lua_pushliteral(L, "out of memory");
        return 2;
    }
    const size_t editor_len = std::strlen(editor);
    const size_t path_len = std::strlen(quoted_path);
    auto *command = static_cast<char *>(std::malloc(editor_len + 1u + path_len + 1u));
    if (command == nullptr) [[unlikely]] {
        std::free(quoted_path);
        lua_pushnil(L);
        lua_pushliteral(L, "out of memory");
        return 2;
    }
    std::memcpy(command, editor, editor_len);
    command[editor_len] = ' ';
    std::memcpy(command + editor_len + 1u, quoted_path, path_len + 1u);
    std::free(quoted_path);

    if (psi_tui_suspend_terminal() != PSI_STATUS_OK) [[unlikely]] {
        std::free(command);
        return luaL_error(L, "failed to release TUI terminal ownership");
    }
    const int status = std::system(command);
    if (psi_tui_resume_terminal() != PSI_STATUS_OK) [[unlikely]] {
        std::free(command);
        return luaL_error(L, "failed to reclaim TUI terminal ownership");
    }
    std::free(command);
    tui_reset_render_cache();
    tui_reset_input_state();
    lua_pushinteger(L, status);
    return 1;
}

int lfn_tui_write(lua_State *L) {
    size_t length = 0u;
    const char *text = lua_type(L, 1) == LUA_TSTRING ? lua_tolstring(L, 1, &length) : "";
    require_tui(L);
    psi_tui_write_terminal(text, length);
    return 0;
}

int lfn_tui_set_alt_screen_active(lua_State *L) {
    const int active = lua_toboolean(L, 1);
    require_tui(L);
    psi_tui_set_alt_screen_active(active);
    return 0;
}

int lfn_tui_set_tick_handler(lua_State *L) {
    psi_host_context *host = PSI_VM_HOST(L);
    psi_vm *vm = host != nullptr ? host->vm : nullptr;
    require_tui(L);
    if (vm == nullptr) {
        lua_pushnil(L);
        return 1;
    }
    lua_settop(L, 1);
    set_registry_callback(L, &vm->tui_tick_callback_ref, 1);
    return 0;
}

int lfn_tui_set_tool_progress_handler(lua_State *L) {
    psi_host_context *host = PSI_VM_HOST(L);
    psi_vm *vm = host != nullptr ? host->vm : nullptr;
    require_tui(L);
    if (vm == nullptr) {
        lua_pushnil(L);
        return 1;
    }
    lua_settop(L, 1);
    set_registry_callback(L, &vm->tui_tool_progress_callback_ref, 1);
    return 0;
}

#else

PSI_COLD int lfn_tui_unavailable(lua_State *L) {
    return luaL_error(L, "TUI support is not compiled in");
}

#define lfn_tui_size lfn_tui_unavailable
#define lfn_tui_poll_key lfn_tui_unavailable
#define lfn_tui_clear lfn_tui_unavailable
#define lfn_tui_draw_line lfn_tui_unavailable
#define lfn_tui_draw_raw_line lfn_tui_unavailable
#define lfn_tui_render_frame lfn_tui_unavailable
#define lfn_tui_render_lines lfn_tui_unavailable
#define lfn_tui_set_cursor lfn_tui_unavailable
#define lfn_tui_refresh lfn_tui_unavailable
#define lfn_tui_suspend lfn_tui_unavailable
#define lfn_tui_external_editor lfn_tui_unavailable
#define lfn_tui_write lfn_tui_unavailable
#define lfn_tui_set_alt_screen_active lfn_tui_unavailable
#define lfn_tui_set_tick_handler lfn_tui_unavailable
#define lfn_tui_set_tool_progress_handler lfn_tui_unavailable

#endif

int lfn_host_tick(lua_State *L) {
    const psi_host_context *host = PSI_VM_HOST(L);
    const psi_vm *vm = host != nullptr ? host->vm : nullptr;
    if (host != nullptr && host->tick_hook != nullptr) {
        host->tick_hook(host->tick_userdata);
    }
    if (vm != nullptr) {
        invoke_registry_callback0(L, vm->tui_tick_callback_ref, "psi.tui_set_tick_handler");
    }
    return 0;
}

int lfn_sleep_ms(lua_State *L) {
    lua_Integer ms = luaL_optinteger(L, 1, 0);
    if (ms <= 0) {
        return 0;
    }
    if (ms > 3600000L) {
        ms = 3600000L;
    }
    struct timespec ts{};
    ts.tv_sec = static_cast<time_t>(ms / 1000L);
    ts.tv_nsec = static_cast<long>((ms % 1000L) * 1000000L);
    nanosleep(&ts, nullptr);
    return 0;
}

int lfn_time_ms(lua_State *L) {
    struct timeval tv{};
    if (gettimeofday(&tv, nullptr) != 0) [[unlikely]] {
        lua_pushinteger(L, static_cast<lua_Integer>(std::time(nullptr)) * 1000);
        return 1;
    }
    lua_pushinteger(L,
        (static_cast<lua_Integer>(tv.tv_sec) * 1000) +
            (static_cast<lua_Integer>(tv.tv_usec) / 1000));
    return 1;
}

int lfn_stdout_write(lua_State *L) {
    size_t len = 0u;
    const char *text = lua_type(L, 1) == LUA_TSTRING ? lua_tolstring(L, 1, &len) : nullptr;
    if (text != nullptr && len > 0u) {
        std::fwrite(text, 1u, len, stdout);
        std::fflush(stdout);
    }
    return 0;
}

int lfn_stdout_is_tty(lua_State *L) {
    lua_pushboolean(L, isatty(fileno(stdout)));
    return 1;
}

int lfn_tool_call(lua_State *L) {
    luaL_checkstring(L, 1);
    luaL_checktype(L, 2, LUA_TTABLE);
    lua_getglobal(L, "psi");
    lua_getfield(L, -1, "tools");
    lua_getfield(L, -1, "dispatch_alist");
    lua_pushvalue(L, 1);
    lua_pushvalue(L, 2);
    if (lua_pcall(L, 2, 1, 0) != LUA_OK) [[unlikely]] {
        return lua_error(L);
    }
    lua_remove(L, -2);
    lua_remove(L, -2);
    return 1;
}

/* ------------------------------------------------------------------
 * VM registration and embedded precompiled bytecode loader
 * ------------------------------------------------------------------ */

void register_gc_mt(lua_State *L, const char *name, lua_CFunction gc_fn) {
    if (luaL_newmetatable(L, name)) {
        lua_pushcfunction(L, gc_fn);
        lua_setfield(L, -2, "__gc");
    }
    lua_pop(L, 1);
}

void register_psi_global(lua_State *L) {
    register_gc_mt(L, kHttpStreamMt, lfn_http_stream_gc);
    register_gc_mt(L, kProcessHandleMt, lfn_process_gc);
    register_gc_mt(L, kFileLockMt, lfn_file_lock_close);
    luaL_getmetatable(L, kFileLockMt);
    lua_pushcfunction(L, lfn_file_lock_close);
    lua_setfield(L, -2, "__close");
    lua_pop(L, 1);

    lua_createtable(L, 0, 96);
    lua_pushlightuserdata(L, &psi::json::null_sentinel);
    lua_setfield(L, -2, "json_null");

    lua_createtable(L, 0, 48);
    lua_setfield(L, -2, "__doc_host");

#define PSI_REG(name, fn)                                                                          \
    do {                                                                                           \
        lua_pushcfunction(L, fn);                                                                  \
        lua_setfield(L, -2, name);                                                                 \
    } while (0)

#define PSI_REG_DOC(name, fn, doc)                                                                 \
    do {                                                                                           \
        lua_pushcfunction(L, fn);                                                                  \
        lua_setfield(L, -2, name);                                                                 \
        lua_getfield(L, -1, "__doc_host");                                                         \
        lua_pushliteral(L, doc);                                                                   \
        lua_setfield(L, -2, name);                                                                 \
        lua_pop(L, 1);                                                                             \
    } while (0)

    PSI_REG_DOC("version", lfn_version, "Return psi's version string.");
    PSI_REG_DOC("log", lfn_log,
        "Write one diagnostic line to stderr (quarantined in the TUI debug log while active).");
    PSI_REG("session_message_count", lfn_session_message_count);
    PSI_REG_DOC("read_file", lfn_read_file,
        "Read a file off disk. Returns text on success, nil + error string on failure.");
    PSI_REG_DOC("read_file_prefix", lfn_read_file_prefix,
        "Read at most N bytes from the beginning of a file. Returns a binary string or nil.");
    PSI_REG_DOC("read_file_limited", lfn_read_file_limited,
        "Read a file only if it is at most N bytes. Returns a binary string or nil.");
    PSI_REG_DOC("read_file_bytes", lfn_read_file_bytes,
        "Read a byte range from a file. Returns bytes plus offset/size metadata.");
    PSI_REG_DOC("read_file_slice", lfn_read_file_slice,
        "Read a [offset, offset+limit) line range from a file without slurping the whole "
        "file. Returns text plus line/truncation metadata.");
    PSI_REG_DOC("file_write", lfn_file_write,
        "Write text to a file (truncating). Creates parent directories if needed.");
    PSI_REG("file_write_secure", lfn_file_write_secure);
    PSI_REG("file_try_lock", lfn_file_try_lock);
    PSI_REG("file_write_atomic", lfn_file_write_atomic);
    PSI_REG_DOC("file_append", lfn_file_append,
        "Append text to a file in 'ab' mode. Optional mode sets file permissions.");
    PSI_REG_DOC("file_append_nosync", lfn_file_append_nosync,
        "Append text to a file without fsync. For scratch/spill files that need no durability.");
    PSI_REG_DOC("tempfile_path", lfn_tempfile_path,
        "Return a temp path under $TMPDIR, $TEMP, $TMP, or /tmp; POSIX creates it 0600.");
    PSI_REG_DOC("random_bytes", lfn_random_bytes,
        "Return N bytes from the host secure random source, or nil plus an error.");
    PSI_REG_DOC("current_date", lfn_current_date,
        "Return the current date as 'YYYY-MM-DD' in the host's local timezone.");
    PSI_REG_DOC("cwd", lfn_cwd, "Return the host process's current working directory.");
    PSI_REG_DOC("parent_directory", lfn_parent_directory, "Return the parent directory of a path.");
    PSI_REG_DOC("path_join", lfn_path_join,
        "Join a base path and a name with the host's separator, normalizing duplicates.");
    PSI_REG_DOC("path_expand", lfn_path_expand,
        "Expand leading '~' and '@' in a path, returning the absolute form.");
    PSI_REG_DOC("path_resolve", lfn_path_resolve,
        "Anchor a relative path at the current working directory; absolute paths pass through.");
    PSI_REG_DOC("path_realpath", lfn_path_realpath,
        "Return the filesystem-canonical path, or nil when it cannot be resolved.");
    PSI_REG_DOC(
        "file_exists", lfn_file_exists, "Return true when a path exists in the filesystem.");
    PSI_REG_DOC("file_type", lfn_file_type,
        "Return 'file', 'directory', 'other', or nil for the path's stat kind.");
    PSI_REG_DOC("file_mode", lfn_file_mode,
        "Return the path's permission bits as an integer, or nil on error/Windows.");
    PSI_REG_DOC("file_chmod", lfn_file_chmod,
        "Set a path's permission bits (masked to 0777); no-op false on Windows.");
    PSI_REG_DOC("list_dir", lfn_list_dir,
        "Return an array of names in a directory, excluding '.' and '..'.");
    PSI_REG_DOC("mkdir_p", lfn_mkdir_p,
        "Create a directory and any missing parents; succeeds if the path already exists.");
    PSI_REG("mkdir_parent", lfn_mkdir_parent);
    PSI_REG_DOC("runtime_info", lfn_runtime_info,
        "Return a table describing compiled-in capabilities (TUI, ANSI, COLOR, REPL_EDITLINE, "
        "ghostty-vt).");
    PSI_REG_DOC("cell_width", lfn_cell_width,
        "Return terminal display cell width for a Unicode codepoint.");
    PSI_REG_DOC("paste_is_safe", lfn_paste_is_safe,
        "Return true when paste data contains no newlines or bracketed paste end sequences.");
    PSI_REG_DOC("tui_text_strip_ansi", lfn_tui_text_strip_ansi,
        "Strip ANSI CSI/OSC terminal control sequences from text.");
    PSI_REG_DOC("tui_text_visible_width", lfn_tui_text_visible_width,
        "Return terminal display cell width for UTF-8 text, ignoring ANSI control sequences.");
    PSI_REG_DOC("tui_text_byte_index_for_width", lfn_tui_text_byte_index_for_width,
        "Return the byte length that fits within a terminal display cell width.");
    PSI_REG_DOC("tui_text_pad_line", lfn_tui_text_pad_line,
        "Pad text with spaces until it reaches a terminal display cell width.");
    PSI_REG_DOC("tui_text_wrap_ansi", lfn_tui_text_wrap_ansi,
        "Wrap styled terminal text to a display cell width while preserving SGR state.");
    PSI_REG_DOC("time_ms", lfn_time_ms,
        "Return a wall-clock millisecond timestamp (gettimeofday); useful for timings, "
        "but not guaranteed monotonic across system clock adjustments.");
    PSI_REG("session_messages", lfn_session_messages);
    PSI_REG("session_messages_from", lfn_session_messages_from);
    PSI_REG("session_token_estimate_from", lfn_session_token_estimate_from);
    PSI_REG("session_keep_recent_by_tokens", lfn_session_keep_recent_by_tokens);
    PSI_REG("process_run", lfn_process_run);
    PSI_REG("process_run_argv", lfn_process_run_argv);
    PSI_REG("process_begin", lfn_process_begin);
    PSI_REG("process_begin_argv", lfn_process_begin_argv);
#if PSI_ENABLE_MCP
    PSI_REG("process_begin_stdio_argv", lfn_process_begin_stdio_argv);
    PSI_REG("process_write", lfn_process_write);
    PSI_REG("process_try_write", lfn_process_try_write);
    PSI_REG("process_close_stdin", lfn_process_close_stdin);
    PSI_REG("process_terminate", lfn_process_terminate);
#endif
    PSI_REG("process_poll", lfn_process_poll);
    PSI_REG("process_finish", lfn_process_finish);
    PSI_REG("session_append", lfn_session_append);
    PSI_REG("session_clear", lfn_session_clear);
    PSI_REG("session_id", lfn_session_id);
    PSI_REG("session_parent_id", lfn_session_parent_id);
    PSI_REG("session_path", lfn_session_path);
    PSI_REG("session_set_id", lfn_session_set_id);
    PSI_REG("session_set_path", lfn_session_set_path);
    PSI_REG("session_set_parent_id", lfn_session_set_parent_id);
    PSI_REG_DOC("is_aborted", lfn_is_aborted,
        "Return true when Ctrl-C/Ctrl-G has fired; long-running Lua should poll this.");
    PSI_REG("abort_trigger", lfn_abort_trigger);
    PSI_REG("abort_reset", lfn_abort_reset);
    PSI_REG("set_usage", lfn_set_usage);
    PSI_REG_DOC("embedded_doc", lfn_embedded_doc,
        "Return the bytes of a doc embedded into the binary (e.g. 'README.md').");
    PSI_REG_DOC("embedded_doc_names", lfn_embedded_doc_names,
        "Return the array of names available to psi.embedded_doc.");
    PSI_REG_DOC("embedded_source", lfn_embedded_source,
        "Return the raw Lua source of an embedded module (e.g. 'psi.render').");
    PSI_REG("embedded_source_names", lfn_embedded_source_names);
    PSI_REG_DOC("json_encode", psi::json::lfn_encode,
        "Encode a Lua value as JSON. Tables with string keys become objects; numeric become "
        "arrays.");
    PSI_REG("_json_session_index", psi::json::lfn_session_index);
    PSI_REG_DOC("json_decode", psi::json::lfn_decode,
        "Decode JSON. Optional true preserves null as psi.json_null and object order. Invalid JSON "
        "raises an error.");
    PSI_REG("http_post", lfn_http_post);
    PSI_REG("http_get", lfn_http_get);
    PSI_REG("http_stream_begin", lfn_http_stream_begin);
    PSI_REG("http_stream_poll", lfn_http_stream_poll);
    PSI_REG("http_stream_finish", lfn_http_stream_finish);
    PSI_REG_DOC("tool_call", lfn_tool_call,
        "Dispatch a tool through the full before/after hook chain. Prefer this over calling "
        "tool.impl directly, which skips hook processing.");
    PSI_REG_DOC("readline", lfn_readline,
        "Prompt for one line of input via built-in raw-TTY line editor or fgets fallback. "
        "Returns nil on EOF.");
    PSI_REG("add_history", lfn_add_history);
    PSI_REG("stdout_write", lfn_stdout_write);
    PSI_REG("stdout_is_tty", lfn_stdout_is_tty);
    PSI_REG("sleep_ms", lfn_sleep_ms);
    PSI_REG("host_tick", lfn_host_tick);
    PSI_REG("tool_progress", lfn_tool_progress);
    PSI_REG("tui_size", lfn_tui_size);
    PSI_REG("tui_poll_key", lfn_tui_poll_key);
    PSI_REG("tui_clear", lfn_tui_clear);
    PSI_REG("tui_draw_line", lfn_tui_draw_line);
    PSI_REG("tui_draw_raw_line", lfn_tui_draw_raw_line);
    PSI_REG("tui_render_frame", lfn_tui_render_frame);
    PSI_REG("tui_render_lines", lfn_tui_render_lines);
    PSI_REG("tui_set_cursor", lfn_tui_set_cursor);
    PSI_REG("tui_refresh", lfn_tui_refresh);
    PSI_REG("tui_suspend", lfn_tui_suspend);
    PSI_REG("tui_external_editor", lfn_tui_external_editor);
    PSI_REG("tui_write", lfn_tui_write);
    PSI_REG("tui_set_alt_screen_active", lfn_tui_set_alt_screen_active);
    PSI_REG("tui_set_tick_handler", lfn_tui_set_tick_handler);
    PSI_REG("tui_set_tool_progress_handler", lfn_tui_set_tool_progress_handler);

#undef PSI_REG_DOC
#undef PSI_REG

    lua_setglobal(L, "psi");
}

int apply_package_path(lua_State *L, const char *boot_file) {
    if (boot_file == nullptr || boot_file[0] == '\0') {
        return PSI_STATUS_OK;
    }
    char *copy = psi_strdup(boot_file);
    if (copy == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    char *parent = parent_directory(copy);
    std::free(copy);
    if (parent == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    char buffer[4096];
    std::snprintf(buffer, sizeof(buffer), "%s/?.lua;%s/?/init.lua", parent, parent);
    std::free(parent);

    lua_getglobal(L, "package");
    lua_pushstring(L, buffer);
    lua_setfield(L, -2, "path");
    lua_pop(L, 1);
    return PSI_STATUS_OK;
}

int load_embedded_chunk(lua_State *L, const psi_embedded_data *e, const char *chunk_name) {
    /* Lua 5.5 mode "B" zero-copy maps fixed alignas(8) .rodata bytecode directly. */
    const char *mode = e->is_bytecode ? "B" : "t";
    return luaL_loadbufferx(L, reinterpret_cast<const char *>(e->data), e->len, chunk_name, mode);
}

int embedded_searcher(lua_State *L) {
    const char *name = luaL_checkstring(L, 1);
    const psi_embedded_data *e =
        embedded_find(psi_embedded_lua_bytecode_table, psi_embedded_lua_bytecode_count, name);
    if (e != nullptr) {
        if (load_embedded_chunk(L, e, e->name) != LUA_OK) [[unlikely]] {
            return lua_error(L);
        }
        return 1;
    }
    lua_pushfstring(L, "\n\tno embedded psi module '%s'", name);
    return 1;
}

void register_embedded_searcher(lua_State *L) {
    lua_getglobal(L, "package");
    lua_getfield(L, -1, "searchers");
    const int n = static_cast<int>(lua_rawlen(L, -1));
    for (int i = n; i >= 2; --i) {
        lua_rawgeti(L, -1, i);
        lua_rawseti(L, -2, i + 1);
    }
    lua_pushcfunction(L, embedded_searcher);
    lua_rawseti(L, -2, 2);
    lua_pop(L, 2);
}

int push_dotted(lua_State *L, const char *name) {
    const size_t len = std::strlen(name);
    size_t start = 0u;
    bool first = true;
    for (size_t i = 0u; i <= len; ++i) {
        if (i == len || name[i] == '.') {
            char token[256];
            const size_t tok_len = i - start;
            if (tok_len == 0u || tok_len >= sizeof(token)) [[unlikely]] {
                if (!first) {
                    lua_pop(L, 1);
                }
                return -1;
            }
            std::memcpy(token, name + start, tok_len);
            token[tok_len] = '\0';
            if (first) {
                lua_getglobal(L, token);
                first = false;
            } else {
                lua_getfield(L, -1, token);
                lua_remove(L, -2);
            }
            if (lua_isnil(L, -1)) [[unlikely]] {
                lua_pop(L, 1);
                return -1;
            }
            start = i + 1u;
        }
    }
    return 0;
}

PSI_COLD void print_lua_error(const char *where, const char *msg) {
    std::fprintf(stderr, "Lua error in %s: %s\n", where, msg != nullptr ? msg : "<unknown>");
}

int begin_call(lua_State *L, const char *dotted) {
    if (push_dotted(L, dotted) != 0) [[unlikely]] {
        std::fprintf(stderr, "undefined Lua procedure: %s\n", dotted);
        return -1;
    }
    return 0;
}

int finish_call(lua_State *L, int nargs, int nresults, const char *where) {
    if (lua_pcall(L, nargs, nresults, 0) != LUA_OK) [[unlikely]] {
        print_lua_error(where, lua_tostring(L, -1));
        lua_pop(L, 1);
        return PSI_STATUS_ERROR;
    }
    return PSI_STATUS_OK;
}

psi_agent_observer *unpack_observer(lua_State *L) {
    return static_cast<psi_agent_observer *>(lua_touserdata(L, lua_upvalueindex(1)));
}

int ob_text_delta(lua_State *L) {
    psi_agent_observer *obs = unpack_observer(L);
    const char *text = luaL_optstring(L, 1, "");
    if (obs != nullptr && obs->on_assistant_text_delta != nullptr) {
        obs->on_assistant_text_delta(obs->userdata, text);
    }
    return 0;
}

int ob_tool_call(lua_State *L) {
    psi_agent_observer *obs = unpack_observer(L);
    const char *id = luaL_optstring(L, 1, nullptr);
    const char *name = luaL_optstring(L, 2, nullptr);
    const char *input_json = luaL_optstring(L, 3, "");
    if (obs != nullptr && obs->on_tool_call != nullptr) {
        obs->on_tool_call(obs->userdata, id, name, input_json);
    }
    return 0;
}

int ob_tool_result(lua_State *L) {
    psi_agent_observer *obs = unpack_observer(L);
    const char *id = luaL_optstring(L, 1, nullptr);
    const char *name = luaL_optstring(L, 2, nullptr);
    const char *output_json = luaL_optstring(L, 3, "");
    if (obs != nullptr && obs->on_tool_result != nullptr) {
        obs->on_tool_result(obs->userdata, id, name, output_json);
    }
    return 0;
}

int ob_thinking_delta(lua_State *L) {
    psi_agent_observer *obs = unpack_observer(L);
    const char *text = luaL_optstring(L, 1, "");
    if (obs != nullptr && obs->on_thinking_delta != nullptr) {
        obs->on_thinking_delta(obs->userdata, text);
    }
    return 0;
}

int ob_tool_call_delta(lua_State *L) {
    psi_agent_observer *obs = unpack_observer(L);
    const char *id = luaL_optstring(L, 1, nullptr);
    const char *partial = luaL_optstring(L, 2, "");
    if (obs != nullptr && obs->on_tool_call_delta != nullptr) {
        obs->on_tool_call_delta(obs->userdata, id, partial);
    }
    return 0;
}

int ob_abort_check(lua_State *L) {
    const auto *sig = static_cast<psi_abort_signal *>(lua_touserdata(L, lua_upvalueindex(1)));
    lua_pushboolean(L, psi_abort_signal_is_triggered(sig) ? 1 : 0);
    return 1;
}

void push_observer_table(lua_State *L, psi_agent_observer *observer) {
    lua_newtable(L);
    if (observer == nullptr) {
        return;
    }
#define PSI_OB_BIND(key, fn)                                                                       \
    do {                                                                                           \
        lua_pushlightuserdata(L, observer);                                                        \
        lua_pushcclosure(L, fn, 1);                                                                \
        lua_setfield(L, -2, key);                                                                  \
    } while (0)
    PSI_OB_BIND("on_assistant_text_delta", ob_text_delta);
    PSI_OB_BIND("on_tool_call", ob_tool_call);
    PSI_OB_BIND("on_tool_result", ob_tool_result);
    PSI_OB_BIND("on_thinking_delta", ob_thinking_delta);
    PSI_OB_BIND("on_tool_call_delta", ob_tool_call_delta);
#undef PSI_OB_BIND
}

int call_agent(psi_vm *vm, const char *procedure, psi_agent_observer *observer,
    psi_abort_signal *abort_signal, const char *model, long max_tokens, const char *user_text,
    long keep_recent, char **output_text) {
    if (vm == nullptr || vm->L == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    if (output_text != nullptr) {
        *output_text = nullptr;
    }
    if (begin_call(vm->L, procedure) != 0) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }

    vm->host.abort_signal = abort_signal;
    vm->host.active_observer = observer;

    lua_newtable(vm->L);
    if (user_text != nullptr) {
        lua_pushstring(vm->L, user_text);
        lua_setfield(vm->L, -2, "user_text");
    }
    if (model != nullptr) {
        lua_pushstring(vm->L, model);
        lua_setfield(vm->L, -2, "model");
    }
    lua_pushinteger(vm->L, static_cast<lua_Integer>(max_tokens));
    lua_setfield(vm->L, -2, "max_tokens");
    if (keep_recent >= 0) {
        lua_pushinteger(vm->L, static_cast<lua_Integer>(keep_recent));
        lua_setfield(vm->L, -2, "keep_recent");
    }
    push_observer_table(vm->L, observer);
    lua_setfield(vm->L, -2, "observer");
    lua_pushlightuserdata(vm->L, abort_signal);
    lua_pushcclosure(vm->L, ob_abort_check, 1);
    lua_setfield(vm->L, -2, "abort_check");

    if (finish_call(vm->L, 1, 2, procedure) != PSI_STATUS_OK) [[unlikely]] {
        vm->host.abort_signal = nullptr;
        vm->host.active_observer = nullptr;
        return PSI_STATUS_ERROR;
    }

    const int ok = lua_toboolean(vm->L, -2);
    const char *text = lua_tostring(vm->L, -1);
    if (output_text != nullptr) {
        *output_text = psi_strdup(text != nullptr ? text : "");
    }
    lua_pop(vm->L, 2);

    vm->host.abort_signal = nullptr;
    vm->host.active_observer = nullptr;
    return ok != 0 ? PSI_STATUS_OK : PSI_STATUS_ERROR;
}

int session_call_with_path(psi_vm *vm, const char *procedure, const char *path) {
    if (vm == nullptr || vm->L == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    if (begin_call(vm->L, procedure) != 0) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    if (path != nullptr) {
        lua_pushstring(vm->L, path);
    } else {
        lua_pushnil(vm->L);
    }
    if (finish_call(vm->L, 1, 1, procedure) != PSI_STATUS_OK) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    const int ok = lua_toboolean(vm->L, -1);
    lua_pop(vm->L, 1);
    return ok != 0 ? PSI_STATUS_OK : PSI_STATUS_ERROR;
}

} // namespace

int psi_vm_init(psi_vm *vm, const char *boot_file, FILE *input, FILE *output, FILE *error_output,
    int load_extensions, int interactive, int trust_override) {
    PSI_UNUSED(input);
    PSI_UNUSED(output);
    PSI_UNUSED(error_output);

    if (vm == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    *vm = psi_vm{};
    vm->boot_file = boot_file;
    vm->host.vm = vm;
    vm->tui_tick_callback_ref = kVmNoRef;
    vm->tui_tool_progress_callback_ref = kVmNoRef;

    if (ghostty_sgr_new(nullptr, &vm->sgr_parser) != GHOSTTY_SUCCESS ||
        ghostty_osc_new(nullptr, &vm->osc_parser) != GHOSTTY_SUCCESS) [[unlikely]] {
        psi_vm_destroy(vm);
        return PSI_STATUS_ERROR;
    }

    vm->L = luaL_newstate();
    if (vm->L == nullptr) [[unlikely]] {
        psi_vm_destroy(vm);
        return PSI_STATUS_ERROR;
    }
    luaL_openlibs(vm->L);

    PSI_VM_HOST(vm->L) = &vm->host;

    if (apply_package_path(vm->L, boot_file) != PSI_STATUS_OK) [[unlikely]] {
        psi_vm_destroy(vm);
        return PSI_STATUS_ERROR;
    }

    register_embedded_searcher(vm->L);
    register_psi_global(vm->L);

    lua_getglobal(vm->L, "psi");
    lua_pushboolean(vm->L, load_extensions != 0 ? 1 : 0);
    lua_setfield(vm->L, -2, "load_user_extensions");
    lua_pushboolean(vm->L, interactive != 0 ? 1 : 0);
    lua_setfield(vm->L, -2, "interactive");
    if (trust_override >= 0) {
        lua_pushboolean(vm->L, trust_override);
    } else {
        lua_pushnil(vm->L);
    }
    lua_setfield(vm->L, -2, "trust_override");
    lua_pop(vm->L, 1);

    if (boot_file != nullptr && boot_file[0] != '\0' && file_exists(boot_file)) {
        if (luaL_dofile(vm->L, boot_file) != LUA_OK) [[unlikely]] {
            std::fprintf(stderr, "failed to load Lua bootstrap: %s\n%s\n", boot_file,
                lua_tostring(vm->L, -1));
            psi_vm_destroy(vm);
            return PSI_STATUS_ERROR;
        }
    } else {
        const psi_embedded_data *boot =
            embedded_find(psi_embedded_lua_bytecode_table, psi_embedded_lua_bytecode_count, "boot");
        if (boot == nullptr) [[unlikely]] {
            std::fprintf(stderr, "psi: no embedded boot module compiled in\n");
            psi_vm_destroy(vm);
            return PSI_STATUS_ERROR;
        }
        if (load_embedded_chunk(vm->L, boot, "=boot") != LUA_OK ||
            lua_pcall(vm->L, 0, 0, 0) != LUA_OK) [[unlikely]] {
            std::fprintf(stderr, "psi: embedded boot failed: %s\n", lua_tostring(vm->L, -1));
            psi_vm_destroy(vm);
            return PSI_STATUS_ERROR;
        }
    }
    return PSI_STATUS_OK;
}

void psi_vm_destroy(psi_vm *vm) {
    if (vm == nullptr) {
        return;
    }
#if PSI_ENABLE_TUI
    tui_reset_render_cache();
    tui_reset_input_state();
#endif
    if (vm->L != nullptr) {
        if (vm->tui_tick_callback_ref != kVmNoRef) {
            luaL_unref(vm->L, LUA_REGISTRYINDEX, vm->tui_tick_callback_ref);
            vm->tui_tick_callback_ref = kVmNoRef;
        }
        if (vm->tui_tool_progress_callback_ref != kVmNoRef) {
            luaL_unref(vm->L, LUA_REGISTRYINDEX, vm->tui_tool_progress_callback_ref);
            vm->tui_tool_progress_callback_ref = kVmNoRef;
        }
        PSI_VM_HOST(vm->L) = nullptr;
        lua_close(vm->L);
        vm->L = nullptr;
    }
    if (vm->sgr_parser != nullptr) {
        ghostty_sgr_free(vm->sgr_parser);
        vm->sgr_parser = nullptr;
    }
    if (vm->osc_parser != nullptr) {
        ghostty_osc_free(vm->osc_parser);
        vm->osc_parser = nullptr;
    }
    vm->host.session = nullptr;
    vm->host.vm = nullptr;
}

void psi_vm_bind_session(psi_vm *vm, psi_session *session) {
    if (vm == nullptr) {
        return;
    }
    vm->host.session = session;
}

void psi_vm_set_tui_active(psi_vm *vm, int active) {
    if (vm == nullptr) {
        return;
    }
    vm->tui_active = active != 0 ? 1 : 0;
}

int psi_vm_run_agent_turn(psi_vm *vm, const char *user_text, psi_agent_observer *observer,
    psi_abort_signal *abort_signal, const char *model, long max_tokens, char **response_text) {
    return call_agent(vm, "psi.agent.run_turn", observer, abort_signal, model, max_tokens,
        user_text != nullptr ? user_text : "", -1, response_text);
}

int psi_vm_run_agent_compact(psi_vm *vm, size_t keep_recent, psi_abort_signal *abort_signal,
    const char *model, long max_tokens, char **summary_text) {
    return call_agent(vm, "psi.agent.run_compact", nullptr, abort_signal, model, max_tokens,
        nullptr, static_cast<long>(keep_recent), summary_text);
}

int psi_vm_session_save(psi_vm *vm, const char *path) {
    return session_call_with_path(vm, "psi.session.save", path);
}

int psi_vm_session_load(psi_vm *vm, const char *path) {
    return session_call_with_path(vm, "psi.session.load", path);
}

int psi_vm_run_lua_mode(psi_vm *vm, const char *mode, const psi_cli_options *options) {
    if (vm == nullptr || vm->L == nullptr || mode == nullptr || options == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    if (begin_call(vm->L, "psi.modes.run") != 0) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }

    lua_createtable(vm->L, 0, 16);
    lua_pushstring(vm->L, mode);
    lua_setfield(vm->L, -2, "mode");
    if (options->payload != nullptr) {
        lua_pushstring(vm->L, options->payload);
        lua_setfield(vm->L, -2, "payload");
    }
    if (options->session_file != nullptr) {
        lua_pushstring(vm->L, options->session_file);
        lua_setfield(vm->L, -2, "session_file");
    }
    if (options->resume != 0) {
        lua_pushboolean(vm->L, 1);
        lua_setfield(vm->L, -2, "resume");
    }
    lua_pushboolean(vm->L, options->no_session);
    lua_setfield(vm->L, -2, "no_session");
    if (options->continue_recent != 0) {
        lua_pushboolean(vm->L, 1);
        lua_setfield(vm->L, -2, "continue_recent");
    }
    lua_pushboolean(vm->L, options->load_extensions != 0 ? 1 : 0);
    lua_setfield(vm->L, -2, "load_extensions");
    if (options->model != nullptr) {
        lua_pushstring(vm->L, options->model);
        lua_setfield(vm->L, -2, "model");
    }
    if (options->thinking_level != nullptr) {
        lua_pushstring(vm->L, options->thinking_level);
        lua_setfield(vm->L, -2, "thinking_level");
    }
    if (options->layout_mode != nullptr) {
        lua_pushstring(vm->L, options->layout_mode);
        lua_setfield(vm->L, -2, "layout_mode");
    }
    if (options->prompt_template_file != nullptr) {
        lua_pushstring(vm->L, options->prompt_template_file);
        lua_setfield(vm->L, -2, "prompt_template_file");
    }
    if (options->no_context_files != 0) {
        lua_pushboolean(vm->L, 1);
        lua_setfield(vm->L, -2, "no_context_files");
    }
    if (options->no_prompt_templates != 0) {
        lua_pushboolean(vm->L, 1);
        lua_setfield(vm->L, -2, "no_prompt_templates");
    }
    if (options->max_tokens > 0L) {
        lua_pushinteger(vm->L, static_cast<lua_Integer>(options->max_tokens));
        lua_setfield(vm->L, -2, "max_tokens");
    }
    lua_pushinteger(vm->L, static_cast<lua_Integer>(options->keep_recent));
    lua_setfield(vm->L, -2, "keep_recent");

    if (finish_call(vm->L, 1, 1, "psi.modes.run") != PSI_STATUS_OK) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    const int ok = lua_toboolean(vm->L, -1);
    lua_pop(vm->L, 1);
    return ok != 0 ? PSI_STATUS_OK : PSI_STATUS_ERROR;
}
