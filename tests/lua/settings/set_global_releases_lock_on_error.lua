--[==[psi-test
expect = "ok"
]==]
local settings = require("psi.settings_manager")
local file = settings.global_path()
local atomic_write = psi.file_write_atomic

local ok, err = settings.set_global("...", true)
assert(ok == false and err == "setting path must not be empty")
assert(not psi.file_exists(file .. ".lock"))

psi.file_write_atomic = function()
  return false
end
ok, err = settings.set_global("failed", true)
assert(ok == false and err == "failed to write " .. file)
assert(not psi.file_exists(file))

local failure = {}
psi.file_write_atomic = function()
  error(failure)
end
local co = coroutine.create(settings.set_global)
ok, err = coroutine.resume(co, "failed", true)
assert(ok == false and err == failure)

-- Keep the errored coroutine alive without closing it: set_global must
-- release its lock without depending on the caller or the garbage collector.
psi.file_write_atomic = atomic_write
assert(settings.set_global("saved", true))
assert(coroutine.status(co) == "dead")
assert(settings.get("saved") and settings.get("failed") == nil)
local mode = psi.file_mode(file)
assert(mode == nil or mode == 384) -- 0600 for a new file
return "ok"
