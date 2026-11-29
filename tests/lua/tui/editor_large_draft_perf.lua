--[==[psi-test
expect = "ok"
]==]
local tui_runtime = require("psi.tui_runtime")
local tui_text = require("psi.tui_text")
local paste = require("psi.tui_editor_paste")

-- Grapheme movement parity on ASCII, combining marks, ZWJ, and flags.
assert(tui_text.next_grapheme_index("abc", 0) == 1)
assert(tui_text.previous_grapheme_index("abc", 3) == 2)
assert(tui_text.grapheme_index_at_or_before("abc", 2) == 2)

local accent = "ae\204\129b" -- "a", "e + combining acute", "b"
assert(tui_text.next_grapheme_index(accent, 1) == 4)
assert(tui_text.previous_grapheme_index(accent, 4) == 1)
assert(tui_text.grapheme_index_at_or_before(accent, 2) == 1)
assert(tui_text.grapheme_index_at_or_before(accent, 4) == 4)

local zwj_ascii = "x\226\128\141ab" -- "x" + ZWJ + "a" is 5 bytes, then "b"
assert(tui_text.next_grapheme_index(zwj_ascii, 0) == 5)
assert(tui_text.previous_grapheme_index(zwj_ascii, 5) == 0)
assert(tui_text.grapheme_index_at_or_before(zwj_ascii, 4) == 0)
assert(tui_text.grapheme_index_at_or_before(zwj_ascii, 5) == 5)

local flag = "\240\159\135\186\240\159\135\184x"
assert(tui_text.next_grapheme_index(flag, 0) == 8)
assert(tui_text.previous_grapheme_index(flag, 8) == 0)

-- Paste marker lookup parity and O(1) starting_at with active registry.
local st = {}
local marker, compacted = paste.compact(st, string.rep("line\n", 15))
assert(compacted and marker == "[paste #1 +16 lines]")
local draft_with_marker = string.rep("a", 2500) .. marker .. string.rep("b", 2500)
local hit = paste.starting_at(st, draft_with_marker, 2500)
assert(hit ~= nil and hit.id == 1 and hit.finish == 2500 + #marker)
assert(paste.starting_at(st, draft_with_marker, 100) == nil)
assert(paste.ending_at(st, draft_with_marker, 2500 + #marker) ~= nil)
assert(paste.ending_at(st, draft_with_marker, 100) == nil)

-- Performance ratchet: O(1) ASCII grapheme stepping at offset 5000.
local draft5k = string.rep("a", 5000)
local t0 = psi.time_ms()
for _ = 1, 200 do
  assert(tui_text.previous_grapheme_index(draft5k, 5000) == 4999)
  assert(tui_text.next_grapheme_index(draft5k, 4999) == 5000)
  assert(tui_text.grapheme_index_at_or_before(draft5k, 4999) == 4999)
end
local grapheme_ms = psi.time_ms() - t0
assert(grapheme_ms < 100, "ASCII grapheme stepping regressed: " .. tostring(grapheme_ms) .. " ms")

-- Performance ratchet: editing a 5 KB live draft must stay sub-quadratic.
local t1 = psi.time_ms()
local edited = tui_runtime._debug_edit_keys(draft5k, 5000, {
  { key = "text", text = "z" },
  { key = "backspace" },
  { key = "left" },
})
local edit_ms = psi.time_ms() - t1
assert(#edited.input == 5000 and edited.cursor == 4999)
assert(edit_ms < 150, "5 KB live draft edit regressed: " .. tostring(edit_ms) .. " ms")

-- Same edit ratchet when a compacted paste marker is active in the draft.
local t2 = psi.time_ms()
local with_paste = tui_runtime._debug_edit_keys(draft5k, 5000, {
  { key = "paste-start" },
  { key = "text", text = string.rep("pasted line\n", 15) },
  { key = "paste-end" },
  { key = "text", text = "z" },
  { key = "backspace" },
})
local paste_edit_ms = psi.time_ms() - t2
assert(with_paste.input:find("[paste #1 +16 lines]", 1, true) ~= nil)
assert(
  paste_edit_ms < 200,
  "5 KB draft with active paste marker regressed: " .. tostring(paste_edit_ms) .. " ms"
)

return "ok"
