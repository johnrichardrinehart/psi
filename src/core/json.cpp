#include "psi/json.hpp"

#include <charconv>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <string_view>

#include "psi/common.hpp"
#include "psi/simd.hpp"

namespace psi::json {

char null_sentinel = 0;

namespace {

constexpr int kJsonDepthMax = 1000;

/* Stack-backed growable byte buffer: avoids heap allocation for <= 2 KiB payloads. */
class ByteBuf {
  public:
    ByteBuf() noexcept : data_(inline_), len_(0), cap_(sizeof(inline_)) {
    }
    ~ByteBuf() noexcept {
        if (data_ != inline_) {
            std::free(data_);
        }
    }

    ByteBuf(const ByteBuf &) = delete;
    ByteBuf &operator=(const ByteBuf &) = delete;

    PSI_ALWAYS_INLINE bool reserve(size_t extra) noexcept {
        if (len_ + extra <= cap_) [[likely]] {
            return true;
        }
        return grow(extra);
    }

    PSI_ALWAYS_INLINE bool push(char c) noexcept {
        if (len_ + 1 > cap_ && !grow(1)) [[unlikely]] {
            return false;
        }
        data_[len_++] = c;
        return true;
    }

    PSI_ALWAYS_INLINE bool append(const char *s, size_t n) noexcept {
        if (n == 0) {
            return true;
        }
        if (len_ + n > cap_ && !grow(n)) [[unlikely]] {
            return false;
        }
        std::memcpy(data_ + len_, s, n);
        len_ += n;
        return true;
    }

    PSI_ALWAYS_INLINE bool append(std::string_view sv) noexcept {
        return append(sv.data(), sv.size());
    }

    void clear() noexcept {
        len_ = 0;
    }
    [[nodiscard]] const char *data() const noexcept {
        return data_;
    }
    [[nodiscard]] size_t size() const noexcept {
        return len_;
    }

  private:
    PSI_COLD bool grow(size_t extra) noexcept {
        if (extra > std::numeric_limits<size_t>::max() - len_) {
            return false;
        }
        const size_t needed = len_ + extra;
        size_t next_cap = cap_;
        while (next_cap < needed) {
            if (next_cap > std::numeric_limits<size_t>::max() / 2u) {
                next_cap = needed;
                break;
            }
            next_cap *= 2u;
        }
        char *next = nullptr;
        if (data_ == inline_) {
            next = static_cast<char *>(std::malloc(next_cap));
            if (next == nullptr) {
                return false;
            }
            std::memcpy(next, inline_, len_);
        } else {
            next = static_cast<char *>(std::realloc(data_, next_cap));
            if (next == nullptr) {
                return false;
            }
        }
        data_ = next;
        cap_ = next_cap;
        return true;
    }

    char *data_;
    size_t len_;
    size_t cap_;
    char inline_[2048];
};

/* Small flat list of emitted string_view keys to deduplicate __jsonorder against lua_next. */
class KeySet {
  public:
    KeySet() noexcept : ptr_(inline_), len_(0), cap_(kInlineCap) {
    }
    ~KeySet() noexcept {
        if (ptr_ != inline_) {
            std::free(ptr_);
        }
    }

    KeySet(const KeySet &) = delete;
    KeySet &operator=(const KeySet &) = delete;

    bool contains(std::string_view key) const noexcept {
        for (size_t i = 0; i < len_; ++i) {
            if (ptr_[i] == key) {
                return true;
            }
        }
        return false;
    }

    bool insert(std::string_view key) noexcept {
        if (len_ == cap_) {
            const size_t next_cap = cap_ * 2u;
            std::string_view *next = nullptr;
            if (ptr_ == inline_) {
                next = static_cast<std::string_view *>(
                    std::malloc(next_cap * sizeof(std::string_view)));
                if (next == nullptr) {
                    return false;
                }
                std::memcpy(next, inline_, len_ * sizeof(std::string_view));
            } else {
                next = static_cast<std::string_view *>(
                    std::realloc(ptr_, next_cap * sizeof(std::string_view)));
                if (next == nullptr) {
                    return false;
                }
            }
            ptr_ = next;
            cap_ = next_cap;
        }
        ptr_[len_++] = key;
        return true;
    }

