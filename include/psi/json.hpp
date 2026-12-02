#pragma once

#include <lua.hpp>

namespace psi::json {

/* Unique sentinel address pushed as lightuserdata for psi.json_null. */
extern char null_sentinel;

/* Attach __jsontype = "array" metatable to the table at top of stack. */
void mark_array(lua_State *L);

/* Lua C functions for psi.json_encode, psi.json_decode, and psi._json_session_index. */
int lfn_encode(lua_State *L);
int lfn_decode(lua_State *L);
int lfn_session_index(lua_State *L);

} // namespace psi::json
