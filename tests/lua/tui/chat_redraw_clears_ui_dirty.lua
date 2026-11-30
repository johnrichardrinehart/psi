--[==[psi-test
expect = "ok"
env = { XDG_CONFIG_HOME = "{TMP}/xdg", XDG_STATE_HOME = "{TMP}/state", XDG_CACHE_HOME = "{TMP}/cache", HOME = "{TMP}/home", PSI_OPENROUTER_MODELS_CACHE = "{TMP}/or.json" }
[[files]]
path = "or.json"
json = {}
]==]
-- Chat mode does not render through state.ui, so chat.redraw must still
-- clear state.ui.dirty; otherwise state.ui.dirty stays true from startup
-- and causes redundant redraws on every idle poll timeout and busy tick.
local tui_runtime = require("psi.tui_runtime")

local polls = { false, false, false, false, false, { key = "ctrl-d" } }
local poll_idx = 0
local initial_paints = 0
local idle_paints = 0
local saved = {}
local stubs = {
  tui_poll_key = function(ms)
    if ms == 0 then
      return nil
    end
    poll_idx = poll_idx + 1
    local ev = polls[poll_idx]
    return ev ~= false and ev or nil
  end,
  tui_size = function()
    return { width = 80, height = 24 }
  end,
  tui_write = function(s)
    if s:find("\27[?2026h", 1, true) then
      if poll_idx == 0 then
        initial_paints = initial_paints + 1
      elseif poll_idx <= 5 then
        idle_paints = idle_paints + 1
      end
    end
  end,
  tui_set_tick_handler = function() end,
  tui_set_tool_progress_handler = function() end,
  tui_set_alt_screen_active = function() end,
  stdout_write = function() end,
}

for k, v in pairs(stubs) do
  saved[k] = psi[k]
  psi[k] = v
end

local ok, err = pcall(tui_runtime.run, { layout_mode = "chat" })

for k, v in pairs(saved) do
  psi[k] = v
end
assert(ok, tostring(err))
assert(initial_paints == 1, "expected 1 initial chat paint, got " .. tostring(initial_paints))
assert(
  idle_paints == 0,
  "expected 0 redundant chat paints across idle poll timeouts, got " .. tostring(idle_paints)
)

return "ok"
