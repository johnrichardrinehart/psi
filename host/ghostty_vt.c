#include "ghostty_vt.h"

#include <stdlib.h>
#include <string.h>

#ifndef PSI_ENABLE_GHOSTTY_VT
#define PSI_ENABLE_GHOSTTY_VT 0
#endif

#if PSI_ENABLE_GHOSTTY_VT
#include <ghostty/vt.h>

bool psi_ghostty_vt_available(void) {
    return true;
}

bool psi_ghostty_vt_paste_is_safe(const char *data, size_t len) {
    if (data == NULL || len == 0) {
        return true;
    }
    return ghostty_paste_is_safe(data, len);
}

bool psi_ghostty_vt_sgr_analyze(
    const char *seq, size_t len, bool *resets, bool *sets_underline, bool *clears_underline) {
    if (resets != NULL) {
        *resets = false;
    }
    if (sets_underline != NULL) {
        *sets_underline = false;
    }
    if (clears_underline != NULL) {
        *clears_underline = false;
    }
    if (seq == NULL || len < 3 || (unsigned char)seq[0] != 0x1bu || seq[1] != '[' ||
        seq[len - 1] != 'm') {
        return false;
    }
    if (len == 3) {
        if (resets != NULL) {
            *resets = true;
        }
        if (clears_underline != NULL) {
            *clears_underline = true;
        }
        return true;
    }

    uint16_t params[64];
    char seps[64];
    size_t count = 0;
    uint32_t acc = 0;
    bool saw_digit = false;

    for (size_t i = 2; i < len; i++) {
        char ch = seq[i];
        if (ch >= '0' && ch <= '9') {
            acc = acc * 10u + (uint32_t)(ch - '0');
            if (acc > 65535u) {
                acc = 65535u;
            }
            saw_digit = true;
        } else if (ch == ';' || ch == ':' || ch == 'm') {
            if (count < 64) {
                params[count] = saw_digit ? (uint16_t)acc : 0u;
                seps[count] = (ch == ':') ? ':' : ';';
                count++;
            }
            acc = 0;
            saw_digit = false;
        } else {
            return false;
        }
    }

    GhosttySgrParser parser = NULL;
    if (ghostty_sgr_new(NULL, &parser) != GHOSTTY_SUCCESS || parser == NULL) {
        return false;
    }
    if (ghostty_sgr_set_params(parser, params, seps, count) != GHOSTTY_SUCCESS) {
        ghostty_sgr_free(parser);
        return false;
    }

    GhosttySgrAttribute attr;
    while (ghostty_sgr_next(parser, &attr)) {
        switch (attr.tag) {
        case GHOSTTY_SGR_ATTR_UNSET:
            if (resets != NULL) {
                *resets = true;
            }
            if (clears_underline != NULL) {
                *clears_underline = true;
            }
            if (sets_underline != NULL) {
                *sets_underline = false;
            }
            break;
        case GHOSTTY_SGR_ATTR_UNDERLINE:
            if (attr.value.underline == GHOSTTY_SGR_UNDERLINE_NONE) {
                if (clears_underline != NULL) {
                    *clears_underline = true;
                }
                if (sets_underline != NULL) {
                    *sets_underline = false;
                }
            } else {
                if (sets_underline != NULL) {
                    *sets_underline = true;
                }
                if (clears_underline != NULL) {
                    *clears_underline = false;
                }
            }
            break;
        default:
            break;
        }
    }

    ghostty_sgr_free(parser);
    return true;
}

const char *psi_ghostty_vt_osc_kind(const char *seq, size_t len) {
    if (seq == NULL || len < 4 || (unsigned char)seq[0] != 0x1bu || seq[1] != ']') {
        return "invalid";
    }
    size_t body_end = len;
    uint8_t term = 0x07;
    if ((unsigned char)seq[len - 1] == 0x07u) {
        body_end = len - 1;
        term = 0x07;
    } else if (len >= 4 && (unsigned char)seq[len - 2] == 0x1bu && seq[len - 1] == '\\') {
        body_end = len - 2;
        term = '\\';
    } else {
        return "invalid";
    }

    GhosttyOscParser parser = NULL;
    if (ghostty_osc_new(NULL, &parser) != GHOSTTY_SUCCESS || parser == NULL) {
        return "invalid";
    }
    for (size_t i = 2; i < body_end; i++) {
        ghostty_osc_next(parser, (uint8_t)seq[i]);
    }
    GhosttyOscCommand cmd = ghostty_osc_end(parser, term);
    GhosttyOscCommandType kind = ghostty_osc_command_type(cmd);
    ghostty_osc_free(parser);

    switch (kind) {
    case GHOSTTY_OSC_COMMAND_CHANGE_WINDOW_TITLE:
        return "window-title";
    case GHOSTTY_OSC_COMMAND_CLIPBOARD_CONTENTS:
        return "clipboard";
    case GHOSTTY_OSC_COMMAND_HYPERLINK_START:
        return "hyperlink-start";
    case GHOSTTY_OSC_COMMAND_HYPERLINK_END:
        return "hyperlink-end";
    case GHOSTTY_OSC_COMMAND_SEMANTIC_PROMPT:
        return "semantic-prompt";
    case GHOSTTY_OSC_COMMAND_REPORT_PWD:
        return "report-pwd";
    case GHOSTTY_OSC_COMMAND_COLOR_OPERATION:
        return "color-operation";
    default:
        return "other";
    }
}

