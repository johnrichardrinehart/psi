--[==[psi-test
expect = "ok"
]==]
-- Verify VT100 DECSTBM scroll-region diffing in tui_renderer:
--   1. Produces the exact same terminal screen rows, cursor position, and
--      reset scroll margins as row-by-row diffing across scroll-up, wrapped
--      tail, multi-row scroll, and scroll-down frames.
--   2. Substantially reduces emitted bytes on scrolling frames.
--   3. Never emits scroll-region sequences when scroll_region_safe is false,
--      and never sets top margin = 1 when alt_screen is false.
local tui_renderer = require("psi.tui_renderer")

local function new_term(width, height)
  local rows = {}
  for r = 1, height do
    rows[r] = ""
  end
  return {
    width = width,
    height = height,
    rows = rows,
    row = 1,
    col = 1,
    top = 1,
    bottom = height,
    cursor_visible = true,
  }
end

local function scroll_up_region(t, top, bottom)
  for r = top, bottom - 1 do
    t.rows[r] = t.rows[r + 1]
  end
  t.rows[bottom] = ""
end

local function scroll_down_region(t, top, bottom)
  for r = bottom, top + 1, -1 do
    t.rows[r] = t.rows[r - 1]
  end
  t.rows[top] = ""
end

local function feed_term(t, s)
  local i = 1
  local n = #s
  while i <= n do
    local b = s:byte(i)
    if b == 27 then
      local nxt = s:sub(i + 1, i + 1)
      if nxt == "[" then
        local j = i + 2
        while j <= n do
          local fb = s:byte(j)
          if fb >= 64 and fb <= 126 then
            break
          end
          j = j + 1
        end
        local params = s:sub(i + 2, j - 1)
        local cmd = s:sub(j, j)
        if cmd == "m" then
          t.rows[t.row] = t.rows[t.row] .. s:sub(i, j)
        elseif cmd == "h" or cmd == "l" then
          if params == "?25" then
            t.cursor_visible = (cmd == "h")
          end
        elseif cmd == "A" then
          t.row = math.max(1, t.row - (tonumber(params) or 1))
        elseif cmd == "B" then
          t.row = math.min(t.height, t.row + (tonumber(params) or 1))
        elseif cmd == "G" then
          t.col = tonumber(params) or 1
        elseif cmd == "H" then
          local r, c = params:match("^(%d*);?(%d*)$")
          t.row = math.max(1, math.min(t.height, tonumber(r) or 1))
          t.col = math.max(1, math.min(t.width, tonumber(c) or 1))
        elseif cmd == "K" then
          if params == "2" then
            t.rows[t.row] = ""
          end
        elseif cmd == "J" then
          if params == "" or params == "0" then
            for r = t.row, t.height do
              t.rows[r] = ""
            end
          elseif params == "2" then
            for r = 1, t.height do
              t.rows[r] = ""
            end
          end
        elseif cmd == "r" then
          if params == "" then
            t.top = 1
            t.bottom = t.height
          else
            local top, bot = params:match("^(%d+);(%d+)$")
            t.top = tonumber(top) or 1
            t.bottom = tonumber(bot) or t.height
          end
          t.row = 1
          t.col = 1
        else
          error("Unhandled CSI: " .. params .. cmd)
        end
        i = j + 1
      elseif nxt == "]" then
        local bel = s:find("\7", i + 2, true) or n
        t.rows[t.row] = t.rows[t.row] .. s:sub(i, bel)
        i = bel + 1
      elseif nxt == "M" then
        if t.row == t.top then
          scroll_down_region(t, t.top, t.bottom)
        else
          t.row = math.max(1, t.row - 1)
        end
        i = i + 2
      else
        error("Unhandled ESC: " .. nxt)
      end
    elseif b == 13 then
      t.col = 1
      i = i + 1
    elseif b == 10 then
      if t.row == t.bottom then
        scroll_up_region(t, t.top, t.bottom)
      else
        t.row = math.min(t.height, t.row + 1)
      end
      i = i + 1
    else
      local j = i
      while j <= n do
        local c = s:byte(j)
        if c == 27 or c == 13 or c == 10 then
          break
        end
        j = j + 1
      end
      t.rows[t.row] = t.rows[t.row] .. s:sub(i, j - 1)
      i = j
    end
  end
end

