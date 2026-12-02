/* High-speed terminal text engine for the Roc platform host.
 *
 * Uses ARMv8 NEON bulk ASCII/escape scanning (host/simd.h) and stack-backed
 * scratch buffers to eliminate per-byte allocations across the C/Roc boundary.
 * Delegates non-ASCII Unicode 17 codepoint cell widths to Roc's compiled
 * UnicodeWidth module (roc__text_cell_width_for_host_1_exposed_generic).
 */

#include "text_fast.h"
#include "roc_abi.h"
#include "simd.h"

#include <lauxlib.h>
#include <stdlib.h>
#include <string.h>

#define PSI_FAST_INLINE_CAP 512u
#define PSI_FAST_ESC 0x1bu
#define PSI_FAST_BEL 0x07u

static const char PSI_FAST_UNDERLINE_OFF[] = "\033[24m";
static const char PSI_FAST_OSC8_CLOSE_BEL[] = "\033]8;;\a";
static const char PSI_FAST_OSC8_CLOSE_ST[] = "\033]8;;\033\\";

struct psi_fast_buf {
    char *data;
    size_t len;
    size_t cap;
    char inline_storage[PSI_FAST_INLINE_CAP];
};

static inline void psi_fast_buf_init(struct psi_fast_buf *b) {
    b->data = b->inline_storage;
    b->len = 0u;
    b->cap = PSI_FAST_INLINE_CAP;
}

static inline void psi_fast_buf_free(struct psi_fast_buf *b) {
    if (b->data != NULL && b->data != b->inline_storage) {
        free(b->data);
    }
    b->data = b->inline_storage;
    b->len = 0u;
    b->cap = PSI_FAST_INLINE_CAP;
}

static inline void psi_fast_buf_clear(struct psi_fast_buf *b) {
    b->len = 0u;
}

static int psi_fast_buf_grow(struct psi_fast_buf *b, size_t extra) {
    if (extra > (size_t)-1 - b->len) {
        return 0;
    }
    size_t needed = b->len + extra;
    if (needed <= b->cap) {
        return 1;
    }
    size_t next_cap = b->cap * 2u;
    while (next_cap < needed) {
        if (next_cap > (size_t)-1 / 2u) {
            next_cap = needed;
            break;
        }
        next_cap *= 2u;
    }
    char *next;
    if (b->data == b->inline_storage) {
        next = (char *)malloc(next_cap);
        if (next == NULL) {
            return 0;
        }
        if (b->len > 0u) {
            memcpy(next, b->inline_storage, b->len);
        }
    } else {
        next = (char *)realloc(b->data, next_cap);
        if (next == NULL) {
            return 0;
        }
    }
    b->data = next;
    b->cap = next_cap;
    return 1;
}

static inline int psi_fast_buf_append(struct psi_fast_buf *b, const char *p, size_t n) {
    if (n == 0u) {
        return 1;
    }
    if (b->len + n > b->cap && !psi_fast_buf_grow(b, n)) {
        return 0;
    }
    memcpy(b->data + b->len, p, n);
    b->len += n;
    return 1;
}

static inline int psi_fast_buf_append_spaces(struct psi_fast_buf *b, size_t count) {
    if (count == 0u) {
        return 1;
    }
    if (b->len + count > b->cap && !psi_fast_buf_grow(b, count)) {
        return 0;
    }
    memset(b->data + b->len, ' ', count);
    b->len += count;
    return 1;
}

static inline int psi_fast_read_escape(const char *text, size_t len, size_t i, size_t *next_i) {
    if (i >= len || (unsigned char)text[i] != PSI_FAST_ESC) {
        return 0;
    }
    if (i + 1u >= len) {
        *next_i = i + 1u;
        return 1;
    }
    unsigned char nb = (unsigned char)text[i + 1u];
    if (nb == (unsigned char)'[') {
        size_t j = i + 2u;
        while (j < len) {
            unsigned char b = (unsigned char)text[j];
            if (b >= 0x40u && b <= 0x7eu) {
                *next_i = j + 1u;
                return 1;
            }
            j++;
        }
        *next_i = len;
        return 1;
    }
    if (nb == (unsigned char)']' || nb == (unsigned char)'_') {
        size_t j = i + 2u;
        while (j < len) {
            unsigned char b = (unsigned char)text[j];
            if (b == PSI_FAST_BEL) {
                *next_i = j + 1u;
                return 1;
            }
            if (b == PSI_FAST_ESC && j + 1u < len && text[j + 1u] == '\\') {
                *next_i = j + 2u;
                return 1;
            }
            j++;
        }
        *next_i = len;
        return 1;
    }
    *next_i = i + 2u;
    return 1;
}

