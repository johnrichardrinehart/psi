#include "psi/process.hpp"

#include <cerrno>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <fcntl.h>
#include <limits>
#include <poll.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#include "psi/abort.hpp"
#include "psi/common.hpp"

#ifndef PSI_ENABLE_MCP
#define PSI_ENABLE_MCP 0
#endif

namespace {

constexpr size_t kProcessOutputMaxBytes = 262144u;
constexpr int kProcessAbortExitStatus = 130;
constexpr int kProcessAbortWaitLimitMs = 1500;
constexpr int kProcessAbortEscalateMs = 500;
constexpr long kMsToNs = 1000000L;
constexpr size_t kReadChunk = 4096u;
constexpr size_t kDrainMaxBytes = 64u * 1024u;
constexpr int kPollDelayMs = 20;
constexpr long kPollDelayNs = static_cast<long>(kPollDelayMs) * kMsToNs;

int append_bytes(
    char **buffer, size_t *length, size_t *capacity, const char *data, size_t bytes) noexcept {
    if (*length > std::numeric_limits<size_t>::max() - bytes - 1u) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    const size_t required = *length + bytes + 1u;

    if (required <= *capacity) {
        std::memcpy(*buffer + *length, data, bytes);
        *length += bytes;
        (*buffer)[*length] = '\0';
        return PSI_STATUS_OK;
    }

    size_t next_capacity = *capacity == 0u ? 4096u : *capacity;
    while (required > next_capacity) {
        if (next_capacity > std::numeric_limits<size_t>::max() / 2u) [[unlikely]] {
            return PSI_STATUS_ERROR;
        }
        next_capacity *= 2u;
    }

    auto *next_buffer = static_cast<char *>(std::malloc(next_capacity));
    if (next_buffer == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }

    if (*buffer != nullptr && *length > 0u) {
        std::memcpy(next_buffer, *buffer, *length);
    }
    std::free(*buffer);
    *buffer = next_buffer;
    *capacity = next_capacity;
    std::memcpy(*buffer + *length, data, bytes);
    *length += bytes;
    (*buffer)[*length] = '\0';
    return PSI_STATUS_OK;
}

} // namespace

struct psi_process_handle {
    pid_t child_pid = -1;
    int pipe_fd = -1;
    int stdin_fd = -1;
    bool aborted = false;
    bool eof_seen = false;
    bool reaped = false;
    int wait_status = 0;

    char *output_buffer = nullptr;
    size_t output_length = 0u;
    size_t output_capacity = 0u;
    int truncated = 0;

    const psi_abort_signal *abort_signal = nullptr;
};