local saved_write = psi.tui_write
local ok, err = pcall(function()
  local W, H = 120, 40
  local t_plain = new_term(W, H)
  local t_scroll = new_term(W, H)
  local r_plain = tui_renderer.new()
  local r_scroll = tui_renderer.new()

  local function make_frame(offset, extra_tail, safe, alt)
    local lines = {}
    lines[1] = "\27[1mworkspace /tmp/project\27[0m"
    for r = 2, 35 do
      local idx = offset + (r - 2)
      lines[r] =
        string.format("line %03d: The quick brown fox jumps over the lazy dog (%d)", idx, idx)
    end
    if extra_tail then
      lines[34] = lines[34] .. " [wrapped]"
      lines[35] = "newly wrapped tail text: " .. extra_tail
    end
    lines[36] = "\27[2mWorking... 0:0" .. tostring(offset % 10) .. "\27[0m"
    lines[37] = string.rep("-", 80)
    lines[38] = "> "
    lines[39] = string.rep("-", 80)
    lines[40] = "model  0%"
    return {
      width = W,
      height = H,
      lines = lines,
      cursor = { row = 38, col = 3, visible = true },
      scroll_region_safe = safe,
      alt_screen = alt,
    }
  end

  local steps = {
    { 1, nil },
    { 2, nil },
    { 3, "chunk A" },
    { 4, "chunk A chunk B" },
    { 6, nil },
    { 9, nil },
    { 8, nil },
    { 6, nil },
    { 2, nil },
  }

  local bytes_plain, bytes_scroll, scroll_hits = 0, 0, 0
  for fi, step in ipairs(steps) do
    local out_p, out_s = "", ""
    psi.tui_write = function(s)
      out_p = out_p .. s
    end
    r_plain:render(make_frame(step[1], step[2], false, false))
    assert(not out_p:find("\27%[%d+;%d+r"), "scroll_region_safe=false must not emit DECSTBM")

    psi.tui_write = function(s)
      out_s = out_s .. s
    end
    r_scroll:render(make_frame(step[1], step[2], true, false))

    feed_term(t_plain, out_p)
    feed_term(t_scroll, out_s)

    if fi > 1 then
      bytes_plain = bytes_plain + #out_p
      bytes_scroll = bytes_scroll + #out_s
    end
    local top_m = out_s:match("\27%[(%d+);%d+r")
    if top_m ~= nil then
      scroll_hits = scroll_hits + 1
      assert(tonumber(top_m) >= 2, "normal-screen DECSTBM must keep top >= 2, got " .. top_m)
    end

    assert(
      t_plain.row == t_scroll.row
        and t_plain.col == t_scroll.col
        and t_plain.cursor_visible == t_scroll.cursor_visible,
      "cursor mismatch at frame " .. tostring(fi)
    )
    assert(
      t_scroll.top == 1 and t_scroll.bottom == H,
      "scroll margins not reset at frame " .. tostring(fi)
    )
    for r = 1, H do
      assert(
        t_plain.rows[r] == t_scroll.rows[r],
        string.format("row %d mismatch at frame %d", r, fi)
      )
    end
  end

  assert(scroll_hits == 8, "expected 8 scroll-region frames, got " .. tostring(scroll_hits))
  assert(
    bytes_scroll * 4 < bytes_plain,
    string.format("expected >4x wire reduction, got plain=%d scroll=%d", bytes_plain, bytes_scroll)
  )

  -- Even when row 1 itself shifts in normal-screen mode, top margin stays >= 2.
  local r_top = tui_renderer.new()
  local lines1, lines2 = {}, {}
  for r = 1, 20 do
    lines1[r] = string.format("row %02d content", r)
    lines2[r] = string.format("row %02d content", r + 1)
  end
  local last_out = ""
  psi.tui_write = function(s)
    last_out = s
  end
  r_top:render({
    width = 80,
    height = 20,
    lines = lines1,
    cursor = { row = 20, col = 1, visible = true },
    scroll_region_safe = true,
    alt_screen = false,
  })
  r_top:render({
    width = 80,
    height = 20,
    lines = lines2,
    cursor = { row = 20, col = 1, visible = true },
    scroll_region_safe = true,
    alt_screen = false,
  })
  local top_normal = tonumber(last_out:match("\27%[(%d+);%d+r"))
  assert(
    top_normal ~= nil and top_normal >= 2,
    "normal-screen must not set top=1, got " .. tostring(top_normal)
  )
end)

psi.tui_write = saved_write
assert(ok, tostring(err))
return "ok"