static inline int psi_fast_hard_newline(const char *text, size_t len, size_t i, size_t *next_i) {
    if (i >= len) {
        return 0;
    }
    unsigned char b = (unsigned char)text[i];
    if (b == '\r') {
        *next_i = (i + 1u < len && text[i + 1u] == '\n') ? i + 2u : i + 1u;
        return 1;
    }
    if (b == '\n') {
        *next_i = i + 1u;
        return 1;
    }
    return 0;
}

static inline uint32_t psi_fast_decode_utf8(
    const char *text, size_t len, size_t i, size_t *next_i) {
    unsigned char b1 = (unsigned char)text[i];
    if (b1 < 0x80u) {
        *next_i = i + 1u;
        return (uint32_t)b1;
    }
    unsigned char b2 = i + 1u < len ? (unsigned char)text[i + 1u] : 0u;
    if (b1 >= 0xc2u && b1 <= 0xdfu && (b2 & 0xc0u) == 0x80u) {
        *next_i = i + 2u;
        return ((uint32_t)(b1 - 0xc0u) << 6) | (uint32_t)(b2 - 0x80u);
    }
    unsigned char b3 = i + 2u < len ? (unsigned char)text[i + 2u] : 0u;
    if (b1 >= 0xe0u && b1 <= 0xefu && (b2 & 0xc0u) == 0x80u && (b3 & 0xc0u) == 0x80u) {
        *next_i = i + 3u;
        return ((uint32_t)(b1 - 0xe0u) << 12) | ((uint32_t)(b2 - 0x80u) << 6) |
            (uint32_t)(b3 - 0x80u);
    }
    unsigned char b4 = i + 3u < len ? (unsigned char)text[i + 3u] : 0u;
    if (b1 >= 0xf0u && b1 <= 0xf4u && (b2 & 0xc0u) == 0x80u && (b3 & 0xc0u) == 0x80u &&
        (b4 & 0xc0u) == 0x80u) {
        *next_i = i + 4u;
        return ((uint32_t)(b1 - 0xf0u) << 18) | ((uint32_t)(b2 - 0x80u) << 12) |
            ((uint32_t)(b3 - 0x80u) << 6) | (uint32_t)(b4 - 0x80u);
    }
    *next_i = i + 1u;
    return (uint32_t)b1;
}

static inline int psi_fast_roc_wcwidth(uint32_t cp) {
    if (cp >= 0x20u && cp <= 0x7eu) {
        return 1;
    }
    if (cp < 0x20u || (cp >= 0x7fu && cp <= 0x9fu)) {
        return 0;
    }
    if (cp > 0x10ffffu) {
        return 1;
    }
    int32_t w = 1;
    roc__text_cell_width_for_host_1_exposed_generic(&w, cp);
    return (int)w;
}

static inline int psi_fast_codepoint_width(uint32_t cp) {
    if (cp == '\t') {
        return 3;
    }
    if (cp >= 0x20u && cp <= 0x7eu) {
        return 1;
    }
    if (cp < 0x20u || (cp >= 0x7fu && cp <= 0x9fu)) {
        return 0;
    }
    int w = psi_fast_roc_wcwidth(cp);
    return w <= 0 ? 0 : (w >= 2 ? 2 : 1);
}

static inline int psi_fast_is_indic_linker(uint32_t cp) {
    switch (cp) {
    case 0x094du:
    case 0x09cdu:
    case 0x0acdu:
    case 0x0b4du:
    case 0x0c4du:
    case 0x0d4du:
    case 0x1039u:
    case 0x17d2u:
    case 0x1a60u:
    case 0x1b44u:
    case 0x1babu:
    case 0xa9c0u:
    case 0xaaf6u:
    case 0x10a3fu:
    case 0x11133u:
    case 0x113d0u:
    case 0x1193eu:
    case 0x11a47u:
    case 0x11a99u:
    case 0x11f42u:
        return 1;
    default:
        return 0;
    }
}

static inline int psi_fast_in(uint32_t cp, uint32_t lo, uint32_t hi) {
    return cp >= lo && cp <= hi;
}

