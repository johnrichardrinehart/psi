#ifndef PSI_HOST_TEXT_FAST_H
#define PSI_HOST_TEXT_FAST_H

#include <lua.h>
#include <stddef.h>

int psi_fast_strip_ansi(lua_State *L, const char *text, size_t len);
int psi_fast_visible_width(const char *text, size_t len);
size_t psi_fast_byte_index_for_width(
    const char *text, size_t len, int width, size_t start, size_t finish);
int psi_fast_pad_line(lua_State *L, const char *text, size_t len, int width);
int psi_fast_wrap_ansi(
    lua_State *L, const char *text, size_t len, int width, int preserve_whitespace);

#endif
