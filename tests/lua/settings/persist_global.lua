--[==[psi-test
expect = "ok"
cwd = "project"
env = { XDG_CONFIG_HOME = "{TMP}/config" }
files = [
  { path = "{TMP}/config/psi/settings.json", json = { untouched = "keep", tui = { prompt = { max_rows = 9 } } } },
  { path = ".psi/settings.json", json = { hideThinkingBlock = false } },
]
]==]
local settings = require("psi.settings_manager")
local path = settings.global_path()
local mode = psi.file_mode(path)
assert(settings.set_global("hideThinkingBlock", true))
local body = psi.json_decode(psi.read_file(path))
assert(body.hideThinkingBlock == true)
assert(body.tui.prompt.max_rows == 9 and body.untouched == "keep")
assert(settings.get("hideThinkingBlock") == false) -- trusted project setting still wins
assert(psi.file_mode(path) == mode)
return "ok"
