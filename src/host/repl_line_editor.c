/* Built-in raw-TTY REPL line editor with history (zero libedit dependency). */

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

#include "psi/goose_bridge.h"

#ifndef PSI_ENABLE_REPL_EDITLINE
#define PSI_ENABLE_REPL_EDITLINE 1
#endif

#define PSI_MAX_HISTORY 1000u

static char *g_history[PSI_MAX_HISTORY];
static size_t g_history_len = 0u;

static void write_all(int fd, const char *data, size_t len) {
    size_t off = 0u;
    while (off < len) {
        ssize_t n = write(fd, data + off, len - off);
        if (n > 0) {
            off += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
}

static int read_byte(int fd, unsigned char *out) {
    for (;;) {
        ssize_t n = read(fd, out, 1u);
        if (n == 1) {
            return 1;
        }
        if (n == 0) {
            return 0;
        }
        if (errno == EINTR) {
            continue;
        }
        return 0;
    }
}

void psi_repl_add_history(const char *line) {
#if !PSI_ENABLE_REPL_EDITLINE
    (void)line;
    return;
#else
    if (line == NULL || line[0] == '\0') {
        return;
    }
    if (g_history_len > 0u && strcmp(g_history[g_history_len - 1u], line) == 0) {
        return;
    }
    if (g_history_len >= PSI_MAX_HISTORY) {
        free(g_history[0]);
        memmove(&g_history[0], &g_history[1], (PSI_MAX_HISTORY - 1u) * sizeof(char *));
        g_history_len = PSI_MAX_HISTORY - 1u;
    }
    size_t len = strlen(line);
    char *copy = (char *)malloc(len + 1u);
    if (copy == NULL) {
        return;
    }
    memcpy(copy, line, len + 1u);
    g_history[g_history_len++] = copy;
#endif
}

struct dyn_buf {
    char *data;
    size_t len;
    size_t cap;
};

static int db_reserve(struct dyn_buf *b, size_t need) {
    if (need <= b->cap) {
        return 1;
    }
    size_t nc = b->cap == 0u ? 128u : b->cap * 2u;
    while (nc < need) {
        nc *= 2u;
    }
    char *p = (char *)realloc(b->data, nc);
    if (p == NULL) {
        return 0;
    }
    b->data = p;
    b->cap = nc;
    return 1;
}

static int db_push(struct dyn_buf *b, char ch) {
    if (!db_reserve(b, b->len + 2u)) {
        return 0;
    }
    b->data[b->len++] = ch;
    b->data[b->len] = '\0';
    return 1;
}

static int db_set(struct dyn_buf *b, const char *s, size_t len) {
    if (!db_reserve(b, len + 1u)) {
        return 0;
    }
    if (len > 0u) {
        memcpy(b->data, s, len);
    }
    b->len = len;
    b->data[len] = '\0';
    return 1;
}

static int db_insert(struct dyn_buf *b, size_t pos, char ch) {
    if (!db_reserve(b, b->len + 2u)) {
        return 0;
    }
    memmove(b->data + pos + 1u, b->data + pos, b->len - pos + 1u);
    b->data[pos] = ch;
    b->len++;
    return 1;
}

static void db_erase(struct dyn_buf *b, size_t pos, size_t count) {
    if (count == 0u || pos >= b->len) {
        return;
    }
    if (pos + count > b->len) {
        count = b->len - pos;
    }
    memmove(b->data + pos, b->data + pos + count, b->len - (pos + count) + 1u);
    b->len -= count;
}

static size_t prev_utf8(const char *s, size_t pos) {
    if (pos == 0u) {
        return 0u;
    }
    size_t p = pos - 1u;
    while (p > 0u && (((unsigned char)s[p]) & 0xc0u) == 0x80u) {
        p--;
    }
    return p;
}

static size_t next_utf8(const char *s, size_t len, size_t pos) {
    if (pos >= len) {
        return len;
    }
    size_t p = pos + 1u;
    while (p < len && (((unsigned char)s[p]) & 0xc0u) == 0x80u) {
        p++;
    }
    return p;
}

static void redraw_line(const char *prompt, size_t plen, const struct dyn_buf *b, size_t cursor) {
    write_all(STDOUT_FILENO, "\r", 1u);
    if (plen > 0u) {
        write_all(STDOUT_FILENO, prompt, plen);
    }
    if (b->len > 0u) {
        write_all(STDOUT_FILENO, b->data, b->len);
    }
    write_all(STDOUT_FILENO, "\x1b[0K", 4u);
    if (cursor < b->len) {
        char seq[32];
        int n = snprintf(seq, sizeof(seq), "\x1b[%zuD", b->len - cursor);
        if (n > 0) {
            write_all(STDOUT_FILENO, seq, (size_t)n);
        }
    }
}

static char *readline_plain(const char *prompt, int is_tty_in) {
    if (is_tty_in && prompt != NULL && prompt[0] != '\0') {
        write_all(STDOUT_FILENO, prompt, strlen(prompt));
    }
    struct dyn_buf b = {NULL, 0u, 0u};
    int saw_any = 0;
    unsigned char ch = 0u;
    while (read_byte(STDIN_FILENO, &ch)) {
        saw_any = 1;
        if (ch == '\n') {
            break;
        }
        if (!db_push(&b, (char)ch)) {
            free(b.data);
            return NULL;
        }
    }
    if (!saw_any) {
        free(b.data);
        return NULL;
    }
    while (b.len > 0u && b.data[b.len - 1u] == '\r') {
        b.data[--b.len] = '\0';
    }
    if (b.data == NULL) {
        return (char *)calloc(1u, 1u);
    }
    return b.data;
}

char *psi_repl_readline(const char *prompt) {
    int tty_in = isatty(STDIN_FILENO) != 0;
    int tty_out = isatty(STDOUT_FILENO) != 0;
    const char *p = prompt != NULL ? prompt : "";
#if !PSI_ENABLE_REPL_EDITLINE
    (void)tty_out;
    return readline_plain(p, tty_in);
#else
    if (!tty_in || !tty_out) {
        return readline_plain(p, tty_in);
    }

    struct termios orig;
    if (tcgetattr(STDIN_FILENO, &orig) != 0) {
        return readline_plain(p, tty_in);
    }
    struct termios raw = orig;
    raw.c_iflag &= (tcflag_t) ~(BRKINT | ICRNL | INPCK | ISTRIP | IXON);
    raw.c_cflag |= CS8;
    raw.c_lflag &= (tcflag_t) ~(ECHO | ICANON | IEXTEN | ISIG);
    raw.c_cc[VMIN] = 1;
    raw.c_cc[VTIME] = 0;
    if (tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) != 0) {
        return readline_plain(p, tty_in);
    }

    size_t plen = strlen(p);
    if (plen > 0u) {
        write_all(STDOUT_FILENO, p, plen);
    }

    struct dyn_buf buf = {NULL, 0u, 0u};
    struct dyn_buf draft = {NULL, 0u, 0u};
    (void)db_set(&buf, "", 0u);
    (void)db_set(&draft, "", 0u);

    size_t cursor = 0u;
    size_t hist_idx = g_history_len;
    unsigned char ch = 0u;

    for (;;) {
        if (!read_byte(STDIN_FILENO, &ch)) {
            tcsetattr(STDIN_FILENO, TCSAFLUSH, &orig);
            free(draft.data);
            if (buf.len == 0u) {
                free(buf.data);
                return NULL;
            }
            write_all(STDOUT_FILENO, "\r\n", 2u);
            return buf.data;
        }
        if (ch == '\r' || ch == '\n') {
            write_all(STDOUT_FILENO, "\r\n", 2u);
            tcsetattr(STDIN_FILENO, TCSAFLUSH, &orig);
            free(draft.data);
            return buf.data;
        } else if (ch == 0x03u) {
            write_all(STDOUT_FILENO, "^C\r\n", 4u);
            buf.len = 0u;
            buf.data[0] = '\0';
            tcsetattr(STDIN_FILENO, TCSAFLUSH, &orig);
            free(draft.data);
            return buf.data;
        } else if (ch == 0x04u) {
            if (buf.len == 0u) {
                write_all(STDOUT_FILENO, "\r\n", 2u);
                tcsetattr(STDIN_FILENO, TCSAFLUSH, &orig);
                free(draft.data);
                free(buf.data);
                return NULL;
            }
            if (cursor < buf.len) {
                size_t nxt = next_utf8(buf.data, buf.len, cursor);
                db_erase(&buf, cursor, nxt - cursor);
                redraw_line(p, plen, &buf, cursor);
            }
        } else if (ch == 0x01u) {
            cursor = 0u;
            redraw_line(p, plen, &buf, cursor);
        } else if (ch == 0x05u) {
            cursor = buf.len;
            redraw_line(p, plen, &buf, cursor);
        } else if (ch == 0x02u) {
            cursor = prev_utf8(buf.data, cursor);
            redraw_line(p, plen, &buf, cursor);
        } else if (ch == 0x06u) {
            cursor = next_utf8(buf.data, buf.len, cursor);
            redraw_line(p, plen, &buf, cursor);
        } else if (ch == 0x0bu) {
            buf.len = cursor;
            buf.data[cursor] = '\0';
            redraw_line(p, plen, &buf, cursor);
        } else if (ch == 0x15u) {
            db_erase(&buf, 0u, cursor);
            cursor = 0u;
            redraw_line(p, plen, &buf, cursor);
        } else if (ch == 0x17u) {
            size_t pos = cursor;
            while (pos > 0u && buf.data[pos - 1u] == ' ') {
                pos--;
            }
            while (pos > 0u && buf.data[pos - 1u] != ' ') {
                pos--;
            }
            db_erase(&buf, pos, cursor - pos);
            cursor = pos;
            redraw_line(p, plen, &buf, cursor);
        } else if (ch == 0x0cu) {
            write_all(STDOUT_FILENO, "\x1b[H\x1b[2J", 7u);
            redraw_line(p, plen, &buf, cursor);
        } else if (ch == 0x7fu || ch == 0x08u) {
            if (cursor > 0u) {
                size_t prev = prev_utf8(buf.data, cursor);
                db_erase(&buf, prev, cursor - prev);
                cursor = prev;
                redraw_line(p, plen, &buf, cursor);
            }
        } else if (ch == 0x10u) {
            if (hist_idx > 0u) {
                if (hist_idx == g_history_len) {
                    (void)db_set(&draft, buf.data, buf.len);
                }
                hist_idx--;
                (void)db_set(&buf, g_history[hist_idx], strlen(g_history[hist_idx]));
                cursor = buf.len;
                redraw_line(p, plen, &buf, cursor);
            }
        } else if (ch == 0x0eu) {
            if (hist_idx < g_history_len) {
                hist_idx++;
                if (hist_idx == g_history_len) {
                    (void)db_set(&buf, draft.data, draft.len);
                } else {
                    (void)db_set(&buf, g_history[hist_idx], strlen(g_history[hist_idx]));
                }
                cursor = buf.len;
                redraw_line(p, plen, &buf, cursor);
            }
        } else if (ch == 0x1bu) {
            unsigned char b1 = 0u, b2 = 0u;
            if (!read_byte(STDIN_FILENO, &b1)) {
                continue;
            }
            if (b1 == '[' && read_byte(STDIN_FILENO, &b2)) {
                if (b2 == 'A' && hist_idx > 0u) {
                    if (hist_idx == g_history_len) {
                        (void)db_set(&draft, buf.data, buf.len);
                    }
                    hist_idx--;
                    (void)db_set(&buf, g_history[hist_idx], strlen(g_history[hist_idx]));
                    cursor = buf.len;
                    redraw_line(p, plen, &buf, cursor);
                } else if (b2 == 'B' && hist_idx < g_history_len) {
                    hist_idx++;
                    if (hist_idx == g_history_len) {
                        (void)db_set(&buf, draft.data, draft.len);
                    } else {
                        (void)db_set(&buf, g_history[hist_idx], strlen(g_history[hist_idx]));
                    }
                    cursor = buf.len;
                    redraw_line(p, plen, &buf, cursor);
                } else if (b2 == 'C') {
                    cursor = next_utf8(buf.data, buf.len, cursor);
                    redraw_line(p, plen, &buf, cursor);
                } else if (b2 == 'D') {
                    cursor = prev_utf8(buf.data, cursor);
                    redraw_line(p, plen, &buf, cursor);
                } else if (b2 == 'H') {
                    cursor = 0u;
                    redraw_line(p, plen, &buf, cursor);
                } else if (b2 == 'F') {
                    cursor = buf.len;
                    redraw_line(p, plen, &buf, cursor);
                } else if (b2 == '1' || b2 == '3' || b2 == '4' || b2 == '7' || b2 == '8') {
                    unsigned char b3 = 0u;
                    if (read_byte(STDIN_FILENO, &b3) && b3 == '~') {
                        if (b2 == '3' && cursor < buf.len) {
                            size_t nxt = next_utf8(buf.data, buf.len, cursor);
                            db_erase(&buf, cursor, nxt - cursor);
                            redraw_line(p, plen, &buf, cursor);
                        } else if (b2 == '1' || b2 == '7') {
                            cursor = 0u;
                            redraw_line(p, plen, &buf, cursor);
                        } else if (b2 == '4' || b2 == '8') {
                            cursor = buf.len;
                            redraw_line(p, plen, &buf, cursor);
                        }
                    }
                }
            }
        } else if (ch >= 0x20u) {
            if (db_insert(&buf, cursor, (char)ch)) {
                cursor++;
                redraw_line(p, plen, &buf, cursor);
            }
        }
    }
#endif
}
