--[==[psi-test
expect = "ok"
env = { XDG_CONFIG_HOME = "{TMP}/xdg", HOME = "{TMP}/home", PSI_AUTH_FILE = "{TMP}/auth.json", PSI_OPENROUTER_MODELS_CACHE = "{TMP}/or.json" }
[[files]]
path = "auth.json"
json = { "openai-codex" = { type = "oauth", access = "tok", refresh = "ref", expires = 9999999999999, accountId = "acct" } }
[[files]]
path = "or.json"
json = {}
]==]
local tui_runtime = require("psi.tui_runtime")
local settings = require("psi.settings_manager")
local registry = require("psi.api_registry")
local agent = require("psi.agent_session")

-- First Enter accepts inline completion; second submits.
tui_runtime._debug_edit_keys(
  "/model openai-codex/gpt-5.4-mini",
  nil,
  { { key = "enter" }, { key = "enter" } },
  false,
  { persist_settings = true }
)

settings.reload()
assert(
  settings.get("defaults.model", nil) == "openai-codex/gpt-5.4-mini",
  "expected defaults.model persisted, got " .. tostring(settings.get("defaults.model", nil))
)

agent.set_model(nil)
agent.configure({})
local desc = registry.resolve_descriptor(nil)
assert(desc ~= nil and desc.ref == "openai-codex/gpt-5.4-mini", "expected remembered model")

tui_runtime._debug_edit_keys("", 0, { { key = "ctrl-p" } }, false, { persist_settings = true })
settings.reload()
local cycled = settings.get("defaults.model", nil)
assert(
  type(cycled) == "string" and cycled ~= "" and cycled ~= "openai-codex/gpt-5.4-mini",
  "expected cycled model persisted, got " .. tostring(cycled)
)

-- remember_model(name) must resolve `name` directly even when override_model differs.
agent.set_model("openai-codex/gpt-5.4-mini")
assert(agent.remember_model("openai-codex/gpt-5.4"))
settings.reload()
assert(
  settings.get("defaults.model", nil) == "openai-codex/gpt-5.4",
  "expected remember_model to ignore prior override, got "
    .. tostring(settings.get("defaults.model", nil))
)

return "ok"
