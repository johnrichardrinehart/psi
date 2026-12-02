#pragma once

#include "psi/common.hpp"

struct psi_abort_signal;
struct psi_http_stream;

int psi_http_global_init();
void *psi_http_share_handle();

int psi_http_stream_begin(const char *url, const char *const *header_lines, size_t header_count,
    const char *body, size_t body_len, const psi_abort_signal *abort_signal, psi_http_stream **out);

int psi_http_stream_poll(psi_http_stream *h, int timeout_ms, char **chunk, size_t *chunk_len);

long psi_http_stream_finish(psi_http_stream *h, char **error_message);

long psi_http_stream_finish_owned(psi_http_stream **slot, char **error_message);
