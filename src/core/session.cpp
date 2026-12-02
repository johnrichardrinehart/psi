#include "psi/session.hpp"

#include <cstdlib>
#include <cstring>
#include <limits>
#include <string_view>

#include "psi/common.hpp"
#include "psi/message.hpp"

namespace {

size_t estimate_tokens(const char *text) noexcept {
    if (text == nullptr || text[0] == '\0') {
        return 0u;
    }
    const size_t len = std::strlen(text);
    return (len + 3u) / 4u;
}

size_t calibrate_tokens(size_t pi_tokens) noexcept {
    constexpr size_t kMax = std::numeric_limits<size_t>::max();
    if (pi_tokens > (kMax - 199u) / 221u) [[unlikely]] {
        return kMax;
    }
    return (221u * pi_tokens + 199u) / 200u;
}

int clear_messages(psi_session *session) noexcept {
    for (size_t i = 0u; i < session->count; ++i) {
        psi_message_free(&session->messages[i]);
    }
    std::free(session->messages);
    std::free(session->token_prefix);
    session->messages = nullptr;
    session->token_prefix = nullptr;
    session->count = 0u;
    session->capacity = 0u;
    return PSI_STATUS_OK;
}

int set_string(char **dst, const char *value) noexcept {
    if (value == nullptr) {
        std::free(*dst);
        *dst = nullptr;
        return PSI_STATUS_OK;
    }
    char *copy = psi_strdup(value);
    if (copy == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    std::free(*dst);
    *dst = copy;
    return PSI_STATUS_OK;
}

} // namespace

void psi_message_init(psi_message *message, psi_message_role role, const char *text) {
    psi_message_init_with_data(message, role, text, nullptr);
}

void psi_message_init_with_data(
    psi_message *message, psi_message_role role, const char *text, const char *data_json) {
    psi_message_init_with_data_and_estimate(
        message, role, text, data_json, calibrate_tokens(estimate_tokens(text)));
}

void psi_message_init_with_data_and_estimate(psi_message *message, psi_message_role role,
    const char *text, const char *data_json, size_t token_estimate) {
    if (message == nullptr) [[unlikely]] {
        return;
    }
    message->role = role;
    message->text = text != nullptr ? psi_strdup(text) : nullptr;
    message->data_json = data_json != nullptr ? psi_strdup(data_json) : nullptr;
    message->token_estimate = token_estimate;
}

void psi_message_free(psi_message *message) {
    if (message == nullptr) [[unlikely]] {
        return;
    }
    std::free(message->text);
    std::free(message->data_json);
    message->text = nullptr;
    message->data_json = nullptr;
    message->token_estimate = 0u;
}

const char *psi_message_role_name(psi_message_role role) {
    switch (role) {
    case PSI_MESSAGE_USER:
        return "user";
    case PSI_MESSAGE_ASSISTANT:
        return "assistant";
    case PSI_MESSAGE_TOOL_CALL:
        return "tool-call";
    case PSI_MESSAGE_TOOL_RESULT:
        return "tool-result";
    case PSI_MESSAGE_CUSTOM:
        return "custom";
    case PSI_MESSAGE_BRANCH_SUMMARY:
        return "branch-summary";
    case PSI_MESSAGE_COMPACTION_SUMMARY:
        return "compaction-summary";
    default:
        return "unknown";
    }
}

void psi_session_init(psi_session *session) {
    if (session == nullptr) [[unlikely]] {
        return;
    }
    *session = psi_session{};
}

void psi_session_free(psi_session *session) {
    if (session == nullptr) [[unlikely]] {
        return;
    }
    clear_messages(session);
    std::free(session->id);
    std::free(session->path);
    std::free(session->parent_id);
    session->id = nullptr;
    session->path = nullptr;
    session->parent_id = nullptr;
}

int psi_session_append(psi_session *session, psi_message_role role, const char *text) {
    return psi_session_append_with_data(session, role, text, nullptr);
}

int psi_session_append_with_data(
    psi_session *session, psi_message_role role, const char *text, const char *data_json) {
    return psi_session_append_with_data_and_estimate(
        session, role, text, data_json, calibrate_tokens(estimate_tokens(text)));
}

int psi_session_append_with_data_and_estimate(psi_session *session, psi_message_role role,
    const char *text, const char *data_json, size_t token_estimate) {
    if (session == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }

    if (session->count == session->capacity) {
        constexpr size_t kMaxMessages = std::numeric_limits<size_t>::max() / sizeof(psi_message);
        constexpr size_t kMaxPrefixes = (std::numeric_limits<size_t>::max() / sizeof(size_t)) - 1u;
        size_t new_capacity = 0u;
        if (session->capacity == 0u) {
            new_capacity = 8u;
        } else {
            if (session->capacity > kMaxMessages / 2u || session->capacity > kMaxPrefixes / 2u)
                [[unlikely]] {
                return PSI_STATUS_ERROR;
            }
            new_capacity = session->capacity * 2u;
        }
        if (new_capacity > kMaxMessages || new_capacity > kMaxPrefixes) [[unlikely]] {
            return PSI_STATUS_ERROR;
        }

        auto *new_messages =
            static_cast<psi_message *>(std::malloc(new_capacity * sizeof(psi_message)));
        if (new_messages == nullptr) [[unlikely]] {
            return PSI_STATUS_ERROR;
        }
        auto *new_prefix = static_cast<size_t *>(std::malloc((new_capacity + 1u) * sizeof(size_t)));
        if (new_prefix == nullptr) [[unlikely]] {
            std::free(new_messages);
            return PSI_STATUS_ERROR;
        }

        if (session->count > 0u) {
            std::memcpy(new_messages, session->messages, session->count * sizeof(*new_messages));
            std::memcpy(
                new_prefix, session->token_prefix, (session->count + 1u) * sizeof(*new_prefix));
        } else {
            new_prefix[0] = 0u;
        }

        std::free(session->messages);
        std::free(session->token_prefix);
        session->messages = new_messages;
        session->token_prefix = new_prefix;
        session->capacity = new_capacity;
    }

    psi_message_init_with_data_and_estimate(
        &session->messages[session->count], role, text, data_json, token_estimate);
    if ((text != nullptr && session->messages[session->count].text == nullptr) ||
        (data_json != nullptr && session->messages[session->count].data_json == nullptr))
        [[unlikely]] {
        psi_message_free(&session->messages[session->count]);
        return PSI_STATUS_ERROR;
    }

    session->token_prefix[session->count + 1u] =
        session->token_prefix[session->count] + session->messages[session->count].token_estimate;
    session->count++;
    return PSI_STATUS_OK;
}

int psi_session_set_id(psi_session *session, const char *id) {
    if (session == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    return set_string(&session->id, id);
}

int psi_session_set_path(psi_session *session, const char *path) {
    if (session == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    return set_string(&session->path, path);
}

int psi_session_set_parent_id(psi_session *session, const char *parent_id) {
    if (session == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    return set_string(&session->parent_id, parent_id);
}

int psi_session_clear(psi_session *session) {
    if (session == nullptr) [[unlikely]] {
        return PSI_STATUS_ERROR;
    }
    return clear_messages(session);
}

psi_message_role psi_session_role_from_name(const char *role_name) {
    if (role_name == nullptr) {
        return PSI_MESSAGE_CUSTOM;
    }
    const std::string_view sv(role_name);
    if (sv == "user") {
        return PSI_MESSAGE_USER;
    }
    if (sv == "assistant") {
        return PSI_MESSAGE_ASSISTANT;
    }
    if (sv == "tool-call") {
        return PSI_MESSAGE_TOOL_CALL;
    }
    if (sv == "tool-result") {
        return PSI_MESSAGE_TOOL_RESULT;
    }
    if (sv == "branch-summary") {
        return PSI_MESSAGE_BRANCH_SUMMARY;
    }
    if (sv == "compaction-summary") {
        return PSI_MESSAGE_COMPACTION_SUMMARY;
    }
    return PSI_MESSAGE_CUSTOM;
}

size_t psi_session_token_estimate_from(const psi_session *session, size_t start_index) {
    if (session == nullptr || session->count == 0u || session->token_prefix == nullptr) {
        return 0u;
    }
    if (start_index < 1u) {
        start_index = 1u;
    }
    if (start_index > session->count) {
        return 0u;
    }
    return session->token_prefix[session->count] - session->token_prefix[start_index - 1u];
}

size_t psi_session_keep_recent_by_tokens(const psi_session *session, size_t target_tokens) {
    if (session == nullptr || session->count == 0u || session->token_prefix == nullptr) {
        return 0u;
    }
    const size_t total = session->token_prefix[session->count];
    if (target_tokens >= total) {
        return session->count;
    }

    const size_t threshold = total - target_tokens;
    size_t lo = 0u;
    size_t hi = session->count;
    while (lo < hi) {
        const size_t mid = lo + (hi - lo) / 2u;
        if (session->token_prefix[mid] < threshold) {
            lo = mid + 1u;
        } else {
            hi = mid;
        }
    }

    size_t start = lo + 1u;
    if (start > session->count) {
        start = session->count;
    }
    return session->count - start + 1u;
}
