--[==[psi-test
expect = "ok"
]==]
local paste = require("psi.tui_editor_paste")
local tui_text = require("psi.tui_text")

local state = {}

local multi = string.rep("line\n", 12)
local marker, compacted = paste.compact(state, multi)
assert(compacted and marker == "[paste #1 +13 lines]", "got " .. tostring(marker))

local ascii = string.rep("a", 1500)
local ascii_marker, ascii_compacted = paste.compact(state, ascii)
assert(
  ascii_compacted and ascii_marker == "[paste #2 1500 chars]",
  "got " .. tostring(ascii_marker)
)

-- Non-BMP codepoint counts as 2 UTF-16 code units.
local emoji = string.rep("\240\159\152\128", 501)
local utf16_marker, utf16_compacted = paste.compact(state, emoji)
assert(
  utf16_compacted and utf16_marker == "[paste #3 1002 chars]",
  "got " .. tostring(utf16_marker)
)

assert(tui_text.normalize_line_endings("a\nb\n") == "a\nb\n")
assert(tui_text.normalize_line_endings("a\r\nb\rc") == "a\nb\nc")

local tui_runtime = require("psi.tui_runtime")
local clean = tui_runtime._debug_edit_keys("", 0, {
  { key = "paste-start" },
  { key = "text", text = "a\tb\x07\r\nc" },
  { key = "paste-end" },
})
assert(clean.input == "a    b\nc", "got " .. tostring(clean.input))

return "ok"
