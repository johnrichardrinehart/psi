-- psi.providers: small provider/model/API registry.
--
-- This keeps provider selection policy in Lua instead of scattering it
-- across the agent loop. It is intentionally compact: providers still
-- implement their own wire adapters, while this module records routing,
-- defaults, model metadata, and compatibility flags.

local M = {}

local providers = {}
local apis = {}
local models = {}
local all_models_cache = nil
local all_models_cache_or = nil

local function copy_table(t)
  local out = {}
  for k, v in pairs(t or {}) do
    if type(v) == "table" then
      out[k] = copy_table(v)
    else
      out[k] = v
    end
  end
  return out
end

function M.register_provider(name, spec)
  if type(name) ~= "string" or name == "" then
    return false, "provider name is required"
  end
  spec = copy_table(spec or {})
  spec.name = name
  providers[name] = spec
  return true
end

function M.register_api(name, spec)
  if type(name) ~= "string" or name == "" then
    return false, "api name is required"
  end
  spec = copy_table(spec or {})
  spec.name = name
  apis[name] = spec
  return true
end

function M.register_model(id, spec)
  if type(id) ~= "string" or id == "" then
    return false, "model id is required"
  end
  spec = copy_table(spec or {})
  spec.id = id
  models[id] = spec
  all_models_cache = nil
  return true
end

function M.provider(name)
  return providers[name]
end

function M.api(name)
  return apis[name]
end

