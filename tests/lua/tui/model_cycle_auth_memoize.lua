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
local registry = require("psi.api_registry")

-- Cycling models (Ctrl-P) must check auth at most once per unique provider
-- rather than once per model entry.
local orig_has_auth = registry.provider_has_auth
local auth_calls = {}
registry.provider_has_auth = function(provider)
  local name = provider or "<none>"
  auth_calls[name] = (auth_calls[name] or 0) + 1
  return orig_has_auth(provider)
end

assert(registry.register_model("test-providerless-model", {}))
tui_runtime._debug_edit_keys("", 0, { { key = "ctrl-p" } }, false, {})
registry.provider_has_auth = orig_has_auth

local checked = 0
for provider, count in pairs(auth_calls) do
  checked = checked + 1
  assert(
    count == 1,
    "expected 1 auth check for " .. tostring(provider) .. ", got " .. tostring(count)
  )
end
assert(checked >= 1, "expected at least one provider auth check")

return "ok"
