#include "psi/http_tls.hpp"

#include <cstdlib>
#include <pthread.h>
#include <unistd.h>

#include "psi/common.hpp"
#include "psi/http_curl_dl.hpp"

#ifdef PSI_HAVE_EMBEDDED_CA
#include "psi/embedded_data.hpp"
#endif

#ifndef PSI_CA_BUNDLE_FILE
#define PSI_CA_BUNDLE_FILE ""
#endif

namespace {

constexpr long kLowSpeedLimit = 1L;
constexpr long kConnectTimeoutDefaultMs = 15000L;
constexpr long kIdleTimeoutDefaultMs = 300000L;
constexpr long kTcpKeepIdleSecs = 30L;
constexpr long kTcpKeepIntvlSecs = 15L;

bool path_readable(const char *path) noexcept {
    return path != nullptr && path[0] != '\0' && access(path, R_OK) == 0;
}

long env_long(const char *name, long fallback) noexcept {
    const char *value = std::getenv(name);
    if (value == nullptr || value[0] == '\0') {
        return fallback;
    }
    char *end = nullptr;
    const long parsed = std::strtol(value, &end, 10);
    if (end == value || parsed < 0L) {
        return fallback;
    }
    return parsed;
}

long ceil_seconds(long ms) noexcept {
    if (ms <= 0L) {
        return 0L;
    }
    return (ms + 999L) / 1000L;
}

const char *ca_bundle_path() noexcept {
    static constexpr const char *kEnvNames[] = {
        "PSI_CA_BUNDLE",
        "CURL_CA_BUNDLE",
        "SSL_CERT_FILE",
        "NIX_SSL_CERT_FILE",
    };
    for (const char *name : kEnvNames) {
        const char *value = std::getenv(name);
        if (path_readable(value)) {
            return value;
        }
    }
    if (path_readable(PSI_CA_BUNDLE_FILE)) {
        return PSI_CA_BUNDLE_FILE;
    }
    return nullptr;
}

pthread_once_t g_tls_once = PTHREAD_ONCE_INIT;
char *g_tls_bundle_path = nullptr;

void tls_resolve_cb() noexcept {
    const char *ca_bundle = ca_bundle_path();
    if (ca_bundle != nullptr) {
        g_tls_bundle_path = psi_strdup(ca_bundle);
    }
}

long idle_timeout_secs() noexcept {
    const long ms = env_long("PSI_HTTP_IDLE_TIMEOUT_MS", -1L);
    if (ms >= 0L) {
        return ceil_seconds(ms);
    }
    const char *value = std::getenv("PSI_HTTP_IDLE_TIMEOUT");
    if (value == nullptr || value[0] == '\0') {
        return ceil_seconds(kIdleTimeoutDefaultMs);
    }
    char *end = nullptr;
    const long secs = std::strtol(value, &end, 10);
    if (end == value || *end != '\0' || secs < 0L) {
        return ceil_seconds(kIdleTimeoutDefaultMs);
    }
    return secs;
}

} // namespace

void psi_http_configure_tls(void *curl) {
    auto *handle = static_cast<CURL *>(curl);
    const psi::CurlApi *api = psi::curl_api();
    if (handle == nullptr || api == nullptr) [[unlikely]] {
        return;
    }

    pthread_once(&g_tls_once, tls_resolve_cb);

    if (g_tls_bundle_path != nullptr) {
        api->easy_setopt(handle, CURLOPT_CAINFO, g_tls_bundle_path);
        return;
    }

#ifdef PSI_HAVE_EMBEDDED_CA
    if (psi_embedded_ca_count > 0u && psi_embedded_ca_table[0].data != nullptr &&
        psi_embedded_ca_table[0].len > 0u) {
        struct curl_blob blob{};
        blob.data = const_cast<unsigned char *>(psi_embedded_ca_table[0].data);
        blob.len = psi_embedded_ca_table[0].len;
        blob.flags = CURL_BLOB_COPY;
        api->easy_setopt(handle, CURLOPT_CAINFO_BLOB, &blob);
    }
#endif
}

void psi_http_configure_resilience(void *curl) {
    auto *handle = static_cast<CURL *>(curl);
    const psi::CurlApi *api = psi::curl_api();
    if (handle == nullptr || api == nullptr) [[unlikely]] {
        return;
    }

    const long connect_ms = env_long("PSI_HTTP_CONNECT_TIMEOUT_MS", kConnectTimeoutDefaultMs);
    if (connect_ms > 0L) {
        api->easy_setopt(handle, CURLOPT_CONNECTTIMEOUT_MS, connect_ms);
    }

    api->easy_setopt(handle, CURLOPT_TCP_KEEPALIVE, 1L);
    api->easy_setopt(handle, CURLOPT_TCP_KEEPIDLE, kTcpKeepIdleSecs);
    api->easy_setopt(handle, CURLOPT_TCP_KEEPINTVL, kTcpKeepIntvlSecs);

    const long idle_secs = idle_timeout_secs();
    if (idle_secs > 0L) {
        api->easy_setopt(handle, CURLOPT_LOW_SPEED_LIMIT, kLowSpeedLimit);
        api->easy_setopt(handle, CURLOPT_LOW_SPEED_TIME, idle_secs);
    }

    const long total_ms = env_long("PSI_HTTP_TOTAL_TIMEOUT_MS", 0L);
    if (total_ms > 0L) {
        api->easy_setopt(handle, CURLOPT_TIMEOUT_MS, total_ms);
    }
}
