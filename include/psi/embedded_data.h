#ifndef PSI_EMBEDDED_DATA_H
#define PSI_EMBEDDED_DATA_H

#include <stddef.h>

/* Uncompressed or precompiled Lua 5.5 bytecode asset embedded in .rodata.
 * Entries in each table are sorted lexicographically by name for O(log N) lookup. */
struct psi_embedded_data {
    const char *name;
    const unsigned char *data;
    size_t len;
    int is_bytecode;
};

/* Precompiled Lua 5.5 bytecode modules (alignas(8) for zero-copy "B" mode). */
extern const struct psi_embedded_data psi_embedded_lua_bytecode_table[];
extern const size_t psi_embedded_lua_bytecode_count;

/* Raw Lua sources (stored in .rodata.psi_cold for psi.embedded_source). */
extern const struct psi_embedded_data psi_embedded_lua_table[];
extern const size_t psi_embedded_lua_count;

/* Documentation, keyed by source-relative path. */
extern const struct psi_embedded_data psi_embedded_docs_table[];
extern const size_t psi_embedded_docs_count;

/* Optional CA bundle, populated when EMBED_CA_FILE is set. */
extern const struct psi_embedded_data psi_embedded_ca_table[];
extern const size_t psi_embedded_ca_count;

#endif
