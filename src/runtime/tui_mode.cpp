#include "psi/runtime.hpp"

#include <cerrno>
#include <clocale>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <sys/stat.h>
#include <termios.h>
#include <unistd.h>

#include "psi/abort.hpp"
#include "psi/session.hpp"
#include "psi/vm.hpp"

#ifndef PSI_ENABLE_TUI
#define PSI_ENABLE_TUI 0
#endif

#if PSI_ENABLE_TUI

namespace {

struct termios g_original_termios{};
bool g_has_original_termios = false;
bool g_alt_screen_active = false;
int g_terminal_fd = -1;

struct StdioGuard {
    bool active = false;
    int stdout_saved = -1;
    int stderr_saved = -1;
    int log_fd = -1;
};

StdioGuard g_stdio_guard{};

constexpr const char kEnableMouse[] = "\033[?1000h\033[?1006h";
constexpr const char kDisableMouse[] = "\033[?1006l\033[?1000l";
constexpr const char kEnableBracketedPaste[] = "\033[?2004h";
constexpr const char kDisableBracketedPaste[] = "\033[?2004l";

void close_on_exec(int fd) noexcept {
    if (fd < 0) {
        return;
    }
    if (const int flags = fcntl(fd, F_GETFD); flags >= 0) {
        fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
    }
}

int mkdirs(const char *path) noexcept {
    char copy[4096];
    if (path == nullptr || path[0] == '\0' || std::strlen(path) >= sizeof(copy)) {
        return PSI_STATUS_ERROR;
    }
    std::memcpy(copy, path, std::strlen(path) + 1u);
    char *cursor = copy + (copy[0] == '/' ? 1 : 0);
    for (; *cursor != '\0'; ++cursor) {
        if (*cursor == '/') {
            *cursor = '\0';
            if (copy[0] != '\0' && mkdir(copy, 0700) != 0 && errno != EEXIST) {
                return PSI_STATUS_ERROR;
            }
            *cursor = '/';
        }
    }
    if (mkdir(copy, 0700) != 0 && errno != EEXIST) {
        return PSI_STATUS_ERROR;
    }
    return PSI_STATUS_OK;
}

int open_debug_log() noexcept {
    const char *xdg = std::getenv("XDG_STATE_HOME");
    const char *home = std::getenv("HOME");
    char directory[4096];
    char path[4096];

    if (xdg != nullptr && xdg[0] != '\0') {
        if (std::snprintf(directory, sizeof(directory), "%s/psi", xdg) >=
            static_cast<int>(sizeof(directory))) {
            return -1;
        }
    } else if (home != nullptr && home[0] != '\0') {
        if (std::snprintf(directory, sizeof(directory), "%s/.local/state/psi", home) >=
            static_cast<int>(sizeof(directory))) {
            return -1;
        }
    } else {
        return -1;
    }
    if (mkdirs(directory) != PSI_STATUS_OK ||
        std::snprintf(path, sizeof(path), "%s/debug.log", directory) >=
            static_cast<int>(sizeof(path))) {
        return -1;
    }

    int flags = O_WRONLY | O_CREAT | O_APPEND | O_NONBLOCK;
#ifdef O_CLOEXEC
    flags |= O_CLOEXEC;
#endif
#ifdef O_NOFOLLOW
    flags |= O_NOFOLLOW;
#endif
    const int fd = open(path, flags, 0600);
    if (fd >= 0) {
        struct stat st{};
        if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_nlink != 1 ||
            fchmod(fd, 0600) != 0) {
            close(fd);
            return -1;
        }
    }
    return fd;
}

void stdio_guard_end() noexcept {
    std::fflush(stdout);
    std::fflush(stderr);
    if (g_stdio_guard.stdout_saved >= 0) {
        dup2(g_stdio_guard.stdout_saved, STDOUT_FILENO);
        close(g_stdio_guard.stdout_saved);
    }
    if (g_stdio_guard.stderr_saved >= 0) {
        dup2(g_stdio_guard.stderr_saved, STDERR_FILENO);
        close(g_stdio_guard.stderr_saved);
    }
    if (g_stdio_guard.log_fd >= 0) {
        close(g_stdio_guard.log_fd);
    }
    g_stdio_guard = StdioGuard{};
}

