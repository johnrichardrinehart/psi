--[==[psi-test
expect = "ok"
]==]
-- Verify full-viewport FRAME redraws avoid scroll-on-clear (CSI J), preserve
-- pre-psi shell scrollback (no CSI 3J), and avoid relative-cursor drift on
-- resize, while partial-height inline frames clear shrunk rows with CSI 2K.
local r = require("psi.tui_renderer")

local saved_write = psi.tui_write
local writes = {}
psi.tui_write = function(text)
  writes[#writes + 1] = text or ""
end

local ok, err = pcall(function()
  local renderer = r.new()

  -- 1. First paint: relative anchor, no CSI 3J, no absolute CUP.
  renderer:render({
    lines = { "top", "mid", "bot" },
    width = 40,
    height = 3,
    cursor = { row = 2, col = 1, visible = true },
    full_viewport = true,
    alt_screen = false,
  })
  local first = writes[1] or ""
  assert(first:find("\r\27[J", 1, true) ~= nil, "first paint should anchor relatively")
  assert(first:find("\27[3J", 1, true) == nil, "first paint must not wipe scrollback")

  -- 2. Non-resize forced full redraw: absolute rows, no CRLF, no CSI J, no CSI 3J.
  renderer:render({
    lines = { "top2", "mid2", "bot2" },
    width = 40,
    height = 3,
    cursor = { row = 2, col = 3, visible = true },
    force_full = true,
    full_viewport = true,
    alt_screen = false,
  })
  local forced = writes[2] or ""
  assert(forced:find("\27[1;1H\27[2K", 1, true) ~= nil, "full-viewport repaint should use CUP")
  assert(forced:find("\r\n", 1, true) == nil, "full-viewport repaint must not emit CRLF")
  assert(forced:find("\27[J", 1, true) == nil, "full-viewport repaint must not emit CSI J")
  assert(forced:find("\27[3J", 1, true) == nil, "non-resize repaint must preserve scrollback")

  -- 3. Primary-screen resize: repaints absolutely without CRLF, CSI J, or CSI 3J
  --    so pre-psi shell scrollback is preserved (matching pi-tui's fullscreen contract).
  renderer:render({
    lines = { "narrow1", "narrow2" },
    width = 20,
    height = 2,
    cursor = { row = 2, col = 1, visible = true },
    force_full = true,
    full_viewport = true,
    alt_screen = false,
  })
  local resized = writes[3] or ""
  assert(resized:find("\27[3J", 1, true) == nil, "FRAME resize must not wipe shell scrollback")
  assert(resized:find("\27[1;1H\27[2K", 1, true) ~= nil, "resize should repaint row 1 absolutely")
  assert(resized:find("\27[2;1H\27[2K", 1, true) ~= nil, "resize should repaint row 2 absolutely")
  assert(resized:find("\r\n", 1, true) == nil, "resize must not emit CRLF")
  assert(resized:find("\27[J", 1, true) == nil, "resize must not emit CSI J")

  -- 4. Alt-screen first paint and resize: absolute CUP from frame 1, no CRLF, no CSI J, no CSI 3J.
  local alt = r.new()
  writes = {}
  alt:render({
    lines = { "alt1", "alt2", "alt3" },
    width = 50,
    height = 3,
    cursor = { row = 1, col = 1, visible = false },
    full_viewport = true,
    alt_screen = true,
  })
  local alt_first = writes[1] or ""
  assert(alt_first:find("\27[1;1H\27[2K", 1, true) ~= nil, "alt-screen first paint should use CUP")
  assert(alt_first:find("\27[J", 1, true) == nil, "alt-screen first paint must not emit CSI J")
  assert(alt_first:find("\27[3J", 1, true) == nil, "alt-screen first paint must not emit CSI 3J")
  alt:render({
    lines = { "alt1b", "alt2b" },
    width = 30,
    height = 2,
    cursor = { row = 1, col = 1, visible = false },
    force_full = true,
    full_viewport = true,
    alt_screen = true,
  })
  local alt_resized = writes[2] or ""
  assert(alt_resized:find("\27[3J", 1, true) == nil, "alt-screen resize must not emit CSI 3J")
  assert(alt_resized:find("\27[1;1H\27[2K", 1, true) ~= nil, "alt-screen resize should use CUP")

  -- 5. Partial-height inline frame (full_viewport=false): keeps relative anchor
  --    and clears shrunk tail rows explicitly with CSI 2K (no CSI J).
  local inline = r.new()
  writes = {}
  inline:render({
    lines = { "a", "b", "c", "d" },
    width = 20,
    height = 4,
    cursor = { row = 3, col = 1, visible = true },
  })
  inline:render({
    lines = { "x", "y" },
    width = 20,
    height = 2,
    cursor = { row = 2, col = 1, visible = true },
  })
  local shrunk = writes[2] or ""
  assert(shrunk:find("\27[2A\r\27[2K", 1, true) ~= nil, "inline repaint should anchor relatively")
  assert(shrunk:find("\27[J", 1, true) == nil, "inline shrink must not emit CSI J")
  assert(
    shrunk:find("\r\n\27[2K\r\n\27[2K", 1, true) ~= nil,
    "inline shrink should clear shrunk tail rows with CSI 2K"
  )
end)

psi.tui_write = saved_write
assert(ok, tostring(err))
return "ok"
