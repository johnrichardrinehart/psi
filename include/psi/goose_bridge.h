#ifndef PSI_GOOSE_BRIDGE_H
#define PSI_GOOSE_BRIDGE_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

#include "goose_psi.h"

extern unsigned char psi_json_null_sentinel;

struct psi_lua_arena;
struct psi_lua_arena *psi_lua_arena_new(void);
void psi_lua_arena_destroy(struct psi_lua_arena *a);
void *psi_lua_arena_alloc(void *ud, void *ptr, size_t osize, size_t nsize);

void psi_c_set_argv(int argc, char **argv);

char *psi_repl_readline(const char *prompt);
void psi_repl_add_history(const char *line);

static inline sl_u8 psi_sl_from_buf(const char *data, size_t len) {
    sl_u8 s;
    s.data = (uint8_t *)(uintptr_t)(data != NULL ? data : "");
    s.len = (int64_t)len;
    return s;
}

static inline sl_u8 psi_sl_from_cstr(const char *cstr) {
    if (cstr == NULL) {
        return psi_sl_from_buf("", 0u);
    }
    return psi_sl_from_buf(cstr, strlen(cstr));
}

#endif
