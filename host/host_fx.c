/* Thin Roc platform host effects for psi.
 *
 * Pure CLI parsing, validation, usage text, and Windows ANSI environment
 * resolution live in Roc (roc/Cli.roc, roc/Runtime.roc, roc/main.roc).
 * This file provides the effectful boundary: env lookups, stdout/stderr,
 * SIGINT wiring, and launching the embedded Lua 5.5 VM / TUI mode.
 */

#include "roc_abi.h"

#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <io.h>
#else
#include <unistd.h>
#endif

#include "psi/abort.h"
#include "psi/runtime.h"
#include "psi/session.h"
#include "psi/vm.h"

#ifndef PSI_ENABLE_TUI
#define PSI_ENABLE_TUI 0
#endif

#ifndef PSI_LUA_BOOT_FILE
#define PSI_LUA_BOOT_FILE ""
#endif

static struct psi_abort_signal *g_print_abort = NULL;
static struct sigaction g_prev_sigint_sa;
static int g_sigint_installed = 0;

static void psi_print_sigint_handler(int sig) {
    (void)sig;
    if (g_print_abort != NULL) {
        g_print_abort->flag = 1;
    }
}

static void psi_install_sigint(struct psi_abort_signal *sig) {
    struct sigaction sa;
    g_print_abort = sig;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = psi_print_sigint_handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    if (sigaction(SIGINT, &sa, &g_prev_sigint_sa) == 0) {
        g_sigint_installed = 1;
    }
}

static void psi_restore_sigint(void) {
    if (g_sigint_installed) {
        sigaction(SIGINT, &g_prev_sigint_sa, NULL);
        g_sigint_installed = 0;
    }
    g_print_abort = NULL;
}

static const char *psi_mode_name(enum psi_cli_mode mode) {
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
        return NULL;
    }
}

static enum psi_cli_mode psi_mode_from_name(const char *name) {
    if (name == NULL) {
        return PSI_CLI_MODE_REPL;
    }
    if (strcmp(name, "print") == 0) {
        return PSI_CLI_MODE_PRINT;
    }
    if (strcmp(name, "eval") == 0) {
        return PSI_CLI_MODE_EVAL;
    }
    if (strcmp(name, "repl") == 0) {
        return PSI_CLI_MODE_REPL;
    }
    if (strcmp(name, "system-prompt") == 0) {
        return PSI_CLI_MODE_SYSTEM_PROMPT;
    }
    if (strcmp(name, "agent") == 0) {
        return PSI_CLI_MODE_AGENT;
    }
    if (strcmp(name, "compact") == 0) {
        return PSI_CLI_MODE_COMPACT;
    }
    if (strcmp(name, "tui") == 0) {
        return PSI_CLI_MODE_TUI;
    }
    if (strcmp(name, "help") == 0) {
        return PSI_CLI_MODE_HELP;
    }
    if (strcmp(name, "version") == 0) {
        return PSI_CLI_MODE_VERSION;
    }
    return PSI_CLI_MODE_REPL;
}

static int psi_run_via_lua(const struct psi_cli_options *options) {
    struct psi_vm vm;
    struct psi_session session;
    const char *mode_name;
    int status;

    mode_name = psi_mode_name(options->mode);
    if (mode_name == NULL) {
        return PSI_STATUS_ERROR;
    }

    psi_session_init(&session);
    status = psi_vm_init(&vm, options->boot_file, stdin, stdout, stderr, options->load_extensions,
        options->mode == PSI_CLI_MODE_REPL && isatty(fileno(stdin)) && isatty(fileno(stdout)),
        options->trust_override);
    if (status != PSI_STATUS_OK) {
        psi_session_free(&session);
        return status;
    }
    psi_vm_bind_session(&vm, &session);

    {
        static struct psi_abort_signal abort_signal;
        psi_abort_signal_init(&abort_signal);
        vm.host.abort_signal = &abort_signal;
        psi_install_sigint(&abort_signal);
    }

    status = psi_vm_run_lua_mode(&vm, mode_name, options);

    psi_restore_sigint();
    psi_vm_destroy(&vm);
    psi_session_free(&session);
    return status;
}

int psi_run_print_mode_dispatch(const struct psi_cli_options *options) {
    if (options->mode == PSI_CLI_MODE_TUI) {
        return psi_run_tui_mode(options);
    }
    return psi_run_via_lua(options);
}

