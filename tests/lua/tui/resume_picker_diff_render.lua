--[==[psi-test
expect = "ok"
env = { XDG_CONFIG_HOME = "{TMP}/xdg", XDG_STATE_HOME = "{TMP}/state", XDG_CACHE_HOME = "{TMP}/cache", HOME = "{TMP}/home", PSI_OPENROUTER_MODELS_CACHE = "{TMP}/or.json" }
[[files]]
path = "or.json"
json = {}
]==]
local session = require("psi.session_manager")
local tui_runtime = require("psi.tui_runtime")

local cwd = psi.cwd()
local dir = session.session_dir_for_cwd(cwd)
for s = 1, 10 do
  local path = string.format("%s/2026-11-29T10-%02d-00-000Z_s%02d.jsonl", dir, s, s)
  assert(psi.mkdir_parent(path))
  local lines = {
    psi.json_encode({
      type = "session",
      version = 3,
      id = "s" .. tostring(s),
      timestamp = string.format("2026-11-29T10:%02d:00.000Z", s),
      cwd = cwd,
    }),
    psi.json_encode({
      type = "message",
      id = "m1",
      timestamp = string.format("2026-11-29T10:%02d:01.000Z", s),
      message = {
        role = "user",
        content = { { type = "text", text = "Session " .. tostring(s) } },
      },
    }),
  }
  assert(psi.file_write(path, table.concat(lines, "\n") .. "\n"))
end

-- Frame 1: initial open.
-- Frame 2: single Down (followed by nil poll to force draw).
-- Frame 3: 5 queued Down keys coalesced into one diff frame, then Esc cancels.
local queue = {
  { key = "down" },
  false,
  { key = "down" },
  { key = "down" },
  { key = "down" },
  { key = "down" },
  { key = "down" },
  false,
  { key = "escape" },
}

local idx = 0
local frames = {}
local clear_calls = 0
local saved = {}
local stubs = {
  tui_poll_key = function()
    idx = idx + 1
    local ev = queue[idx]
    return ev ~= false and ev or nil
  end,
  tui_size = function()
    return { width = 80, height = 24 }
  end,
  tui_render_lines = function(lines, row, col, visible, force_full, top)
    frames[#frames + 1] = {
      line_count = #lines,
      row = row,
      col = col,
      visible = visible,
      force_full = force_full,
      top = top,
    }
  end,
  tui_clear = function()
    clear_calls = clear_calls + 1
  end,
  tui_draw_line = function() end,
  tui_set_cursor = function() end,
  tui_refresh = function() end,
  tui_write = function() end,
  tui_set_tick_handler = function() end,
  tui_set_tool_progress_handler = function() end,
  tui_set_alt_screen_active = function() end,
  stdout_write = function() end,
}

for k, v in pairs(stubs) do
  saved[k] = psi[k]
  psi[k] = v
end

local ok, err = pcall(tui_runtime.run, { resume = true })

for k, v in pairs(saved) do
  psi[k] = v
end
assert(ok, tostring(err))

assert(clear_calls == 0, "expected 0 tui_clear calls, got " .. tostring(clear_calls))
assert(#frames == 3, "expected 3 coalesced picker frames, got " .. tostring(#frames))
assert(frames[1].force_full == true and frames[1].line_count == 24)
assert(frames[2].force_full == false and frames[2].line_count == 24)
assert(frames[3].force_full == false and frames[3].line_count == 24)
assert(frames[2].row == frames[1].row + 1, "expected single Down to advance cursor by 1")
assert(frames[3].row == frames[2].row + 5, "expected 5 coalesced Downs to advance cursor by 5")

return "ok"
