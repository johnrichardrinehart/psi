#pragma once

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <cstring>

#include "psi/common.hpp"

#if defined(__aarch64__)
#include <arm_neon.h>
#elif defined(__x86_64__) || defined(_M_X64)
#include <emmintrin.h>
#endif

namespace psi::simd {

#if defined(__aarch64__)
PSI_ALWAYS_INLINE unsigned neon_first_match(uint8x16_t mask) noexcept {
    const uint8x8_t narrowed = vshrn_n_u16(vreinterpretq_u16_u8(mask), 4);
    const uint64_t bits = vget_lane_u64(vreinterpret_u64_u8(narrowed), 0);
    return static_cast<unsigned>(std::countr_zero(bits) >> 2);
}
#endif

/* Find first byte equal to `needle`, or `len` if absent. */
PSI_HOT inline size_t find_byte(const char *p, size_t len, uint8_t needle) noexcept {
    size_t i = 0;
#if defined(__aarch64__)
    const uint8x16_t target = vdupq_n_u8(needle);
    while (i + 16 <= len) {
        const uint8x16_t v = vld1q_u8(reinterpret_cast<const uint8_t *>(p + i));
        const uint8x16_t eq = vceqq_u8(v, target);
        if (vmaxvq_u8(eq) != 0) {
            return i + neon_first_match(eq);
        }
        i += 16;
    }
#elif defined(__x86_64__) || defined(_M_X64)
    const __m128i target = _mm_set1_epi8(static_cast<char>(needle));
    while (i + 16 <= len) {
        const __m128i v = _mm_loadu_si128(reinterpret_cast<const __m128i *>(p + i));
        const int mask = _mm_movemask_epi8(_mm_cmpeq_epi8(v, target));
        if (mask != 0) {
            return i + static_cast<size_t>(std::countr_zero(static_cast<unsigned>(mask)));
        }
        i += 16;
    }
#endif
    while (i < len) {
        if (static_cast<uint8_t>(p[i]) == needle) {
            return i;
        }
        ++i;
    }
    return len;
}

/* Scan prefix of printable ASCII bytes [0x20, 0x7e] (rejects ESC 0x1b, C0, DEL, UTF-8 >= 0x80). */
PSI_HOT inline size_t scan_ascii_printable(const char *p, size_t len) noexcept {
    size_t i = 0;
#if defined(__aarch64__)
    const uint8x16_t lo_bound = vdupq_n_u8(0x20);
    const uint8x16_t hi_bound = vdupq_n_u8(0x7f);
    while (i + 16 <= len) {
        const uint8x16_t v = vld1q_u8(reinterpret_cast<const uint8_t *>(p + i));
        const uint8x16_t special = vorrq_u8(vcltq_u8(v, lo_bound), vcgeq_u8(v, hi_bound));
        if (vmaxvq_u8(special) != 0) {
            return i + neon_first_match(special);
        }
        i += 16;
    }
#elif defined(__x86_64__) || defined(_M_X64)
    const __m128i sign_flip = _mm_set1_epi8(static_cast<char>(0x80));
    const __m128i lo_thresh = _mm_set1_epi8(static_cast<char>(0x20 ^ 0x80)); /* -96 */
    const __m128i hi_thresh = _mm_set1_epi8(static_cast<char>(0x7e ^ 0x80)); /* -2 */
    while (i + 16 <= len) {
        const __m128i v = _mm_loadu_si128(reinterpret_cast<const __m128i *>(p + i));
        const __m128i u = _mm_xor_si128(v, sign_flip);
        const __m128i special =
            _mm_or_si128(_mm_cmplt_epi8(u, lo_thresh), _mm_cmpgt_epi8(u, hi_thresh));
        const int mask = _mm_movemask_epi8(special);
        if (mask != 0) {
            return i + static_cast<size_t>(std::countr_zero(static_cast<unsigned>(mask)));
        }
        i += 16;
    }
#endif
    while (i < len) {
        const uint8_t b = static_cast<uint8_t>(p[i]);
        if (b < 0x20u || b >= 0x7fu) {
            return i;
        }
        ++i;
    }
    return len;
}

/* Scan prefix of non-whitespace printable ASCII bytes [0x21, 0x7e] (for word wrapping). */
PSI_HOT inline size_t scan_ascii_word(const char *p, size_t len) noexcept {
    size_t i = 0;
#if defined(__aarch64__)
    const uint8x16_t lo_bound = vdupq_n_u8(0x20);
    const uint8x16_t hi_bound = vdupq_n_u8(0x7f);
    while (i + 16 <= len) {
        const uint8x16_t v = vld1q_u8(reinterpret_cast<const uint8_t *>(p + i));
        const uint8x16_t special = vorrq_u8(vcleq_u8(v, lo_bound), vcgeq_u8(v, hi_bound));
        if (vmaxvq_u8(special) != 0) {
            return i + neon_first_match(special);
        }
        i += 16;
    }
#elif defined(__x86_64__) || defined(_M_X64)
    const __m128i sign_flip = _mm_set1_epi8(static_cast<char>(0x80));
    const __m128i lo_thresh = _mm_set1_epi8(static_cast<char>(0x21 ^ 0x80)); /* -95 */
    const __m128i hi_thresh = _mm_set1_epi8(static_cast<char>(0x7e ^ 0x80)); /* -2 */
    while (i + 16 <= len) {
        const __m128i v = _mm_loadu_si128(reinterpret_cast<const __m128i *>(p + i));
        const __m128i u = _mm_xor_si128(v, sign_flip);
        const __m128i special =
            _mm_or_si128(_mm_cmplt_epi8(u, lo_thresh), _mm_cmpgt_epi8(u, hi_thresh));
        const int mask = _mm_movemask_epi8(special);
        if (mask != 0) {
            return i + static_cast<size_t>(std::countr_zero(static_cast<unsigned>(mask)));
        }
        i += 16;
    }
#endif
    while (i < len) {
        const uint8_t b = static_cast<uint8_t>(p[i]);
        if (b <= 0x20u || b >= 0x7fu) {
            return i;
        }
        ++i;
    }
    return len;
}

/* Scan prefix of JSON-safe string bytes: rejects '"', '\\', and control bytes < 0x20. */
PSI_HOT inline size_t scan_json_string(const char *p, size_t len) noexcept {
    size_t i = 0;
#if defined(__aarch64__)
    const uint8x16_t q = vdupq_n_u8(static_cast<uint8_t>('"'));
    const uint8x16_t bs = vdupq_n_u8(static_cast<uint8_t>('\\'));
    const uint8x16_t ctrl = vdupq_n_u8(0x20);
    while (i + 16 <= len) {
        const uint8x16_t v = vld1q_u8(reinterpret_cast<const uint8_t *>(p + i));
        const uint8x16_t special =
            vorrq_u8(vorrq_u8(vceqq_u8(v, q), vceqq_u8(v, bs)), vcltq_u8(v, ctrl));
        if (vmaxvq_u8(special) != 0) {
            return i + neon_first_match(special);
        }
        i += 16;
    }
#elif defined(__x86_64__) || defined(_M_X64)
    const __m128i q = _mm_set1_epi8('"');
    const __m128i bs = _mm_set1_epi8('\\');
    const __m128i hi_mask = _mm_set1_epi8(static_cast<char>(0xe0));
    const __m128i zero = _mm_setzero_si128();
    while (i + 16 <= len) {
        const __m128i v = _mm_loadu_si128(reinterpret_cast<const __m128i *>(p + i));
        const __m128i is_ctrl = _mm_cmpeq_epi8(_mm_and_si128(v, hi_mask), zero);
        const __m128i special =
            _mm_or_si128(_mm_or_si128(_mm_cmpeq_epi8(v, q), _mm_cmpeq_epi8(v, bs)), is_ctrl);
        const int mask = _mm_movemask_epi8(special);
        if (mask != 0) {
            return i + static_cast<size_t>(std::countr_zero(static_cast<unsigned>(mask)));
        }
        i += 16;
    }
#endif
    while (i < len) {
        const uint8_t b = static_cast<uint8_t>(p[i]);
        if (b < 0x20u || b == '"' || b == '\\') {
            return i;
        }
        ++i;
    }
    return len;
}

/* Count '\n' bytes in `p[0..len)` using 16-byte SIMD vectorization. */
PSI_HOT inline size_t count_newlines(const char *p, size_t len) noexcept {
    size_t count = 0;
    size_t i = 0;
#if defined(__aarch64__)
    const uint8x16_t nl = vdupq_n_u8(static_cast<uint8_t>('\n'));
    const size_t vec_limit = len & ~size_t{15};
    while (i < vec_limit) {
        uint8x16_t acc = vdupq_n_u8(0);
        const size_t batch_end = std::min(vec_limit, i + size_t{255} * 16u);
        for (; i < batch_end; i += 16) {
            const uint8x16_t v = vld1q_u8(reinterpret_cast<const uint8_t *>(p + i));
            acc = vsubq_u8(acc, vceqq_u8(v, nl));
        }
        count += static_cast<size_t>(vaddlvq_u8(acc));
    }
#elif defined(__x86_64__) || defined(_M_X64)
    const __m128i nl = _mm_set1_epi8('\n');
    while (i + 16 <= len) {
        const __m128i v = _mm_loadu_si128(reinterpret_cast<const __m128i *>(p + i));
        const unsigned mask = static_cast<unsigned>(_mm_movemask_epi8(_mm_cmpeq_epi8(v, nl)));
        count += static_cast<size_t>(std::popcount(mask));
        i += 16;
    }
#endif
    while (i < len) {
        if (p[i] == '\n') {
            ++count;
        }
        ++i;
    }
    return count;
}

} // namespace psi::simd
