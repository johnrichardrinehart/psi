#include "psi/repl_line_editor.hpp"

#include <cerrno>
#include <cstdio>
#include <cstring>
#include <string>
#include <termios.h>
#include <unistd.h>
#include <vector>

#include "psi/common.hpp"
#include "psi/wcwidth.hpp"

#ifndef PSI_ENABLE_REPL_EDITLINE
#define PSI_ENABLE_REPL_EDITLINE 1
#endif

namespace psi::repl {
namespace {

std::vector<std::string> &history_store() {
    static std::vector<std::string> store;
    return store;
}

std::optional<std::string> readline_fallback(const char *prompt) {
    if (prompt != nullptr && prompt[0] != '\0') {
        std::fputs(prompt, stdout);
        std::fflush(stdout);
    }
    std::string line;
    char chunk[1024];
    bool got_any = false;
    while (std::fgets(chunk, sizeof(chunk), stdin) != nullptr) {
        got_any = true;
        const size_t n = std::strlen(chunk);
        line.append(chunk, n);
        if (n > 0u && chunk[n - 1u] == '\n') {
            break;
        }
    }
    if (!got_any) {
        return std::nullopt;
    }
    while (!line.empty() && (line.back() == '\n' || line.back() == '\r')) {
        line.pop_back();
    }
    return line;
}

#if PSI_ENABLE_REPL_EDITLINE

void write_all(int fd, const char *data, size_t len) noexcept {
    size_t off = 0u;
    while (off < len) {
        const ssize_t n = write(fd, data + off, len - off);
        if (n > 0) {
            off += static_cast<size_t>(n);
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
}

void write_str(int fd, const std::string &s) noexcept {
    write_all(fd, s.data(), s.size());
}

/* Compute terminal cell width of UTF-8 text using libghostty-vt, skipping CSI sequences. */
size_t display_width(const char *s, size_t len) noexcept {
    size_t width = 0u;
    size_t i = 0u;
    while (i < len) {
        const unsigned char b = static_cast<unsigned char>(s[i]);
        if (b == 0x1bu && i + 1u < len && s[i + 1u] == '[') {
            i += 2u;
            while (i < len &&
                (static_cast<unsigned char>(s[i]) < 0x40u ||
                    static_cast<unsigned char>(s[i]) > 0x7eu)) {
                ++i;
            }
            if (i < len) {
                ++i;
            }
            continue;
        }
        if (b < 0x80u) {
            if (b >= 0x20u && b != 0x7fu) {
                ++width;
            }
            ++i;
            continue;
        }
        uint32_t cp = b;
        size_t adv = 1u;
        if ((b & 0xe0u) == 0xc0u && i + 1u < len) {
            cp = ((b & 0x1fu) << 6) | (static_cast<unsigned char>(s[i + 1u]) & 0x3fu);
            adv = 2u;
        } else if ((b & 0xf0u) == 0xe0u && i + 2u < len) {
            cp = ((b & 0x0fu) << 12) | ((static_cast<unsigned char>(s[i + 1u]) & 0x3fu) << 6) |
                (static_cast<unsigned char>(s[i + 2u]) & 0x3fu);
            adv = 3u;
        } else if ((b & 0xf8u) == 0xf0u && i + 3u < len) {
            cp = ((b & 0x07u) << 18) | ((static_cast<unsigned char>(s[i + 1u]) & 0x3fu) << 12) |
                ((static_cast<unsigned char>(s[i + 2u]) & 0x3fu) << 6) |
                (static_cast<unsigned char>(s[i + 3u]) & 0x3fu);
            adv = 4u;
        }
        const int w = psi_wcwidth(static_cast<int>(cp));
        if (w > 0) {
            width += static_cast<size_t>(w);
        }
        i += adv;
    }
    return width;
}

size_t utf8_prev(const std::string &buf, size_t pos) noexcept {
    if (pos == 0u) {
        return 0u;
    }
    --pos;
    while (pos > 0u && (static_cast<unsigned char>(buf[pos]) & 0xc0u) == 0x80u) {
        --pos;
    }
    return pos;
}

size_t utf8_next(const std::string &buf, size_t pos) noexcept {
    if (pos >= buf.size()) {
        return buf.size();
    }
    const unsigned char b = static_cast<unsigned char>(buf[pos]);
    size_t adv = 1u;
    if ((b & 0xe0u) == 0xc0u) {
        adv = 2u;
    } else if ((b & 0xf0u) == 0xe0u) {
        adv = 3u;
    } else if ((b & 0xf8u) == 0xf0u) {
        adv = 4u;
    }
    return (pos + adv <= buf.size()) ? (pos + adv) : buf.size();
}

struct RawTermGuard {
    struct termios orig{};
    bool active = false;

    bool enter() noexcept {
        if (tcgetattr(STDIN_FILENO, &orig) != 0) {
            return false;
        }
        struct termios raw = orig;
        raw.c_iflag &= static_cast<tcflag_t>(~(BRKINT | ICRNL | INPCK | ISTRIP | IXON));
        raw.c_cflag |= static_cast<tcflag_t>(CS8);
        raw.c_lflag &= static_cast<tcflag_t>(~(ECHO | ICANON | IEXTEN | ISIG));
        raw.c_cc[VMIN] = 1;
        raw.c_cc[VTIME] = 0;
        if (tcsetattr(STDIN_FILENO, TCSADRAIN, &raw) != 0) {
            return false;
        }
        active = true;
        return true;
    }

    ~RawTermGuard() noexcept {
        if (active) {
            tcsetattr(STDIN_FILENO, TCSADRAIN, &orig);
        }
    }
};

void refresh_line(const char *prompt, size_t prompt_w, const std::string &buf, size_t cursor) {
    std::string out;
    out.reserve(buf.size() + 64u);
    out.append("\r");
    if (prompt != nullptr) {
        out.append(prompt);
    }
    out.append(buf);
    out.append("\033[K");
    const size_t col = prompt_w + display_width(buf.data(), cursor);
    char move[32];
    const int n = std::snprintf(move, sizeof(move), "\r\033[%zuC", col);
    if (col > 0u && n > 0) {
        out.append(move, static_cast<size_t>(n));
    } else {
        out.append("\r");
    }
    write_str(STDOUT_FILENO, out);
}

std::optional<std::string> readline_tty(const char *prompt) {
    std::fflush(stdout);
    RawTermGuard guard;
    if (!guard.enter()) {
        return readline_fallback(prompt);
    }

    const size_t prompt_w = (prompt != nullptr) ? display_width(prompt, std::strlen(prompt)) : 0u;
    std::string buf;
    std::string saved_draft;
    size_t cursor = 0u;
    auto &hist = history_store();
    size_t hist_idx = hist.size();

    refresh_line(prompt, prompt_w, buf, cursor);

    for (;;) {
        unsigned char ch = 0u;
        const ssize_t nread = read(STDIN_FILENO, &ch, 1u);
        if (nread <= 0) {
            if (nread < 0 && errno == EINTR) {
                continue;
            }
            write_all(STDOUT_FILENO, "\r\n", 2u);
            return std::nullopt;
        }

        if (ch == '\r' || ch == '\n') {
            write_all(STDOUT_FILENO, "\r\n", 2u);
            return buf;
        }
        if (ch == 4u) { /* Ctrl-D */
            if (buf.empty()) {
                write_all(STDOUT_FILENO, "\r\n", 2u);
                return std::nullopt;
            }
            if (cursor < buf.size()) {
                const size_t next = utf8_next(buf, cursor);
                buf.erase(cursor, next - cursor);
                refresh_line(prompt, prompt_w, buf, cursor);
            }
            continue;
        }
        if (ch == 3u) { /* Ctrl-C */
            write_all(STDOUT_FILENO, "^C\r\n", 4u);
            return std::string();
        }
        if (ch == 127u || ch == 8u) { /* Backspace */
            if (cursor > 0u) {
                const size_t prev = utf8_prev(buf, cursor);
                buf.erase(prev, cursor - prev);
                cursor = prev;
                refresh_line(prompt, prompt_w, buf, cursor);
            }
            continue;
        }
        if (ch == 1u) { /* Ctrl-A */
            cursor = 0u;
            refresh_line(prompt, prompt_w, buf, cursor);
            continue;
        }
        if (ch == 5u) { /* Ctrl-E */
            cursor = buf.size();
            refresh_line(prompt, prompt_w, buf, cursor);
            continue;
        }
        if (ch == 2u) { /* Ctrl-B */
            cursor = utf8_prev(buf, cursor);
            refresh_line(prompt, prompt_w, buf, cursor);
            continue;
        }
        if (ch == 6u) { /* Ctrl-F */
            cursor = utf8_next(buf, cursor);
            refresh_line(prompt, prompt_w, buf, cursor);
            continue;
        }
        if (ch == 11u) { /* Ctrl-K */
            buf.erase(cursor);
            refresh_line(prompt, prompt_w, buf, cursor);
            continue;
        }
        if (ch == 21u) { /* Ctrl-U */
            buf.erase(0u, cursor);
            cursor = 0u;
            refresh_line(prompt, prompt_w, buf, cursor);
            continue;
        }
        if (ch == 23u) { /* Ctrl-W */
            size_t prev = cursor;
            while (prev > 0u && buf[prev - 1u] == ' ') {
                --prev;
            }
            while (prev > 0u && buf[prev - 1u] != ' ') {
                --prev;
            }
            buf.erase(prev, cursor - prev);
            cursor = prev;
            refresh_line(prompt, prompt_w, buf, cursor);
            continue;
        }
        if (ch == 12u) { /* Ctrl-L */
            write_all(STDOUT_FILENO, "\033[H\033[2J", 7u);
            refresh_line(prompt, prompt_w, buf, cursor);
            continue;
        }
        if (ch == 16u || ch == 14u) { /* Ctrl-P / Ctrl-N */
            if (ch == 16u && hist_idx > 0u) {
                if (hist_idx == hist.size()) {
                    saved_draft = buf;
                }
                --hist_idx;
                buf = hist[hist_idx];
                cursor = buf.size();
                refresh_line(prompt, prompt_w, buf, cursor);
            } else if (ch == 14u && hist_idx < hist.size()) {
                ++hist_idx;
                buf = (hist_idx == hist.size()) ? saved_draft : hist[hist_idx];
                cursor = buf.size();
                refresh_line(prompt, prompt_w, buf, cursor);
            }
            continue;
        }
        if (ch == 27u) { /* Escape sequence */
            unsigned char seq[4] = {};
            if (read(STDIN_FILENO, &seq[0], 1u) != 1) {
                continue;
            }
            if (seq[0] == '[' || seq[0] == 'O') {
                if (read(STDIN_FILENO, &seq[1], 1u) != 1) {
                    continue;
                }
                if (seq[1] == 'A' && hist_idx > 0u) { /* Up */
                    if (hist_idx == hist.size()) {
                        saved_draft = buf;
                    }
                    --hist_idx;
                    buf = hist[hist_idx];
                    cursor = buf.size();
                } else if (seq[1] == 'B' && hist_idx < hist.size()) { /* Down */
                    ++hist_idx;
                    buf = (hist_idx == hist.size()) ? saved_draft : hist[hist_idx];
                    cursor = buf.size();
                } else if (seq[1] == 'C') { /* Right */
                    cursor = utf8_next(buf, cursor);
                } else if (seq[1] == 'D') { /* Left */
                    cursor = utf8_prev(buf, cursor);
                } else if (seq[1] == 'H') { /* Home */
                    cursor = 0u;
                } else if (seq[1] == 'F') { /* End */
                    cursor = buf.size();
                } else if (seq[1] >= '0' && seq[1] <= '9') {
                    if (read(STDIN_FILENO, &seq[2], 1u) == 1 && seq[2] == '~') {
                        if (seq[1] == '3' && cursor < buf.size()) { /* Delete */
                            const size_t next = utf8_next(buf, cursor);
                            buf.erase(cursor, next - cursor);
                        } else if (seq[1] == '1' || seq[1] == '7') {
                            cursor = 0u;
                        } else if (seq[1] == '4' || seq[1] == '8') {
                            cursor = buf.size();
                        }
                    }
                }
                refresh_line(prompt, prompt_w, buf, cursor);
            }
            continue;
        }

        if (ch >= 0x20u && ch < 0x7fu) {
            buf.insert(cursor, 1u, static_cast<char>(ch));
            ++cursor;
            refresh_line(prompt, prompt_w, buf, cursor);
            continue;
        }
        if (ch >= 0xc2u && ch <= 0xf4u) {
            char utf8[4] = {static_cast<char>(ch), 0, 0, 0};
            const size_t need = (ch <= 0xdfu) ? 1u : (ch <= 0xefu ? 2u : 3u);
            bool ok = true;
            for (size_t k = 1u; k <= need; ++k) {
                unsigned char cont = 0u;
                if (read(STDIN_FILENO, &cont, 1u) != 1 || (cont & 0xc0u) != 0x80u) {
                    ok = false;
                    break;
                }
                utf8[k] = static_cast<char>(cont);
            }
            if (ok) {
                buf.insert(cursor, utf8, 1u + need);
                cursor += 1u + need;
                refresh_line(prompt, prompt_w, buf, cursor);
            }
        }
    }
}

#endif

} // namespace

std::optional<std::string> readline(const char *prompt) {
#if PSI_ENABLE_REPL_EDITLINE
    if (isatty(STDIN_FILENO) && isatty(STDOUT_FILENO)) {
        return readline_tty(prompt);
    }
#endif
    return readline_fallback(prompt);
}

void add_history(const char *line) {
#if PSI_ENABLE_REPL_EDITLINE
    if (line == nullptr || line[0] == '\0') {
        return;
    }
    auto &hist = history_store();
    if (!hist.empty() && hist.back() == line) {
        return;
    }
    hist.emplace_back(line);
#else
    PSI_UNUSED(line);
#endif
}

} // namespace psi::repl