static int psi_fast_is_indic_consonant(uint32_t cp) {
    if (cp < 0x0915u || cp > 0x11f33u) {
        return 0;
    }
    return psi_fast_in(cp, 0x0915u, 0x0939u) || psi_fast_in(cp, 0x0958u, 0x095fu) ||
        psi_fast_in(cp, 0x0978u, 0x097fu) || psi_fast_in(cp, 0x0995u, 0x09a8u) ||
        psi_fast_in(cp, 0x09aau, 0x09b0u) || cp == 0x09b2u || psi_fast_in(cp, 0x09b6u, 0x09b9u) ||
        psi_fast_in(cp, 0x09dcu, 0x09ddu) || cp == 0x09dfu || psi_fast_in(cp, 0x09f0u, 0x09f1u) ||
        psi_fast_in(cp, 0x0a95u, 0x0aa8u) || psi_fast_in(cp, 0x0aaau, 0x0ab0u) ||
        psi_fast_in(cp, 0x0ab2u, 0x0ab3u) || psi_fast_in(cp, 0x0ab5u, 0x0ab9u) || cp == 0x0af9u ||
        psi_fast_in(cp, 0x0b15u, 0x0b28u) || psi_fast_in(cp, 0x0b2au, 0x0b30u) ||
        psi_fast_in(cp, 0x0b32u, 0x0b33u) || psi_fast_in(cp, 0x0b35u, 0x0b39u) ||
        psi_fast_in(cp, 0x0b5cu, 0x0b5du) || cp == 0x0b5fu || cp == 0x0b71u ||
        psi_fast_in(cp, 0x0c15u, 0x0c28u) || psi_fast_in(cp, 0x0c2au, 0x0c39u) ||
        psi_fast_in(cp, 0x0c58u, 0x0c5au) || psi_fast_in(cp, 0x0d15u, 0x0d3au) ||
        psi_fast_in(cp, 0x1000u, 0x102au) || cp == 0x103fu || psi_fast_in(cp, 0x1050u, 0x1055u) ||
        psi_fast_in(cp, 0x105au, 0x105du) || cp == 0x1061u || psi_fast_in(cp, 0x1065u, 0x1066u) ||
        psi_fast_in(cp, 0x106eu, 0x1070u) || psi_fast_in(cp, 0x1075u, 0x1081u) || cp == 0x108eu ||
        psi_fast_in(cp, 0x1780u, 0x17b3u) || psi_fast_in(cp, 0x1a20u, 0x1a54u) ||
        psi_fast_in(cp, 0x1b0bu, 0x1b0cu) || psi_fast_in(cp, 0x1b13u, 0x1b33u) ||
        psi_fast_in(cp, 0x1b45u, 0x1b4cu) || psi_fast_in(cp, 0x1b83u, 0x1ba0u) ||
        psi_fast_in(cp, 0x1baeu, 0x1bafu) || psi_fast_in(cp, 0x1bbbu, 0x1bbdu) ||
        psi_fast_in(cp, 0xa989u, 0xa98bu) || psi_fast_in(cp, 0xa98fu, 0xa9b2u) ||
        psi_fast_in(cp, 0xa9e0u, 0xa9e4u) || psi_fast_in(cp, 0xa9e7u, 0xa9efu) ||
        psi_fast_in(cp, 0xa9fau, 0xa9feu) || psi_fast_in(cp, 0xaa60u, 0xaa6fu) ||
        psi_fast_in(cp, 0xaa71u, 0xaa73u) || cp == 0xaa7au || psi_fast_in(cp, 0xaa7eu, 0xaa7fu) ||
        psi_fast_in(cp, 0xaae0u, 0xaaeau) || psi_fast_in(cp, 0xabc0u, 0xabdau) || cp == 0x10a00u ||
        psi_fast_in(cp, 0x10a10u, 0x10a13u) || psi_fast_in(cp, 0x10a15u, 0x10a17u) ||
        psi_fast_in(cp, 0x10a19u, 0x10a35u) || psi_fast_in(cp, 0x11103u, 0x11126u) ||
        cp == 0x11144u || cp == 0x11147u || psi_fast_in(cp, 0x11380u, 0x11389u) || cp == 0x1138bu ||
        cp == 0x1138eu || psi_fast_in(cp, 0x11390u, 0x113b5u) ||
        psi_fast_in(cp, 0x11900u, 0x11906u) || cp == 0x11909u ||
        psi_fast_in(cp, 0x1190cu, 0x11913u) || psi_fast_in(cp, 0x11915u, 0x11916u) ||
        psi_fast_in(cp, 0x11918u, 0x1192fu) || cp == 0x11a00u ||
        psi_fast_in(cp, 0x11a0bu, 0x11a32u) || cp == 0x11a50u ||
        psi_fast_in(cp, 0x11a5cu, 0x11a83u) || psi_fast_in(cp, 0x11f04u, 0x11f10u) ||
        psi_fast_in(cp, 0x11f12u, 0x11f33u);
}

