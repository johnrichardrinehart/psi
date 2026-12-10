/* Virtual-memory bump+slab Lua 5.5 allocator modeled on Goose's data stacks.
 *
 * Reserves a single MAP_NORESERVE 64 MiB virtual arena (0 physical pages until
 * touched, MADV_NOHUGEPAGE) and serves all small Lua allocations (<= 512 B:
 * TString, Table, Node, Proto, LClosure, CClosure, UpVal) from 10 size-class
 * intrusive freelists backed by pointer-bump allocation. Zero mutexes, zero
 * per-block malloc headers, tight Cortex-A53 L1d locality, and O(1) teardown. */

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#include "psi/goose_bridge.h"

#define PSI_LUA_ARENA_RESERVE (64u << 20)
#define PSI_LUA_ARENA_CLASSES 10

static const size_t g_class_sizes[PSI_LUA_ARENA_CLASSES] = {
    16u, 32u, 48u, 64u, 96u, 128u, 192u, 256u, 384u, 512u};

struct psi_lua_arena {
    uint8_t *base;
    size_t capacity;
    size_t offset;
    void *freelists[PSI_LUA_ARENA_CLASSES];
};

static inline int psi_size_to_class(size_t n) {
    if (n <= 64u) {
        if (n <= 16u)
            return 0;
        if (n <= 32u)
            return 1;
        if (n <= 48u)
            return 2;
        return 3;
    }
    if (n <= 256u) {
        if (n <= 96u)
            return 4;
        if (n <= 128u)
            return 5;
        if (n <= 192u)
            return 6;
        return 7;
    }
    if (n <= 384u)
        return 8;
    if (n <= 512u)
        return 9;
    return -1;
}

static inline int psi_ptr_in_arena(const struct psi_lua_arena *a, const void *p) {
    return a->base != NULL && (uintptr_t)p >= (uintptr_t)a->base &&
        (uintptr_t)p - (uintptr_t)a->base < a->capacity;
}

static inline void *psi_arena_pop_or_bump(struct psi_lua_arena *a, int cls) {
    void *p = a->freelists[cls];
    if (p != NULL) {
        a->freelists[cls] = *(void **)p;
        return p;
    }
    size_t sz = g_class_sizes[cls];
    if (a->offset + sz <= a->capacity) {
        uint8_t *out = a->base + a->offset;
        a->offset += sz;
        return out;
    }
    return malloc(sz);
}

struct psi_lua_arena *psi_lua_arena_new(void) {
    struct psi_lua_arena *a = (struct psi_lua_arena *)calloc(1u, sizeof(*a));
    if (a == NULL) {
        return NULL;
    }
    int flags = MAP_PRIVATE | MAP_ANONYMOUS;
#ifdef MAP_NORESERVE
    flags |= MAP_NORESERVE;
#endif
    void *p = mmap(NULL, PSI_LUA_ARENA_RESERVE, PROT_READ | PROT_WRITE, flags, -1, 0);
    if (p != MAP_FAILED) {
#ifdef MADV_NOHUGEPAGE
        (void)madvise(p, PSI_LUA_ARENA_RESERVE, MADV_NOHUGEPAGE);
#endif
        a->base = (uint8_t *)p;
        a->capacity = PSI_LUA_ARENA_RESERVE;
    }
    return a;
}

void psi_lua_arena_destroy(struct psi_lua_arena *a) {
    if (a == NULL) {
        return;
    }
    if (a->base != NULL) {
        (void)munmap(a->base, a->capacity);
        a->base = NULL;
    }
    free(a);
}

void *psi_lua_arena_alloc(void *ud, void *ptr, size_t osize, size_t nsize) {
    struct psi_lua_arena *a = (struct psi_lua_arena *)ud;

    if (nsize == 0u) {
        if (ptr == NULL) {
            return NULL;
        }
        if (psi_ptr_in_arena(a, ptr)) {
            int cls = psi_size_to_class(osize);
            if (cls >= 0) {
                *(void **)ptr = a->freelists[cls];
                a->freelists[cls] = ptr;
            }
            return NULL;
        }
        free(ptr);
        return NULL;
    }

    if (ptr == NULL) {
        int cls = psi_size_to_class(nsize);
        if (cls >= 0 && a->base != NULL) {
            return psi_arena_pop_or_bump(a, cls);
        }
        return malloc(nsize);
    }

    int old_in_arena = psi_ptr_in_arena(a, ptr);
    int new_cls = psi_size_to_class(nsize);

    if (old_in_arena) {
        int old_cls = psi_size_to_class(osize);
        if (new_cls == old_cls && new_cls >= 0) {
            return ptr;
        }
        void *np = (new_cls >= 0) ? psi_arena_pop_or_bump(a, new_cls) : malloc(nsize);
        if (np == NULL) {
            return NULL;
        }
        size_t copy_n = osize < nsize ? osize : nsize;
        memcpy(np, ptr, copy_n);
        if (old_cls >= 0) {
            *(void **)ptr = a->freelists[old_cls];
            a->freelists[old_cls] = ptr;
        }
        return np;
    }

    if (new_cls >= 0 && a->base != NULL) {
        void *np = psi_arena_pop_or_bump(a, new_cls);
        if (np == NULL) {
            return NULL;
        }
        size_t copy_n = osize < nsize ? osize : nsize;
        memcpy(np, ptr, copy_n);
        free(ptr);
        return np;
    }

    return realloc(ptr, nsize);
}
