#pragma once

#include "psi/message.hpp"

struct psi_session {
    psi_message *messages = nullptr;
    size_t *token_prefix = nullptr;
    size_t count = 0;
    size_t capacity = 0;
    char *id = nullptr;
    char *path = nullptr;
    char *parent_id = nullptr;
};

void psi_session_init(psi_session *session);
void psi_session_free(psi_session *session);
int psi_session_append(psi_session *session, psi_message_role role, const char *text);
int psi_session_append_with_data(
    psi_session *session, psi_message_role role, const char *text, const char *data_json);
int psi_session_append_with_data_and_estimate(psi_session *session, psi_message_role role,
    const char *text, const char *data_json, size_t token_estimate);
int psi_session_set_id(psi_session *session, const char *id);
int psi_session_set_path(psi_session *session, const char *path);
int psi_session_set_parent_id(psi_session *session, const char *parent_id);
int psi_session_clear(psi_session *session);
psi_message_role psi_session_role_from_name(const char *role_name);
size_t psi_session_token_estimate_from(const psi_session *session, size_t start_index);
size_t psi_session_keep_recent_by_tokens(const psi_session *session, size_t target_tokens);
