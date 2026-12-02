#include "psi/http_curl_dl.hpp"

#include <dlfcn.h>
#include <pthread.h>

#include "psi/common.hpp"

#ifndef PSI_LIBCURL_PATH
#if defined(__APPLE__)
#define PSI_LIBCURL_PATH "libcurl.4.dylib"
#else
#define PSI_LIBCURL_PATH "libcurl.so.4"
#endif
#endif

namespace psi {
namespace {

pthread_once_t g_curl_dl_once = PTHREAD_ONCE_INIT;
CurlApi g_curl_api{};
bool g_curl_loaded = false;

template <typename FnPtr> bool load_sym(void *handle, const char *name, FnPtr &out) noexcept {
    void *sym = dlsym(handle, name);
    if (sym == nullptr) [[unlikely]] {
        return false;
    }
    out = reinterpret_cast<FnPtr>(sym);
    return true;
}

PSI_COLD void load_curl_once() noexcept {
    static constexpr const char kBakedPath[] = PSI_LIBCURL_PATH;
    void *handle = nullptr;

    if (kBakedPath[0] != '\0') {
        handle = dlopen(kBakedPath, RTLD_LAZY | RTLD_LOCAL);
    }
    if (handle == nullptr) {
#if defined(__APPLE__)
        handle = dlopen("libcurl.4.dylib", RTLD_LAZY | RTLD_LOCAL);
#else
        handle = dlopen("libcurl.so.4", RTLD_LAZY | RTLD_LOCAL);
#endif
    }
    if (handle == nullptr) [[unlikely]] {
        return;
    }

    CurlApi api{};
    const bool ok = load_sym(handle, "curl_global_init", api.global_init) &&
        load_sym(handle, "curl_easy_init", api.easy_init) &&
        load_sym(handle, "curl_easy_cleanup", api.easy_cleanup) &&
        load_sym(handle, "curl_easy_setopt", api.easy_setopt) &&
        load_sym(handle, "curl_easy_perform", api.easy_perform) &&
        load_sym(handle, "curl_easy_getinfo", api.easy_getinfo) &&
        load_sym(handle, "curl_easy_strerror", api.easy_strerror) &&
        load_sym(handle, "curl_slist_append", api.slist_append) &&
        load_sym(handle, "curl_slist_free_all", api.slist_free_all) &&
        load_sym(handle, "curl_share_init", api.share_init) &&
        load_sym(handle, "curl_share_setopt", api.share_setopt) &&
        load_sym(handle, "curl_share_cleanup", api.share_cleanup);
    if (!ok) [[unlikely]] {
        dlclose(handle);
        return;
    }

    g_curl_api = api;
    g_curl_loaded = true;
}

} // namespace

const CurlApi *curl_api() noexcept {
    pthread_once(&g_curl_dl_once, load_curl_once);
    return g_curl_loaded ? &g_curl_api : nullptr;
}

} // namespace psi
