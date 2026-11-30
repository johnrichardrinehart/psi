--[==[psi-test
expect = "ok"
env = { XDG_CONFIG_HOME = "{TMP}/xdg", XDG_STATE_HOME = "{TMP}/state", XDG_CACHE_HOME = "{TMP}/cache", HOME = "{TMP}/home", PSI_OPENROUTER_MODELS_CACHE = "{TMP}/or.json" }
[[files]]
path = "or.json"
json = {}
]==]
-- Verify busy streaming redraw scheduling:
--   1. A throttled dirty frame clamps the scheduler's poll timeout to the
--      remaining throttle window instead of sleeping a full 50ms poll.
--   2. Active ~50ms streaming does not fire standalone spinner-only redraws
--      that steal throttle slots right before incoming text deltas.
--   3. Pauses >= 80ms still paint standalone spinner frames.
local registry = require("psi.api_registry")
local sched = require("psi.sched")
local session_mod = require("psi.session_manager")
local tui_runtime = require("psi.tui_runtime")

local fake_now = 1000
local write_times = {}
local active_tick = nil
local poll_requests = {}

local saved = {}
local saved_save = session_mod.save
local saved_http_resolver = sched.resolvers["http"]

local stubs = {
  sleep_ms = function(ms)
    assert(ms == 100, "scheduler shortened a requested sleep")
  end,
  time_ms = function()
    return fake_now
  end,
  tui_size = function()
    return { width = 80, height = 24 }
  end,
  tui_write = function()
    write_times[#write_times + 1] = fake_now
  end,
  tui_set_tick_handler = function(fn)
    active_tick = fn
  end,
  host_tick = function()
    if active_tick ~= nil then
      active_tick()
    end
  end,
  tui_set_tool_progress_handler = function() end,
  tui_set_alt_screen_active = function() end,
  stdout_write = function() end,
}

local keys = {
  { key = "text", text = "hello" },
  { key = "enter" },
  { key = "ctrl-d" },
}
local ki = 0
stubs.tui_poll_key = function(ms)
  if ms == 0 then
    return nil
  end
  ki = ki + 1
  return keys[ki] or { key = "ctrl-d" }
end

for k, v in pairs(stubs) do
  saved[k] = psi[k]
  psi[k] = v
end
session_mod.save = function()
  return true
end
sched.resolvers["http"] = function(req)
  poll_requests[#poll_requests + 1] = req.ms
  fake_now = fake_now + (req.ms or 0)
  return nil, false
end

local results = {}
package.loaded["test_sched_provider"] = {
  run_turn = function(opts)
    local obs = opts.observer or {}
    -- Initial busy paint at t=1000 happens during submit before run_turn;
    -- advance to t=1100 and deliver delta 1.
    fake_now = 1100
    obs.on_assistant_text_delta("delta1 ")
    sched.yield_tick()
    results.after_d1 = #write_times
    results.d1_time = write_times[#write_times]

    -- Delta 2 arrives 4ms later (inside the 16ms throttle window): must defer
    -- and clamp the next 50ms http_poll to 12ms.
    fake_now = 1104
    obs.on_assistant_text_delta("delta2 ")
    sched.sleep_ms(100)
    sched.http_poll("fake-handle", 50)
    results.clamped_ms = poll_requests[#poll_requests]
    -- Next tick at t=1116 flushes deferred delta 2.
    sched.yield_tick()
    results.after_d2 = #write_times
    results.d2_time = write_times[#write_times]

    -- Empty poll timeout 50ms later (t=1166, < 80ms since last paint at 1116):
    -- must NOT paint a standalone spinner-only frame.
    fake_now = 1166
    sched.yield_tick()
    results.after_50ms_idle = #write_times

    -- Delta 3 arrives 2ms later (t=1168): paints immediately without being
    -- blocked by a spinner-only frame.
    fake_now = 1168
    obs.on_assistant_text_delta("delta3")
    sched.yield_tick()
    results.after_d3 = #write_times
    results.d3_time = write_times[#write_times]

    -- Pause for 80ms (t=1248): standalone spinner redraw must fire.
    fake_now = 1248
    sched.yield_tick()
    results.after_80ms_pause = #write_times
    results.pause_time = write_times[#write_times]

    return true, "delta1 delta2 delta3"
  end,
  has_auth = function()
    return true
  end,
}

registry.register_api("test-sched-api", { module = "test_sched_provider" })
registry.register_provider("test-sched-prov", { api = "test-sched-api" })
registry.register_model("test-sched-prov/mock", {
  provider = "test-sched-prov",
  api = "test-sched-api",
  context_window = 100000,
})

local ok, err = pcall(tui_runtime.run, { model = "test-sched-prov/mock" })

for k, v in pairs(saved) do
  psi[k] = v
end
session_mod.save = saved_save
sched.resolvers["http"] = saved_http_resolver
package.loaded["test_sched_provider"] = nil

assert(ok, tostring(err))
assert(results.d1_time == 1100, "delta 1 should paint at 1100, got " .. tostring(results.d1_time))
assert(
  results.clamped_ms == 12,
  "expected deferred dirty frame to clamp 50ms poll to 12ms, got " .. tostring(results.clamped_ms)
)
assert(
  results.after_d2 == results.after_d1 + 1 and results.d2_time == 1116,
  "delta 2 should flush at 1116, got time=" .. tostring(results.d2_time)
)
assert(
  results.after_50ms_idle == results.after_d2,
  "50ms idle tick during active streaming should not paint spinner-only frame"
)
assert(
  results.after_d3 == results.after_d2 + 1 and results.d3_time == 1168,
  "delta 3 should paint immediately at 1168, got time=" .. tostring(results.d3_time)
)
assert(
  results.after_80ms_pause == results.after_d3 + 1 and results.pause_time == 1248,
  "80ms pause should paint standalone spinner frame at 1248"
)

return "ok"
