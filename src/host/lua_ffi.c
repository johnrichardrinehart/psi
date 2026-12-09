/* Non-longjmping Lua 5.5 + C runtime FFI helpers called by Goose extern fns. */

#include <lauxlib.h>
#include <lua.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "psi/goose_bridge.h"

unsigned char psi_json_null_sentinel = 0;

static int g_argc = 0;
static char **g_argv = NULL;

void psi_c_set_argv(int argc, char **argv) {
    g_argc = argc;
    g_argv = argv;
}

uint64_t psi_c_argv_ptr(int32_t idx) {
    if (g_argv == NULL || idx < 0 || idx >= g_argc || g_argv[idx] == NULL) {
        return 0u;
    }
    return (uint64_t)(uintptr_t)g_argv[idx];
}

static inline lua_State *to_L(uint64_t handle) {
    return (lua_State *)(uintptr_t)handle;
}

void psi_lua_push_table_line(uint64_t Lh, int32_t table_idx, int64_t row_idx, sl_u8 data) {
    lua_State *L = to_L(Lh);
    lua_pushlstring(
        L, data.data != NULL ? (const char *)data.data : "", data.len > 0 ? (size_t)data.len : 0u);
    lua_rawseti(L, (int)table_idx, (lua_Integer)row_idx);
}

int32_t psi_lua_absindex(uint64_t Lh, int32_t idx) {
    return (int32_t)lua_absindex(to_L(Lh), (int)idx);
}

int32_t psi_lua_gettop(uint64_t Lh) {
    return (int32_t)lua_gettop(to_L(Lh));
}

void psi_lua_settop(uint64_t Lh, int32_t idx) {
    lua_settop(to_L(Lh), (int)idx);
}

void psi_lua_pop(uint64_t Lh, int32_t n) {
    lua_pop(to_L(Lh), (int)n);
}

int32_t psi_lua_type(uint64_t Lh, int32_t idx) {
    return (int32_t)lua_type(to_L(Lh), (int)idx);
}

int32_t psi_lua_checkstack(uint64_t Lh, int32_t extra) {
    return (int32_t)lua_checkstack(to_L(Lh), (int)extra);
}

int32_t psi_lua_toboolean(uint64_t Lh, int32_t idx) {
    return (int32_t)lua_toboolean(to_L(Lh), (int)idx);
}

int32_t psi_lua_isinteger(uint64_t Lh, int32_t idx) {
    return (int32_t)lua_isinteger(to_L(Lh), (int)idx);
}

int64_t psi_lua_tointeger(uint64_t Lh, int32_t idx) {
    return (int64_t)lua_tointeger(to_L(Lh), (int)idx);
}

double psi_lua_tonumber(uint64_t Lh, int32_t idx) {
    return (double)lua_tonumber(to_L(Lh), (int)idx);
}

uint64_t psi_lua_tolstring_ptr(uint64_t Lh, int32_t idx, r_i64 out_len) {
    size_t len = 0u;
    const char *s = lua_tolstring(to_L(Lh), (int)idx, &len);
    if (s == NULL) {
        *out_len = 0;
        return 0u;
    }
    *out_len = (int64_t)len;
    return (uint64_t)(uintptr_t)s;
}

int64_t psi_lua_rawlen(uint64_t Lh, int32_t idx) {
    return (int64_t)lua_rawlen(to_L(Lh), (int)idx);
}

int32_t psi_lua_rawgeti(uint64_t Lh, int32_t idx, int64_t n) {
    return (int32_t)lua_rawgeti(to_L(Lh), (int)idx, (lua_Integer)n);
}

void psi_lua_rawseti(uint64_t Lh, int32_t idx, int64_t n) {
    lua_rawseti(to_L(Lh), (int)idx, (lua_Integer)n);
}

void psi_lua_rawset(uint64_t Lh, int32_t idx) {
    lua_rawset(to_L(Lh), (int)idx);
}

int32_t psi_lua_rawget(uint64_t Lh, int32_t idx) {
    return (int32_t)lua_rawget(to_L(Lh), (int)idx);
}

void psi_lua_pushnil(uint64_t Lh) {
    lua_pushnil(to_L(Lh));
}

void psi_lua_pushboolean(uint64_t Lh, int32_t b) {
    lua_pushboolean(to_L(Lh), (int)b);
}

void psi_lua_pushinteger(uint64_t Lh, int64_t v) {
    lua_pushinteger(to_L(Lh), (lua_Integer)v);
}

