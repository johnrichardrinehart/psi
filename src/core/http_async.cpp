#include "psi/http_async.hpp"

#include <cstdlib>
#include <cstring>
#include <limits>
#include <pthread.h>
#include <sys/time.h>

#include "psi/abort.hpp"
#include "psi/common.hpp"
#include "psi/http_curl_dl.hpp"
#include "psi/http_tls.hpp"

namespace {

constexpr size_t kStreamTotalMaxBytes = 64u * 1024u * 1024u;
constexpr size_t kStreamQueueMaxBytes = 4u * 1024u * 1024u;

pthread_once_t g_http_init_once = PTHREAD_ONCE_INIT;
int g_http_init_status = 1;

CURLSH *g_http_share = nullptr;
pthread_mutex_t g_http_share_locks[CURL_LOCK_DATA_LAST];

void share_lock_cb(CURL *handle, curl_lock_data data, curl_lock_access access, void *userptr) {
    PSI_UNUSED(handle);
    PSI_UNUSED(access);
    PSI_UNUSED(userptr);
    if (static_cast<int>(data) >= 0 &&
        static_cast<int>(data) < static_cast<int>(CURL_LOCK_DATA_LAST)) {
        pthread_mutex_lock(&g_http_share_locks[static_cast<int>(data)]);
    }
}

void share_unlock_cb(CURL *handle, curl_lock_data data, void *userptr) {
    PSI_UNUSED(handle);
    PSI_UNUSED(userptr);
    if (static_cast<int>(data) >= 0 &&
        static_cast<int>(data) < static_cast<int>(CURL_LOCK_DATA_LAST)) {
        pthread_mutex_unlock(&g_http_share_locks[static_cast<int>(data)]);
    }
}

void share_init(const psi::CurlApi *api) {
    for (int i = 0; i < static_cast<int>(CURL_LOCK_DATA_LAST); ++i) {
        if (pthread_mutex_init(&g_http_share_locks[i], nullptr) != 0) [[unlikely]] {
            while (i > 0) {
                --i;
                pthread_mutex_destroy(&g_http_share_locks[i]);
            }
            return;
        }
    }
    CURLSH *share = api->share_init();
    if (share == nullptr) [[unlikely]] {
        return;
    }
    if (api->share_setopt(share, CURLSHOPT_LOCKFUNC, share_lock_cb) != CURLSHE_OK ||
        api->share_setopt(share, CURLSHOPT_UNLOCKFUNC, share_unlock_cb) != CURLSHE_OK ||
        api->share_setopt(share, CURLSHOPT_SHARE, CURL_LOCK_DATA_SSL_SESSION) != CURLSHE_OK ||
        api->share_setopt(share, CURLSHOPT_SHARE, CURL_LOCK_DATA_CONNECT) != CURLSHE_OK) {
        api->share_cleanup(share);
        return;
    }
    g_http_share = share;
}

void http_init_cb() {
    const psi::CurlApi *api = psi::curl_api();
    if (api == nullptr) [[unlikely]] {
        g_http_init_status = 1;
        return;
    }
    g_http_init_status = (api->global_init(CURL_GLOBAL_DEFAULT) == CURLE_OK) ? 0 : 1;
    if (g_http_init_status == 0) {
        share_init(api);
    }
}

int slist_append_safe(const psi::CurlApi *api, struct curl_slist **list, const char *line) {
    struct curl_slist *next = api->slist_append(*list, line);
    if (next == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    *list = next;
    return PSI_STATUS_OK;
}

struct ChunkNode {
    char *data = nullptr;
    size_t len = 0u;
    ChunkNode *next = nullptr;
};

} // namespace

struct psi_http_stream {
    pthread_t thread{};
    bool thread_started = false;

    char *url = nullptr;
    struct curl_slist *headers = nullptr;
    char *body = nullptr;
    size_t body_len = 0u;
    const psi_abort_signal *abort_signal = nullptr;

    pthread_mutex_t mu{};
    pthread_cond_t cond{};
    ChunkNode *queue_head = nullptr;
    ChunkNode *queue_tail = nullptr;
    size_t queue_bytes = 0u;
    size_t total_bytes = 0u;

