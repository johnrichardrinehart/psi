#include "psi/common.hpp"

#include <cstdlib>
#include <cstring>

char *psi_strdup(const char *text) {
    return psi_strdup_n(text, text != nullptr ? std::strlen(text) : 0u);
}

char *psi_strdup_n(const char *text, size_t length) {
    if (text == nullptr) [[unlikely]] {
        char *copy = static_cast<char *>(std::malloc(1u));
        if (copy != nullptr) {
            copy[0] = '\0';
        }
        return copy;
    }

    if (length == static_cast<size_t>(-1)) [[unlikely]] {
        return nullptr;
    }
    char *copy = static_cast<char *>(std::malloc(length + 1u));
    if (copy == nullptr) [[unlikely]] {
        return nullptr;
    }

    if (length > 0u) {
        std::memcpy(copy, text, length);
    }
    copy[length] = '\0';
    return copy;
}
