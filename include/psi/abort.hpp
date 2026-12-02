#pragma once

#include <csignal>

#include "psi/common.hpp"

struct psi_abort_signal {
    volatile sig_atomic_t flag = 0;
};

inline void psi_abort_signal_init(psi_abort_signal *s) noexcept {
    if (s != nullptr) {
        s->flag = 0;
    }
}

inline void psi_abort_signal_trigger(psi_abort_signal *s) noexcept {
    if (s != nullptr) {
        s->flag = 1;
    }
}

inline int psi_abort_signal_is_triggered(const psi_abort_signal *s) noexcept {
    return (s != nullptr && s->flag != 0) ? 1 : 0;
}

inline void psi_abort_signal_reset(psi_abort_signal *s) noexcept {
    if (s != nullptr) {
        s->flag = 0;
    }
}
