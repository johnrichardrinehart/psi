#pragma once

#include "psi/common.hpp"

enum psi_message_role {
    PSI_MESSAGE_USER = 0,
    PSI_MESSAGE_ASSISTANT = 1,
    PSI_MESSAGE_TOOL_CALL = 2,
    PSI_MESSAGE_TOOL_RESULT = 3,
    PSI_MESSAGE_CUSTOM = 4,
    PSI_MESSAGE_BRANCH_SUMMARY = 5,
    PSI_MESSAGE_COMPACTION_SUMMARY = 6
};

struct psi_message {
    psi_message_role role = PSI_MESSAGE_USER;
    char *text = nullptr;
    char *data_json = nullptr;
    size_t token_estimate = 0;
};

void psi_message_init(psi_message *message, psi_message_role role, const char *text);
void psi_message_init_with_data(
    psi_message *message, psi_message_role role, const char *text, const char *data_json);
void psi_message_init_with_data_and_estimate(psi_message *message, psi_message_role role,
    const char *text, const char *data_json, size_t token_estimate);
void psi_message_free(psi_message *message);
const char *psi_message_role_name(psi_message_role role);
