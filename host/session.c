/* Session + message storage backed by Roc pure helpers for token estimation,
 * calibration, and role mapping. */

#include "roc_abi.h"

#include <stdlib.h>
#include <string.h>
#include "psi/common.h"
#include "psi/message.h"
#include "psi/session.h"

static size_t psi_estimate_tokens(const char *text) {
    if (text == NULL || text[0] == '\0') {
        return 0u;
    }
    RocStr s = roc_str_from_cstr(text);
    uint64_t est = 0;
    roc__session_estimate_tokens_for_host_1_exposed_generic(&est, &s);
    return (size_t)est;
}

static size_t psi_calibrate_tokens(size_t pi_tokens) {
    uint64_t out = 0;
    roc__session_calibrate_tokens_for_host_1_exposed_generic(&out, (uint64_t)pi_tokens);
    return (size_t)out;
}

void psi_message_init(struct psi_message *message, enum psi_message_role role, const char *text) {
    psi_message_init_with_data(message, role, text, NULL);
}

void psi_message_init_with_data(struct psi_message *message, enum psi_message_role role,
    const char *text, const char *data_json) {
    psi_message_init_with_data_and_estimate(
        message, role, text, data_json, psi_calibrate_tokens(psi_estimate_tokens(text)));
}

void psi_message_init_with_data_and_estimate(struct psi_message *message,
    enum psi_message_role role, const char *text, const char *data_json, size_t token_estimate) {
    if (message == NULL) {
        return;
    }
    message->role = role;
    message->text = text != NULL ? psi_strdup(text) : NULL;
    message->data_json = data_json != NULL ? psi_strdup(data_json) : NULL;
    message->token_estimate = token_estimate;
}

void psi_message_free(struct psi_message *message) {
    if (message == NULL) {
        return;
    }
    free(message->text);
    free(message->data_json);
    message->text = NULL;
    message->data_json = NULL;
    message->token_estimate = 0u;
}

const char *psi_message_role_name(enum psi_message_role role) {
    RocStr out;
    roc__session_role_name_for_host_1_exposed_generic(&out, (uint32_t)role);
    const char *bytes = roc_str_bytes(&out);
    size_t len = roc_str_len(&out);
    const char *result = "unknown";
    if (len == 4 && memcmp(bytes, "user", 4) == 0) {
        result = "user";
    } else if (len == 9 && memcmp(bytes, "assistant", 9) == 0) {
        result = "assistant";
    } else if (len == 9 && memcmp(bytes, "tool-call", 9) == 0) {
        result = "tool-call";
    } else if (len == 11 && memcmp(bytes, "tool-result", 11) == 0) {
        result = "tool-result";
    } else if (len == 6 && memcmp(bytes, "custom", 6) == 0) {
        result = "custom";
    } else if (len == 14 && memcmp(bytes, "branch-summary", 14) == 0) {
        result = "branch-summary";
    } else if (len == 18 && memcmp(bytes, "compaction-summary", 18) == 0) {
        result = "compaction-summary";
    }
    roc_str_dec(&out);
    return result;
}

static int psi_session_clear_messages(struct psi_session *session) {
    for (size_t index = 0u; index < session->count; index++) {
        psi_message_free(&session->messages[index]);
    }
    free(session->messages);
    free(session->token_prefix);
    session->messages = NULL;
    session->token_prefix = NULL;
    session->count = 0u;
    session->capacity = 0u;
    return PSI_STATUS_OK;
}

static int psi_session_set_string(char **dst, const char *value) {
    if (value == NULL) {
        free(*dst);
        *dst = NULL;
        return PSI_STATUS_OK;
    }
    char *copy = psi_strdup(value);
    if (copy == NULL) {
        return PSI_STATUS_ERROR;
    }
    free(*dst);
    *dst = copy;
    return PSI_STATUS_OK;
}

void psi_session_init(struct psi_session *session) {
    if (session == NULL) {
        return;
    }
    memset(session, 0, sizeof(*session));
}

void psi_session_free(struct psi_session *session) {
    if (session == NULL) {
        return;
    }
    psi_session_clear_messages(session);
    free(session->id);
    free(session->path);
    free(session->parent_id);
    session->id = NULL;
    session->path = NULL;
    session->parent_id = NULL;
}

int psi_session_append(struct psi_session *session, enum psi_message_role role, const char *text) {
    return psi_session_append_with_data(session, role, text, NULL);
}