char *psi_ghostty_vt_render_screen(
    const char *vt_bytes, size_t len, uint16_t cols, uint16_t rows, size_t *out_len) {
    if (out_len != NULL) {
        *out_len = 0;
    }
    if (cols == 0) {
        cols = 80;
    }
    if (rows == 0) {
        rows = 24;
    }

    GhosttyTerminal term = NULL;
    if (ghostty_terminal_new(NULL, &term, cols, rows) != GHOSTTY_SUCCESS || term == NULL) {
        return NULL;
    }
    if (vt_bytes != NULL && len > 0) {
        ghostty_terminal_vt_write(term, (const uint8_t *)vt_bytes, len);
    }

    GhosttyFormatterTerminalOptions opts;
    memset(&opts, 0, sizeof(opts));
    opts.size = sizeof(opts);
    opts.emit = GHOSTTY_FORMATTER_FORMAT_PLAIN;
    opts.trim = true;

    GhosttyFormatter fmt = NULL;
    if (ghostty_formatter_terminal_new(NULL, &fmt, term, opts) != GHOSTTY_SUCCESS || fmt == NULL) {
        ghostty_terminal_free(term);
        return NULL;
    }

    size_t needed = 0;
    GhosttyResult res = ghostty_formatter_format_buf(fmt, NULL, 0, &needed);
    if (res != GHOSTTY_SUCCESS && res != GHOSTTY_OUT_OF_SPACE) {
        ghostty_formatter_free(fmt);
        ghostty_terminal_free(term);
        return NULL;
    }

    char *buf = (char *)malloc(needed + 1);
    if (buf == NULL) {
        ghostty_formatter_free(fmt);
        ghostty_terminal_free(term);
        return NULL;
    }
    size_t written = 0;
    if (needed > 0) {
        res = ghostty_formatter_format_buf(fmt, (uint8_t *)buf, needed, &written);
        if (res != GHOSTTY_SUCCESS) {
            free(buf);
            ghostty_formatter_free(fmt);
            ghostty_terminal_free(term);
            return NULL;
        }
    }
    buf[written] = '\0';
    if (out_len != NULL) {
        *out_len = written;
    }
    ghostty_formatter_free(fmt);
    ghostty_terminal_free(term);
    return buf;
}

#else

bool psi_ghostty_vt_available(void) {
    return false;
}

bool psi_ghostty_vt_paste_is_safe(const char *data, size_t len) {
    if (data == NULL) {
        return true;
    }
    for (size_t i = 0; i < len; i++) {
        if (data[i] == '\n') {
            return false;
        }
        if ((unsigned char)data[i] == 0x1bu && i + 5 < len &&
            memcmp(data + i, "\x1b[201~", 6) == 0) {
            return false;
        }
    }
    return true;
}

bool psi_ghostty_vt_sgr_analyze(
    const char *seq, size_t len, bool *resets, bool *sets_underline, bool *clears_underline) {
    (void)seq;
    (void)len;
    if (resets != NULL) {
        *resets = false;
    }
    if (sets_underline != NULL) {
        *sets_underline = false;
    }
    if (clears_underline != NULL) {
        *clears_underline = false;
    }
    return false;
}

const char *psi_ghostty_vt_osc_kind(const char *seq, size_t len) {
    (void)seq;
    (void)len;
    return "unavailable";
}

char *psi_ghostty_vt_render_screen(
    const char *vt_bytes, size_t len, uint16_t cols, uint16_t rows, size_t *out_len) {
    (void)vt_bytes;
    (void)len;
    (void)cols;
    (void)rows;
    if (out_len != NULL) {
        *out_len = 0;
    }
    return NULL;
}

#endif
