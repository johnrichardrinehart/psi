/* Thin libghostty-vt C adapter called by src/goose/vt_text.goose via extern fn.
 *
 * Uses process-lifetime reusable GhosttySgrParser and GhosttyOscParser handles
 * so hot-path wrap_ansi calls perform zero heap allocations per escape sequence.
 */

#include <ghostty/vt.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "goose_psi.h"

static GhosttySgrParser g_sgr_parser = NULL;
static GhosttyOscParser g_osc_parser = NULL;

static void ensure_vt_parsers(void) {
    if (g_sgr_parser == NULL) {
        (void)ghostty_sgr_new(NULL, &g_sgr_parser);
    }
    if (g_osc_parser == NULL) {
        (void)ghostty_osc_new(NULL, &g_osc_parser);
    }
}

gs_i32 psi_vt_codepoint_width(gs_u32 cp) {
    return (gs_i32)ghostty_unicode_codepoint_width(cp);
}

uint8_t psi_vt_paste_is_safe(sl_u8 data) {
    if (data.data == NULL || data.len <= 0) {
        return 1u;
    }
    return ghostty_paste_is_safe((const char *)data.data, (size_t)data.len) ? 1u : 0u;
}

uint8_t psi_vt_sgr_analyze(sl_u8 seq, r_vt_text_SgrEffect_g7 out) {
    out->resets_g = 0u;
    out->sets_underline_g = 0u;
    out->clears_underline_g = 0u;
    if (seq.data == NULL || seq.len < 3 || seq.data[0] != 0x1bu || seq.data[1] != '[' ||
        seq.data[seq.len - 1] != 'm') {
        return 0u;
    }
    if (seq.len == 3) {
        out->resets_g = 1u;
        out->clears_underline_g = 1u;
        return 1u;
    }

    ensure_vt_parsers();
    if (g_sgr_parser == NULL) {
        return 0u;
    }

    uint16_t params[64];
    char seps[64];
    size_t count = 0u;
    uint32_t acc = 0u;
    bool saw_digit = false;

    for (int64_t i = 2; i < seq.len; i++) {
        unsigned char ch = seq.data[i];
        if (ch >= '0' && ch <= '9') {
            acc = acc * 10u + (uint32_t)(ch - '0');
            if (acc > 65535u) {
                acc = 65535u;
            }
            saw_digit = true;
        } else if (ch == ';' || ch == ':' || ch == 'm') {
            if (count < 64u) {
                params[count] = saw_digit ? (uint16_t)acc : 0u;
                seps[count] = (ch == ':') ? ':' : ';';
                count++;
            }
            acc = 0u;
            saw_digit = false;
        } else {
            return 0u;
        }
    }

    if (ghostty_sgr_set_params(g_sgr_parser, params, seps, count) != GHOSTTY_SUCCESS) {
        return 0u;
    }

    GhosttySgrAttribute attr;
    while (ghostty_sgr_next(g_sgr_parser, &attr)) {
        switch (attr.tag) {
        case GHOSTTY_SGR_ATTR_UNSET:
            out->resets_g = 1u;
            out->clears_underline_g = 1u;
            out->sets_underline_g = 0u;
            break;
        case GHOSTTY_SGR_ATTR_UNDERLINE:
            if (attr.value.underline == GHOSTTY_SGR_UNDERLINE_NONE) {
                out->clears_underline_g = 1u;
                out->sets_underline_g = 0u;
            } else {
                out->sets_underline_g = 1u;
                out->clears_underline_g = 0u;
            }
            break;
        default:
            break;
        }
    }
    return 1u;
}

/* Returns: 0 = none, 1 = hyperlink start (BEL), 2 = hyperlink start (ST), 3 = hyperlink end. */
gs_i32 psi_vt_osc8_analyze(sl_u8 seq) {
    if (seq.data == NULL || seq.len < 5 || seq.data[0] != 0x1bu || seq.data[1] != ']') {
        return 0;
    }
    int64_t payload_end = 0;
    uint8_t term_byte = 0;
    int32_t term_kind = 0;
    if (seq.data[seq.len - 1] == 0x07u) {
        payload_end = seq.len - 1;
        term_byte = 0x07u;
        term_kind = 1;
    } else if (seq.len >= 6 && seq.data[seq.len - 2] == 0x1bu && seq.data[seq.len - 1] == '\\') {
        payload_end = seq.len - 2;
        term_byte = '\\';
        term_kind = 2;
    } else {
        return 0;
    }

    ensure_vt_parsers();
    if (g_osc_parser == NULL) {
        return 0;
    }

    ghostty_osc_reset(g_osc_parser);
    for (int64_t i = 2; i < payload_end; i++) {
        ghostty_osc_next(g_osc_parser, seq.data[i]);
    }
    GhosttyOscCommand cmd = ghostty_osc_end(g_osc_parser, term_byte);
    switch (ghostty_osc_command_type(cmd)) {
    case GHOSTTY_OSC_COMMAND_HYPERLINK_START:
        return term_kind;
    case GHOSTTY_OSC_COMMAND_HYPERLINK_END:
        return 3;
    default:
        return 0;
    }
}
