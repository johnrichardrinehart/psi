#include "roc_abi.h"

#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const size_t ROC_SEAMLESS_SLICE_BIT = (size_t)1 << 63;

void *roc_alloc(size_t size, unsigned int alignment) {
    void *ptr = NULL;
    size_t align = alignment < sizeof(void *) ? sizeof(void *) : (size_t)alignment;
    if (size == 0) {
        size = 1;
    }
    if (posix_memalign(&ptr, align, size) != 0) {
        return NULL;
    }
    return ptr;
}

void *roc_realloc(void *ptr, size_t new_size, size_t old_size, unsigned int alignment) {
    if (new_size == 0) {
        new_size = 1;
    }
    if (alignment <= sizeof(void *) * 2) {
        return realloc(ptr, new_size);
    }
    void *fresh = roc_alloc(new_size, alignment);
    if (fresh == NULL) {
        return NULL;
    }
    if (ptr != NULL) {
        size_t copy_len = old_size < new_size ? old_size : new_size;
        memcpy(fresh, ptr, copy_len);
        free(ptr);
    }
    return fresh;
}

void roc_dealloc(void *ptr, unsigned int alignment) {
    (void)alignment;
    free(ptr);
}

void roc_panic(void *msg, unsigned int tag_id) {
    const RocStr *s = (const RocStr *)msg;
    if (s != NULL) {
        fprintf(stderr, "psi (roc panic tag=%u): %.*s\n", tag_id, (int)roc_str_len(s),
            roc_str_bytes(s));
    } else {
        fprintf(stderr, "psi (roc panic tag=%u)\n", tag_id);
    }
    fflush(stderr);
    abort();
}

void roc_dbg(void *loc, void *msg) {
    const RocStr *l = (const RocStr *)loc;
    const RocStr *m = (const RocStr *)msg;
    fprintf(stderr, "[roc dbg %.*s] %.*s\n", l ? (int)roc_str_len(l) : 0, l ? roc_str_bytes(l) : "",
        m ? (int)roc_str_len(m) : 0, m ? roc_str_bytes(m) : "");
}

bool roc_str_is_small(const RocStr *s) {
    return ((intptr_t)s->capacity) < 0;
}

size_t roc_str_len(const RocStr *s) {
    if (s == NULL) {
        return 0;
    }
    if (roc_str_is_small(s)) {
        return (size_t)(((const unsigned char *)s)[sizeof(RocStr) - 1] & 0x7fu);
    }
    return s->len & ~ROC_SEAMLESS_SLICE_BIT;
}

const char *roc_str_bytes(const RocStr *s) {
    if (s == NULL) {
        return "";
    }
    if (roc_str_is_small(s)) {
        return (const char *)s;
    }
    return s->bytes != NULL ? s->bytes : "";
}

RocStr roc_str_from_bytes(const char *data, size_t len) {
    RocStr s;
    memset(&s, 0, sizeof(s));
    if (len < sizeof(RocStr)) {
        if (len > 0 && data != NULL) {
            memcpy(&s, data, len);
        }
        ((unsigned char *)&s)[sizeof(RocStr) - 1] = (unsigned char)(0x80u | len);
        return s;
    }
    int64_t *raw = (int64_t *)roc_alloc(sizeof(int64_t) + len, 8);
    if (raw == NULL) {
        abort();
    }
    *raw = 1;
    char *payload = (char *)(raw + 1);
    if (data != NULL) {
        memcpy(payload, data, len);
    }
    s.bytes = payload;
    s.len = len;
    s.capacity = len;
    return s;
}

RocStr roc_str_from_cstr(const char *cstr) {
    if (cstr == NULL) {
        return roc_str_from_bytes("", 0);
    }
    return roc_str_from_bytes(cstr, strlen(cstr));
}

char *roc_str_to_cstr(const RocStr *s) {
    size_t len = roc_str_len(s);
    const char *src = roc_str_bytes(s);
    char *out = (char *)malloc(len + 1);
    if (out == NULL) {
        return NULL;
    }
    if (len > 0) {
        memcpy(out, src, len);
    }
    out[len] = '\0';
    return out;
}

static void roc_dec_alloc_ptr(void *alloc_ptr, unsigned int alignment) {
    if (alloc_ptr == NULL) {
        return;
    }
    _Atomic int64_t *rc_ptr = (_Atomic int64_t *)((char *)alloc_ptr - sizeof(int64_t));
    int64_t current = atomic_load_explicit(rc_ptr, memory_order_relaxed);
    if (current == 0) {
        return;
    }
    int64_t prev = atomic_fetch_sub_explicit(rc_ptr, 1, memory_order_acq_rel);
    if (prev == 1) {
        roc_dealloc((void *)rc_ptr, alignment);
    }
}

void roc_str_dec(RocStr *s) {
    if (s == NULL || roc_str_is_small(s)) {
        return;
    }
    if (s->capacity == 0 && s->bytes == NULL) {
        return;
    }
    void *alloc_ptr =
        (s->len & ROC_SEAMLESS_SLICE_BIT) != 0 ? (void *)(s->capacity << 1) : (void *)s->bytes;
    roc_dec_alloc_ptr(alloc_ptr, 8);
    memset(s, 0, sizeof(*s));
}

RocList roc_list_str_from_argv(int argc, char **argv) {
    RocList list;
    memset(&list, 0, sizeof(list));
    if (argc <= 0 || argv == NULL) {
        return list;
    }
    /* Roc 0-alpha4 List of refcounted elements (List Str) uses a 16-byte header:
     *   [elements - 16] = allocation element count (used when seamless slices drop)
     *   [elements -  8] = atomic refcount (1 = uniquely owned, 0 = immortal)
     */
    size_t count = (size_t)argc;
    size_t bytes = 2u * sizeof(int64_t) + count * sizeof(RocStr);
    int64_t *raw = (int64_t *)roc_alloc(bytes, 8);
    if (raw == NULL) {
        abort();
    }
    raw[0] = (int64_t)count;
    raw[1] = 1;
    RocStr *elems = (RocStr *)(raw + 2);
    for (size_t i = 0; i < count; i++) {
        elems[i] = roc_str_from_cstr(argv[i] != NULL ? argv[i] : "");
    }
    list.elements = elems;
    list.len = count;
    list.capacity = count;
    return list;
}

void roc_list_str_dec(RocList *list) {
    if (list == NULL || list->elements == NULL) {
        return;
    }
    bool is_slice = ((intptr_t)list->capacity) < 0;
    void *alloc_ptr = is_slice ? (void *)(list->capacity << 1) : list->elements;
    _Atomic int64_t *rc_ptr = (_Atomic int64_t *)((char *)alloc_ptr - sizeof(int64_t));
    int64_t *raw_ptr = (int64_t *)((char *)alloc_ptr - 2u * sizeof(int64_t));
    int64_t current = atomic_load_explicit(rc_ptr, memory_order_relaxed);
    if (current != 0) {
        int64_t prev = atomic_fetch_sub_explicit(rc_ptr, 1, memory_order_acq_rel);
        if (prev == 1) {
            size_t drop_count = is_slice ? (size_t)raw_ptr[0] : list->len;
            RocStr *elems = (RocStr *)alloc_ptr;
            for (size_t i = 0; i < drop_count; i++) {
                roc_str_dec(&elems[i]);
            }
            roc_dealloc((void *)raw_ptr, 8);
        }
    }
    memset(list, 0, sizeof(*list));
}
