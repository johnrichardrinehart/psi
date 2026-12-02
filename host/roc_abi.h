#ifndef PSI_HOST_ROC_ABI_H
#define PSI_HOST_ROC_ABI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    char *bytes;
    size_t len;
    size_t capacity;
} RocStr;

typedef struct {
    void *elements;
    size_t len;
    size_t capacity;
} RocList;

/* Roc runtime memory hooks */
void *roc_alloc(size_t size, unsigned int alignment);
void *roc_realloc(void *ptr, size_t new_size, size_t old_size, unsigned int alignment);
void roc_dealloc(void *ptr, unsigned int alignment);
void roc_panic(void *msg, unsigned int tag_id);
void roc_dbg(void *loc, void *msg);

/* RocStr / RocList helpers */
bool roc_str_is_small(const RocStr *s);
size_t roc_str_len(const RocStr *s);
const char *roc_str_bytes(const RocStr *s);
RocStr roc_str_from_bytes(const char *data, size_t len);
RocStr roc_str_from_cstr(const char *cstr);
char *roc_str_to_cstr(const RocStr *s);
void roc_str_dec(RocStr *s);

RocList roc_list_str_from_argv(int argc, char **argv);
void roc_list_str_dec(RocList *list);

/* Exported Roc platform entrypoints (roc/platform/main.roc) */
extern void roc__main_for_host_1_exposed_generic(int32_t *out, const RocList *args);
extern void roc__path_parent_for_host_1_exposed_generic(RocStr *out, const RocStr *p);
extern void roc__path_join_for_host_1_exposed_generic(
    RocStr *out, const RocStr *base, const RocStr *name);
extern void roc__path_expand_for_host_1_exposed_generic(
    RocStr *out, const RocStr *p, const RocStr *home);
extern void roc__path_resolve_for_host_1_exposed_generic(
    RocStr *out, const RocStr *p, const RocStr *home, const RocStr *cwd);
extern void roc__runtime_version_for_host_1_exposed_generic(RocStr *out, uint8_t dummy);
extern void roc__session_estimate_tokens_for_host_1_exposed_generic(
    uint64_t *out, const RocStr *text);
extern void roc__session_calibrate_tokens_for_host_1_exposed_generic(
    uint64_t *out, uint64_t tokens);
extern void roc__session_role_from_name_for_host_1_exposed_generic(
    uint32_t *out, const RocStr *name);
extern void roc__session_role_name_for_host_1_exposed_generic(RocStr *out, uint32_t role);
extern void roc__session_json_index_for_host_1_exposed_generic(RocStr *out, const RocStr *text);
extern void roc__session_shell_quote_for_host_1_exposed_generic(RocStr *out, const RocStr *text);
extern void roc__text_cell_width_for_host_1_exposed_generic(int32_t *out, uint32_t cp);
extern void roc__text_strip_ansi_for_host_1_exposed_generic(RocStr *out, const RocStr *text);
extern void roc__text_visible_width_for_host_1_exposed_generic(int64_t *out, const RocStr *text);
extern void roc__text_byte_index_for_width_for_host_1_exposed_generic(
    int64_t *out, const RocStr *text, int64_t width, int64_t start, int64_t finish);
extern void roc__text_pad_line_for_host_1_exposed_generic(
    RocStr *out, const RocStr *text, int64_t width);
extern void roc__text_wrap_ansi_for_host_1_exposed_generic(
    RocList *out, const RocStr *text, int64_t width, bool preserve);
extern void roc__tui_escape_complete_for_host_1_exposed_generic(bool *out, const RocStr *seq);
extern void roc__tui_escape_key_for_host_1_exposed_generic(RocStr *out, const RocStr *seq);
extern void roc__tui_format_render_frame_for_host_1_exposed_generic(
    RocStr *out, const RocStr *frame, int64_t row, int64_t col, bool visible);

#endif