namespace {

int begin_exec(char *const argv[], const psi_abort_signal *abort_signal, bool use_stdin_pipe,
    bool protocol_stdout, const char *const *env_pairs, int env_count, psi_process_handle **out) {
    if (out == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    *out = nullptr;
    if (argv == nullptr || argv[0] == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }

    int pipe_fds[2] = {-1, -1};
    int stdin_fds[2] = {-1, -1};
    if (pipe(pipe_fds) != 0) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    if (use_stdin_pipe && pipe(stdin_fds) != 0) [[unlikely]] {
        close(pipe_fds[0]);
        close(pipe_fds[1]);
        return PSI_STATUS_ERROR;
    }

    const pid_t child_pid = fork();
    if (child_pid < 0) [[unlikely]] {
        close(pipe_fds[0]);
        close(pipe_fds[1]);
        if (stdin_fds[0] >= 0) {
            close(stdin_fds[0]);
        }
        if (stdin_fds[1] >= 0) {
            close(stdin_fds[1]);
        }
        return PSI_STATUS_ERROR;
    }

    if (child_pid == 0) {
        (void)setpgid(0, 0);
        signal(SIGPIPE, SIG_DFL);
        if (close(pipe_fds[0]) != 0) {
            _exit(127);
        }
        if (stdin_fds[1] >= 0 && close(stdin_fds[1]) != 0) {
            _exit(127);
        }
        if (use_stdin_pipe) {
            if (dup2(stdin_fds[0], 0) < 0) {
                _exit(127);
            }
            if (stdin_fds[0] > 2 && close(stdin_fds[0]) != 0) {
                _exit(127);
            }
        } else {
            const int devnull = open("/dev/null", O_RDONLY);
            if (devnull < 0) {
                _exit(127);
            }
            if (dup2(devnull, 0) < 0) {
                _exit(127);
            }
            if (devnull > 2 && close(devnull) != 0) {
                _exit(127);
            }
        }
        if (dup2(pipe_fds[1], 1) < 0) {
            _exit(127);
        }
        if (protocol_stdout) {
            const int devnull = open("/dev/null", O_WRONLY);
            if (devnull < 0) {
                _exit(127);
            }
            if (dup2(devnull, 2) < 0) {
                _exit(127);
            }
            if (devnull > 2 && close(devnull) != 0) {
                _exit(127);
            }
        } else {
            if (dup2(pipe_fds[1], 2) < 0) {
                _exit(127);
            }
        }
        if (close(pipe_fds[1]) != 0) {
            _exit(127);
        }
        for (int ei = 0; ei < env_count && env_pairs != nullptr && env_pairs[ei] != nullptr; ++ei) {
            const char *pair = env_pairs[ei];
            const char *eq = std::strchr(pair, '=');
            if (eq != nullptr && eq != pair) {
                char key[256];
                const size_t klen = static_cast<size_t>(eq - pair);
                if (klen < sizeof(key)) {
                    std::memcpy(key, pair, klen);
                    key[klen] = '\0';
                    setenv(key, eq + 1, 1);
                }
            }
        }
        execvp(argv[0], argv);
        _exit(127);
    }

    close(pipe_fds[1]);
    if (stdin_fds[0] >= 0) {
        close(stdin_fds[0]);
    }
    if (int flags = fcntl(pipe_fds[0], F_GETFL, 0); flags != -1) {
        fcntl(pipe_fds[0], F_SETFL, flags | O_NONBLOCK);
    }
    if (stdin_fds[1] >= 0) {
        if (int flags = fcntl(stdin_fds[1], F_GETFL, 0); flags != -1) {
            fcntl(stdin_fds[1], F_SETFL, flags | O_NONBLOCK);
        }
    }

    (void)setpgid(child_pid, child_pid);

    auto *h = static_cast<psi_process_handle *>(std::calloc(1u, sizeof(psi_process_handle)));
    if (h == nullptr) [[unlikely]] {
        close(pipe_fds[0]);
        if (stdin_fds[1] >= 0) {
            close(stdin_fds[1]);
        }
        kill(-child_pid, SIGTERM);
        waitpid(child_pid, nullptr, 0);
        return PSI_STATUS_ERROR;
    }
    h->child_pid = child_pid;
    h->pipe_fd = pipe_fds[0];
    h->stdin_fd = stdin_fds[1];
    h->abort_signal = abort_signal;
    *out = h;
    return PSI_STATUS_OK;
}

bool try_reap(psi_process_handle *h) noexcept {
    if (h == nullptr) {
        return false;
    }
    if (h->reaped) {
        return true;
    }
    const pid_t r = waitpid(h->child_pid, &h->wait_status, WNOHANG);
    if (r == h->child_pid || r < 0) {
        h->reaped = true;
        return true;
    }
    return false;
}

} // namespace

int psi_process_begin_argv(
    char *const argv[], const psi_abort_signal *abort_signal, psi_process_handle **out) {
    return begin_exec(argv, abort_signal, false, false, nullptr, 0, out);
}

int psi_process_begin_stdio_argv(char *const argv[], const char *const *env_pairs, int env_count,
    const psi_abort_signal *abort_signal, psi_process_handle **out) {
#if PSI_ENABLE_MCP
    return begin_exec(argv, abort_signal, true, true, env_pairs, env_count, out);
#else
    PSI_UNUSED(argv);
    PSI_UNUSED(env_pairs);
    PSI_UNUSED(env_count);
    PSI_UNUSED(abort_signal);
    if (out != nullptr) {
        *out = nullptr;
    }
    return PSI_STATUS_ERROR;
#endif
}

int psi_process_begin(
    const char *command, const psi_abort_signal *abort_signal, psi_process_handle **out) {
    if (command == nullptr || out == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    char *argv[4] = {
        const_cast<char *>("sh"),
        const_cast<char *>("-lc"),
        const_cast<char *>(command),
        nullptr,
    };
    return begin_exec(argv, abort_signal, false, false, nullptr, 0, out);
}

int psi_process_write(psi_process_handle *h, const char *data, size_t len) {
#if PSI_ENABLE_MCP
    if (h == nullptr || data == nullptr || h->stdin_fd < 0) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }

    struct sigaction ignore_pipe{};
    struct sigaction old_pipe{};
    ignore_pipe.sa_handler = SIG_IGN;
    sigemptyset(&ignore_pipe.sa_mask);
    const bool have_old_pipe = sigaction(SIGPIPE, &ignore_pipe, &old_pipe) == 0;

    int status = PSI_STATUS_OK;
    size_t written = 0u;
    while (written < len) {
        if (psi_abort_signal_is_triggered(h->abort_signal) && !h->aborted) {
            h->aborted = true;
            kill(-h->child_pid, SIGTERM);
            status = PSI_STATUS_ERROR;
            break;
        }
        const ssize_t n = write(h->stdin_fd, data + written, len - written);
        if (n > 0) {
            written += static_cast<size_t>(n);
            continue;
        }
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            struct timespec delay{0, kPollDelayNs};
            nanosleep(&delay, nullptr);
            continue;
        }
        status = PSI_STATUS_ERROR;
        break;
    }

