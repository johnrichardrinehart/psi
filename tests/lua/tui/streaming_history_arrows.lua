--[==[psi-test
expect = "ok"
]==]
local edit = require("psi.tui_runtime")._debug_edit_keys
local opts = { busy = true, prompt_history = { "last turn" } }
local recalled = edit("", 0, { { key = "up" } }, false, opts)
assert(recalled.input == "last turn" and recalled.cursor == 0)
local restored = edit("draft", 0, { { key = "up" }, { key = "down" } }, false, opts)
assert(restored.input == "draft" and restored.cursor == 0)
local moved = edit("one\ntwo", 6, { { key = "up" } }, false, opts)
assert(moved.input == "one\ntwo" and moved.cursor < 4)
return "ok"