  private:
    static constexpr size_t kInlineCap = 32u;
    std::string_view *ptr_;
    size_t len_;
    size_t cap_;
    std::string_view inline_[kInlineCap];
};

PSI_HOT bool write_json_string(ByteBuf &out, const char *s, size_t len) noexcept {
    static constexpr char kHex[] = "0123456789abcdef";
    if (!out.reserve(len + 2u)) [[unlikely]] {
        return false;
    }
    if (!out.push('"')) [[unlikely]] {
        return false;
    }
    size_t i = 0u;
    while (i < len) {
        const size_t safe = psi::simd::scan_json_string(s + i, len - i);
        if (safe > 0u) {
            if (!out.append(s + i, safe)) [[unlikely]] {
                return false;
            }
            i += safe;
            if (i >= len) {
                break;
            }
        }
        const unsigned char c = static_cast<unsigned char>(s[i++]);
        switch (c) {
        case '"':
            if (!out.append("\\\"", 2u)) {
                return false;
            }
            break;
        case '\\':
            if (!out.append("\\\\", 2u)) {
                return false;
            }
            break;
        case '\b':
            if (!out.append("\\b", 2u)) {
                return false;
            }
            break;
        case '\f':
            if (!out.append("\\f", 2u)) {
                return false;
            }
            break;
        case '\n':
            if (!out.append("\\n", 2u)) {
                return false;
            }
            break;
        case '\r':
            if (!out.append("\\r", 2u)) {
                return false;
            }
            break;
        case '\t':
            if (!out.append("\\t", 2u)) {
                return false;
            }
            break;
        default: {
            char esc[6] = {'\\', 'u', '0', '0', kHex[(c >> 4) & 0xfu], kHex[c & 0xfu]};
            if (!out.append(esc, 6u)) {
                return false;
            }
            break;
        }
        }
    }
    return out.push('"');
}

bool table_is_array(lua_State *L, int idx) noexcept {
    idx = lua_absindex(L, idx);
    if (lua_getmetatable(L, idx)) {
        lua_getfield(L, -1, "__jsontype");
        if (lua_type(L, -1) == LUA_TSTRING) {
            size_t tlen = 0u;
            const char *tag = lua_tolstring(L, -1, &tlen);
            const std::string_view sv(tag != nullptr ? tag : "", tlen);
            const bool is_arr = (sv == "array");
            const bool is_obj = (sv == "object");
            lua_pop(L, 2);
            if (is_arr) {
                return true;
            }
            if (is_obj) {
                return false;
            }
        } else {
            lua_pop(L, 2);
        }
    }

    lua_Integer count = 0;
    lua_pushnil(L);
    while (lua_next(L, idx) != 0) {
        if (lua_type(L, -2) == LUA_TSTRING) {
            lua_pop(L, 2);
            return false;
        }
        ++count;
        lua_pop(L, 1);
    }
    if (count == 0) {
        return false;
    }
    for (lua_Integer i = 1; i <= count; ++i) {
        lua_rawgeti(L, idx, i);
        const bool is_nil = lua_isnil(L, -1);
        lua_pop(L, 1);
        if (is_nil) {
            return false;
        }
    }
    return true;
}

PSI_HOT bool encode_value(lua_State *L, int idx, int depth, ByteBuf &out) noexcept {
    if (depth <= 0) [[unlikely]] {
        return false;
    }
    idx = lua_absindex(L, idx);
    const int t = lua_type(L, idx);

    switch (t) {
    case LUA_TSTRING: {
        size_t slen = 0u;
        const char *s = lua_tolstring(L, idx, &slen);
        return write_json_string(out, s != nullptr ? s : "", slen);
    }
    case LUA_TBOOLEAN:
        return lua_toboolean(L, idx) ? out.append("true", 4u) : out.append("false", 5u);
    case LUA_TNUMBER: {
        char numbuf[64];
        if (lua_isinteger(L, idx)) {
            const auto iv = static_cast<long long>(lua_tointeger(L, idx));
            auto [ptr, ec] = std::to_chars(numbuf, numbuf + sizeof(numbuf), iv);
            if (ec != std::errc{}) [[unlikely]] {
                return false;
            }
            return out.append(numbuf, static_cast<size_t>(ptr - numbuf));
        }
        const double dv = static_cast<double>(lua_tonumber(L, idx));
        if (!std::isfinite(dv)) [[unlikely]] {
            return out.append("null", 4u);
        }
        if (dv == 0.0) {
            return out.push('0');
        }
        auto [ptr, ec] = std::to_chars(numbuf, numbuf + sizeof(numbuf), dv);
        if (ec != std::errc{}) [[unlikely]] {
            return false;
        }
        return out.append(numbuf, static_cast<size_t>(ptr - numbuf));
    }
    case LUA_TNIL:
        return out.append("null", 4u);
    case LUA_TTABLE: {
        if (!lua_checkstack(L, 8)) [[unlikely]] {
            return false;
        }
        if (table_is_array(L, idx)) {
            if (!out.push('[')) {
                return false;
            }
            const lua_Integer n = static_cast<lua_Integer>(lua_rawlen(L, idx));
            for (lua_Integer i = 1; i <= n; ++i) {
                if (i > 1 && !out.push(',')) {
                    return false;
                }
                lua_rawgeti(L, idx, i);
                const bool ok = encode_value(L, -1, depth - 1, out);
                lua_pop(L, 1);
                if (!ok) [[unlikely]] {
                    return false;
                }
            }
            return out.push(']');
        }

        if (!out.push('{')) {
            return false;
        }
        bool first = true;
        KeySet emitted;

        if (lua_getmetatable(L, idx)) {
            lua_getfield(L, -1, "__jsonorder");
            if (lua_istable(L, -1)) {
                const int order_index = lua_gettop(L);
                const lua_Integer n = static_cast<lua_Integer>(lua_rawlen(L, order_index));
                for (lua_Integer i = 1; i <= n; ++i) {
                    lua_rawgeti(L, order_index, i);
                    if (lua_type(L, -1) == LUA_TSTRING) {
                        size_t klen = 0u;
                        const char *key = lua_tolstring(L, -1, &klen);
                        const std::string_view ksv(key != nullptr ? key : "", klen);
                        if (!emitted.contains(ksv)) {
                            lua_pushvalue(L, -1);
                            lua_gettable(L, idx);
                            if (!lua_isnil(L, -1)) {
                                if (!first && !out.push(',')) {
                                    lua_pop(L, 4);
                                    return false;
                                }
                                first = false;
                                if (!write_json_string(out, ksv.data(), ksv.size()) ||
                                    !out.push(':') || !encode_value(L, -1, depth - 1, out) ||
                                    !emitted.insert(ksv)) {
                                    lua_pop(L, 4);
                                    return false;
                                }
                            }
                            lua_pop(L, 1);
                        }
                    }
                    lua_pop(L, 1);
                }
            }
            lua_pop(L, 2);
        }

        lua_pushnil(L);
        while (lua_next(L, idx) != 0) {
            if (lua_type(L, -2) == LUA_TSTRING) {
                size_t klen = 0u;
                const char *key = lua_tolstring(L, -2, &klen);
                const std::string_view ksv(key != nullptr ? key : "", klen);
                if (ksv != "__kind" && ksv != "__jsontype" && !emitted.contains(ksv)) {
                    if (!first && !out.push(',')) {
                        lua_pop(L, 2);
                        return false;
                    }
                    first = false;
                    if (!write_json_string(out, ksv.data(), ksv.size()) || !out.push(':') ||
                        !encode_value(L, -1, depth - 1, out)) {
                        lua_pop(L, 2);
                        return false;
                    }
                }
            }
            lua_pop(L, 1);
        }
        return out.push('}');
    }
    default:
        return out.append("null", 4u);
    }
}

/* ------------------------------------------------------------------
 * Zero-copy RFC 8259 JSON parser (decodes directly onto Lua stack)
 * ------------------------------------------------------------------ */

inline int hex_digit(char c) noexcept {
    if (c >= '0' && c <= '9') {
        return c - '0';
    }
    if (c >= 'a' && c <= 'f') {
        return 10 + (c - 'a');
    }
    if (c >= 'A' && c <= 'F') {
        return 10 + (c - 'A');
    }
    return -1;
}

bool append_utf8(ByteBuf &buf, uint32_t cp) noexcept {
    if (cp < 0x80u) {
        return buf.push(static_cast<char>(cp));
    }
    if (cp < 0x800u) {
        char tmp[2] = {
            static_cast<char>(0xc0u | (cp >> 6)),
            static_cast<char>(0x80u | (cp & 0x3fu)),
        };
        return buf.append(tmp, 2u);
    }
    if (cp < 0x10000u) {
        char tmp[3] = {
            static_cast<char>(0xe0u | (cp >> 12)),
            static_cast<char>(0x80u | ((cp >> 6) & 0x3fu)),
            static_cast<char>(0x80u | (cp & 0x3fu)),
        };
        return buf.append(tmp, 3u);
    }
    char tmp[4] = {
        static_cast<char>(0xf0u | (cp >> 18)),
        static_cast<char>(0x80u | ((cp >> 12) & 0x3fu)),
        static_cast<char>(0x80u | ((cp >> 6) & 0x3fu)),
        static_cast<char>(0x80u | (cp & 0x3fu)),
    };
    return buf.append(tmp, 4u);
}

class JsonParser {
  public:
    JsonParser(const char *data, size_t len) noexcept : data_(data), len_(len), pos_(0u) {
    }

