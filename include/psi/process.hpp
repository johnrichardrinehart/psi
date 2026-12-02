#pragma once

#include "psi/common.hpp"

struct psi_abort_signal;
struct psi_process_handle;

using psi_process_progress_cb = void (*)(void *userdata, const char *chunk, size_t len);

int psi_process_run_shell(const char *command, char **output_text, int *exit_status, int *truncated,
    psi_process_progress_cb on_chunk, void *userdata, const psi_abort_signal *abort_signal);

int psi_process_run_argv(char *const argv[], char **output_text, int *exit_status, int *truncated,
    const psi_abort_signal *abort_signal);

int psi_process_begin(
    const char *command, const psi_abort_signal *abort_signal, psi_process_handle **out);

int psi_process_begin_argv(
    char *const argv[], const psi_abort_signal *abort_signal, psi_process_handle **out);

int psi_process_begin_stdio_argv(char *const argv[], const char *const *env_pairs, int env_count,
    const psi_abort_signal *abort_signal, psi_process_handle **out);

int psi_process_write(psi_process_handle *h, const char *data, size_t len);

int psi_process_try_write(psi_process_handle *h, const char *data, size_t len, size_t *written);

int psi_process_close_stdin(psi_process_handle *h);

int psi_process_terminate(psi_process_handle *h);

int psi_process_poll(psi_process_handle *h, int timeout_ms, char **chunk, size_t *chunk_len);

int psi_process_finish(psi_process_handle *h, char **output_text, int *exit_status, int *truncated);
