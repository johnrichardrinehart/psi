#pragma once

#include <cstddef>

#define PSI_VERSION "0.4.0"

#ifndef PSI_GIT_COMMIT
#define PSI_GIT_COMMIT "unknown"
#endif

#ifndef PSI_LUA_BOOT_FILE
#define PSI_LUA_BOOT_FILE ""
#endif

#define PSI_UNUSED(x) ((void)(x))
#define PSI_ARRAY_SIZE(x) (sizeof(x) / sizeof((x)[0]))

#if defined(__clang__) || defined(__GNUC__)
#define PSI_COLD __attribute__((cold, noinline))
#define PSI_HOT __attribute__((hot))
#define PSI_ALWAYS_INLINE __attribute__((always_inline)) inline
#else
#define PSI_COLD
#define PSI_HOT
#define PSI_ALWAYS_INLINE inline
#endif

enum psi_status {
    PSI_STATUS_OK = 0,
    PSI_STATUS_ERROR = 1
};

char *psi_strdup(const char *text);
char *psi_strdup_n(const char *text, size_t length);
