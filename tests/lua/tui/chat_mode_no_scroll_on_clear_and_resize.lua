--[==[psi-test
expect = "ok"
]==]
-- Verify chat-mode repaints never emit CSI J (matching pi-tui's TuiMainScreen),
-- wrap resize clears in synchronized output, erase shrunk rows explicitly with
-- CSI 2K, and honor pi's Termux height-only resize guard.
local rt = require("psi.tui_runtime")

local SYNC_PREFIX = "\27[?2026h\27[?25l"

local snapshots = rt._debug_chat_redraw_sequence({
  { kind = "user", text = "first user message for resize test" },
  { kind = "assistant", text = "assistant response text" },
  { kind = "set_input", text = "a" },
  { kind = "set_input", text = "line1\nline2\nline3" },
  { kind = "set_input", text = "ab" },
  { kind = "resize", width = 44, height = 16 },
  { kind = "resize", width = 100, height = 30 },
}, { width = 80, height = 24 })

-- First paint starts synchronized and does not emit CSI J.
assert(snapshots[1].output:sub(1, #SYNC_PREFIX + 1) == SYNC_PREFIX .. "\r")
assert(snapshots[1].output:find("\27[J", 1, true) == nil, "first paint must not emit CSI J")

-- Keystroke repaint must move up by cursor_offset inside synchronized output
-- and never emit CSI J.
local after_a = snapshots[3]
local up_a = SYNC_PREFIX .. "\27[" .. tostring(snapshots[2].cursor_offset) .. "F"
assert(after_a.output:sub(1, #up_a) == up_a, "expected synchronized cursor-up anchor on keystroke")
assert(after_a.output:find("\27[J", 1, true) == nil, "same-height keystroke must not emit CSI J")
assert(after_a.output:find("\27[2K", 1, true) ~= nil, "keystroke repaint should clear lines with CSI 2K")

-- Shrinking a 3-line draft back to 1 line must clear the 2 trailing rows with
-- explicit CSI 2K + cursor-up (no CSI J anywhere).
local after_shrink = snapshots[5]
local up_shrink = SYNC_PREFIX .. "\27[" .. tostring(snapshots[4].cursor_offset) .. "F"
assert(after_shrink.output:sub(1, #up_shrink) == up_shrink, "expected cursor-up anchor on shrink")
assert(after_shrink.output:find("\27[J", 1, true) == nil, "shrink must never emit CSI J")
assert(
  after_shrink.output:find("\r\n\27[2K\r\n\27[2K\27[2A", 1, true) ~= nil,
  "shrink must clear leftover rows with explicit CSI 2K and restore cursor"
)

-- Resizes must wrap screen+scrollback clear inside synchronized output and
-- re-commit the transcript cleanly.
for _, idx in ipairs({ 6, 7 }) do
  local snap = snapshots[idx]
  local resize_prefix = SYNC_PREFIX .. "\27[2J\27[H\27[3J"
  assert(
    snap.output:sub(1, #resize_prefix) == resize_prefix,
    "chat resize step " .. tostring(idx) .. " should clear screen and scrollback inside sync output"
  )
  assert(
    snap.output:find("first user message", 1, true) ~= nil,
    "chat resize step " .. tostring(idx) .. " should re-commit transcript at new width"
  )
  assert(snap.committed_entries == 1, "expected 1 committed entry after chat resize")
end

-- Termux height-only resize must not wipe and replay scrollback (matching pi),
-- while width changes still trigger a full re-render.
local saved_getenv = os.getenv
os.getenv = function(name)
  if name == "TERMUX_VERSION" then
    return "0.118.1"
  end
  return saved_getenv(name)
end
local ok, err = pcall(function()
  local termux_snaps = rt._debug_chat_redraw_sequence({
    { kind = "user", text = "termux history line" },
    { kind = "assistant", text = "reply" },
    { kind = "resize", width = 80, height = 14 },
    { kind = "resize", width = 80, height = 3 },
    { kind = "resize", width = 60, height = 14 },
  }, { width = 80, height = 24 })
  assert(
    termux_snaps[3].output:find("\27[3J", 1, true) == nil,
    "Termux height-only resize must not wipe scrollback when live region fits"
  )
  assert(
    termux_snaps[4].output:find("\27[2J\27[H\27[3J", 1, true) ~= nil,
    "Termux height shrink below live-region height must fall back to full re-render"
  )
  assert(
    termux_snaps[5].output:find("\27[2J\27[H\27[3J", 1, true) ~= nil,
    "Termux width resize must still re-render scrollback"
  )
end)
os.getenv = saved_getenv
assert(ok, tostring(err))

-- When a tall live entry (> terminal height) commits and shrinks, tail clearing
-- must never exceed remaining viewport rows below committed + live lines.
local tall_lines = {}
for i = 1, 20 do
  tall_lines[i] = "tall-line-" .. tostring(i)
end
local tall_snaps = rt._debug_chat_redraw_sequence({
  { kind = "assistant", text = table.concat(tall_lines, "\n") },
  { kind = "rebuild", entries = { { role = "user", text = "short1" }, { role = "assistant", text = "short2" } } },
}, { width = 80, height = 10 })
local after_tall_shrink = tall_snaps[2]
assert(after_tall_shrink.output:find("\27[J", 1, true) == nil, "tall shrink must not emit CSI J")
-- Height=10, committed_lines=2 (short1 + blank? or 1), live_rows=after_tall_shrink.live_rows;
-- verify total trailing CSI 2K clears + live_rows does not overflow viewport height (10).
local tail_up = after_tall_shrink.output:match("\r\n\27%[2K\27%[(%d+)A")
if tail_up ~= nil then
  assert(
    tonumber(tail_up) + after_tall_shrink.live_rows <= 10,
    "tail clear must not scroll past viewport bottom"
  )
end

return "ok"