static inline int psi_fast_is_zw_mod(uint32_t cp) {
    if (cp < 0x0300u || cp == 0x200du || cp > 0x10ffffu) {
        return 0;
    }
    return psi_fast_in(cp, 0x1f3fbu, 0x1f3ffu) || psi_fast_roc_wcwidth(cp) == 0;
}

static void psi_fast_next_cluster(
    const char *text, size_t len, size_t i, size_t *next_i, int *cluster_width) {
    unsigned char lead = (unsigned char)text[i];
    /* Fast path for ASCII not followed by combining mark / ZWJ / ZWNJ (>= 0x80). */
    if (lead < 0x80u && (i + 1u >= len || (unsigned char)text[i + 1u] < 0x80u)) {
        *next_i = i + 1u;
        *cluster_width = (lead >= 0x20u && lead <= 0x7eu) ? 1 : (lead == '\t' ? 3 : 0);
        return;
    }
    size_t after = i;
    uint32_t cp = psi_fast_decode_utf8(text, len, i, &after);
    int width = psi_fast_codepoint_width(cp);
    int cluster_is_indic = psi_fast_is_indic_consonant(cp);
    int indic_chain_valid = cluster_is_indic;
    int indic_linker_pending = 0;

    if (psi_fast_in(cp, 0x1f1e6u, 0x1f1ffu)) {
        size_t after2 = after;
        width = 2;
        if (after < len) {
            uint32_t cp2 = psi_fast_decode_utf8(text, len, after, &after2);
            if (psi_fast_in(cp2, 0x1f1e6u, 0x1f1ffu)) {
                after = after2;
            }
        }
    }

    i = after;
    int saw_zwj = 0;
    while (i < len) {
        unsigned char nb = (unsigned char)text[i];
        if (nb < 0x80u && !saw_zwj) {
            break;
        }
        size_t next_after = i;
        uint32_t ncp = psi_fast_decode_utf8(text, len, i, &next_after);
        if (indic_chain_valid && psi_fast_is_indic_linker(ncp)) {
            indic_linker_pending = 1;
            i = next_after;
        } else if (ncp == 0x200cu) {
            indic_chain_valid = 0;
            indic_linker_pending = 0;
            saw_zwj = 0;
            i = next_after;
        } else if (psi_fast_is_zw_mod(ncp)) {
            i = next_after;
        } else if (ncp == 0x200du) {
            if (!cluster_is_indic) {
                saw_zwj = 1;
            }
            i = next_after;
        } else if (indic_chain_valid && indic_linker_pending && psi_fast_is_indic_consonant(ncp)) {
            width += psi_fast_codepoint_width(ncp);
            indic_linker_pending = 0;
            i = next_after;
        } else if (saw_zwj) {
            int nw = psi_fast_codepoint_width(ncp);
            if (nw > width) {
                width = nw;
            }
            if (width < 2) {
                width = 2;
            }
            saw_zwj = 0;
            i = next_after;
        } else {
            break;
        }
    }
    *next_i = i;
    *cluster_width = width;
}

int psi_fast_strip_ansi(lua_State *L, const char *text, size_t len) {
    size_t first_esc = psi_simd_find_esc(text, len);
    if (first_esc == len) {
        if (lua_type(L, 1) == LUA_TSTRING) {
            lua_pushvalue(L, 1);
        } else {
            lua_pushlstring(L, text, len);
        }
        return 1;
    }
    luaL_Buffer b;
    luaL_buffinit(L, &b);
    if (first_esc > 0u) {
        luaL_addlstring(&b, text, first_esc);
    }
    size_t i = first_esc;
    while (i < len) {
        size_t next_i = i;
        if (psi_fast_read_escape(text, len, i, &next_i)) {
            i = next_i;
        } else {
            size_t span = psi_simd_find_esc(text + i, len - i);
            luaL_addlstring(&b, text + i, span);
            i += span;
        }
    }
    luaL_pushresult(&b);
    return 1;
}