    PSI_ALWAYS_INLINE void skip_ws() noexcept {
        while (pos_ < len_) {
            const char c = data_[pos_];
            if (c == ' ' || c == '\t' || c == '\n' || c == '\r') {
                ++pos_;
            } else {
                break;
            }
        }
    }

    [[nodiscard]] bool at_end() const noexcept {
        return pos_ == len_;
    }

    /* Parse JSON string; if zero-copy slice, sets `view` directly without touching `scratch`. */
    PSI_HOT bool parse_string_view(std::string_view &view, ByteBuf &scratch) noexcept {
        if (pos_ >= len_ || data_[pos_] != '"') [[unlikely]] {
            return false;
        }
        ++pos_;
        const size_t start = pos_;
        const size_t run = psi::simd::scan_json_string(data_ + pos_, len_ - pos_);
        if (pos_ + run < len_ && data_[pos_ + run] == '"') [[likely]] {
            view = std::string_view(data_ + start, run);
            pos_ += run + 1u;
            return true;
        }

        scratch.clear();
        if (run > 0u && !scratch.append(data_ + pos_, run)) {
            return false;
        }
        pos_ += run;

        while (pos_ < len_) {
            const unsigned char c = static_cast<unsigned char>(data_[pos_]);
            if (c == '"') {
                ++pos_;
                view = std::string_view(scratch.data(), scratch.size());
                return true;
            }
            if (c < 0x20u) [[unlikely]] {
                return false;
            }
            if (c != '\\') {
                const size_t seg = psi::simd::scan_json_string(data_ + pos_, len_ - pos_);
                if (!scratch.append(data_ + pos_, seg)) {
                    return false;
                }
                pos_ += seg;
                continue;
            }

            ++pos_;
            if (pos_ >= len_) [[unlikely]] {
                return false;
            }
            const char esc = data_[pos_++];
            switch (esc) {
            case '"':
                if (!scratch.push('"')) {
                    return false;
                }
                break;
            case '\\':
                if (!scratch.push('\\')) {
                    return false;
                }
                break;
            case '/':
                if (!scratch.push('/')) {
                    return false;
                }
                break;
            case 'b':
                if (!scratch.push('\b')) {
                    return false;
                }
                break;
            case 'f':
                if (!scratch.push('\f')) {
                    return false;
                }
                break;
            case 'n':
                if (!scratch.push('\n')) {
                    return false;
                }
                break;
            case 'r':
                if (!scratch.push('\r')) {
                    return false;
                }
                break;
            case 't':
                if (!scratch.push('\t')) {
                    return false;
                }
                break;
            case 'u': {
                uint32_t cp = 0u;
                if (!parse_hex4(cp)) {
                    return false;
                }
                if (cp >= 0xd800u && cp <= 0xdbffu) {
                    if (pos_ + 6u <= len_ && data_[pos_] == '\\' && data_[pos_ + 1u] == 'u') {
                        pos_ += 2u;
                        uint32_t low = 0u;
                        if (!parse_hex4(low)) {
                            return false;
                        }
                        if (low >= 0xdc00u && low <= 0xdfffu) {
                            cp = 0x10000u + (((cp - 0xd800u) << 10) | (low - 0xdc00u));
                        } else {
                            cp = 0xfffdu;
                        }
                    } else {
                        cp = 0xfffdu;
                    }
                } else if (cp >= 0xdc00u && cp <= 0xdfffu) {
                    cp = 0xfffdu;
                }
                if (!append_utf8(scratch, cp)) {
                    return false;
                }
                break;
            }
            default:
                return false;
            }
        }
        return false;
    }

