#pragma once

#include <cstddef>

struct psi_embedded_data {
    const char *name;
    const unsigned char *data;
    size_t len;
    int is_bytecode;
};

/* Precompiled Lua 5.5 bytecode modules (sorted by name, alignas(8) buffers). */
extern const psi_embedded_data psi_embedded_lua_bytecode_table[];
extern const size_t psi_embedded_lua_bytecode_count;

/* Raw Lua sources kept in cold rodata strictly for psi.embedded_source(). */
extern const psi_embedded_data psi_embedded_lua_table[];
extern const size_t psi_embedded_lua_count;

/* Documentation files kept in cold rodata for psi.embedded_doc(). */
extern const psi_embedded_data psi_embedded_docs_table[];
extern const size_t psi_embedded_docs_count;

/* Optional embedded CA bundle populated when EMBED_CA_FILE is set. */
extern const psi_embedded_data psi_embedded_ca_table[];
extern const size_t psi_embedded_ca_count;
