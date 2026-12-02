#include "psi/random.hpp"
#include "psi/common.hpp"

#include <cerrno>
#include <fcntl.h>
#include <unistd.h>

#if defined(__linux__)
#include <sys/random.h>
#endif

int psi_random_bytes(unsigned char *buffer, size_t len) {
    if (len == 0u) {
        return PSI_STATUS_OK;
    }
    if (buffer == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }

#if defined(__linux__)
    size_t off = 0u;
    while (off < len) {
        ssize_t n = getrandom(buffer + off, len - off, 0);
        if (n < 0) [[unlikely]] {
            if (errno == EINTR) {
                continue;
            }
            if (errno == ENOSYS) {
                break;
            }
            return PSI_STATUS_ERROR;
        }
        if (n == 0) [[unlikely]] {
            break;
        }
        off += static_cast<size_t>(n);
    }
    if (off == len) {
        return PSI_STATUS_OK;
    }
#endif

    int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    if (fd < 0) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    size_t read_off = 0u;
    while (read_off < len) {
        ssize_t n = read(fd, buffer + read_off, len - read_off);
        if (n < 0) [[unlikely]] {
            if (errno == EINTR) {
                continue;
            }
            close(fd);
            return PSI_STATUS_ERROR;
        }
        if (n == 0) [[unlikely]] {
            close(fd);
            return PSI_STATUS_ERROR;
        }
        read_off += static_cast<size_t>(n);
    }
    if (close(fd) != 0) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    return PSI_STATUS_OK;
}