    PSI_HOT bool parse_to_lua(lua_State *L, bool preserve, int depth) noexcept {
        if (depth <= 0 || !lua_checkstack(L, 8)) [[unlikely]] {
            return false;
        }
        skip_ws();
        if (pos_ >= len_) [[unlikely]] {
            return false;
        }

        const char c = data_[pos_];
        switch (c) {
        case '"': {
            std::string_view sv;
            if (!parse_string_view(sv, scratch_)) {
                return false;
            }
            lua_pushlstring(L, sv.data(), sv.size());
            return true;
        }
        case '{':
            return parse_object(L, preserve, depth);
        case '[':
            return parse_array(L, preserve, depth);
        case 't':
            if (pos_ + 4u <= len_ && std::memcmp(data_ + pos_, "true", 4u) == 0) {
                pos_ += 4u;
                lua_pushboolean(L, 1);
                return true;
            }
            return false;
        case 'f':
            if (pos_ + 5u <= len_ && std::memcmp(data_ + pos_, "false", 5u) == 0) {
                pos_ += 5u;
                lua_pushboolean(L, 0);
                return true;
            }
            return false;
        case 'n':
            if (pos_ + 4u <= len_ && std::memcmp(data_ + pos_, "null", 4u) == 0) {
                pos_ += 4u;
                if (preserve) {
                    lua_pushlightuserdata(L, &null_sentinel);
                } else {
                    lua_pushnil(L);
                }
                return true;
            }
            return false;
        default:
            if (c == '-' || (c >= '0' && c <= '9')) {
                return parse_number(L);
            }
            return false;
        }
    }

