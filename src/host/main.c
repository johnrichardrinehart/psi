/* Process entry point: boots Goose runtime, parses CLI via src/goose/cli.goose,
 * and dispatches into Lua 5.5 / TUI modes. */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "psi/goose_bridge.h"
#include "psi/runtime.h"

#ifndef PSI_ENABLE_TUI
#define PSI_ENABLE_TUI 0
#endif

#ifndef PSI_LUA_BOOT_FILE
#define PSI_LUA_BOOT_FILE ""
#endif

static char *dup_gs_bytes(const uint8_t *ptr, int64_t len) {
    size_t n = (len > 0 && ptr != NULL) ? (size_t)len : 0u;
    char *s = (char *)malloc(n + 1u);
    if (s == NULL) {
        return NULL;
    }
    if (n > 0u) {
        memcpy(s, ptr, n);
    }
    s[n] = '\0';
    return s;
}

void psi_cli_usage(const char *program_name) {
    gs_i64 len = 0;
    const uint8_t *usage = psi_gs_cli_usage(psi_sl_from_cstr(program_name), &len);
    if (usage != NULL && len > 0) {
        (void)fwrite(usage, 1u, (size_t)len, stdout);
    }
}

int main(int argc, char **argv) {
    goose_init(argc, argv);
    psi_c_set_argv(argc, argv);

    const char *prog = (argc > 0 && argv != NULL && argv[0] != NULL) ? argv[0] : "psi";

    if (!psi_gs_cli_parse(argc, PSI_ENABLE_TUI ? 1u : 0u, psi_sl_from_cstr(PSI_LUA_BOOT_FILE))) {
        gs_i64 elen = 0;
        const uint8_t *err = psi_gs_cli_error(&elen);
        if (err != NULL && elen > 0) {
            (void)fwrite(err, 1u, (size_t)elen, stderr);
        }
        psi_cli_usage(prog);
        goose_exit();
        return 1;
    }

    __typeof__(psi_gs_cli_options()) gopts = psi_gs_cli_options();
    if (gopts.mode_g == PSI_CLI_MODE_HELP) {
        psi_cli_usage(prog);
        fflush(stdout);
        _exit(0);
    }
    if (gopts.mode_g == PSI_CLI_MODE_VERSION) {
        fputs(PSI_VERSION "\n", stdout);
        fflush(stdout);
        _exit(0);
    }

    struct psi_cli_options opts;
    memset(&opts, 0, sizeof(opts));
    opts.mode = (enum psi_cli_mode)gopts.mode_g;
    opts.keep_recent = (long)gopts.keep_recent_g;
    opts.max_tokens = (long)gopts.max_tokens_g;
    opts.load_extensions = (int)gopts.load_extensions_g;
    opts.no_context_files = (int)gopts.no_context_files_g;
    opts.no_prompt_templates = (int)gopts.no_prompt_templates_g;
    opts.no_session = (int)gopts.no_session_g;
    opts.resume = (int)gopts.resume_g;
    opts.continue_recent = (int)gopts.continue_recent_g;
    opts.trust_override = (int)gopts.trust_override_g;

    gs_i64 n = 0;
    char *boot_s = NULL;
    char *payload_s = NULL;
    char *session_s = NULL;
    char *model_s = NULL;
    char *thinking_s = NULL;
    char *layout_s = NULL;
    char *template_s = NULL;

    const uint8_t *p = psi_gs_cli_boot(&n);
    boot_s = dup_gs_bytes(p, n);
    opts.boot_file = boot_s != NULL ? boot_s : "";

    if (gopts.has_payload_g) {
        p = psi_gs_cli_payload(&n);
        payload_s = dup_gs_bytes(p, n);
        opts.payload = payload_s;
    }
    if (gopts.has_session_file_g) {
        p = psi_gs_cli_session(&n);
        session_s = dup_gs_bytes(p, n);
        opts.session_file = session_s;
    }
    if (gopts.has_model_g) {
        p = psi_gs_cli_model(&n);
        model_s = dup_gs_bytes(p, n);
        opts.model = model_s;
    }
    if (gopts.has_thinking_g) {
        p = psi_gs_cli_thinking(&n);
        thinking_s = dup_gs_bytes(p, n);
        opts.thinking_level = thinking_s;
    }
    if (gopts.has_layout_g) {
        p = psi_gs_cli_layout(&n);
        layout_s = dup_gs_bytes(p, n);
        opts.layout_mode = layout_s;
    }
    if (gopts.has_prompt_template_g) {
        p = psi_gs_cli_template(&n);
        template_s = dup_gs_bytes(p, n);
        opts.prompt_template_file = template_s;
    }

    int status = psi_run_print_mode_dispatch(&opts);

    free(boot_s);
    free(payload_s);
    free(session_s);
    free(model_s);
    free(thinking_s);
    free(layout_s);
    free(template_s);
    goose_exit();
    return status == PSI_STATUS_OK ? 0 : 1;
}
