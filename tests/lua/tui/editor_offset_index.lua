--[==[psi-test
expect = "ok"
]==]
local text = require("psi.tui_text")
local tui = require("psi.tui_runtime")
local clusters = { "a", "界", "é", "👩‍💻", "🇬🇧", "🇺🇸", "z" }
local draft = table.concat(clusters)
local cursor = #draft
for i = #clusters, 1, -1 do
  local previous = cursor - #clusters[i]
  assert(text.previous_grapheme_index(draft, cursor) == previous)
  assert(text.next_grapheme_index(draft, previous) == cursor)
  if #clusters[i] > 1 then
    assert(text.grapheme_index_at_or_before(draft, cursor - 1) == previous)
  end
  cursor = previous
end
assert(text.previous_grapheme_index(draft .. "界", #draft + #"界") == #draft)
assert(text.byte_index_for_width("prefix界界\nsuffix", 2, 6, 12) == 9)
assert(text.byte_index_for_width("prefix界界\nsuffix", 10, 6, 12) == 12)
local ascii = string.rep("a", 4096)
local lines = tui._debug_input_lines(ascii, #ascii, 40, "", "").lines
assert(table.concat(lines) == ascii)
return "ok"
