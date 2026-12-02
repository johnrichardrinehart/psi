#pragma once

#include "psi/common.hpp"

enum psi_cli_mode {
    PSI_CLI_MODE_HELP = 0,
    PSI_CLI_MODE_VERSION = 1,
    PSI_CLI_MODE_PRINT = 2,
    PSI_CLI_MODE_EVAL = 3,
    PSI_CLI_MODE_REPL = 4,
    PSI_CLI_MODE_SYSTEM_PROMPT = 5,
    PSI_CLI_MODE_AGENT = 6,
    PSI_CLI_MODE_COMPACT = 7,
    PSI_CLI_MODE_TUI = 8
};

struct psi_cli_options {
    psi_cli_mode mode = PSI_CLI_MODE_REPL;
    const char *payload = nullptr;
    const char *boot_file = PSI_LUA_BOOT_FILE;
    const char *session_file = nullptr;
    const char *model = nullptr;
    const char *thinking_level = nullptr;
    const char *layout_mode = nullptr;
    const char *prompt_template_file = nullptr;
    long max_tokens = 0;
    long keep_recent = 12;
    int resume = 0;
    int continue_recent = 0;
    int no_session = 0;
    int load_extensions = 1;
    int no_context_files = 0;
    int no_prompt_templates = 0;
    int trust_override = -1;
};

int psi_cli_parse(psi_cli_options *options, int argc, char **argv);
PSI_COLD void psi_cli_usage(const char *program_name);
int psi_run_tui_mode(const psi_cli_options *options);
int psi_run_print_mode_dispatch(const psi_cli_options *options);
void psi_tui_write_terminal(const char *text, size_t length);
void psi_tui_set_alt_screen_active(int active);
int psi_tui_suspend_terminal();
int psi_tui_resume_terminal();