    /* Validate and skip any JSON value without allocating Lua objects. */
    bool skip_value(int depth) noexcept {
        if (depth <= 0) [[unlikely]] {
            return false;
        }
        skip_ws();
        if (pos_ >= len_) [[unlikely]] {
            return false;
        }
        const char c = data_[pos_];
        switch (c) {
        case '"': {
            std::string_view ignored;
            return parse_string_view(ignored, scratch_);
        }
        case '{': {
            ++pos_;
            skip_ws();
            if (pos_ < len_ && data_[pos_] == '}') {
                ++pos_;
                return true;
            }
            for (;;) {
                skip_ws();
                std::string_view key;
                if (!parse_string_view(key, scratch_)) {
                    return false;
                }
                skip_ws();
                if (pos_ >= len_ || data_[pos_] != ':') {
                    return false;
                }
                ++pos_;
                if (!skip_value(depth - 1)) {
                    return false;
                }
                skip_ws();
                if (pos_ >= len_) {
                    return false;
                }
                if (data_[pos_] == '}') {
                    ++pos_;
                    return true;
                }
                if (data_[pos_] != ',') {
                    return false;
                }
                ++pos_;
            }
        }
        case '[': {
            ++pos_;
            skip_ws();
            if (pos_ < len_ && data_[pos_] == ']') {
                ++pos_;
                return true;
            }
            for (;;) {
                if (!skip_value(depth - 1)) {
                    return false;
                }
                skip_ws();
                if (pos_ >= len_) {
                    return false;
                }
                if (data_[pos_] == ']') {
                    ++pos_;
                    return true;
                }
                if (data_[pos_] != ',') {
                    return false;
                }
                ++pos_;
            }
        }
        case 't':
            if (pos_ + 4u <= len_ && std::memcmp(data_ + pos_, "true", 4u) == 0) {
                pos_ += 4u;
                return true;
            }
            return false;
        case 'f':
            if (pos_ + 5u <= len_ && std::memcmp(data_ + pos_, "false", 5u) == 0) {
                pos_ += 5u;
                return true;
            }
            return false;
        case 'n':
            if (pos_ + 4u <= len_ && std::memcmp(data_ + pos_, "null", 4u) == 0) {
                pos_ += 4u;
                return true;
            }
            return false;
        default:
            if (c == '-' || (c >= '0' && c <= '9')) {
                bool is_float = false;
                size_t start = 0u;
                return scan_number(start, is_float);
            }
            return false;
        }
    }

