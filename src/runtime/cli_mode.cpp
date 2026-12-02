#include "psi/runtime.hpp"

#include <cctype>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string_view>
#include <unistd.h>

#include "psi/abort.hpp"
#include "psi/session.hpp"
#include "psi/vm.hpp"

namespace {

psi_abort_signal *g_print_abort = nullptr;
struct sigaction g_prev_sigint_sa{};
bool g_sigint_installed = false;

void print_sigint_handler(int sig) {
    PSI_UNUSED(sig);
    if (g_print_abort != nullptr) {
        g_print_abort->flag = 1;
    }
}

void install_sigint(psi_abort_signal *sig) {
    g_print_abort = sig;
    struct sigaction sa{};
    sa.sa_handler = print_sigint_handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    if (sigaction(SIGINT, &sa, &g_prev_sigint_sa) == 0) {
        g_sigint_installed = true;
    }
}

void restore_sigint() {
    if (g_sigint_installed) {
        sigaction(SIGINT, &g_prev_sigint_sa, nullptr);
        g_sigint_installed = false;
    }
    g_print_abort = nullptr;
}

const char *mode_name(psi_cli_mode mode) noexcept {
    switch (mode) {
    case PSI_CLI_MODE_PRINT:
        return "print";
    case PSI_CLI_MODE_EVAL:
        return "eval";
    case PSI_CLI_MODE_REPL:
        return "repl";
    case PSI_CLI_MODE_SYSTEM_PROMPT:
        return "system-prompt";
    case PSI_CLI_MODE_AGENT:
        return "agent";
    case PSI_CLI_MODE_COMPACT:
        return "compact";
    default:
        return nullptr;
    }
}

bool env_truthy(const char *name) noexcept {
    const char *value = std::getenv(name);
    if (value == nullptr || value[0] == '\0') {
        return false;
    }
    const std::string_view sv(value);
    return sv == "1" || sv == "on" || sv == "true" || sv == "yes" || sv == "ON" || sv == "TRUE" ||
        sv == "YES";
}

bool env_falsey(const char *name) noexcept {
    const char *value = std::getenv(name);
    if (value == nullptr || value[0] == '\0') {
        return false;
    }
    const std::string_view sv(value);
    return sv == "0" || sv == "off" || sv == "false" || sv == "no" || sv == "OFF" ||
        sv == "FALSE" || sv == "NO";
}

bool env_nonempty(const char *name) noexcept {
    const char *value = std::getenv(name);
    return value != nullptr && value[0] != '\0';
}

bool ascii_contains_ci(const char *haystack, const char *needle) noexcept {
    if (haystack == nullptr || needle == nullptr) {
        return false;
    }
    const size_t needle_len = std::strlen(needle);
    if (needle_len == 0u) {
        return true;
    }
    for (size_t i = 0u; haystack[i] != '\0'; ++i) {
        size_t j = 0u;
        for (; j < needle_len; ++j) {
            const unsigned char a = static_cast<unsigned char>(haystack[i + j]);
            const unsigned char b = static_cast<unsigned char>(needle[j]);
            if (a == 0u) {
                return false;
            }
            if (std::tolower(a) != std::tolower(b)) {
                break;
            }
        }
        if (j == needle_len) {
            return true;
        }
    }
    return false;
}

bool windows_environment() noexcept {
    const char *os = std::getenv("OS");
    return os != nullptr && std::strcmp(os, "Windows_NT") == 0;
}

bool windows_ansi_terminal() noexcept {
    if (!windows_environment()) {
        return true;
    }
    if (env_falsey("PSI_ANSI")) {
        return false;
    }
    if (env_truthy("PSI_ANSI")) {
        return true;
    }
    if (env_nonempty("WT_SESSION") || env_nonempty("ANSICON") || env_nonempty("MSYSTEM")) {
        return true;
    }
    if (ascii_contains_ci(std::getenv("TERM_PROGRAM"), "mintty")) {
        return true;
    }
    if (const char *conemu = std::getenv("ConEmuANSI"); conemu != nullptr) {
        const std::string_view sv(conemu);
        if (sv == "ON" || sv == "on" || sv == "1" || sv == "true" || sv == "TRUE") {
            return true;
        }
    }
    if (const char *term = std::getenv("TERM"); term != nullptr && term[0] != '\0' &&
        std::strcmp(term, "dumb") != 0 &&
        (ascii_contains_ci(term, "cygwin") || ascii_contains_ci(term, "msys") ||
            ascii_contains_ci(term, "mintty"))) {
        return true;
    }
    return true;
}

int run_via_lua(const psi_cli_options *options) {
    const char *mname = mode_name(options->mode);
    if (mname == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }

    psi_session session{};
    psi_session_init(&session);

    psi_vm vm{};
    const int interactive =
        (options->mode == PSI_CLI_MODE_REPL && isatty(fileno(stdin)) && isatty(fileno(stdout))) ?
        1 :
        0;
    int status = psi_vm_init(&vm, options->boot_file, stdin, stdout, stderr,
        options->load_extensions, interactive, options->trust_override);
    if (status != PSI_STATUS_OK) [[unlikely]] {
        psi_session_free(&session);
        return status;
    }
    psi_vm_bind_session(&vm, &session);

    static psi_abort_signal abort_signal;
    psi_abort_signal_init(&abort_signal);
    vm.host.abort_signal = &abort_signal;
    install_sigint(&abort_signal);

    status = psi_vm_run_lua_mode(&vm, mname, options);

    restore_sigint();
    psi_vm_destroy(&vm);
    psi_session_free(&session);
    return status;
}

} // namespace

int psi_run_print_mode_dispatch(const psi_cli_options *options) {
    if (options->mode == PSI_CLI_MODE_TUI) {
        if (!windows_ansi_terminal()) {
            psi_cli_options fallback = *options;
            std::fprintf(stderr, "psi: ANSI/TUI disabled by PSI_ANSI=0; starting --repl instead\n");
            std::fflush(stderr);
            fallback.mode = PSI_CLI_MODE_REPL;
            return run_via_lua(&fallback);
        }
        return psi_run_tui_mode(options);
    }
    return run_via_lua(options);
}