    if (have_old_pipe) {
        sigaction(SIGPIPE, &old_pipe, nullptr);
    }
    return status;
#else
    PSI_UNUSED(h);
    PSI_UNUSED(data);
    PSI_UNUSED(len);
    return PSI_STATUS_ERROR;
#endif
}

int psi_process_close_stdin(psi_process_handle *h) {
#if PSI_ENABLE_MCP
    if (h == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    if (h->stdin_fd >= 0) {
        close(h->stdin_fd);
        h->stdin_fd = -1;
    }
    return PSI_STATUS_OK;
#else
    PSI_UNUSED(h);
    return PSI_STATUS_ERROR;
#endif
}

int psi_process_try_write(psi_process_handle *h, const char *data, size_t len, size_t *written) {
#if PSI_ENABLE_MCP
    if (written != nullptr) {
        *written = 0u;
    }
    if (h == nullptr || data == nullptr || h->stdin_fd < 0) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    if (len == 0u) {
        return PSI_STATUS_OK;
    }
    if (psi_abort_signal_is_triggered(h->abort_signal) && !h->aborted) {
        h->aborted = true;
        kill(-h->child_pid, SIGTERM);
        return PSI_STATUS_ERROR;
    }

    struct sigaction ignore_pipe{};
    struct sigaction old_pipe{};
    ignore_pipe.sa_handler = SIG_IGN;
    sigemptyset(&ignore_pipe.sa_mask);
    const bool have_old_pipe = sigaction(SIGPIPE, &ignore_pipe, &old_pipe) == 0;

    int status = PSI_STATUS_OK;
    const ssize_t n = write(h->stdin_fd, data, len);
    if (n > 0) {
        if (written != nullptr) {
            *written = static_cast<size_t>(n);
        }
    } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
        /* Caller retries after cooperative yield. */
    } else {
        status = PSI_STATUS_ERROR;
    }

    if (have_old_pipe) {
        sigaction(SIGPIPE, &old_pipe, nullptr);
    }
    return status;
#else
    PSI_UNUSED(h);
    PSI_UNUSED(data);
    PSI_UNUSED(len);
    if (written != nullptr) {
        *written = 0u;
    }
    return PSI_STATUS_ERROR;
#endif
}

