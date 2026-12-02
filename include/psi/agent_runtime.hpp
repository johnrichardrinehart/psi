#pragma once

#include "psi/common.hpp"

struct psi_agent_observer {
    void *userdata = nullptr;
    void (*on_assistant_text_delta)(void *userdata, const char *text) = nullptr;
    void (*on_tool_call)(void *userdata, const char *tool_call_id, const char *tool_name,
        const char *input_json) = nullptr;
    void (*on_tool_result)(void *userdata, const char *tool_call_id, const char *tool_name,
        const char *output_json) = nullptr;
    void (*on_tool_progress)(
        void *userdata, const char *tool_call_id, const char *chunk, size_t len) = nullptr;
    void (*on_thinking_delta)(void *userdata, const char *text) = nullptr;
    void (*on_tool_call_delta)(
        void *userdata, const char *tool_call_id, const char *partial_json) = nullptr;
    void (*on_turn_start)(void *userdata) = nullptr;
    void (*on_turn_end)(void *userdata) = nullptr;
};