int stdio_guard_begin() noexcept {
    if (g_stdio_guard.active) {
        return PSI_STATUS_OK;
    }
    std::fflush(stdout);
    std::fflush(stderr);
    int log_fd = open_debug_log();
    if (log_fd < 0) {
        log_fd = open("/dev/null", O_WRONLY);
    }
    if (log_fd < 0) {
        return PSI_STATUS_ERROR;
    }
    g_stdio_guard.stdout_saved = dup(STDOUT_FILENO);
    g_stdio_guard.stderr_saved = dup(STDERR_FILENO);
    close_on_exec(g_stdio_guard.stdout_saved);
    close_on_exec(g_stdio_guard.stderr_saved);
    g_stdio_guard.log_fd = log_fd;
    if (g_stdio_guard.stdout_saved < 0 || g_stdio_guard.stderr_saved < 0 ||
        dup2(log_fd, STDOUT_FILENO) < 0 || dup2(log_fd, STDERR_FILENO) < 0) {
        stdio_guard_end();
        return PSI_STATUS_ERROR;
    }
    g_stdio_guard.active = true;
    return PSI_STATUS_OK;
}

void apply_raw_mode(struct termios *attrs) noexcept {
    attrs->c_iflag &= static_cast<tcflag_t>(~(BRKINT | ICRNL | INPCK | ISTRIP | IXON));
    attrs->c_oflag &= static_cast<tcflag_t>(~(OPOST));
    attrs->c_cflag |= static_cast<tcflag_t>(CS8);
    attrs->c_lflag &= static_cast<tcflag_t>(~(ECHO | ICANON | IEXTEN | ISIG));
    attrs->c_cc[VMIN] = 0;
    attrs->c_cc[VTIME] = 0;
}

void fprint_shell_quoted(FILE *out, const char *text) {
    std::fputc('\'', out);
    for (const char *p = (text != nullptr ? text : ""); *p != '\0'; ++p) {
        if (*p == '\'') {
            std::fputs("'\\''", out);
        } else {
            std::fputc(*p, out);
        }
    }
    std::fputc('\'', out);
}

void print_resume_command(const psi_session *session) {
    if (session == nullptr) {
        return;
    }
    if (session->id != nullptr && session->id[0] != '\0') {
        std::fputs("\nResume with: psi --session ", stdout);
        fprint_shell_quoted(stdout, session->id);
        std::fputc('\n', stdout);
        std::fflush(stdout);
        return;
    }
    if (session->path != nullptr && session->path[0] != '\0') {
        std::fputs("\nResume with: psi --session ", stdout);
        fprint_shell_quoted(stdout, session->path);
        std::fputc('\n', stdout);
        std::fflush(stdout);
    }
}

void write_enter_seq(FILE *out) {
    std::fputs("\033[?1049h", out);
    std::fputs(kEnableMouse, out);
    std::fputs(kEnableBracketedPaste, out);
    std::fputs("\033[?25h\033[2J\033[H", out);
}

void write_leave_seq(FILE *out) {
    std::fputs(kDisableBracketedPaste, out);
    std::fputs(kDisableMouse, out);
    std::fputs("\033[?2026l\033[0m\033[?25h\033[?1049l", out);
}

void write_leave_inline_seq(FILE *out) {
    std::fputs(kDisableBracketedPaste, out);
    std::fputs("\033[?2026l\033[0m\033[?25h", out);
}

int enter_terminal() {
    if (tcgetattr(STDIN_FILENO, &g_original_termios) != 0) {
        std::perror("tcgetattr");
        return PSI_STATUS_ERROR;
    }
    g_has_original_termios = true;
    struct termios raw_attrs = g_original_termios;
    apply_raw_mode(&raw_attrs);
    if (tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw_attrs) != 0) {
        std::perror("tcsetattr");
        return PSI_STATUS_ERROR;
    }
    std::fputs(kEnableBracketedPaste, stdout);
    std::fflush(stdout);
    return PSI_STATUS_OK;
}

void leave_terminal() {
    if (g_alt_screen_active) {
        write_leave_seq(stdout);
        g_alt_screen_active = false;
    } else {
        write_leave_inline_seq(stdout);
    }
    std::fflush(stdout);
    if (g_has_original_termios) {
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &g_original_termios);
    }
    g_alt_screen_active = false;
}

void atexit_restore() {
    stdio_guard_end();
    if (g_has_original_termios) {
        leave_terminal();
        g_has_original_termios = false;
    }
    if (g_terminal_fd >= 0) {
        close(g_terminal_fd);
        g_terminal_fd = -1;
    }
}

int install_atexit() {
    static bool installed = false;
    if (!installed) {
        if (std::atexit(atexit_restore) != 0) {
            return PSI_STATUS_ERROR;
        }
        installed = true;
    }
    return PSI_STATUS_OK;
}

} // namespace

