/* Lazy dlopen shim for libcurl.
 *
 * Keeps libcurl and its TLS stack out of DT_NEEDED so --version, --eval,
 * and TUI startup pay zero dynamic-loader cost or RSS until HTTP is used.
 */

#include <curl/curl.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>

#ifndef PSI_LIBCURL_PATH
#define PSI_LIBCURL_PATH "libcurl.so.4"
#endif

struct psi_curl_api {
    void *handle;
    int loaded;
    CURLcode (*global_init)(long flags);
    void (*global_cleanup)(void);
    CURL *(*easy_init)(void);
    void (*easy_cleanup)(CURL *curl);
    CURLcode (*easy_setopt)(CURL *curl, CURLoption option, ...);
    CURLcode (*easy_getinfo)(CURL *curl, CURLINFO info, ...);
    CURLcode (*easy_perform)(CURL *curl);
    const char *(*easy_strerror)(CURLcode code);
    CURLSH *(*share_init)(void);
    CURLSHcode (*share_cleanup)(CURLSH *share);
    CURLSHcode (*share_setopt)(CURLSH *share, CURLSHoption option, ...);
    struct curl_slist *(*slist_append)(struct curl_slist *list, const char *data);
    void (*slist_free_all)(struct curl_slist *list);
};

static struct psi_curl_api g_curl;
static pthread_once_t g_curl_once = PTHREAD_ONCE_INIT;

static void *psi_load_sym(void *handle, const char *name) {
    return dlsym(handle, name);
}

static void psi_curl_load_once(void) {
    void *h = NULL;
    if (PSI_LIBCURL_PATH[0] != '\0') {
        h = dlopen(PSI_LIBCURL_PATH, RTLD_LAZY | RTLD_LOCAL);
    }
    if (h == NULL) {
#ifdef __APPLE__
        h = dlopen("libcurl.4.dylib", RTLD_LAZY | RTLD_LOCAL);
#else
        h = dlopen("libcurl.so.4", RTLD_LAZY | RTLD_LOCAL);
#endif
    }
    if (h == NULL) {
#ifdef __APPLE__
        h = dlopen("libcurl.dylib", RTLD_LAZY | RTLD_LOCAL);
#else
        h = dlopen("libcurl.so", RTLD_LAZY | RTLD_LOCAL);
#endif
    }
    if (h == NULL) {
        return;
    }
    g_curl.handle = h;
    *(void **)(&g_curl.global_init) = psi_load_sym(h, "curl_global_init");
    *(void **)(&g_curl.global_cleanup) = psi_load_sym(h, "curl_global_cleanup");
    *(void **)(&g_curl.easy_init) = psi_load_sym(h, "curl_easy_init");
    *(void **)(&g_curl.easy_cleanup) = psi_load_sym(h, "curl_easy_cleanup");
    *(void **)(&g_curl.easy_setopt) = psi_load_sym(h, "curl_easy_setopt");
    *(void **)(&g_curl.easy_getinfo) = psi_load_sym(h, "curl_easy_getinfo");
    *(void **)(&g_curl.easy_perform) = psi_load_sym(h, "curl_easy_perform");
    *(void **)(&g_curl.easy_strerror) = psi_load_sym(h, "curl_easy_strerror");
    *(void **)(&g_curl.share_init) = psi_load_sym(h, "curl_share_init");
    *(void **)(&g_curl.share_cleanup) = psi_load_sym(h, "curl_share_cleanup");
    *(void **)(&g_curl.share_setopt) = psi_load_sym(h, "curl_share_setopt");
    *(void **)(&g_curl.slist_append) = psi_load_sym(h, "curl_slist_append");
    *(void **)(&g_curl.slist_free_all) = psi_load_sym(h, "curl_slist_free_all");

    if (g_curl.global_init && g_curl.easy_init && g_curl.easy_cleanup && g_curl.easy_setopt &&
        g_curl.easy_getinfo && g_curl.easy_perform && g_curl.easy_strerror && g_curl.share_init &&
        g_curl.share_cleanup && g_curl.share_setopt && g_curl.slist_append &&
        g_curl.slist_free_all) {
        g_curl.loaded = 1;
    }
}

