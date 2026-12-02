pub const c = @cImport({
    @cInclude("sys/stat.h");
    @cInclude("lua.h");
    @cInclude("lauxlib.h");
    @cInclude("lualib.h");
    @cInclude("curl/curl.h");
    @cInclude("ghostty/vt.h");
});

pub const State = c.lua_State;
pub const Integer = c.lua_Integer;
pub const Number = c.lua_Number;
pub const CFunction = c.lua_CFunction;

pub const OK = c.LUA_OK;
pub const MULTRET = c.LUA_MULTRET;
pub const REGISTRYINDEX = c.LUA_REGISTRYINDEX;
pub const MININTEGER = c.LUA_MININTEGER;
pub const MAXINTEGER = c.LUA_MAXINTEGER;
pub const EXTRASPACE = c.LUA_EXTRASPACE;

pub const TNIL = c.LUA_TNIL;
pub const TBOOLEAN = c.LUA_TBOOLEAN;
pub const TLIGHTUSERDATA = c.LUA_TLIGHTUSERDATA;
pub const TNUMBER = c.LUA_TNUMBER;
pub const TSTRING = c.LUA_TSTRING;
pub const TTABLE = c.LUA_TTABLE;
pub const TFUNCTION = c.LUA_TFUNCTION;
pub const TUSERDATA = c.LUA_TUSERDATA;
pub const TTHREAD = c.LUA_TTHREAD;

pub inline fn openLibs(L: *State) void {
    c.luaL_openselectedlibs(L, ~@as(c_int, 0), 0);
}

pub inline fn pop(L: *State, n: c_int) void {
    c.lua_settop(L, -n - 1);
}

pub inline fn newtable(L: *State) void {
    c.lua_createtable(L, 0, 0);
}

pub inline fn isNil(L: *State, idx: c_int) bool {
    return c.lua_type(L, idx) == TNIL;
}

pub inline fn isTable(L: *State, idx: c_int) bool {
    return c.lua_type(L, idx) == TTABLE;
}

pub inline fn isString(L: *State, idx: c_int) bool {
    return c.lua_type(L, idx) == TSTRING;
}

pub inline fn isFunction(L: *State, idx: c_int) bool {
    return c.lua_type(L, idx) == TFUNCTION;
}

pub inline fn pushCFunction(L: *State, f: CFunction) void {
    c.lua_pushcclosure(L, f, 0);
}

pub inline fn toString(L: *State, idx: c_int) ?[*:0]const u8 {
    return c.lua_tolstring(L, idx, null);
}

pub inline fn toLString(L: *State, idx: c_int) ?[]const u8 {
    var len: usize = 0;
    const ptr = c.lua_tolstring(L, idx, &len) orelse return null;
    return ptr[0..len];
}

pub inline fn checkLString(L: *State, arg: c_int) []const u8 {
    var len: usize = 0;
    const ptr = c.luaL_checklstring(L, arg, &len);
    return ptr[0..len];
}

pub inline fn optLString(L: *State, arg: c_int, def: [:0]const u8) []const u8 {
    var len: usize = 0;
    const ptr = c.luaL_optlstring(L, arg, def.ptr, &len);
    return ptr[0..len];
}

pub inline fn toInteger(L: *State, idx: c_int) Integer {
    return c.lua_tointegerx(L, idx, null);
}

pub inline fn toNumber(L: *State, idx: c_int) Number {
    return c.lua_tonumberx(L, idx, null);
}

pub inline fn pcall(L: *State, nargs: c_int, nresults: c_int, msgh: c_int) c_int {
    return c.lua_pcallk(L, nargs, nresults, msgh, 0, null);
}

pub inline fn loadBuffer(L: *State, buf: []const u8, name: [:0]const u8) c_int {
    return c.luaL_loadbufferx(L, buf.ptr, buf.len, name.ptr, null);
}

pub inline fn loadBufferMode(L: *State, buf: []const u8, name: [:0]const u8, mode: [:0]const u8) c_int {
    return c.luaL_loadbufferx(L, buf.ptr, buf.len, name.ptr, mode.ptr);
}

pub inline fn doFile(L: *State, filename: [*:0]const u8) c_int {
    const rc = c.luaL_loadfilex(L, filename, null);
    if (rc != OK) return rc;
    return pcall(L, 0, MULTRET, 0);
}

pub inline fn newUserdata(L: *State, comptime T: type) *T {
    const raw = c.lua_newuserdatauv(L, @sizeOf(T), 0);
    return @ptrCast(@alignCast(raw));
}

pub inline fn getExtraSpace(L: *State) *anyopaque {
    const base: [*]u8 = @ptrCast(L);
    return @ptrCast(base - EXTRASPACE);
}

pub inline fn remove(L: *State, idx: c_int) void {
    c.lua_rotate(L, idx, -1);
    pop(L, 1);
}

pub inline fn pushSlice(L: *State, s: []const u8) void {
    _ = c.lua_pushlstring(L, s.ptr, s.len);
}

pub inline fn raiseError(L: *State, msg: [:0]const u8) c_int {
    _ = c.lua_pushlstring(L, msg.ptr, msg.len);
    return c.lua_error(L);
}