void psi_lua_pushnumber(uint64_t Lh, double v) {
    lua_pushnumber(to_L(Lh), (lua_Number)v);
}

void psi_lua_pushlstring(uint64_t Lh, sl_u8 s) {
    lua_pushlstring(
        to_L(Lh), s.data != NULL ? (const char *)s.data : "", s.len > 0 ? (size_t)s.len : 0u);
}

void psi_lua_pushvalue(uint64_t Lh, int32_t idx) {
    lua_pushvalue(to_L(Lh), (int)idx);
}

void psi_lua_push_json_null(uint64_t Lh) {
    lua_pushlightuserdata(to_L(Lh), (void *)&psi_json_null_sentinel);
}

void psi_lua_newtable(uint64_t Lh) {
    lua_newtable(to_L(Lh));
}

int32_t psi_lua_next(uint64_t Lh, int32_t idx) {
    return (int32_t)lua_next(to_L(Lh), (int)idx);
}

int32_t psi_lua_getmetatable(uint64_t Lh, int32_t idx) {
    return (int32_t)lua_getmetatable(to_L(Lh), (int)idx);
}

int32_t psi_lua_setmetatable(uint64_t Lh, int32_t idx) {
    return (int32_t)lua_setmetatable(to_L(Lh), (int)idx);
}

int32_t psi_lua_getfield(uint64_t Lh, int32_t idx, sl_u8 name) {
    char buf[64];
    size_t n = (name.len > 0 && (size_t)name.len < sizeof(buf)) ? (size_t)name.len : 0u;
    if (name.data == NULL || n == 0u) {
        lua_pushnil(to_L(Lh));
        return LUA_TNIL;
    }
    memcpy(buf, name.data, n);
    buf[n] = '\0';
    return (int32_t)lua_getfield(to_L(Lh), (int)idx, buf);
}

void psi_lua_setfield(uint64_t Lh, int32_t idx, sl_u8 name) {
    char buf[64];
    size_t n = (name.len > 0 && (size_t)name.len < sizeof(buf)) ? (size_t)name.len : 0u;
    if (name.data == NULL || n == 0u) {
        lua_pop(to_L(Lh), 1);
        return;
    }
    memcpy(buf, name.data, n);
    buf[n] = '\0';
    lua_setfield(to_L(Lh), (int)idx, buf);
}

void psi_lua_mark_array(uint64_t Lh) {
    lua_State *L = to_L(Lh);
    lua_newtable(L);
    lua_pushlstring(L, "array", 5u);
    lua_setfield(L, -2, "__jsontype");
    lua_setmetatable(L, -2);
}

static char g_f64_buf[64];

uint64_t psi_c_format_f64_ptr(double val, r_i64 out_len) {
    if (!isfinite(val)) {
        memcpy(g_f64_buf, "null", 4u);
        *out_len = 4;
        return (uint64_t)(uintptr_t)g_f64_buf;
    }
    int n = 0;
    if (val == trunc(val) && fabs(val) < 9007199254740992.0) {
        long long iv = (long long)val;
        n = snprintf(g_f64_buf, sizeof(g_f64_buf), "%lld", iv);
    } else {
        n = snprintf(g_f64_buf, sizeof(g_f64_buf), "%.15g", val);
        if (n < 0 || (size_t)n >= sizeof(g_f64_buf) || strtod(g_f64_buf, NULL) != val) {
            n = snprintf(g_f64_buf, sizeof(g_f64_buf), "%.17g", val);
        }
    }
    if (n < 0 || (size_t)n >= sizeof(g_f64_buf)) {
        g_f64_buf[0] = '0';
        *out_len = 1;
    } else {
        *out_len = (int64_t)n;
    }
    return (uint64_t)(uintptr_t)g_f64_buf;
}

uint8_t psi_c_parse_f64(sl_u8 s, r_f64 out) {
    char stack_buf[128];
    char *buf = stack_buf;
    if (s.data == NULL || s.len <= 0) {
        return 0u;
    }
    if ((size_t)s.len >= sizeof(stack_buf)) {
        buf = (char *)malloc((size_t)s.len + 1u);
        if (buf == NULL) {
            return 0u;
        }
    }
    memcpy(buf, s.data, (size_t)s.len);
    buf[s.len] = '\0';
    char *end = NULL;
    double d = strtod(buf, &end);
    int ok = (end == buf + s.len) && !isnan(d);
    if (buf != stack_buf) {
        free(buf);
    }
    if (!ok) {
        return 0u;
    }
    *out = d;
    return 1u;
}
