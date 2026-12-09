/* TLS bundle discovery for libcurl (zero zlib). */

#include <curl/curl.h>
#include <pthread.h>
#include <stdlib.h>
#include <unistd.h>

#include "psi/common.h"
#include "psi/http_tls.h"

#ifdef PSI_HAVE_EMBEDDED_CA
#include "psi/embedded_data.h"
#endif

#ifndef PSI_CA_BUNDLE_FILE
#define PSI_CA_BUNDLE_FILE ""
#endif

#define PSI_HTTP_LOW_SPEED_LIMIT 1L
#define PSI_HTTP_CONNECT_TIMEOUT_DEFAULT_MS 15000L
#define PSI_HTTP_IDLE_TIMEOUT_DEFAULT_MS 300000L
#define PSI_HTTP_TCP_KEEPIDLE_SECS 30L
#define PSI_HTTP_TCP_KEEPINTVL_SECS 15L

static int psi_http_path_readable(const char *path) {
    return path != NULL && path[0] != '\0' && access(path, R_OK) == 0;
}

static long psi_http_env_long(const char *name, long fallback) {
    const char *value = getenv(name);
    char *end = NULL;
    long parsed;

    if (value == NULL || value[0] == '\0')
        return fallback;
    parsed = strtol(value, &end, 10);
    if (end == value || parsed < 0L)
        return fallback;
    return parsed;
}

static long psi_http_ceil_seconds(long ms) {
    if (ms <= 0L)
        return 0L;
    return (ms + 999L) / 1000L;
}

static const char *psi_http_ca_bundle_path(void) {
    static const char *const env_names[] = {
        "PSI_CA_BUNDLE",
        "CURL_CA_BUNDLE",
        "SSL_CERT_FILE",
        "NIX_SSL_CERT_FILE",
    };
    for (size_t i = 0u; i < sizeof(env_names) / sizeof(env_names[0]); i++) {
        const char *value = getenv(env_names[i]);
        if (psi_http_path_readable(value))
            return value;
    }
    if (psi_http_path_readable(PSI_CA_BUNDLE_FILE))
        return PSI_CA_BUNDLE_FILE;
    return NULL;
}

static pthread_once_t psi_http_tls_once = PTHREAD_ONCE_INIT;
static char *psi_http_tls_bundle_path = NULL;

static void psi_http_tls_resolve_cb(void) {
    const char *ca_bundle = psi_http_ca_bundle_path();
    if (ca_bundle != NULL) {
        psi_http_tls_bundle_path = psi_strdup(ca_bundle);
    }
}

void psi_http_configure_tls(void *curl) {
    CURL *handle = (CURL *)curl;

    if (handle == NULL)
        return;

    pthread_once(&psi_http_tls_once, psi_http_tls_resolve_cb);

    if (psi_http_tls_bundle_path != NULL) {
        curl_easy_setopt(handle, CURLOPT_CAINFO, psi_http_tls_bundle_path);
        return;
    }

#ifdef PSI_HAVE_EMBEDDED_CA
    if (psi_embedded_ca_count > 0u && psi_embedded_ca_table[0].data != NULL &&
        psi_embedded_ca_table[0].len > 0u) {
        struct curl_blob blob;
        blob.data = (void *)psi_embedded_ca_table[0].data;
        blob.len = psi_embedded_ca_table[0].len;
        blob.flags = CURL_BLOB_COPY;
        curl_easy_setopt(handle, CURLOPT_CAINFO_BLOB, &blob);
    }
#endif
}

static long psi_http_idle_timeout_secs(void) {
    long ms = psi_http_env_long("PSI_HTTP_IDLE_TIMEOUT_MS", -1L);
    if (ms >= 0L)
        return psi_http_ceil_seconds(ms);

    const char *value = getenv("PSI_HTTP_IDLE_TIMEOUT");
    if (value == NULL || value[0] == '\0')
        return psi_http_ceil_seconds(PSI_HTTP_IDLE_TIMEOUT_DEFAULT_MS);
    char *end = NULL;
    long secs = strtol(value, &end, 10);
    if (end == value || *end != '\0' || secs < 0L)
        return psi_http_ceil_seconds(PSI_HTTP_IDLE_TIMEOUT_DEFAULT_MS);
    return secs;
}

void psi_http_configure_resilience(void *curl) {
    CURL *handle = (CURL *)curl;
    if (handle == NULL)
        return;

    long connect_ms =
        psi_http_env_long("PSI_HTTP_CONNECT_TIMEOUT_MS", PSI_HTTP_CONNECT_TIMEOUT_DEFAULT_MS);
    if (connect_ms > 0L)
        curl_easy_setopt(handle, CURLOPT_CONNECTTIMEOUT_MS, connect_ms);

    curl_easy_setopt(handle, CURLOPT_TCP_KEEPALIVE, 1L);
    curl_easy_setopt(handle, CURLOPT_TCP_KEEPIDLE, PSI_HTTP_TCP_KEEPIDLE_SECS);
    curl_easy_setopt(handle, CURLOPT_TCP_KEEPINTVL, PSI_HTTP_TCP_KEEPINTVL_SECS);

    long idle_secs = psi_http_idle_timeout_secs();
    if (idle_secs > 0L) {
        curl_easy_setopt(handle, CURLOPT_LOW_SPEED_LIMIT, PSI_HTTP_LOW_SPEED_LIMIT);
        curl_easy_setopt(handle, CURLOPT_LOW_SPEED_TIME, idle_secs);
    }

    long total_ms = psi_http_env_long("PSI_HTTP_TOTAL_TIMEOUT_MS", 0L);
    if (total_ms > 0L)
        curl_easy_setopt(handle, CURLOPT_TIMEOUT_MS, total_ms);
}
