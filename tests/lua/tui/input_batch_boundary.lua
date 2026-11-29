--[==[psi-test
expect = "ok"
env = { XDG_CONFIG_HOME = "{TMP}/xdg", XDG_STATE_HOME = "{TMP}/state", XDG_CACHE_HOME = "{TMP}/cache", HOME = "{TMP}/home", PSI_OPENROUTER_MODELS_CACHE = "{TMP}/or.json" }
[[files]]
path = "or.json"
json = {}
]==]
local tui_runtime = require("psi.tui_runtime")

-- Regression: peeking next_event while coalescing insert-mode text at batch == 64
-- must not drop next_event when the inner batch loop breaks.
local queue = {}
for _ = 1, 63 do
  queue[#queue + 1] = { key = "right" }
end
queue[#queue + 1] = { key = "text", text = "a" }
queue[#queue + 1] = { key = "text", text = "b" }
queue[#queue + 1] = { key = "backspace" }
queue[#queue + 1] = { key = "text", text = "!" }
queue[#queue + 1] = false -- yield one poll so redraw() captures the resulting input
queue[#queue + 1] = { key = "ctrl-c" }
queue[#queue + 1] = { key = "ctrl-c" }

local idx = 0
local rendered = {}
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
  tui_render_lines = function(lines)
    if type(lines) == "table" then
      rendered[#rendered + 1] = table.concat(lines, "\n")
    end
  end,
  tui_render_frame = function(text)
    if type(text) == "string" then
      rendered[#rendered + 1] = text
    end
  end,
  tui_write = function(text)
    if type(text) == "string" then
      rendered[#rendered + 1] = text
    end
  end,
  tui_clear = function() end,
  tui_draw_line = function() end,
  tui_set_cursor = function() end,
  tui_refresh = function() end,
  tui_set_tick_handler = function() end,
  tui_set_tool_progress_handler = function() end,
  tui_set_alt_screen_active = function() end,
  stdout_write = function() end,
}

for k, v in pairs(stubs) do
  saved[k] = psi[k]
  psi[k] = v
end

local ok, err = pcall(tui_runtime.run, { layout_mode = "frame" })

for k, v in pairs(saved) do
  psi[k] = v
end
assert(ok, tostring(err))

local all_out = table.concat(rendered, "\n")
assert(all_out:find("a!", 1, true) ~= nil, "expected 'a!' after preserved backspace")
assert(all_out:find("ab!", 1, true) == nil, "backspace at batch boundary was dropped")

return "ok"