function M.model(id)
  local exact = models[id]
  if exact then
    return exact
  end
  if type(id) ~= "string" or id == "" then
    return nil
  end

  local slug = id
  local prefix = "openrouter/"
  if slug:sub(1, #prefix) == prefix then
    slug = slug:sub(#prefix + 1)
  else
    local owner = slug:match("^([^/]+)/")
    if owner and providers[owner] then
      return nil
    end
  end

  local ok, openrouter_models = pcall(require, "psi.providers.openrouter_models")
  local meta = ok and openrouter_models and openrouter_models.model(slug)
  if type(meta) ~= "table" then
    return nil
  end

  local out = copy_table(meta)
  out.id = prefix .. slug
  out.provider = "openrouter"
  out.api = "openrouter-chat-completions"
  return out
end

function M.all_providers()
  local out = {}
  for name, spec in pairs(providers) do
    out[#out + 1] = { name = name, api = spec.api, default_model = spec.default_model }
  end
  table.sort(out, function(a, b)
    return a.name < b.name
  end)
  return out
end

function M.all_apis()
  local out = {}
  for name, spec in pairs(apis) do
    out[#out + 1] = { name = name, module = spec.module, compat = copy_table(spec.compat or {}) }
  end
  table.sort(out, function(a, b)
    return a.name < b.name
  end)
  return out
end

function M.all_models()
  local ok, openrouter_models = pcall(require, "psi.providers.openrouter_models")
  local openrouter_all = ok and openrouter_models and openrouter_models.all()

  if all_models_cache == nil or all_models_cache_or ~= openrouter_all then
    local built = {}
    local seen = {}
    for id, spec in pairs(models) do
      local item = copy_table(spec)
      item.id = id
      seen[id] = true
      built[#built + 1] = item
    end
    if type(openrouter_all) == "table" then
      for slug, spec in pairs(openrouter_all) do
        local id = "openrouter/" .. slug
        if not seen[id] then
          local item = copy_table(spec)
          item.id = id
          item.provider = "openrouter"
          item.api = "openrouter-chat-completions"
          built[#built + 1] = item
        end
      end
    end
    table.sort(built, function(a, b)
      return a.id < b.id
    end)
    all_models_cache = built
    all_models_cache_or = openrouter_all
  end

  return copy_table(all_models_cache)
end

local function env(name, fallback)
  local v = os.getenv(name)
  if v and v ~= "" then
    return v
  end
  return fallback
end

local function canonical_id(provider_name, model_id)
  if type(provider_name) ~= "string" or provider_name == "" then
    return model_id
  end
  if type(model_id) ~= "string" or model_id == "" then
    return model_id
  end
  return provider_name .. "/" .. model_id
end

M.register_api("anthropic-messages", {
  module = "psi.providers.anthropic",
  compat = {
    supports_reasoning = true,
    supports_tool_use = true,
    thinking_format = "anthropic",
  },
})

M.register_api("ollama-chat", {
  module = "psi.providers.ollama",
  compat = {
    supports_tool_use = true,
    thinking_format = "openai-compatible",
  },
})

M.register_api("openrouter-chat-completions", {
  module = "psi.providers.openrouter",
  compat = {
    supports_tool_use = true,
    supports_reasoning_effort = false,
    max_tokens_field = "max_tokens",
  },
})

M.register_api("openai-codex-responses", {
  module = "psi.providers.openai_codex",
  compat = {
    supports_tool_use = true,
    supports_reasoning_effort = true,
    thinking_format = "openai-responses",
  },
})

M.register_api("pi-messages", {
  module = "psi.providers.radius",
  compat = { supports_tool_use = true, supports_reasoning = true },
})

M.register_api("copilot-responses", {
  module = "psi.providers.github_copilot",
  compat = { supports_tool_use = true, thinking_format = "openai-responses" },
})

M.register_api("meta-responses", {
  module = "psi.providers.meta",
  compat = { supports_tool_use = true, thinking_format = "openai-responses" },
})

M.register_api("xai-chat-completions", {
  module = "psi.providers.xai",
  compat = { supports_tool_use = true },
})

M.register_api("moonshot-messages", {
  module = "psi.providers.moonshot",
  compat = {
    supports_reasoning = true,
    supports_tool_use = true,
    thinking_format = "anthropic",
  },
})

M.register_provider("anthropic", {
  display_name = "Anthropic",
  api = "anthropic-messages",
  model_env = "PSI_ANTHROPIC_MODEL",
  default_model = "claude-opus-4-8",
  auth = {
    api_key = { env = "ANTHROPIC_API_KEY" },
  },
})

M.register_provider("ollama", {
  display_name = "Ollama",
  api = "ollama-chat",
  model_env = "PSI_OLLAMA_MODEL",
  default_model = "llama3.1:latest",
  auth = {},
})

M.register_provider("openrouter", {
  display_name = "OpenRouter",
  api = "openrouter-chat-completions",
  model_env = "PSI_OPENROUTER_MODEL",
  default_model = "google/gemini-3-flash-preview",
  auth = {
    api_key = { env = "OPENROUTER_API_KEY" },
  },
})

M.register_provider("openai-codex", {
  display_name = "OpenAI Codex",
  api = "openai-codex-responses",
  model_env = "PSI_OPENAI_CODEX_MODEL",
  default_model = "gpt-5.5",
  auth = {
    oauth = {
      label = "OpenAI account",
      module = "psi.providers.oauth_openai_codex",
    },
  },
})

M.register_provider("radius", {
  display_name = "Radius",
  api = "pi-messages",
  model_env = "PSI_RADIUS_MODEL",
  default_model = "balanced",
  auth = {
    api_key = { env = "RADIUS_API_KEY" },
    oauth = { label = "Radius account", module = "psi.providers.oauth_radius" },
  },
})

M.register_model("radius/balanced", {
  provider = "radius",
  api = "pi-messages",
  context_window = 1048576,
  max_output_tokens = 65536,
  reasoning = true,
  supports_tool_use = true,
  input = { "text", "image" },
})

M.register_provider("github-copilot", {
  display_name = "GitHub Copilot",
  api = "copilot-responses",
  model_env = "PSI_GITHUB_COPILOT_MODEL",
  default_model = "gpt-5-mini",
  auth = {
    oauth = { label = "GitHub account", module = "psi.providers.oauth_github_copilot" },
  },
})

M.register_model("github-copilot/gpt-5-mini", {
  provider = "github-copilot",
  api = "copilot-responses",
  supports_tool_use = true,
  input = { "text" },
})

M.register_provider("meta", {
  display_name = "Meta Muse",
  api = "meta-responses",
  model_env = "PSI_META_MODEL",
  default_model = "muse-spark-1.3",
  auth = {
    api_key = { env = "META_API_KEY" },
    oauth = { label = "Meta account", module = "psi.providers.oauth_meta" },
  },
})

M.register_model("meta/muse-spark-1.3", {
  provider = "meta",
  api = "meta-responses",
  supports_tool_use = true,
  input = { "text" },
})

M.register_provider("xai", {
  display_name = "xAI Grok",
  api = "xai-chat-completions",
  model_env = "PSI_XAI_MODEL",
  default_model = "grok-4.7",
  auth = {
    api_key = { env = "XAI_API_KEY" },
    oauth = { label = "xAI account", module = "psi.providers.oauth_xai" },
  },
})

M.register_model("xai/grok-4.7", {
  provider = "xai",
  api = "xai-chat-completions",
  context_window = 500000,
  max_output_tokens = 500000,
  supports_tool_use = true,
  input = { "text", "image" },
})

M.register_provider("moonshot", {
  display_name = "Moonshot (Kimi For Coding)",
  api = "moonshot-messages",
  model_env = "PSI_MOONSHOT_MODEL",
  default_model = "k3",
  auth = {
    api_key = { env = "KIMI_API_KEY" },
  },
})

M.register_model("anthropic/claude-opus-4-8", {
  provider = "anthropic",
  api = "anthropic-messages",
  context_window = 1000000,
  max_output_tokens = 128000,
  reasoning = true,
  input = { "text", "image" },
})

M.register_model("anthropic/claude-opus-4-7", {
  provider = "anthropic",
  api = "anthropic-messages",
  context_window = 1000000,
  max_output_tokens = 128000,
  reasoning = true,
  input = { "text", "image" },
})

M.register_model("ollama/llama3.1:latest", {
  provider = "ollama",
  api = "ollama-chat",
  local_model = true,
})

M.register_model("openrouter/google/gemini-3-flash-preview", {
  provider = "openrouter",
  api = "openrouter-chat-completions",
  context_window = 1048576,
  max_output_tokens = 65536,
  reasoning = true,
  supports_tool_use = true,
  input = { "text", "image" },
})

M.register_model("openai-codex/gpt-5.6-terra", {
  provider = "openai-codex",
  api = "openai-codex-responses",
  context_window = 272000,
  max_output_tokens = 128000,
  reasoning = true,
  supports_tool_use = true,
  input = { "text", "image" },
})

M.register_model("openai-codex/gpt-5.6-sol", {
  provider = "openai-codex",
  api = "openai-codex-responses",
  context_window = 272000,
  max_output_tokens = 128000,
  reasoning = true,
  supports_tool_use = true,
  input = { "text", "image" },
})

M.register_model("openai-codex/gpt-5.6-luna", {
  provider = "openai-codex",
  api = "openai-codex-responses",
  context_window = 272000,
  max_output_tokens = 128000,
  reasoning = true,
  supports_tool_use = true,
  input = { "text", "image" },
})

M.register_model("openai-codex/gpt-5.5", {
  provider = "openai-codex",
  api = "openai-codex-responses",
  context_window = 272000,
  max_output_tokens = 128000,
  reasoning = true,
  supports_tool_use = true,
  input = { "text", "image" },
})

M.register_model("openai-codex/gpt-5.4", {
  provider = "openai-codex",
  api = "openai-codex-responses",
  context_window = 272000,
  max_output_tokens = 128000,
  reasoning = true,
  supports_tool_use = true,
  input = { "text", "image" },
})

M.register_model("openai-codex/gpt-5.4-mini", {
  provider = "openai-codex",
  api = "openai-codex-responses",
  context_window = 272000,
  max_output_tokens = 128000,
  reasoning = true,
  supports_tool_use = true,
  input = { "text", "image" },
})

M.register_model("openai-codex/gpt-5.3-codex", {
  provider = "openai-codex",
  api = "openai-codex-responses",
  context_window = 272000,
  max_output_tokens = 128000,
  reasoning = true,
  supports_tool_use = true,
  input = { "text", "image" },
})

M.register_model("openai-codex/gpt-5.3-codex-spark", {
  provider = "openai-codex",
  api = "openai-codex-responses",
  context_window = 128000,
  max_output_tokens = 128000,
  reasoning = true,
  supports_tool_use = true,
  input = { "text" },
})

M.register_model("moonshot/k3", {
  provider = "moonshot",
  api = "moonshot-messages",
  context_window = 1048576,
  max_output_tokens = 65536,
  reasoning = true,
  supports_tool_use = true,
  input = { "text" },
})

M.register_model("moonshot/kimi-for-coding", {
  provider = "moonshot",
  api = "moonshot-messages",
  context_window = 262144,
  max_output_tokens = 16384,
  reasoning = true,
  supports_tool_use = true,
  input = { "text" },
})

M.register_model("moonshot/kimi-for-coding-highspeed", {
  provider = "moonshot",
  api = "moonshot-messages",
  context_window = 262144,
  max_output_tokens = 16384,
  reasoning = true,
  supports_tool_use = true,
  input = { "text" },
})

function M.resolve_model(provider_name, requested)
  local p = providers[provider_name]
  if not p then
    return requested
  end
  if requested and requested ~= "" then
    return requested
  end
  local ok, settings = pcall(require, "psi.settings_manager")
  if ok and settings then
    local configured = settings.get("defaults.model", nil)
    if type(configured) == "string" and configured ~= "" then
      local prefix = provider_name .. "/"
      if configured:sub(1, #prefix) == prefix then
        return configured:sub(#prefix + 1)
      end
      if settings.get("defaults.provider", nil) == provider_name then
        return configured
      end
    end
  end
  return env(p.model_env, p.default_model)
end

-- Pi's default-model priority, restricted to providers Psi implements.
local FALLBACK_PROVIDER_ORDER = {
  "anthropic",
  "openai-codex",
  "radius",
  "github-copilot",
  "openrouter",
  "xai",
  "moonshot",
  "meta",
}

local function first_authenticated_provider()
  local checked = { ollama = true }
  for _, name in ipairs(FALLBACK_PROVIDER_ORDER) do
    checked[name] = true
    if providers[name] and M.provider_has_auth(name) then
      return providers[name]
    end
  end
  -- New providers can be available without a preferred default. Ollama's
  -- auth check does not establish that a local server is running.
  for _, item in ipairs(M.all_providers()) do
    if not checked[item.name] and M.provider_has_auth(item.name) then
      return providers[item.name]
    end
  end
end

local function split_model_ref(model)
  if type(model) == "string" then
    local name, id = model:match("^([^/]+)/(.+)$")
    if name and providers[name] then
      return providers[name], id
    end
  end
end

function M.resolve_route(model)
  local spec, id = split_model_ref(model)
  if spec then
    return spec, id
  end

  local env_provider = os.getenv("PSI_PROVIDER")
  if env_provider and providers[env_provider] then
    return providers[env_provider], model
  end

  local ok, settings = pcall(require, "psi.settings_manager")
  if ok and settings then
    local configured_model = settings.get("defaults.model", nil)
    local configured_spec, configured_id = split_model_ref(configured_model)
    if
      (not model or model == "")
      and configured_spec
      and M.provider_has_auth(configured_spec.name)
    then
      return configured_spec, configured_id
    end
    local configured_provider = settings.get("defaults.provider", nil)
    if providers[configured_provider] and M.provider_has_auth(configured_provider) then
      return providers[configured_provider], model
    end
    if
      configured_spec
      and (model == configured_id or models[canonical_id(configured_spec.name, model)])
      and M.provider_has_auth(configured_spec.name)
    then
      return configured_spec, model
    end
    -- A bare ID from another registered provider is not a model override
    -- within the default provider. Match locally before the auth fallback.
    for _, item in ipairs(M.all_providers()) do
      if models[canonical_id(item.name, model)] and M.provider_has_auth(item.name) then
        return providers[item.name], model
      end
    end
  end

  return first_authenticated_provider(), model
end

function M.resolve_descriptor(model)
  local spec, requested = M.resolve_route(model)
  if not spec then
    return nil
  end
  local real_model = M.resolve_model(spec.name, requested)
  local fallback = spec.name == "openrouter" and M.model(real_model) or models[real_model]
  local meta = M.model(canonical_id(spec.name, real_model)) or fallback or {}
  local out = copy_table(meta)
  out.provider = spec.name
  out.api = out.api or spec.api
  out.compat = copy_table((apis[out.api] and apis[out.api].compat) or {})
  out.id = real_model
  out.model = real_model
  out.ref = canonical_id(spec.name, real_model)
  return out
end

function M.load_provider(spec)
  if not spec or not spec.api then
    return nil
  end
  return M.load_api(spec.api)
end

function M.load_api(api_name)
  local spec = apis[api_name]
  if not spec or not spec.module then
    return nil
  end
  return require(spec.module)
end

-- Must never throw; the resolver treats this as total.
function M.provider_has_auth(provider_name)
  local spec = providers[provider_name]
  if not spec then
    return false
  end
  local ok, mod = pcall(M.load_api, spec.api)
  if not ok or type(mod) ~= "table" then
    return false
  end
  if type(mod.has_auth) ~= "function" then
    return true
  end
  local ok_call, result = pcall(mod.has_auth)
  return ok_call and result == true
end

return M
