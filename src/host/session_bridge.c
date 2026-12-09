/* C session API bridge delegating storage to src/goose/session.goose. */

#include <string.h>

#include "psi/goose_bridge.h"
#include "psi/session.h"

const char *psi_message_role_name(enum psi_message_role role) {
    gs_i64 len = 0;
    const uint8_t *p = psi_gs_session_role_name((gs_i32)role, &len);
    /* Role names are NUL-terminated static string literals in Goose. */
    return p != NULL ? (const char *)p : "unknown";
}

void psi_session_init(struct psi_session *session) {
    if (session != NULL) {
        memset(session, 0, sizeof(*session));
    }
    psi_gs_session_reset();
}

void psi_session_free(struct psi_session *session) {
    psi_gs_session_reset();
    if (session != NULL) {
        memset(session, 0, sizeof(*session));
    }
}

int psi_session_append(struct psi_session *session, enum psi_message_role role, const char *text) {
    return psi_session_append_with_data(session, role, text, NULL);
}

int psi_session_append_with_data(struct psi_session *session, enum psi_message_role role,
    const char *text, const char *data_json) {
    if (session == NULL) {
        return PSI_STATUS_ERROR;
    }
    psi_gs_session_append((gs_i32)role, text != NULL ? 1u : 0u, psi_sl_from_cstr(text),
        data_json != NULL ? 1u : 0u, psi_sl_from_cstr(data_json), 0u, 0u);
    session->count = (size_t)psi_gs_session_count();
    return PSI_STATUS_OK;
}

int psi_session_append_with_data_and_estimate(struct psi_session *session,
    enum psi_message_role role, const char *text, const char *data_json, size_t token_estimate) {
    if (session == NULL) {
        return PSI_STATUS_ERROR;
    }
    psi_gs_session_append((gs_i32)role, text != NULL ? 1u : 0u, psi_sl_from_cstr(text),
        data_json != NULL ? 1u : 0u, psi_sl_from_cstr(data_json), 1u, (gs_u64)token_estimate);
    session->count = (size_t)psi_gs_session_count();
    return PSI_STATUS_OK;
}

int psi_session_set_id(struct psi_session *session, const char *id) {
    if (session == NULL) {
        return PSI_STATUS_ERROR;
    }
    psi_gs_session_set_id(id != NULL ? 1u : 0u, psi_sl_from_cstr(id));
    return PSI_STATUS_OK;
}

int psi_session_set_path(struct psi_session *session, const char *path) {
    if (session == NULL) {
        return PSI_STATUS_ERROR;
    }
    psi_gs_session_set_path(path != NULL ? 1u : 0u, psi_sl_from_cstr(path));
    return PSI_STATUS_OK;
}

int psi_session_set_parent_id(struct psi_session *session, const char *parent_id) {
    if (session == NULL) {
        return PSI_STATUS_ERROR;
    }
    psi_gs_session_set_parent_id(parent_id != NULL ? 1u : 0u, psi_sl_from_cstr(parent_id));
    return PSI_STATUS_OK;
}

int psi_session_clear(struct psi_session *session) {
    if (session == NULL) {
        return PSI_STATUS_ERROR;
    }
    psi_gs_session_clear();
    session->count = 0u;
    return PSI_STATUS_OK;
}

enum psi_message_role psi_session_role_from_name(const char *role_name) {
    if (role_name == NULL) {
        return PSI_MESSAGE_CUSTOM;
    }
    return (enum psi_message_role)psi_gs_session_role_from_name(psi_sl_from_cstr(role_name));
}

size_t psi_session_token_estimate_from(const struct psi_session *session, size_t start_index) {
    if (session == NULL) {
        return 0u;
    }
    return (size_t)psi_gs_session_token_estimate_from((gs_i64)start_index);
}

size_t psi_session_keep_recent_by_tokens(const struct psi_session *session, size_t target_tokens) {
    if (session == NULL) {
        return 0u;
    }
    return (size_t)psi_gs_session_keep_recent_by_tokens((gs_u64)target_tokens);
}
