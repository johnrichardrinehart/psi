#pragma once

#include <cstdint>
#include <ghostty/vt.h>

/* Unicode 17 terminal cell width backed directly by libghostty-vt. */
inline int psi_wcwidth(int cp) noexcept {
    if (cp < 0 || cp > 0x10ffff) [[unlikely]] {
        return 1;
    }
    return static_cast<int>(ghostty_unicode_codepoint_width(static_cast<uint32_t>(cp)));
}