int psi_fast_visible_width(const char *text, size_t len) {
    size_t i = 0u;
    int width = 0;
    while (i < len) {
        size_t ascii_run = psi_simd_find_special_text(text + i, len - i);
        if (ascii_run > 0u) {
            /* If the byte right after the ASCII run is non-ASCII (>= 0x80),
             * hold back the last ASCII char so combining marks attach to it. */
            if (i + ascii_run < len && (unsigned char)text[i + ascii_run] >= 0x80u) {
                if (ascii_run > 1u) {
                    width += (int)(ascii_run - 1u);
                    i += ascii_run - 1u;
                }
            } else {
                width += (int)ascii_run;
                i += ascii_run;
                continue;
            }
        }
        size_t next_i = i;
        if (!psi_fast_read_escape(text, len, i, &next_i)) {
            int cw = 0;
            psi_fast_next_cluster(text, len, i, &next_i, &cw);
            width += cw;
        }
        i = next_i;
    }
    return width;
}

size_t psi_fast_byte_index_for_width(
    const char *text, size_t len, int width, size_t start, size_t finish) {
    if (finish > len) {
        finish = len;
    }
    size_t i = start > finish ? finish : start;
    if (width <= 0) {
        return i;
    }
    int seen = 0;
    while (i < finish) {
        size_t ascii_run = psi_simd_find_special_text(text + i, finish - i);
        if (ascii_run > 0u) {
            size_t safe = ascii_run;
            if (i + ascii_run < finish && (unsigned char)text[i + ascii_run] >= 0x80u) {
                safe = ascii_run - 1u;
            }
            if (safe > 0u) {
                int rem = width - seen;
                if ((int)safe > rem) {
                    return i + (size_t)rem;
                }
                seen += (int)safe;
                i += safe;
                if (safe == ascii_run) {
                    continue;
                }
            }
        }
        size_t next_i = i;
        if (!psi_fast_read_escape(text, finish, i, &next_i)) {
            int cw = 0;
            psi_fast_next_cluster(text, finish, i, &next_i, &cw);
            if (seen + cw > width) {
                return i;
            }
            seen += cw;
        }
        i = next_i;
    }
    return finish;
}

int psi_fast_pad_line(lua_State *L, const char *text, size_t len, int width) {
    if (width < 1) {
        width = 1;
    }
    int vis = psi_fast_visible_width(text, len);
    if (width <= vis) {
        if (lua_type(L, 1) == LUA_TSTRING) {
            lua_pushvalue(L, 1);
        } else {
            lua_pushlstring(L, text, len);
        }
        return 1;
    }
    size_t spaces = (size_t)(width - vis);
    luaL_Buffer b;
    char *dst = luaL_buffinitsize(L, &b, len + spaces);
    if (len > 0u) {
        memcpy(dst, text, len);
    }
    memset(dst + len, ' ', spaces);
    luaL_pushresultsize(&b, len + spaces);
    return 1;
}

/* ---- ANSI-preserving word wrap ---- */

struct psi_fast_wrap_ctx {
    lua_State *L;
    int table_index;
    int line_count;
    int line_width;
    int word_width;
    int pending_space;
    int pending_space_width;
    int soft_wrapped;
    int width;
    int active_underline;
    int active_hyperlink_term;
    struct psi_fast_buf line;
    struct psi_fast_buf word;
    struct psi_fast_buf active_sgr;
    struct psi_fast_buf active_hyperlink;
};

static int psi_fast_sgr_resets(const char *seq, size_t len) {
    if (len < 3u || (unsigned char)seq[0] != PSI_FAST_ESC || seq[1] != '[' ||
        seq[len - 1u] != 'm') {
        return 0;
    }
    if (len == 3u) {
        return 1;
    }
    int val = 0;
    int saw = 0;
    for (size_t i = 2u; i + 1u < len; i++) {
        unsigned char ch = (unsigned char)seq[i];
        if (ch >= '0' && ch <= '9') {
            val = val * 10 + (int)(ch - '0');
            saw = 1;
        } else {
            if (saw && val == 0) {
                return 1;
            }
            val = 0;
            saw = 0;
        }
    }
    return saw && val == 0;
}

static int psi_fast_parse_sgr_val(const char *seq, size_t len, size_t *i, int *out) {
    int saw = 0;
    int parsed = 0;
    while (*i + 1u < len) {
        unsigned char ch = (unsigned char)seq[*i];
        if (ch < '0' || ch > '9') {
            break;
        }
        parsed = parsed * 10 + (int)(ch - '0');
        saw = 1;
        (*i)++;
    }
    *out = saw ? parsed : 0;
    return saw;
}