struct decoded_opts {
    struct psi_cli_options opts;
    char *payload_buf;
    char *boot_buf;
    char *session_buf;
    char *model_buf;
    char *thinking_buf;
    char *layout_buf;
    char *template_buf;
    int has_payload;
    int has_session_file;
    int has_model;
    int has_thinking_level;
    int has_layout_mode;
    int has_prompt_template_file;
};

static void decoded_opts_free(struct decoded_opts *d) {
    free(d->payload_buf);
    free(d->boot_buf);
    free(d->session_buf);
    free(d->model_buf);
    free(d->thinking_buf);
    free(d->layout_buf);
    free(d->template_buf);
}

static char *dup_slice(const char *p, size_t len) {
    char *s = (char *)malloc(len + 1);
    if (s == NULL) {
        return NULL;
    }
    if (len > 0) {
        memcpy(s, p, len);
    }
    s[len] = '\0';
    return s;
}

static int decode_cli_options(const char *data, size_t len, struct decoded_opts *out) {
    memset(out, 0, sizeof(*out));
    out->opts.mode = PSI_ENABLE_TUI ? PSI_CLI_MODE_TUI : PSI_CLI_MODE_REPL;
    out->opts.boot_file = PSI_LUA_BOOT_FILE;
    out->opts.keep_recent = 12l;
    out->opts.load_extensions = 1;
    out->opts.trust_override = -1;

    size_t i = 0;
    while (i < len) {
        size_t eq = i;
        while (eq < len && data[eq] != '=') {
            eq++;
        }
        if (eq >= len) {
            return -1;
        }
        const char *key = data + i;
        size_t key_len = eq - i;

        size_t colon = eq + 1;
        size_t val_len = 0;
        while (colon < len && data[colon] >= '0' && data[colon] <= '9') {
            val_len = val_len * 10u + (size_t)(data[colon] - '0');
            colon++;
        }
        if (colon >= len || data[colon] != ':') {
            return -1;
        }
        size_t val_start = colon + 1;
        if (val_start + val_len > len) {
            return -1;
        }
        const char *val = data + val_start;
        char *val_str = dup_slice(val, val_len);
        if (val_str == NULL) {
            return -1;
        }

        if (key_len == 4 && memcmp(key, "mode", 4) == 0) {
            out->opts.mode = psi_mode_from_name(val_str);
            free(val_str);
        } else if (key_len == 11 && memcmp(key, "has_payload", 11) == 0) {
            out->has_payload = strcmp(val_str, "1") == 0;
            free(val_str);
        } else if (key_len == 7 && memcmp(key, "payload", 7) == 0) {
            free(out->payload_buf);
            out->payload_buf = val_str;
        } else if (key_len == 9 && memcmp(key, "boot_file", 9) == 0) {
            free(out->boot_buf);
            out->boot_buf = val_str;
            out->opts.boot_file = out->boot_buf;
        } else if (key_len == 16 && memcmp(key, "has_session_file", 16) == 0) {
            out->has_session_file = strcmp(val_str, "1") == 0;
            free(val_str);
        } else if (key_len == 12 && memcmp(key, "session_file", 12) == 0) {
            free(out->session_buf);
            out->session_buf = val_str;
        } else if (key_len == 9 && memcmp(key, "has_model", 9) == 0) {
            out->has_model = strcmp(val_str, "1") == 0;
            free(val_str);
        } else if (key_len == 5 && memcmp(key, "model", 5) == 0) {
            free(out->model_buf);
            out->model_buf = val_str;
        } else if (key_len == 18 && memcmp(key, "has_thinking_level", 18) == 0) {
            out->has_thinking_level = strcmp(val_str, "1") == 0;
            free(val_str);
        } else if (key_len == 14 && memcmp(key, "thinking_level", 14) == 0) {
            free(out->thinking_buf);
            out->thinking_buf = val_str;
        } else if (key_len == 15 && memcmp(key, "has_layout_mode", 15) == 0) {
            out->has_layout_mode = strcmp(val_str, "1") == 0;
            free(val_str);
        } else if (key_len == 11 && memcmp(key, "layout_mode", 11) == 0) {
            free(out->layout_buf);
            out->layout_buf = val_str;
        } else if (key_len == 24 && memcmp(key, "has_prompt_template_file", 24) == 0) {
            out->has_prompt_template_file = strcmp(val_str, "1") == 0;
            free(val_str);
        } else if (key_len == 20 && memcmp(key, "prompt_template_file", 20) == 0) {
            free(out->template_buf);
            out->template_buf = val_str;
        } else if (key_len == 10 && memcmp(key, "max_tokens", 10) == 0) {
            out->opts.max_tokens = strtol(val_str, NULL, 10);
            free(val_str);
        } else if (key_len == 11 && memcmp(key, "keep_recent", 11) == 0) {
            out->opts.keep_recent = strtol(val_str, NULL, 10);
            free(val_str);
        } else if (key_len == 6 && memcmp(key, "resume", 6) == 0) {
            out->opts.resume = strcmp(val_str, "1") == 0;
            free(val_str);
        } else if (key_len == 15 && memcmp(key, "continue_recent", 15) == 0) {
            out->opts.continue_recent = strcmp(val_str, "1") == 0;
            free(val_str);
        } else if (key_len == 10 && memcmp(key, "no_session", 10) == 0) {
            out->opts.no_session = strcmp(val_str, "1") == 0;
            free(val_str);
        } else if (key_len == 15 && memcmp(key, "load_extensions", 15) == 0) {
            out->opts.load_extensions = strcmp(val_str, "1") == 0;
            free(val_str);
        } else if (key_len == 16 && memcmp(key, "no_context_files", 16) == 0) {
            out->opts.no_context_files = strcmp(val_str, "1") == 0;
            free(val_str);
        } else if (key_len == 19 && memcmp(key, "no_prompt_templates", 19) == 0) {
            out->opts.no_prompt_templates = strcmp(val_str, "1") == 0;
            free(val_str);
        } else if (key_len == 14 && memcmp(key, "trust_override", 14) == 0) {
            out->opts.trust_override = (int)strtol(val_str, NULL, 10);
            free(val_str);
        } else {
            free(val_str);
        }

        i = val_start + val_len;
        if (i < len && data[i] == '\n') {
            i++;
        }
    }

    out->opts.payload = out->has_payload ? out->payload_buf : NULL;
    out->opts.session_file = out->has_session_file ? out->session_buf : NULL;
    out->opts.model = out->has_model ? out->model_buf : NULL;
    out->opts.thinking_level = out->has_thinking_level ? out->thinking_buf : NULL;
    out->opts.layout_mode = out->has_layout_mode ? out->layout_buf : NULL;
    out->opts.prompt_template_file = out->has_prompt_template_file ? out->template_buf : NULL;
    return 0;
}

