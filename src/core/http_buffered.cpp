#include "psi/http_buffered.hpp"

#include <cstdlib>
#include <cstring>
#include <limits>

#include "psi/abort.hpp"
#include "psi/common.hpp"
#include "psi/http_async.hpp"
#include "psi/http_curl_dl.hpp"
#include "psi/http_tls.hpp"

namespace {

constexpr size_t kBufferedMaxBytes = 16u * 1024u * 1024u;

int slist_append_safe(const psi::CurlApi *api, struct curl_slist **list, const char *line) {
    struct curl_slist *next = api->slist_append(*list, line);
    if (next == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    *list = next;
    return PSI_STATUS_OK;
}

struct HttpBuffer {
    char *data = nullptr;
    size_t length = 0u;
    size_t capacity = 0u;
    bool too_large = false;
};

size_t buffer_callback(void *contents, size_t size, size_t nmemb, void *userp) {
    auto *buffer = static_cast<HttpBuffer *>(userp);
    if (size != 0u && nmemb > std::numeric_limits<size_t>::max() / size) [[unlikely]] {
        buffer->too_large = true;
        return 0u;
    }
    const size_t total = size * nmemb;
    if (total > kBufferedMaxBytes || buffer->length > kBufferedMaxBytes - total) [[unlikely]] {
        buffer->too_large = true;
        return 0u;
    }
    const size_t required = buffer->length + total + 1u;
    if (required > buffer->capacity) {
        size_t next_capacity = buffer->capacity == 0u ? 4096u : buffer->capacity;
        while (required > next_capacity) {
            if (next_capacity > kBufferedMaxBytes) {
                next_capacity = required;
                break;
            }
            next_capacity *= 2u;
        }
        if (next_capacity > kBufferedMaxBytes + 1u) {
            next_capacity = kBufferedMaxBytes + 1u;
        }
        auto *next = static_cast<char *>(std::realloc(buffer->data, next_capacity));
        if (next == nullptr) [[unlikely]] {
            return 0u;
        }
        buffer->data = next;
        buffer->capacity = next_capacity;
    }
    std::memcpy(buffer->data + buffer->length, contents, total);
    buffer->length += total;
    buffer->data[buffer->length] = '\0';
    return total;
}

int xferinfo_cb(
    void *clientp, curl_off_t dltotal, curl_off_t dlnow, curl_off_t ultotal, curl_off_t ulnow) {
    const auto *abort_signal = static_cast<const psi_abort_signal *>(clientp);
    PSI_UNUSED(dltotal);
    PSI_UNUSED(dlnow);
    PSI_UNUSED(ultotal);
    PSI_UNUSED(ulnow);
    return psi_abort_signal_is_triggered(abort_signal) ? 1 : 0;
}

void set_error(
    const psi::CurlApi *api, char **error_message, CURLcode code, const char *error_buffer) {
    if (error_message == nullptr) {
        return;
    }
    const char *message = (error_buffer != nullptr && error_buffer[0] != '\0') ?
        error_buffer :
        api->easy_strerror(code);
    *error_message = psi_strdup(message);
}

CURL *build_handle(const psi::CurlApi *api, const char *url, const char *const *header_lines,
    size_t header_count, const char *body, size_t body_len, struct curl_slist **headers_out,
    const psi_abort_signal *abort_signal, char *error_buffer) {
    CURL *curl = api->easy_init();
    if (curl == nullptr) [[unlikely]] {
        return nullptr;
    }

    if (void *share = psi_http_share_handle(); share != nullptr) {
        api->easy_setopt(curl, CURLOPT_SHARE, share);
    }

    struct curl_slist *headers = nullptr;
    for (size_t i = 0u; i < header_count; ++i) {
        if (slist_append_safe(api, &headers, header_lines[i]) != PSI_STATUS_OK) [[unlikely]] {
            api->slist_free_all(headers);
            api->easy_cleanup(curl);
            return nullptr;
        }
    }
    *headers_out = headers;

    api->easy_setopt(curl, CURLOPT_URL, url);
    if (error_buffer != nullptr) {
        error_buffer[0] = '\0';
        api->easy_setopt(curl, CURLOPT_ERRORBUFFER, error_buffer);
    }
    psi_http_configure_tls(curl);
    psi_http_configure_resilience(curl);
    api->easy_setopt(curl, CURLOPT_HTTPHEADER, headers);
    if (body != nullptr) {
        api->easy_setopt(curl, CURLOPT_POST, 1L);
        api->easy_setopt(curl, CURLOPT_POSTFIELDS, body);
        api->easy_setopt(curl, CURLOPT_POSTFIELDSIZE, static_cast<long>(body_len));
    }
    api->easy_setopt(curl, CURLOPT_NOPROGRESS, 0L);
    api->easy_setopt(curl, CURLOPT_XFERINFOFUNCTION, xferinfo_cb);
    api->easy_setopt(curl, CURLOPT_XFERINFODATA, const_cast<psi_abort_signal *>(abort_signal));
    return curl;
}

} // namespace

int psi_http_post(const char *url, const char *const *header_lines, size_t header_count,
    const char *body, size_t body_len, const psi_abort_signal *abort_signal, long *status_code,
    char **response_body, size_t *response_len, char **error_message) {
    if (status_code != nullptr) {
        *status_code = 0L;
    }
    if (response_body != nullptr) {
        *response_body = nullptr;
    }
    if (response_len != nullptr) {
        *response_len = 0u;
    }
    if (error_message != nullptr) {
        *error_message = nullptr;
    }

    if (psi_http_global_init() != PSI_STATUS_OK) [[unlikely]] {
        if (error_message != nullptr) {
            *error_message = psi_strdup("failed to load libcurl");
        }
        return PSI_STATUS_ERROR;
    }
    const psi::CurlApi *api = psi::curl_api();
    if (api == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }

    struct curl_slist *headers = nullptr;
    char error_buffer[CURL_ERROR_SIZE];
    CURL *curl = build_handle(
        api, url, header_lines, header_count, body, body_len, &headers, abort_signal, error_buffer);
    if (curl == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }

    HttpBuffer buffer{};
    api->easy_setopt(curl, CURLOPT_WRITEFUNCTION, buffer_callback);
    api->easy_setopt(curl, CURLOPT_WRITEDATA, &buffer);

    const CURLcode code = api->easy_perform(curl);
    if (code == CURLE_OK && status_code != nullptr) {
        api->easy_getinfo(curl, CURLINFO_RESPONSE_CODE, status_code);
    }

    api->slist_free_all(headers);
    api->easy_cleanup(curl);

    if (code != CURLE_OK) [[unlikely]] {
        std::free(buffer.data);
        if (buffer.too_large && error_message != nullptr) {
            *error_message = psi_strdup("HTTP response exceeded byte limit");
        } else {
            set_error(api, error_message, code, error_buffer);
        }
        return PSI_STATUS_ERROR;
    }

    if (response_body != nullptr) {
        if (buffer.data != nullptr) {
            *response_body = buffer.data;
        } else {
            *response_body = psi_strdup("");
            if (*response_body == nullptr) [[unlikely]] {
                return PSI_STATUS_ERROR;
            }
        }
        if (response_len != nullptr) {
            *response_len = buffer.length;
        }
    } else {
        std::free(buffer.data);
    }
    return PSI_STATUS_OK;
}

int psi_http_get(const char *url, const char *const *header_lines, size_t header_count,
    const psi_abort_signal *abort_signal, long *status_code, char **response_body,
    size_t *response_len, char **error_message) {
    return psi_http_post(url, header_lines, header_count, nullptr, 0u, abort_signal, status_code,
        response_body, response_len, error_message);
}