static void psi_fast_update_sgr_flags(struct psi_fast_wrap_ctx *ctx, const char *seq, size_t len) {
    if (len < 3u || (unsigned char)seq[0] != PSI_FAST_ESC || seq[1] != '[' ||
        seq[len - 1u] != 'm') {
        return;
    }
    if (psi_fast_sgr_resets(seq, len)) {
        ctx->active_underline = 0;
        return;
    }
    size_t i = 2u;
    while (i + 1u < len) {
        if (seq[i] == ';') {
            i++;
            continue;
        }
        int code = 0;
        if (!psi_fast_parse_sgr_val(seq, len, &i, &code)) {
            i++;
            continue;
        }
        if (code == 0 || code == 24) {
            ctx->active_underline = 0;
        } else if (code == 4) {
            ctx->active_underline = 1;
        } else if (code == 38 || code == 48) {
            if (i + 1u < len && seq[i] == ';') {
                i++;
            }
            int mode = 0;
            if (psi_fast_parse_sgr_val(seq, len, &i, &mode)) {
                int rem = mode == 5 ? 1 : (mode == 2 ? 3 : 0);
                while (rem > 0 && i + 1u < len) {
                    int ignored = 0;
                    if (seq[i] == ';') {
                        i++;
                    }
                    if (!psi_fast_parse_sgr_val(seq, len, &i, &ignored)) {
                        break;
                    }
                    rem--;
                }
            }
        }
    }
}

static int psi_fast_update_osc8(struct psi_fast_wrap_ctx *ctx, const char *seq, size_t len) {
    if (len < 5u || (unsigned char)seq[0] != PSI_FAST_ESC || seq[1] != ']' || seq[2] != '8' ||
        seq[3] != ';') {
        return 1;
    }
    size_t pstart = 4u;
    while (pstart < len && seq[pstart] != ';') {
        pstart++;
    }
    if (pstart >= len) {
        return 1;
    }
    pstart++;
    size_t pend;
    if ((unsigned char)seq[len - 1u] == PSI_FAST_BEL) {
        pend = len - 1u;
        ctx->active_hyperlink_term = PSI_FAST_BEL;
    } else if ((unsigned char)seq[len - 2u] == PSI_FAST_ESC && seq[len - 1u] == '\\') {
        pend = len - 2u;
        ctx->active_hyperlink_term = '\\';
    } else {
        return 1;
    }
    if (pend <= pstart) {
        psi_fast_buf_clear(&ctx->active_hyperlink);
        ctx->active_hyperlink_term = 0;
        return 1;
    }
    psi_fast_buf_clear(&ctx->active_hyperlink);
    return psi_fast_buf_append(&ctx->active_hyperlink, seq, len);
}

static int psi_fast_update_escape(struct psi_fast_wrap_ctx *ctx, const char *seq, size_t len) {
    if (len >= 3u && (unsigned char)seq[0] == PSI_FAST_ESC && seq[1] == '[' &&
        seq[len - 1u] == 'm') {
        psi_fast_update_sgr_flags(ctx, seq, len);
        if (psi_fast_sgr_resets(seq, len)) {
            psi_fast_buf_clear(&ctx->active_sgr);
            return 1;
        }
        return psi_fast_buf_append(&ctx->active_sgr, seq, len);
    }
    if (len >= 5u && (unsigned char)seq[0] == PSI_FAST_ESC && seq[1] == ']') {
        return psi_fast_update_osc8(ctx, seq, len);
    }
    return 1;
}

static int psi_fast_update_active_in_span(
    struct psi_fast_wrap_ctx *ctx, const char *text, size_t len) {
    size_t i = 0u;
    while (i < len) {
        size_t off = psi_simd_find_esc(text + i, len - i);
        i += off;
        if (i >= len) {
            break;
        }
        size_t next_i = i;
        if (psi_fast_read_escape(text, len, i, &next_i)) {
            if (!psi_fast_update_escape(ctx, text + i, next_i - i)) {
                return 0;
            }
            i = next_i;
        } else {
            i++;
        }
    }
    return 1;
}