static int psi_curl_ensure(void) {
    pthread_once(&g_curl_once, psi_curl_load_once);
    return g_curl.loaded;
}

CURLcode curl_global_init(long flags) {
    if (!psi_curl_ensure()) {
        return CURLE_FAILED_INIT;
    }
    return g_curl.global_init(flags);
}

void curl_global_cleanup(void) {
    if (g_curl.loaded && g_curl.global_cleanup != NULL) {
        g_curl.global_cleanup();
    }
}

CURL *curl_easy_init(void) {
    if (!psi_curl_ensure()) {
        return NULL;
    }
    return g_curl.easy_init();
}

void curl_easy_cleanup(CURL *curl) {
    if (g_curl.loaded && g_curl.easy_cleanup != NULL) {
        g_curl.easy_cleanup(curl);
    }
}

#undef curl_easy_setopt
CURLcode curl_easy_setopt(CURL *curl, CURLoption option, ...) {
    if (!psi_curl_ensure()) {
        return CURLE_FAILED_INIT;
    }
    va_list ap;
    va_start(ap, option);
    CURLcode rc;
    if ((int)option < CURLOPTTYPE_OBJECTPOINT) {
        long val = va_arg(ap, long);
        rc = g_curl.easy_setopt(curl, option, val);
    } else if ((int)option >= CURLOPTTYPE_OFF_T && (int)option < CURLOPTTYPE_BLOB) {
        curl_off_t val = va_arg(ap, curl_off_t);
        rc = g_curl.easy_setopt(curl, option, val);
    } else {
        void *val = va_arg(ap, void *);
        rc = g_curl.easy_setopt(curl, option, val);
    }
    va_end(ap);
    return rc;
}

#undef curl_easy_getinfo
CURLcode curl_easy_getinfo(CURL *curl, CURLINFO info, ...) {
    if (!psi_curl_ensure()) {
        return CURLE_FAILED_INIT;
    }
    va_list ap;
    va_start(ap, info);
    void *ptr = va_arg(ap, void *);
    va_end(ap);
    return g_curl.easy_getinfo(curl, info, ptr);
}

CURLcode curl_easy_perform(CURL *curl) {
    if (!psi_curl_ensure()) {
        return CURLE_FAILED_INIT;
    }
    return g_curl.easy_perform(curl);
}

const char *curl_easy_strerror(CURLcode code) {
    if (!psi_curl_ensure()) {
        return "libcurl failed to load dynamically";
    }
    return g_curl.easy_strerror(code);
}

CURLSH *curl_share_init(void) {
    if (!psi_curl_ensure()) {
        return NULL;
    }
    return g_curl.share_init();
}

CURLSHcode curl_share_cleanup(CURLSH *share) {
    if (!g_curl.loaded || g_curl.share_cleanup == NULL) {
        return CURLSHE_OK;
    }
    return g_curl.share_cleanup(share);
}

#undef curl_share_setopt
CURLSHcode curl_share_setopt(CURLSH *share, CURLSHoption option, ...) {
    if (!psi_curl_ensure()) {
        return CURLSHE_INVALID;
    }
    va_list ap;
    va_start(ap, option);
    CURLSHcode rc;
    if (option == CURLSHOPT_SHARE || option == CURLSHOPT_UNSHARE) {
        int val = va_arg(ap, int);
        rc = g_curl.share_setopt(share, option, val);
    } else {
        void *val = va_arg(ap, void *);
        rc = g_curl.share_setopt(share, option, val);
    }
    va_end(ap);
    return rc;
}

struct curl_slist *curl_slist_append(struct curl_slist *list, const char *data) {
    if (!psi_curl_ensure()) {
        return NULL;
    }
    return g_curl.slist_append(list, data);
}

void curl_slist_free_all(struct curl_slist *list) {
    if (g_curl.loaded && g_curl.slist_free_all != NULL) {
        g_curl.slist_free_all(list);
    }
}