    bool done = false;
    long http_status = 0L;
    CURLcode curl_code = CURLE_OK;
    char curl_error[CURL_ERROR_SIZE]{};
    bool write_failed = false;
};

namespace {

void free_request(const psi::CurlApi *api, psi_http_stream *h) {
    if (h == nullptr) {
        return;
    }
    if (api != nullptr) {
        api->slist_free_all(h->headers);
    }
    std::free(h->url);
    std::free(h->body);
    std::free(h);
}

void queue_push_fail(psi_http_stream *h) {
    pthread_mutex_lock(&h->mu);
    h->write_failed = true;
    pthread_cond_broadcast(&h->cond);
    pthread_mutex_unlock(&h->mu);
}

bool queue_would_exceed_limits(const psi_http_stream *h, size_t len) noexcept {
    if (len > kStreamTotalMaxBytes || h->total_bytes > kStreamTotalMaxBytes - len) {
        return true;
    }
    if (len > kStreamQueueMaxBytes || h->queue_bytes > kStreamQueueMaxBytes - len) {
        return true;
    }
    return false;
}

bool queue_push(psi_http_stream *h, const char *data, size_t len) {
    if (len == 0u) {
        return true;
    }
    pthread_mutex_lock(&h->mu);
    if (h->write_failed || queue_would_exceed_limits(h, len)) [[unlikely]] {
        h->write_failed = true;
        pthread_cond_broadcast(&h->cond);
        pthread_mutex_unlock(&h->mu);
        return false;
    }
    h->total_bytes += len;
    h->queue_bytes += len;
    pthread_mutex_unlock(&h->mu);

    auto *node = static_cast<ChunkNode *>(std::malloc(sizeof(ChunkNode)));
    if (node == nullptr) [[unlikely]] {
        queue_push_fail(h);
        return false;
    }
    node->data = static_cast<char *>(std::malloc(len));
    if (node->data == nullptr) [[unlikely]] {
        std::free(node);
        queue_push_fail(h);
        return false;
    }
    std::memcpy(node->data, data, len);
    node->len = len;
    node->next = nullptr;

    pthread_mutex_lock(&h->mu);
    if (h->queue_tail == nullptr) {
        h->queue_head = node;
    } else {
        h->queue_tail->next = node;
    }
    h->queue_tail = node;
    pthread_cond_signal(&h->cond);
    pthread_mutex_unlock(&h->mu);
    return true;
}

ChunkNode *queue_detach_locked(psi_http_stream *h) noexcept {
    ChunkNode *node = h->queue_head;
    h->queue_head = nullptr;
    h->queue_tail = nullptr;
    h->queue_bytes = 0u;
    return node;
}

void chunk_list_free(ChunkNode *node) noexcept {
    while (node != nullptr) {
        ChunkNode *next = node->next;
        std::free(node->data);
        std::free(node);
        node = next;
    }
}

void queue_requeue_front(psi_http_stream *h, ChunkNode *head, size_t bytes) {
    if (head == nullptr) {
        return;
    }
    ChunkNode *tail = head;
    while (tail->next != nullptr) {
        tail = tail->next;
    }
    pthread_mutex_lock(&h->mu);
    tail->next = h->queue_head;
    h->queue_head = head;
    if (h->queue_tail == nullptr) {
        h->queue_tail = tail;
    }
    h->queue_bytes += bytes;
    pthread_mutex_unlock(&h->mu);
}

void queue_free_all(psi_http_stream *h) noexcept {
    chunk_list_free(queue_detach_locked(h));
}

size_t stream_write_cb(void *data, size_t size, size_t nmemb, void *userdata) {
    auto *h = static_cast<psi_http_stream *>(userdata);
    if (size != 0u && nmemb > std::numeric_limits<size_t>::max() / size) [[unlikely]] {
        queue_push_fail(h);
        return 0u;
    }
    const size_t total = size * nmemb;
    if (!queue_push(h, static_cast<const char *>(data), total)) [[unlikely]] {
        return 0u;
    }
    return total;
}

int stream_xferinfo_cb(
    void *clientp, curl_off_t dltotal, curl_off_t dlnow, curl_off_t ultotal, curl_off_t ulnow) {
    const auto *s = static_cast<const psi_abort_signal *>(clientp);
    PSI_UNUSED(dltotal);
    PSI_UNUSED(dlnow);
    PSI_UNUSED(ultotal);
    PSI_UNUSED(ulnow);
    return (s != nullptr && psi_abort_signal_is_triggered(s)) ? 1 : 0;
}

void *stream_thread_fn(void *arg) {
    auto *h = static_cast<psi_http_stream *>(arg);
    const psi::CurlApi *api = psi::curl_api();
    long status = 0L;
    CURL *curl = api != nullptr ? api->easy_init() : nullptr;
    if (curl == nullptr) [[unlikely]] {
        pthread_mutex_lock(&h->mu);
        h->curl_code = CURLE_OUT_OF_MEMORY;
        h->done = true;
        pthread_cond_broadcast(&h->cond);
        pthread_mutex_unlock(&h->mu);
        return nullptr;
    }

    api->easy_setopt(curl, CURLOPT_URL, h->url);
    api->easy_setopt(curl, CURLOPT_HTTPHEADER, h->headers);
    api->easy_setopt(curl, CURLOPT_POST, 1L);
    api->easy_setopt(curl, CURLOPT_POSTFIELDS, h->body);
    api->easy_setopt(curl, CURLOPT_POSTFIELDSIZE, static_cast<long>(h->body_len));
    h->curl_error[0] = '\0';
    api->easy_setopt(curl, CURLOPT_ERRORBUFFER, h->curl_error);
    if (g_http_share != nullptr) {
        api->easy_setopt(curl, CURLOPT_SHARE, g_http_share);
    }
    psi_http_configure_tls(curl);
    psi_http_configure_resilience(curl);
    api->easy_setopt(curl, CURLOPT_WRITEFUNCTION, stream_write_cb);
    api->easy_setopt(curl, CURLOPT_WRITEDATA, h);
    api->easy_setopt(curl, CURLOPT_NOPROGRESS, 0L);
    api->easy_setopt(curl, CURLOPT_XFERINFOFUNCTION, stream_xferinfo_cb);
    api->easy_setopt(curl, CURLOPT_XFERINFODATA, const_cast<psi_abort_signal *>(h->abort_signal));

    const CURLcode code = api->easy_perform(curl);
    if (code == CURLE_OK) {
        api->easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
    }
    api->easy_cleanup(curl);

    pthread_mutex_lock(&h->mu);
    h->curl_code = code;
    h->http_status = status;
    h->done = true;
    pthread_cond_broadcast(&h->cond);
    pthread_mutex_unlock(&h->mu);
    return nullptr;
}

void chunk_list_join(psi_http_stream *h, ChunkNode *head, char **out, size_t *out_len) {
    if (head->next == nullptr) {
        *out = head->data;
        *out_len = head->len;
        std::free(head);
        return;
    }

    size_t total = 0u;
    for (ChunkNode *node = head; node != nullptr; node = node->next) {
        total += node->len;
    }

    auto *joined = static_cast<char *>(std::malloc(total));
    if (joined == nullptr) [[unlikely]] {
        const size_t rest_bytes = total - head->len;
        *out = head->data;
        *out_len = head->len;
        ChunkNode *rest = head->next;
        std::free(head);
        queue_requeue_front(h, rest, rest_bytes);
        return;
    }

    size_t off = 0u;
    ChunkNode *node = head;
    while (node != nullptr) {
        ChunkNode *next = node->next;
        std::memcpy(joined + off, node->data, node->len);
        off += node->len;
        std::free(node->data);
        std::free(node);
        node = next;
    }
    *out = joined;
    *out_len = off;
}

long finish_live(psi_http_stream *h, char **error_message) {
    const psi::CurlApi *api = psi::curl_api();
    if (h->thread_started) {
        pthread_join(h->thread, nullptr);
        h->thread_started = false;
    }

    const long status = h->http_status;
    const CURLcode code = h->curl_code;
    if (code != CURLE_OK && error_message != nullptr) {
        const char *message = h->curl_error[0] != '\0' ?
            h->curl_error :
            (api != nullptr ? api->easy_strerror(code) : "curl error");
        *error_message = psi_strdup(message);
    }

    queue_free_all(h);
    pthread_cond_destroy(&h->cond);
    pthread_mutex_destroy(&h->mu);
    if (api != nullptr) {
        api->slist_free_all(h->headers);
    }
    std::free(h->url);
    std::free(h->body);
    std::free(h);

    return (code == CURLE_OK) ? status : -1L;
}

} // namespace

int psi_http_global_init() {
    pthread_once(&g_http_init_once, http_init_cb);
    return g_http_init_status == 0 ? PSI_STATUS_OK : PSI_STATUS_ERROR;
}

void *psi_http_share_handle() {
    if (psi_http_global_init() != PSI_STATUS_OK) {
        return nullptr;
    }
    return g_http_share;
}

int psi_http_stream_begin(const char *url, const char *const *header_lines, size_t header_count,
    const char *body, size_t body_len, const psi_abort_signal *abort_signal,
    psi_http_stream **out) {
    if (out == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    *out = nullptr;
    if (url == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    if (psi_http_global_init() != PSI_STATUS_OK) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    const psi::CurlApi *api = psi::curl_api();
    if (api == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }

    auto *h = static_cast<psi_http_stream *>(std::calloc(1u, sizeof(psi_http_stream)));
    if (h == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }

    h->url = psi_strdup(url);
    h->body_len = body_len;
    if (body != nullptr && body_len > 0u) {
        h->body = static_cast<char *>(std::malloc(body_len));
        if (h->body != nullptr) {
            std::memcpy(h->body, body, body_len);
        }
    } else {
        h->body = psi_strdup("");
    }
    if (h->url == nullptr || h->body == nullptr) [[unlikely]] {
        free_request(api, h);
        return PSI_STATUS_ERROR;
    }

    for (size_t i = 0u; i < header_count; ++i) {
        if (slist_append_safe(api, &h->headers, header_lines[i]) != PSI_STATUS_OK) [[unlikely]] {
            free_request(api, h);
            return PSI_STATUS_ERROR;
        }
    }
    h->abort_signal = abort_signal;
    h->curl_code = CURLE_OK;
    h->curl_error[0] = '\0';
    h->http_status = 0L;

    if (pthread_mutex_init(&h->mu, nullptr) != 0) [[unlikely]] {
        free_request(api, h);
        return PSI_STATUS_ERROR;
    }
    if (pthread_cond_init(&h->cond, nullptr) != 0) [[unlikely]] {
        pthread_mutex_destroy(&h->mu);
        free_request(api, h);
        return PSI_STATUS_ERROR;
    }

    if (pthread_create(&h->thread, nullptr, stream_thread_fn, h) != 0) [[unlikely]] {
        pthread_cond_destroy(&h->cond);
        pthread_mutex_destroy(&h->mu);
        free_request(api, h);
        return PSI_STATUS_ERROR;
    }
    h->thread_started = true;
    *out = h;
    return PSI_STATUS_OK;
}

int psi_http_stream_poll(psi_http_stream *h, int timeout_ms, char **chunk, size_t *chunk_len) {
    if (chunk != nullptr) {
        *chunk = nullptr;
    }
    if (chunk_len != nullptr) {
        *chunk_len = 0u;
    }
    if (h == nullptr) [[unlikely]] {
        return 2;
    }

    pthread_mutex_lock(&h->mu);
    if (h->queue_head == nullptr && !h->done && timeout_ms != 0) {
        if (timeout_ms < 0) {
            pthread_cond_wait(&h->cond, &h->mu);
        } else {
            struct timeval now{};
            gettimeofday(&now, nullptr);
            long sec = static_cast<long>(now.tv_sec) + static_cast<long>(timeout_ms / 1000);
            long nsec = static_cast<long>(now.tv_usec) * 1000L +
                static_cast<long>(timeout_ms % 1000) * 1000000L;
            if (nsec >= 1000000000L) {
                sec += 1L;
                nsec -= 1000000000L;
            }
            struct timespec ts{};
            ts.tv_sec = static_cast<time_t>(sec);
            ts.tv_nsec = nsec;
            pthread_cond_timedwait(&h->cond, &h->mu, &ts);
        }
    }

    ChunkNode *node = queue_detach_locked(h);
    int result = 0;
    if (node != nullptr) {
        result = 1;
    } else if (h->done) {
        result = 2;
    }
    pthread_mutex_unlock(&h->mu);

    if (node != nullptr) {
        if (chunk != nullptr) {
            char *joined = nullptr;
            size_t joined_len = 0u;
            chunk_list_join(h, node, &joined, &joined_len);
            *chunk = joined;
            if (chunk_len != nullptr) {
                *chunk_len = joined_len;
            }
        } else {
            chunk_list_free(node);
        }
    }
    return result;
}

long psi_http_stream_finish(psi_http_stream *h, char **error_message) {
    if (error_message != nullptr) {
        *error_message = nullptr;
    }
    if (h == nullptr) [[unlikely]] {
        return -1L;
    }
    return finish_live(h, error_message);
}

long psi_http_stream_finish_owned(psi_http_stream **slot, char **error_message) {
    if (error_message != nullptr) {
        *error_message = nullptr;
    }
    if (slot == nullptr || *slot == nullptr) {
        return 0L;
    }
    psi_http_stream *h = *slot;
    *slot = nullptr;
    return finish_live(h, error_message);
}
