#pragma once

#include "psi/common.hpp"

struct psi_session;
struct psi_vm;
struct psi_agent_observer;
struct psi_abort_signal;

struct psi_host_usage {
    long input = 0;
    long output = 0;
    long cache_read = 0;
    long cache_write = 0;
    long total = 0;
    long context_window = 0;
};

using psi_host_tick_fn = void (*)(void *userdata);

struct psi_host_context {
    psi_session *session = nullptr;
    psi_vm *vm = nullptr;
    psi_agent_observer *active_observer = nullptr;
    const char *active_tool_id = nullptr;
    psi_abort_signal *abort_signal = nullptr;
    psi_host_usage usage{};
    psi_host_tick_fn tick_hook = nullptr;
    void *tick_userdata = nullptr;
};
