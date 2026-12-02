#ifndef PSI_HOST_SIMD_H
#define PSI_HOST_SIMD_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

/* Find the first byte outside printable ASCII [0x20..0x7e].
 * Returns len if the entire buffer is printable ASCII (no ESC, control, or UTF-8). */
static inline size_t psi_simd_find_special_text(const char *s, size_t len) {
    size_t i = 0;
#if defined(__aarch64__)
    const uint8x16_t lo = vdupq_n_u8(0x20u);
    const uint8x16_t hi = vdupq_n_u8(0x7eu);
    while (i + 16u <= len) {
        uint8x16_t v = vld1q_u8((const uint8_t *)(s + i));
        uint8x16_t bad = vorrq_u8(vcltq_u8(v, lo), vcgtq_u8(v, hi));
        if (vmaxvq_u8(bad) != 0u) {
            break;
        }
        i += 16u;
    }
#endif
    while (i < len) {
        unsigned char c = (unsigned char)s[i];
        if (c < 0x20u || c > 0x7eu) {
            return i;
        }
        i++;
    }
    return len;
}

static inline bool psi_simd_is_printable_ascii(const char *s, size_t len) {
    return psi_simd_find_special_text(s, len) == len;
}

/* Find the first '\n' byte in s[0..len). Returns len if none. */
static inline size_t psi_simd_find_lf(const char *s, size_t len) {
#if defined(__aarch64__)
    size_t i = 0;
    const uint8x16_t lf = vdupq_n_u8('\n');
    while (i + 16u <= len) {
        uint8x16_t v = vld1q_u8((const uint8_t *)(s + i));
        if (vmaxvq_u8(vceqq_u8(v, lf)) != 0u) {
            break;
        }
        i += 16u;
    }
    while (i < len) {
        if (s[i] == '\n') {
            return i;
        }
        i++;
    }
    return len;
#else
    const void *hit = memchr(s, '\n', len);
    return hit != NULL ? (size_t)((const char *)hit - s) : len;
#endif
}

/* Find the first '\n' or '\r' byte in s[0..len). Returns len if none. */
static inline size_t psi_simd_find_newline(const char *s, size_t len) {
    size_t i = 0;
#if defined(__aarch64__)
    const uint8x16_t lf = vdupq_n_u8('\n');
    const uint8x16_t cr = vdupq_n_u8('\r');
    while (i + 16u <= len) {
        uint8x16_t v = vld1q_u8((const uint8_t *)(s + i));
        uint8x16_t hit = vorrq_u8(vceqq_u8(v, lf), vceqq_u8(v, cr));
        if (vmaxvq_u8(hit) != 0u) {
            break;
        }
        i += 16u;
    }
#endif
    while (i < len) {
        char c = s[i];
        if (c == '\n' || c == '\r') {
            return i;
        }
        i++;
    }
    return len;
}

/* Find the first byte requiring JSON string escaping (< 0x20, '"', or '\\').
 * Returns len if the entire string can be emitted verbatim. */
static inline size_t psi_simd_json_find_escape(const char *s, size_t len) {
    size_t i = 0;
#if defined(__aarch64__)
    const uint8x16_t ctrl = vdupq_n_u8(0x20u);
    const uint8x16_t quote = vdupq_n_u8('"');
    const uint8x16_t bslash = vdupq_n_u8('\\');
    while (i + 16u <= len) {
        uint8x16_t v = vld1q_u8((const uint8_t *)(s + i));
        uint8x16_t bad =
            vorrq_u8(vcltq_u8(v, ctrl), vorrq_u8(vceqq_u8(v, quote), vceqq_u8(v, bslash)));
        if (vmaxvq_u8(bad) != 0u) {
            break;
        }
        i += 16u;
    }
#endif
    while (i < len) {
        unsigned char c = (unsigned char)s[i];
        if (c < 0x20u || c == (unsigned char)'"' || c == (unsigned char)'\\') {
            return i;
        }
        i++;
    }
    return len;
}

/* Find the first ESC (0x1b) byte in s[0..len). Returns len if none. */
static inline size_t psi_simd_find_esc(const char *s, size_t len) {
#if defined(__aarch64__)
    size_t i = 0;
    const uint8x16_t esc = vdupq_n_u8(0x1bu);
    while (i + 16u <= len) {
        uint8x16_t v = vld1q_u8((const uint8_t *)(s + i));
        if (vmaxvq_u8(vceqq_u8(v, esc)) != 0u) {
            break;
        }
        i += 16u;
    }
    while (i < len) {
        if ((unsigned char)s[i] == 0x1bu) {
            return i;
        }
        i++;
    }
    return len;
#else
    const void *hit = memchr(s, 0x1b, len);
    return hit != NULL ? (size_t)((const char *)hit - s) : len;
#endif
}

#endif