int psi_process_terminate(psi_process_handle *h) {
    if (h == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    if (h->stdin_fd >= 0) {
        close(h->stdin_fd);
        h->stdin_fd = -1;
    }
    if (!h->reaped) {
        h->aborted = true;
        kill(-h->child_pid, SIGTERM);
    }
    return PSI_STATUS_OK;
}

int psi_process_poll(psi_process_handle *h, int timeout_ms, char **chunk, size_t *chunk_len) {
    if (chunk != nullptr) {
        *chunk = nullptr;
    }
    if (chunk_len != nullptr) {
        *chunk_len = 0u;
    }
    if (h == nullptr) [[unlikely]] {
        return 2;
    }

    if (psi_abort_signal_is_triggered(h->abort_signal) && !h->aborted) {
        h->aborted = true;
        kill(-h->child_pid, SIGTERM);
    }

    char read_buffer[kReadChunk];
    long total_waited_ns = 0L;
    const long max_wait_ns = (timeout_ms > 0) ? static_cast<long>(timeout_ms) * kMsToNs : 0L;

    for (;;) {
        ssize_t read_count = read(h->pipe_fd, read_buffer, sizeof(read_buffer));
        if (read_count > 0) {
            char *acc = nullptr;
            size_t drained = 0u;
            if (chunk != nullptr) {
                acc = static_cast<char *>(std::malloc(kDrainMaxBytes + kReadChunk + 1u));
                if (acc == nullptr) [[unlikely]] {
                    return -1;
                }
            }

            for (;;) {
                const size_t read_size = static_cast<size_t>(read_count);
                if (read_size > sizeof(read_buffer)) [[unlikely]] {
                    std::free(acc);
                    return -1;
                }
                if (acc != nullptr) {
                    std::memcpy(acc + drained, read_buffer, read_size);
                }
                if (h->output_length < kProcessOutputMaxBytes) {
                    size_t to_copy = read_size;
                    if (h->output_length + to_copy > kProcessOutputMaxBytes) {
                        h->truncated = 1;
                        to_copy = kProcessOutputMaxBytes - h->output_length;
                    }
                    (void)append_bytes(&h->output_buffer, &h->output_length, &h->output_capacity,
                        read_buffer, to_copy);
                } else {
                    h->truncated = 1;
                }

                drained += read_size;
                if (drained >= kDrainMaxBytes) {
                    break;
                }
                read_count = read(h->pipe_fd, read_buffer, sizeof(read_buffer));
                if (read_count <= 0) {
                    break;
                }
            }

            if (acc != nullptr) {
                acc[drained] = '\0';
                if (auto *shrunk = static_cast<char *>(std::realloc(acc, drained + 1u));
                    shrunk != nullptr) {
                    acc = shrunk;
                }
            }
            if (chunk != nullptr) {
                *chunk = acc;
            }
            if (chunk_len != nullptr) {
                *chunk_len = drained;
            }
            return 1;
        }

        if (read_count == 0) {
            h->eof_seen = true;
            return 2;
        }

        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
            if (try_reap(h)) {
                h->eof_seen = true;
                return 2;
            }
            if (h->aborted) {
                h->eof_seen = true;
                return 2;
            }
            if (timeout_ms <= 0) {
                return 0;
            }

            long step_ms = static_cast<long>(kPollDelayMs);
            if ((max_wait_ns - total_waited_ns) / kMsToNs < step_ms) {
                step_ms = (max_wait_ns - total_waited_ns) / kMsToNs;
            }
            if (step_ms <= 0L) {
                return 0;
            }

            struct pollfd pfd{};
            pfd.fd = h->pipe_fd;
            pfd.events = POLLIN;
            pfd.revents = 0;
            (void)poll(&pfd, 1, static_cast<int>(step_ms));
            total_waited_ns += step_ms * kMsToNs;

            if (psi_abort_signal_is_triggered(h->abort_signal) && !h->aborted) {
                h->aborted = true;
                kill(-h->child_pid, SIGTERM);
            }
            continue;
        }
        h->eof_seen = true;
        return 2;
    }
}