    /* Fast path for psi._json_session_index: extracts "type" and "timestamp" without Lua DOM. */
    bool scan_session_index(
        ByteBuf &type_buf, bool &has_type, ByteBuf &ts_buf, bool &has_ts) noexcept {
        has_type = false;
        has_ts = false;
        skip_ws();
        if (pos_ >= len_ || data_[pos_] != '{') {
            return false;
        }
        ++pos_;
        skip_ws();
        if (pos_ < len_ && data_[pos_] == '}') {
            ++pos_;
            skip_ws();
            return pos_ == len_;
        }
        for (;;) {
            skip_ws();
            std::string_view key;
            if (!parse_string_view(key, scratch_)) {
                return false;
            }
            const bool is_type = (key == "type");
            const bool is_ts = (key == "timestamp");
            skip_ws();
            if (pos_ >= len_ || data_[pos_] != ':') {
                return false;
            }
            ++pos_;
            skip_ws();
            if ((is_type || is_ts) && pos_ < len_ && data_[pos_] == '"') {
                std::string_view val;
                ByteBuf &target = is_type ? type_buf : ts_buf;
                if (!parse_string_view(val, scratch_)) {
                    return false;
                }
                target.clear();
                if (!target.append(val)) {
                    return false;
                }
                if (is_type) {
                    has_type = true;
                } else {
                    has_ts = true;
                }
            } else {
                if (is_type) {
                    has_type = false;
                } else if (is_ts) {
                    has_ts = false;
                }
                if (!skip_value(kJsonDepthMax - 1)) {
                    return false;
                }
            }
            skip_ws();
            if (pos_ >= len_) {
                return false;
            }
            if (data_[pos_] == '}') {
                ++pos_;
                skip_ws();
                return pos_ == len_;
            }
            if (data_[pos_] != ',') {
                return false;
            }
            ++pos_;
        }
    }

  private:
    bool parse_hex4(uint32_t &out) noexcept {
        if (pos_ + 4u > len_) {
            return false;
        }
        uint32_t val = 0u;
        for (int i = 0; i < 4; ++i) {
            const int d = hex_digit(data_[pos_++]);
            if (d < 0) {
                return false;
            }
            val = (val << 4) | static_cast<uint32_t>(d);
        }
        out = val;
        return true;
    }

