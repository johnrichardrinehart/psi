#pragma once

#include <curl/curl.h>

namespace psi {

struct CurlApi {
    CURLcode (*global_init)(long flags) = nullptr;
    CURL *(*easy_init)(void) = nullptr;
    void (*easy_cleanup)(CURL *curl) = nullptr;
    CURLcode (*easy_setopt)(CURL *curl, CURLoption option, ...) = nullptr;
    CURLcode (*easy_perform)(CURL *curl) = nullptr;
    CURLcode (*easy_getinfo)(CURL *curl, CURLINFO info, ...) = nullptr;
    const char *(*easy_strerror)(CURLcode code) = nullptr;
    struct curl_slist *(*slist_append)(struct curl_slist *list, const char *str) = nullptr;
    void (*slist_free_all)(struct curl_slist *list) = nullptr;
    CURLSH *(*share_init)(void) = nullptr;
    CURLSHcode (*share_setopt)(CURLSH *share, CURLSHoption option, ...) = nullptr;
    CURLSHcode (*share_cleanup)(CURLSH *share) = nullptr;
};

/* Lazily dlopen libcurl on first HTTP call; returns nullptr if unavailable. */
const CurlApi *curl_api() noexcept;

} // namespace psi