static int psi_fast_push_line(struct psi_fast_wrap_ctx *ctx, int final_line) {
    if (!final_line && ctx->line.len > 0u && ctx->active_underline) {
        if (!psi_fast_buf_append(
                &ctx->line, PSI_FAST_UNDERLINE_OFF, sizeof(PSI_FAST_UNDERLINE_OFF) - 1u)) {
            return 0;
        }
    }
    if (!final_line && ctx->line.len > 0u && ctx->active_hyperlink.len > 0u) {
        const char *close = ctx->active_hyperlink_term == PSI_FAST_BEL ? PSI_FAST_OSC8_CLOSE_BEL :
                                                                         PSI_FAST_OSC8_CLOSE_ST;
        size_t clen = ctx->active_hyperlink_term == PSI_FAST_BEL ?
            sizeof(PSI_FAST_OSC8_CLOSE_BEL) - 1u :
            sizeof(PSI_FAST_OSC8_CLOSE_ST) - 1u;
        if (!psi_fast_buf_append(&ctx->line, close, clen)) {
            return 0;
        }
    }
    ctx->line_count++;
    lua_pushlstring(ctx->L, ctx->line.data, ctx->line.len);
    lua_rawseti(ctx->L, ctx->table_index, (lua_Integer)ctx->line_count);
    psi_fast_buf_clear(&ctx->line);
    if (!final_line && ctx->active_sgr.len > 0u) {
        if (!psi_fast_buf_append(&ctx->line, ctx->active_sgr.data, ctx->active_sgr.len)) {
            return 0;
        }
    }
    if (!final_line && ctx->active_hyperlink.len > 0u) {
        if (!psi_fast_buf_append(
                &ctx->line, ctx->active_hyperlink.data, ctx->active_hyperlink.len)) {
            return 0;
        }
    }
    return 1;
}

static int psi_fast_append_piece(
    struct psi_fast_wrap_ctx *ctx, const char *piece, size_t piece_len, int piece_width) {
    if (piece_width == 0) {
        return psi_fast_buf_append(&ctx->line, piece, piece_len);
    }
    if (ctx->line_width > 0 && ctx->line_width + piece_width > ctx->width) {
        if (!psi_fast_push_line(ctx, 0)) {
            return 0;
        }
        ctx->line_width = 0;
        ctx->soft_wrapped = 1;
    }
    if (!psi_fast_buf_append(&ctx->line, piece, piece_len)) {
        return 0;
    }
    ctx->line_width += piece_width;
    ctx->soft_wrapped = 0;
    return 1;
}

static int psi_fast_flush_word(struct psi_fast_wrap_ctx *ctx) {
    if (ctx->word.len == 0u) {
        return 1;
    }
    if (ctx->pending_space) {
        int sp_w = ctx->pending_space_width > 0 ? ctx->pending_space_width : 1;
        if (ctx->line_width == 0 && ctx->soft_wrapped) {
            /* Drop leading space on soft-wrapped line. */
        } else if (ctx->line_width > 0 && ctx->line_width + sp_w + ctx->word_width > ctx->width) {
            if (!psi_fast_push_line(ctx, 0)) {
                return 0;
            }
            ctx->line_width = 0;
            ctx->soft_wrapped = 1;
        } else {
            if (!psi_fast_buf_append_spaces(&ctx->line, (size_t)sp_w)) {
                return 0;
            }
            ctx->line_width += sp_w;
        }
    }
    ctx->pending_space = 0;
    ctx->pending_space_width = 0;

    if (ctx->word_width <= ctx->width) {
        if (!psi_fast_append_piece(ctx, ctx->word.data, ctx->word.len, ctx->word_width)) {
            return 0;
        }
        if (!psi_fast_update_active_in_span(ctx, ctx->word.data, ctx->word.len)) {
            return 0;
        }
    } else {
        size_t j = 0u;
        while (j < ctx->word.len) {
            size_t next_j = j;
            if (psi_fast_read_escape(ctx->word.data, ctx->word.len, j, &next_j)) {
                if (!psi_fast_buf_append(&ctx->line, ctx->word.data + j, next_j - j) ||
                    !psi_fast_update_escape(ctx, ctx->word.data + j, next_j - j)) {
                    return 0;
                }
            } else {
                int cw = 0;
                psi_fast_next_cluster(ctx->word.data, ctx->word.len, j, &next_j, &cw);
                if (!psi_fast_append_piece(ctx, ctx->word.data + j, next_j - j, cw)) {
                    return 0;
                }
            }
            j = next_j;
        }
    }
    psi_fast_buf_clear(&ctx->word);
    ctx->word_width = 0;
    return 1;
}