int psi_process_finish(
    psi_process_handle *h, char **output_text, int *exit_status, int *truncated) {
    if (h == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }

    if (h->stdin_fd >= 0) {
        close(h->stdin_fd);
        h->stdin_fd = -1;
    }
    close(h->pipe_fd);

    if (!h->reaped) {
        int waited_ms = 0;
        bool sigkilled = false;
        for (;;) {
            const pid_t r = waitpid(h->child_pid, &h->wait_status, WNOHANG);
            if (r == h->child_pid || r < 0) {
                h->reaped = true;
                break;
            }
            if (!h->aborted && psi_abort_signal_is_triggered(h->abort_signal)) {
                h->aborted = true;
                kill(-h->child_pid, SIGTERM);
            }
            if (h->aborted) {
                if (!sigkilled && waited_ms >= kProcessAbortEscalateMs) {
                    kill(-h->child_pid, SIGKILL);
                    sigkilled = true;
                }
                if (waited_ms >= kProcessAbortWaitLimitMs) {
                    (void)waitpid(h->child_pid, &h->wait_status, 0);
                    h->reaped = true;
                    break;
                }
            }
            struct timespec delay{0, kPollDelayNs};
            nanosleep(&delay, nullptr);
            waited_ms += kPollDelayMs;
        }
    }

    if (exit_status != nullptr) {
        if (h->aborted) {
            *exit_status = kProcessAbortExitStatus;
        } else if (WIFEXITED(h->wait_status)) {
            *exit_status = WEXITSTATUS(h->wait_status);
        } else if (WIFSIGNALED(h->wait_status)) {
            *exit_status = 128 + WTERMSIG(h->wait_status);
        } else {
            *exit_status = -1;
        }
    }
    if (truncated != nullptr) {
        *truncated = h->truncated;
    }
    if (output_text != nullptr) {
        if (h->output_buffer == nullptr) {
            *output_text = psi_strdup("");
            if (*output_text == nullptr) [[unlikely]] {
                std::free(h);
                return PSI_STATUS_ERROR;
            }
        } else {
            *output_text = h->output_buffer;
            h->output_buffer = nullptr;
        }
    } else {
        std::free(h->output_buffer);
    }
    std::free(h);
    return PSI_STATUS_OK;
}

int psi_process_run_shell(const char *command, char **output_text, int *exit_status, int *truncated,
    psi_process_progress_cb on_chunk, void *userdata, const psi_abort_signal *abort_signal) {
    if (command == nullptr || output_text == nullptr || exit_status == nullptr ||
        truncated == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }

    psi_process_handle *h = nullptr;
    if (psi_process_begin(command, abort_signal, &h) != PSI_STATUS_OK || h == nullptr)
        [[unlikely]] {
        return PSI_STATUS_ERROR;
    }

    for (;;) {
        char *chunk = nullptr;
        size_t chunk_len = 0u;
        const int r = psi_process_poll(h, kPollDelayMs, &chunk, &chunk_len);
        if (r == 1 && chunk != nullptr) {
            if (on_chunk != nullptr) {
                on_chunk(userdata, chunk, chunk_len);
            }
            std::free(chunk);
        }
        if (r == 2 || r < 0) {
            break;
        }
    }

    return psi_process_finish(h, output_text, exit_status, truncated);
}

int psi_process_run_argv(char *const argv[], char **output_text, int *exit_status, int *truncated,
    const psi_abort_signal *abort_signal) {
    if (argv == nullptr || argv[0] == nullptr || output_text == nullptr || exit_status == nullptr ||
        truncated == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }

    psi_process_handle *h = nullptr;
    if (psi_process_begin_argv(argv, abort_signal, &h) != PSI_STATUS_OK || h == nullptr)
        [[unlikely]] {
        return PSI_STATUS_ERROR;
    }

    for (;;) {
        char *chunk = nullptr;
        size_t chunk_len = 0u;
        const int r = psi_process_poll(h, kPollDelayMs, &chunk, &chunk_len);
        if (r == 1 && chunk != nullptr) {
            std::free(chunk);
        }
        if (r == 2 || r < 0) {
            break;
        }
    }

    return psi_process_finish(h, output_text, exit_status, truncated);
}