    bool scan_number(size_t &start, bool &is_float) noexcept {
        start = pos_;
        is_float = false;
        if (pos_ < len_ && data_[pos_] == '-') {
            ++pos_;
        }
        if (pos_ >= len_) {
            return false;
        }
        if (data_[pos_] == '0') {
            ++pos_;
        } else if (data_[pos_] >= '1' && data_[pos_] <= '9') {
            ++pos_;
            while (pos_ < len_ && data_[pos_] >= '0' && data_[pos_] <= '9') {
                ++pos_;
            }
        } else {
            return false;
        }
        if (pos_ < len_ && data_[pos_] == '.') {
            is_float = true;
            ++pos_;
            if (pos_ >= len_ || data_[pos_] < '0' || data_[pos_] > '9') {
                return false;
            }
            while (pos_ < len_ && data_[pos_] >= '0' && data_[pos_] <= '9') {
                ++pos_;
            }
        }
        if (pos_ < len_ && (data_[pos_] == 'e' || data_[pos_] == 'E')) {
            is_float = true;
            ++pos_;
            if (pos_ < len_ && (data_[pos_] == '+' || data_[pos_] == '-')) {
                ++pos_;
            }
            if (pos_ >= len_ || data_[pos_] < '0' || data_[pos_] > '9') {
                return false;
            }
            while (pos_ < len_ && data_[pos_] >= '0' && data_[pos_] <= '9') {
                ++pos_;
            }
        }
        return true;
    }

    PSI_HOT bool parse_number(lua_State *L) noexcept {
        size_t start = 0u;
        bool is_float = false;
        if (!scan_number(start, is_float)) [[unlikely]] {
            return false;
        }
        const char *begin = data_ + start;
        const char *end = data_ + pos_;

        if (!is_float) {
            long long iv = 0;
            auto [ptr, ec] = std::from_chars(begin, end, iv);
            if (ec == std::errc{} && ptr == end) [[likely]] {
                lua_pushinteger(L, static_cast<lua_Integer>(iv));
                return true;
            }
        }

        double dv = 0.0;
        auto [ptr, ec] = std::from_chars(begin, end, dv);
        if (ec != std::errc{} && ec != std::errc::result_out_of_range) [[unlikely]] {
            return false;
        }
        if (ptr != end) [[unlikely]] {
            return false;
        }
        if (std::isfinite(dv) && dv >= static_cast<double>(LUA_MININTEGER) &&
            dv <= static_cast<double>(LUA_MAXINTEGER)) {
            const auto iv = static_cast<lua_Integer>(dv);
            if (dv == static_cast<double>(iv)) {
                lua_pushinteger(L, iv);
                return true;
            }
        }
        lua_pushnumber(L, static_cast<lua_Number>(dv));
        return true;
    }

    PSI_HOT bool parse_array(lua_State *L, bool preserve, int depth) noexcept {
        ++pos_; /* '[' */
        lua_createtable(L, 4, 0);
        mark_array(L);
        skip_ws();
        if (pos_ < len_ && data_[pos_] == ']') {
            ++pos_;
            return true;
        }
        lua_Integer idx = 1;
        for (;;) {
            if (!parse_to_lua(L, preserve, depth - 1)) {
                lua_pop(L, 1);
                return false;
            }
            lua_rawseti(L, -2, idx++);
            skip_ws();
            if (pos_ >= len_) {
                lua_pop(L, 1);
                return false;
            }
            if (data_[pos_] == ']') {
                ++pos_;
                return true;
            }
            if (data_[pos_] != ',') {
                lua_pop(L, 1);
                return false;
            }
            ++pos_;
        }
    }