void psi_tui_write_terminal(const char *text, size_t length) {
    if (text == nullptr || length == 0u || g_terminal_fd < 0) {
        return;
    }
    size_t offset = 0u;
    while (offset < length) {
        const ssize_t written = write(g_terminal_fd, text + offset, length - offset);
        if (written > 0) {
            offset += static_cast<size_t>(written);
        } else if (written < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
}

void psi_tui_set_alt_screen_active(int active) {
    g_alt_screen_active = active != 0;
}

int psi_tui_suspend_terminal() {
    stdio_guard_end();
    if (g_alt_screen_active) {
        write_leave_seq(stdout);
    } else {
        write_leave_inline_seq(stdout);
    }
    std::fflush(stdout);
    if (g_has_original_termios && tcsetattr(STDIN_FILENO, TCSAFLUSH, &g_original_termios) != 0) {
        return PSI_STATUS_ERROR;
    }
    return PSI_STATUS_OK;
}

int psi_tui_resume_terminal() {
    if (!g_has_original_termios) {
        return PSI_STATUS_ERROR;
    }
    struct termios raw_attrs = g_original_termios;
    apply_raw_mode(&raw_attrs);
    if (tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw_attrs) != 0) {
        return PSI_STATUS_ERROR;
    }
    if (g_alt_screen_active) {
        write_enter_seq(stdout);
    } else {
        std::fputs(kEnableBracketedPaste, stdout);
    }
    std::fflush(stdout);
    return stdio_guard_begin();
}

int psi_run_tui_mode(const psi_cli_options *options) {
    if (!isatty(fileno(stdin)) || !isatty(fileno(stdout))) [[unlikely]] {
        std::fprintf(stderr, "TUI mode requires a terminal\n");
        return PSI_STATUS_ERROR;
    }

    psi_session session{};
    psi_session_init(&session);

    psi_vm vm{};
    int status = psi_vm_init(&vm, options->boot_file, stdin, stdout, stderr,
        options->load_extensions, 1, options->trust_override);
    if (status != PSI_STATUS_OK) [[unlikely]] {
        psi_session_free(&session);
        return status;
    }
    psi_vm_bind_session(&vm, &session);

    psi_abort_signal abort_signal{};
    psi_abort_signal_init(&abort_signal);
    vm.host.abort_signal = &abort_signal;

    std::setlocale(LC_CTYPE, "");
    if (install_atexit() != PSI_STATUS_OK || enter_terminal() != PSI_STATUS_OK) [[unlikely]] {
        psi_vm_destroy(&vm);
        psi_session_free(&session);
        return PSI_STATUS_ERROR;
    }
    g_terminal_fd = dup(STDOUT_FILENO);
    close_on_exec(g_terminal_fd);
    if (g_terminal_fd < 0 || stdio_guard_begin() != PSI_STATUS_OK) [[unlikely]] {
        stdio_guard_end();
        leave_terminal();
        g_has_original_termios = false;
        if (g_terminal_fd >= 0) {
            close(g_terminal_fd);
            g_terminal_fd = -1;
        }
        psi_vm_destroy(&vm);
        psi_session_free(&session);
        std::fprintf(stderr, "failed to establish TUI terminal ownership\n");
        return PSI_STATUS_ERROR;
    }

    psi_vm_set_tui_active(&vm, 1);
    status = psi_vm_run_lua_mode(&vm, "tui", options);
    psi_vm_set_tui_active(&vm, 0);

    stdio_guard_end();
    leave_terminal();
    g_has_original_termios = false;
    close(g_terminal_fd);
    g_terminal_fd = -1;
    if (!options->no_session) {
        print_resume_command(&session);
    }
    psi_vm_destroy(&vm);
    psi_session_free(&session);
    return status;
}

#else

void psi_tui_write_terminal(const char *text, size_t length) {
    PSI_UNUSED(text);
    PSI_UNUSED(length);
}

void psi_tui_set_alt_screen_active(int active) {
    PSI_UNUSED(active);
}

int psi_tui_suspend_terminal() {
    return PSI_STATUS_ERROR;
}

int psi_tui_resume_terminal() {
    return PSI_STATUS_ERROR;
}

int psi_run_tui_mode(const psi_cli_options *options) {
    PSI_UNUSED(options);
    std::fprintf(stderr, "TUI mode is not compiled in\n");
    return PSI_STATUS_ERROR;
}

#endif