int psi_fast_wrap_ansi(
    lua_State *L, const char *text, size_t len, int width, int preserve_whitespace) {
    if (width < 1) {
        width = 1;
    }
    /* Ultra-fast path: single-line printable ASCII fitting in width. */
    if (len <= (size_t)width && psi_simd_is_printable_ascii(text, len)) {
        lua_createtable(L, 1, 0);
        if (lua_type(L, 1) == LUA_TSTRING) {
            lua_pushvalue(L, 1);
        } else {
            lua_pushlstring(L, text, len);
        }
        lua_rawseti(L, -2, 1);
        return 1;
    }

    lua_newtable(L);
    struct psi_fast_wrap_ctx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.L = L;
    ctx.table_index = lua_gettop(L);
    ctx.width = width;
    psi_fast_buf_init(&ctx.line);
    psi_fast_buf_init(&ctx.word);
    psi_fast_buf_init(&ctx.active_sgr);
    psi_fast_buf_init(&ctx.active_hyperlink);

    int ok = 1;
    if (preserve_whitespace) {
        size_t i = 0u;
        while (ok && i < len) {
            size_t next_i = i;
            if (psi_fast_read_escape(text, len, i, &next_i)) {
                ok = psi_fast_buf_append(&ctx.line, text + i, next_i - i) &&
                    psi_fast_update_escape(&ctx, text + i, next_i - i);
            } else if (psi_fast_hard_newline(text, len, i, &next_i)) {
                ok = psi_fast_push_line(&ctx, 0);
                ctx.line_width = 0;
            } else {
                int cw = 0;
                psi_fast_next_cluster(text, len, i, &next_i, &cw);
                ok = psi_fast_append_piece(&ctx, text + i, next_i - i, cw);
            }
            i = next_i;
        }
    } else {
        size_t i = 0u;
        while (ok && i < len) {
            size_t next_i = i;
            if (psi_fast_read_escape(text, len, i, &next_i)) {
                ok = psi_fast_buf_append(&ctx.word, text + i, next_i - i);
            } else if (psi_fast_hard_newline(text, len, i, &next_i)) {
                ok = psi_fast_flush_word(&ctx) && psi_fast_push_line(&ctx, 0);
                ctx.line_width = 0;
                ctx.pending_space = 0;
                ctx.pending_space_width = 0;
                ctx.soft_wrapped = 0;
            } else {
                unsigned char b = (unsigned char)text[i];
                if (b == ' ' || b == '\t') {
                    int cw = 0;
                    psi_fast_next_cluster(text, len, i, &next_i, &cw);
                    ok = psi_fast_flush_word(&ctx);
                    ctx.pending_space = 1;
                    ctx.pending_space_width += cw > 0 ? cw : 1;
                } else if (b > 0x20u && b <= 0x7eu) {
                    /* Bulk-scan contiguous printable non-space ASCII word bytes. */
                    size_t j = i + 1u;
                    while (j < len) {
                        unsigned char c = (unsigned char)text[j];
                        if (c <= 0x20u || c > 0x7eu) {
                            break;
                        }
                        j++;
                    }
                    /* Hold back last ASCII byte if a UTF-8 combining mark immediately follows. */
                    if (j < len && (unsigned char)text[j] >= 0x80u && j - i > 1u) {
                        j--;
                    }
                    if (j < len && (unsigned char)text[j] >= 0x80u && j == i + 1u) {
                        int cw = 0;
                        psi_fast_next_cluster(text, len, i, &next_i, &cw);
                        ok = psi_fast_buf_append(&ctx.word, text + i, next_i - i);
                        ctx.word_width += cw;
                    } else {
                        ok = psi_fast_buf_append(&ctx.word, text + i, j - i);
                        ctx.word_width += (int)(j - i);
                        next_i = j;
                    }
                } else {
                    int cw = 0;
                    psi_fast_next_cluster(text, len, i, &next_i, &cw);
                    ok = psi_fast_buf_append(&ctx.word, text + i, next_i - i);
                    ctx.word_width += cw;
                }
            }
            i = next_i;
        }
        if (ok) {
            ok = psi_fast_flush_word(&ctx);
        }
    }

    if (ok && (ctx.line.len > 0u || ctx.line_count == 0)) {
        ok = psi_fast_push_line(&ctx, 1);
    }

    psi_fast_buf_free(&ctx.line);
    psi_fast_buf_free(&ctx.word);
    psi_fast_buf_free(&ctx.active_sgr);
    psi_fast_buf_free(&ctx.active_hyperlink);

    if (!ok) {
        return luaL_error(L, "out of memory");
    }
    return 1;
}