/* ---- Roc hosted effects (roc/platform/Host.roc) ---- */

/* Return RocStr by value so the C compiler uses the platform ABI's indirect
 * return register (rdi on x86_64 SysV, x8 on aarch64 AAPCS64), matching
 * LLVM's `ptr sret(%str.RocStr)` declaration emitted by Roc. */
RocStr roc_fx_get_env(const RocStr *name) {
    char *key = roc_str_to_cstr(name);
    const char *val = key != NULL ? getenv(key) : NULL;
    free(key);
    return roc_str_from_cstr(val != NULL ? val : "");
}

void roc_fx_write_stdout(const RocStr *text) {
    size_t len = roc_str_len(text);
    if (len > 0) {
        fwrite(roc_str_bytes(text), 1, len, stdout);
        fflush(stdout);
    }
}

void roc_fx_write_stderr(const RocStr *text) {
    size_t len = roc_str_len(text);
    if (len > 0) {
        fwrite(roc_str_bytes(text), 1, len, stderr);
        fflush(stderr);
    }
}

bool roc_fx_is_windows_host(void) {
#ifdef _WIN32
    return true;
#else
    return false;
#endif
}

bool roc_fx_tui_compiled_in(void) {
    return PSI_ENABLE_TUI != 0;
}

RocStr roc_fx_default_boot_file(void) {
    return roc_str_from_cstr(PSI_LUA_BOOT_FILE);
}

int32_t roc_fx_run_mode(const RocStr *encoded) {
    struct decoded_opts d;
    if (decode_cli_options(roc_str_bytes(encoded), roc_str_len(encoded), &d) != 0) {
        fprintf(stderr, "psi: failed to decode CLI options from Roc host\n");
        decoded_opts_free(&d);
        return 1;
    }
    int status = psi_run_print_mode_dispatch(&d.opts);
    decoded_opts_free(&d);
    return status == PSI_STATUS_OK ? 0 : 1;
}
