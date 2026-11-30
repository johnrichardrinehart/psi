--[==[psi-test
expect = "ok"
env = { PSI_PROVIDER = "", PSI_MODEL = "", PSI_THINKING = "", XDG_CONFIG_HOME = "{TMP}/xdg", HOME = "{TMP}/home", PSI_AUTH_FILE = "{TMP}/auth.json" }
[[files]]
path = "xdg/psi/settings.json"
json = { defaults = { model = "moonshot/k3" } }
[[files]]
path = "auth.json"
json = { "openai-codex" = { type = "oauth", access = "tok", refresh = "ref", expires = 9999999999999, accountId = "acct" }, moonshot = { type = "api_key", key = "sk-moonshot-test" } }
]==]
local agent = require("psi.agent_session")
local registry = require("psi.api_registry")
local settings = require("psi.settings_manager")
local text = require("psi.tui_text")
local tui = require("psi.tui_status")

settings.reload()
agent.set_model(nil)
agent.configure({})

local d0 = agent.model_descriptor()
assert(d0 and d0.ref == "moonshot/k3", "expected default ref moonshot/k3")
assert(d0.reasoning == true, "expected reasoning metadata")
assert(agent.thinking_level_for(d0) == "medium", "expected default medium thinking")

-- effective_model() must preserve the provider prefix so callers round-trip cleanly.
local eff = agent.effective_model()
assert(eff == "moonshot/k3", "expected prefixed effective_model, got " .. tostring(eff))
local d_eff = agent.model_descriptor(eff)
assert(d_eff and d_eff.ref == "moonshot/k3" and d_eff.reasoning == true)

-- Even when a bare model id is resolved directly, defaults.model's authenticated
-- provider must take precedence over higher-priority fallback providers (openai-codex).
local d_bare = registry.resolve_descriptor("k3")
assert(
  d_bare and d_bare.ref == "moonshot/k3",
  "expected bare model to stay on moonshot, got " .. tostring(d_bare and d_bare.ref)
)
assert(d_bare.reasoning == true)
assert(registry.resolve_descriptor("gpt-5.5").ref == "openai-codex/gpt-5.5")
assert(agent.thinking_level_for(d_bare) == "medium")

-- Status bar preserves provider metadata whether given a full ref or (provider, id).
local bar_ref = text.strip_ansi(tui.status_bar({ model = "moonshot/k3" }))
assert(bar_ref:find("1.0M", 1, true) ~= nil, "expected 1.0M context window in " .. bar_ref)
assert(bar_ref:find("k3", 1, true) ~= nil, "expected model id in " .. bar_ref)
assert(bar_ref:find("medium", 1, true) ~= nil, "expected thinking level in " .. bar_ref)

local bar_pair = text.strip_ansi(tui.status_bar({
  model = "k3",
  provider = "moonshot",
}))
assert(bar_pair:find("1.0M", 1, true) ~= nil, "expected 1.0M context window in " .. bar_pair)
assert(bar_pair:find("medium", 1, true) ~= nil, "expected thinking level in " .. bar_pair)

-- Explicit provider/model ref still overrides defaults.model.
local d_codex = registry.resolve_descriptor("openai-codex/gpt-5.5")
assert(d_codex and d_codex.ref == "openai-codex/gpt-5.5" and d_codex.provider == "openai-codex")

-- Explicit defaults.provider still takes precedence over defaults.model's provider
-- for bare model ids.
local orig_get = settings.get
settings.get = function(key, default)
  if key == "defaults.provider" then
    return "openai-codex"
  end
  return orig_get(key, default)
end
local d_explicit_provider = registry.resolve_descriptor("gpt-5.5")
assert(
  d_explicit_provider and d_explicit_provider.ref == "openai-codex/gpt-5.5",
  "expected explicit defaults.provider to win for bare model"
)
settings.get = orig_get

return "ok"
