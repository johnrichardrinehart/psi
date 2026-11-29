--[==[psi-test
expect = "ok"
env = { PSI_OPENROUTER_MODELS_CACHE = "{TMP}/openrouter_models_all.json", OPENROUTER_API_KEY = "" }
[[files]]
path = "openrouter_models_all.json"
json = { "openai/gpt-5.1-codex" = { context_window = 400000, max_output_tokens = 128000, reasoning = true, supports_tool_use = true, input = ["text"] } }
]==]
local openrouter_models = require("psi.providers.openrouter_models")
local registry = require("psi.api_registry")
local http_calls = 0
psi.http_get = function()
  http_calls = http_calls + 1
  return 200,
    '{"data":[{"id":"acme/new-model","context_length":65536,"supported_parameters":["tools"],"architecture":{"modality":"text->text"}}]}'
end

local all = openrouter_models.all()
assert(http_calls == 0, "expected 0 HTTP calls with warm cache, got " .. tostring(http_calls))
assert(all["openai/gpt-5.1-codex"] ~= nil)

local function has_model(list, id)
  for _, m in ipairs(list) do
    if m.id == id then
      return true
    end
  end
  return false
end

assert(has_model(registry.all_models(), "openrouter/openai/gpt-5.1-codex"))
assert(http_calls == 0)

-- Registering a local model invalidates the cached list.
registry.register_model("anthropic/test-cache-model", { provider = "anthropic" })
assert(has_model(registry.all_models(), "anthropic/test-cache-model"))

-- Missing-slug lookup refreshes OpenRouter and invalidates the registry cache.
assert(openrouter_models.model("acme/new-model") ~= nil)
assert(http_calls == 1)
assert(has_model(registry.all_models(), "openrouter/acme/new-model"))

-- Cold empty cache without an OpenRouter key must not fetch in all(),
-- yet must still refresh on demand in model().
assert(psi.file_write(openrouter_models.cache_path(), "{}"))
openrouter_models._reset_for_tests()
assert(next(openrouter_models.all()) == nil)
assert(http_calls == 1)
assert(not has_model(registry.all_models(), "openrouter/acme/new-model"))
assert(openrouter_models.model("acme/new-model") ~= nil)
assert(http_calls == 2)
assert(has_model(registry.all_models(), "openrouter/acme/new-model"))

local listed = registry.all_models()
for _, model in ipairs(listed) do
  if model.id == "openrouter/acme/new-model" then
    model.id = "changed"
    model.input[1] = "changed"
  end
end
for _, model in ipairs(registry.all_models()) do
  assert(model.id ~= "changed")
  if model.id == "openrouter/acme/new-model" then
    assert(model.input[1] == "text")
  end
end

psi.http_get = function()
  return 503, ""
end
assert(not openrouter_models.refresh())
assert(has_model(registry.all_models(), "openrouter/acme/new-model"))
psi.http_get = function()
  return 200, "{}"
end
assert(not openrouter_models.refresh())
assert(has_model(registry.all_models(), "openrouter/acme/new-model"))
psi.http_get = function()
  return 200, '{"data":[]}'
end
assert(openrouter_models.refresh())
assert(not has_model(registry.all_models(), "openrouter/acme/new-model"))

return "ok"