    PSI_HOT bool parse_object(lua_State *L, bool preserve, int depth) noexcept {
        ++pos_; /* '{' */
        lua_newtable(L);
        const int obj_idx = lua_gettop(L);
        int order_idx = 0;
        lua_Integer order_n = 1;
        if (preserve) {
            lua_newtable(L);
            order_idx = lua_gettop(L);
        }

        skip_ws();
        if (pos_ < len_ && data_[pos_] == '}') {
            ++pos_;
            if (preserve) {
                lua_newtable(L);
                lua_pushliteral(L, "object");
                lua_setfield(L, -2, "__jsontype");
                lua_pushvalue(L, order_idx);
                lua_setfield(L, -2, "__jsonorder");
                lua_setmetatable(L, obj_idx);
                lua_pop(L, 1);
            }
            return true;
        }

        for (;;) {
            skip_ws();
            std::string_view key;
            if (!parse_string_view(key, scratch_)) {
                lua_settop(L, obj_idx - 1);
                return false;
            }
            lua_pushlstring(L, key.data(), key.size());
            if (preserve) {
                lua_pushvalue(L, -1);
                lua_rawseti(L, order_idx, order_n++);
            }
            skip_ws();
            if (pos_ >= len_ || data_[pos_] != ':') {
                lua_settop(L, obj_idx - 1);
                return false;
            }
            ++pos_;
            if (!parse_to_lua(L, preserve, depth - 1)) {
                lua_settop(L, obj_idx - 1);
                return false;
            }
            lua_rawset(L, obj_idx);

            skip_ws();
            if (pos_ >= len_) {
                lua_settop(L, obj_idx - 1);
                return false;
            }
            if (data_[pos_] == '}') {
                ++pos_;
                if (preserve) {
                    lua_newtable(L);
                    lua_pushliteral(L, "object");
                    lua_setfield(L, -2, "__jsontype");
                    lua_pushvalue(L, order_idx);
                    lua_setfield(L, -2, "__jsonorder");
                    lua_setmetatable(L, obj_idx);
                    lua_pop(L, 1);
                }
                return true;
            }
            if (data_[pos_] != ',') {
                lua_settop(L, obj_idx - 1);
                return false;
            }
            ++pos_;
        }
    }

    const char *data_;
    size_t len_;
    size_t pos_;
    ByteBuf scratch_;
};

} // namespace

void mark_array(lua_State *L) {
    lua_newtable(L);
    lua_pushliteral(L, "array");
    lua_setfield(L, -2, "__jsontype");
    lua_setmetatable(L, -2);
}

int lfn_encode(lua_State *L) {
    if (lua_gettop(L) < 1 || lua_isnil(L, 1)) {
        lua_pushliteral(L, "null");
        return 1;
    }
    ByteBuf out;
    if (!encode_value(L, 1, kJsonDepthMax, out)) [[unlikely]] {
        return luaL_error(L, "failed to encode value as JSON (cyclic or too deeply nested)");
    }
    lua_pushlstring(L, out.data(), out.size());
    return 1;
}

int lfn_decode(lua_State *L) {
    size_t len = 0u;
    const char *text = luaL_checklstring(L, 1, &len);
    if (len == 0u) {
        lua_pushnil(L);
        return 1;
    }
    const bool preserve = lua_toboolean(L, 2) != 0;
    JsonParser parser(text, len);
    if (!parser.parse_to_lua(L, preserve, kJsonDepthMax)) [[unlikely]] {
        return luaL_error(L, "invalid JSON");
    }
    parser.skip_ws();
    if (!parser.at_end()) [[unlikely]] {
        lua_pop(L, 1);
        return luaL_error(L, "invalid JSON");
    }
    return 1;
}

int lfn_session_index(lua_State *L) {
    size_t len = 0u;
    const char *text = luaL_checklstring(L, 1, &len);
    JsonParser parser(text, len);
    ByteBuf type_buf;
    ByteBuf ts_buf;
    bool has_type = false;
    bool has_ts = false;
    if (!parser.scan_session_index(type_buf, has_type, ts_buf, has_ts)) {
        return 0;
    }
    lua_pushboolean(L, 1);
    if (has_type) {
        lua_pushlstring(L, type_buf.data(), type_buf.size());
    } else {
        lua_pushnil(L);
    }
    if (has_ts) {
        lua_pushlstring(L, ts_buf.data(), ts_buf.size());
    } else {
        lua_pushnil(L);
    }
    return 3;
}

} // namespace psi::json
