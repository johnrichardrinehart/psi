--[==[psi-test
expect = "ok"
env = { PSI_OPENROUTER_MODELS_CACHE = "{TMP}/openrouter_models.json" }
[[files]]
path = "openrouter_models.json"
json = { "google/gemini-3-flash-preview" = { context_window = 1048576, max_output_tokens = 65536, reasoning = true, supports_tool_use = true, input = ["text", "image"] } }
]==]
-- Registered non-OpenRouter providers must never fall through to
-- openrouter_models (which would trigger a blocking OpenRouter HTTP
-- catalog fetch on cache miss or hijack the provider's API metadata).
local openrouter_models = require("psi.providers.openrouter_models")
local registry = require("psi.api_registry")

local http_calls = 0
local saved_http_get = psi.http_get
psi.http_get = function()
  http_calls = http_calls + 1
  return 500, ""
end

local ok, err = pcall(function()
  openrouter_models._reset_for_tests()

  assert(registry.model("openai-codex/nonexistent-model") == nil)
  assert(registry.model("anthropic/nonexistent-model") == nil)
  assert(
    http_calls == 0,
    "non-OpenRouter provider model() must not hit HTTP, got " .. tostring(http_calls)
  )

  local ollama_hf = registry.resolve_descriptor("ollama/hf.co/unsloth/qwen3")
  assert(ollama_hf and ollama_hf.provider == "ollama" and ollama_hf.api == "ollama-chat")
  assert(
    http_calls == 0,
    "ollama slashed model must not hit OpenRouter HTTP, got " .. tostring(http_calls)
  )

  -- A non-OpenRouter model whose tail happens to match a cached OpenRouter
  -- slug must keep its own provider API rather than inheriting OpenRouter's.
  local ollama_overlap = registry.resolve_descriptor("ollama/google/gemini-3-flash-preview")
  assert(
    ollama_overlap and ollama_overlap.provider == "ollama" and ollama_overlap.api == "ollama-chat"
  )
  assert(http_calls == 0)

  registry.register_model("openrouter/vendor/local-only", { provider = "openrouter" })
  assert(registry.resolve_descriptor("openrouter/vendor/local-only").id == "vendor/local-only")
  assert(http_calls == 0, "exact local hits must not fetch the catalog")

  -- OpenRouter prefixed and unprefixed non-provider vendor slugs still resolve.
  local or_full = registry.model("openrouter/google/gemini-3-flash-preview")
  local or_slug = registry.model("google/gemini-3-flash-preview")
  assert(or_full and or_full.provider == "openrouter" and or_full.context_window == 1048576)
  assert(or_slug and or_slug.provider == "openrouter" and or_slug.context_window == 1048576)
  assert(http_calls == 0)
end)

psi.http_get = saved_http_get
assert(ok, tostring(err))
return "ok"