int psi_session_append_with_data(struct psi_session *session, enum psi_message_role role,
    const char *text, const char *data_json) {
    return psi_session_append_with_data_and_estimate(
        session, role, text, data_json, psi_calibrate_tokens(psi_estimate_tokens(text)));
}

int psi_session_append_with_data_and_estimate(struct psi_session *session,
    enum psi_message_role role, const char *text, const char *data_json, size_t token_estimate) {
    if (session == NULL) {
        return PSI_STATUS_ERROR;
    }
    if (session->count == session->capacity) {
        size_t max_messages = (size_t)-1 / sizeof(struct psi_message);
        size_t max_prefixes = ((size_t)-1 / sizeof(size_t)) - 1u;
        size_t new_capacity;
        if (session->capacity == 0u) {
            new_capacity = 8u;
        } else {
            if (session->capacity > max_messages / 2u || session->capacity > max_prefixes / 2u) {
                return PSI_STATUS_ERROR;
            }
            new_capacity = session->capacity * 2u;
        }
        if (new_capacity > max_messages || new_capacity > max_prefixes) {
            return PSI_STATUS_ERROR;
        }
        struct psi_message *new_messages =
            (struct psi_message *)malloc(new_capacity * sizeof(*new_messages));
        if (new_messages == NULL) {
            return PSI_STATUS_ERROR;
        }
        size_t *new_prefix = (size_t *)malloc((new_capacity + 1u) * sizeof(*new_prefix));
        if (new_prefix == NULL) {
            free(new_messages);
            return PSI_STATUS_ERROR;
        }
        if (session->count > 0u) {
            memcpy(new_messages, session->messages, session->count * sizeof(*new_messages));
            memcpy(new_prefix, session->token_prefix, (session->count + 1u) * sizeof(*new_prefix));
        } else {
            new_prefix[0] = 0u;
        }
        free(session->messages);
        free(session->token_prefix);
        session->messages = new_messages;
        session->token_prefix = new_prefix;
        session->capacity = new_capacity;
    }

    psi_message_init_with_data_and_estimate(
        &session->messages[session->count], role, text, data_json, token_estimate);
    if ((text != NULL && session->messages[session->count].text == NULL) ||
        (data_json != NULL && session->messages[session->count].data_json == NULL)) {
        psi_message_free(&session->messages[session->count]);
        return PSI_STATUS_ERROR;
    }
    session->token_prefix[session->count + 1u] =
        session->token_prefix[session->count] + session->messages[session->count].token_estimate;
    session->count++;
    return PSI_STATUS_OK;
}

int psi_session_set_id(struct psi_session *session, const char *id) {
    return session != NULL ? psi_session_set_string(&session->id, id) : PSI_STATUS_ERROR;
}

int psi_session_set_path(struct psi_session *session, const char *path) {
    return session != NULL ? psi_session_set_string(&session->path, path) : PSI_STATUS_ERROR;
}

int psi_session_set_parent_id(struct psi_session *session, const char *parent_id) {
    return session != NULL ? psi_session_set_string(&session->parent_id, parent_id) :
                             PSI_STATUS_ERROR;
}

int psi_session_clear(struct psi_session *session) {
    return session != NULL ? psi_session_clear_messages(session) : PSI_STATUS_ERROR;
}

enum psi_message_role psi_session_role_from_name(const char *role_name) {
    if (role_name == NULL) {
        return PSI_MESSAGE_CUSTOM;
    }
    RocStr s = roc_str_from_cstr(role_name);
    uint32_t role = (uint32_t)PSI_MESSAGE_CUSTOM;
    roc__session_role_from_name_for_host_1_exposed_generic(&role, &s);
    return (enum psi_message_role)role;
}

size_t psi_session_token_estimate_from(const struct psi_session *session, size_t start_index) {
    if (session == NULL || session->count == 0u || session->token_prefix == NULL) {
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

size_t psi_session_keep_recent_by_tokens(const struct psi_session *session, size_t target_tokens) {
    if (session == NULL || session->count == 0u || session->token_prefix == NULL) {
        return 0u;
    }
    size_t total = session->token_prefix[session->count];
    if (target_tokens >= total) {
        return session->count;
    }
    size_t threshold = total - target_tokens;
    size_t lo = 0u;
    size_t hi = session->count;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2u;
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
