-- boot.lua: psi Lua bootstrap. The C layer has already:
--   1. Set package.path to locate lua/psi/*.lua modules.
--   2. Created a `psi` global table populated with FFI primitives.
--
-- Subsystems attach lazily onto `psi` via __index and package.preload
-- wrappers so headless invocations (--eval, --print) avoid loading TUI,
-- doc, provider, and tool modules until first access, while preserving
-- every boot-time initialization hook for both `psi.<name>` and direct
-- `require("psi.<module>")` callers.

-- Pause GC during bootstrap so no collection sweeps run before ready;
-- PSI_GC_MODE activates at the end.
collectgarbage("stop")

local function load_raw_module(modname)
  package.preload[modname] = nil
  local loaded = package.loaded[modname]
  if loaded ~= nil then
    return loaded
  end
  local errs = {}
  local searchers = package.searchers
  for i = 2, #searchers do
    local loader, extra = searchers[i](modname)
    if type(loader) == "function" then
      local res = loader(modname, extra)
      if res ~= nil then
        package.loaded[modname] = res
      elseif package.loaded[modname] == nil then
        package.loaded[modname] = true
      end
      return package.loaded[modname]
    elseif type(loader) == "string" then
      errs[#errs + 1] = loader
    end
  end
  error("module '" .. modname .. "' not found:" .. table.concat(errs))
end

local function load_extension(acquire, name, label)
  local ok, ext = pcall(acquire, name)
  if not ok then
    psi.notice.error(
      "psi: " .. label .. " failed to load: " .. tostring(ext),
      { source = "extension-loader" }
    )
  elseif type(ext) == "function" then
    local inv_ok, inv_err = pcall(ext, psi)
    if not inv_ok then
      psi.notice.error(
        "psi: " .. label .. " failed during init: " .. tostring(inv_err),
        { source = "extension-loader" }
      )
    end
  end
end

local builtin_extensions_installed = false
local btw_installed = false
local render_hooks_installed = false
local boot_extensions_done = false
local is_reboot = rawget(psi, "_boot_loaded") == true
rawset(psi, "_boot_loaded", true)

local function register_default_render_hooks(render)
  if render_hooks_installed then
    return
  end
  render_hooks_installed = true

  -- Default event-hook registrations.
  --
  -- Assistant text flows through a line-buffered markdown stream when
  -- PSI_MARKDOWN is not explicitly disabled. The stream accumulates
  -- partial lines between deltas; only complete lines emerge styled.
  -- after-turn flushes any trailing partial line.
  local md_enabled = (os.getenv("PSI_MARKDOWN") ~= "0")
  local md_stream = nil
  local function ensure_md_stream()
    if not md_enabled then
      return nil
    end
    if md_stream == nil then
      md_stream = psi.markdown.new_stream()
    end
    return md_stream
  end

  render.register_hook("assistant-text", function(payload)
    -- When assistant text resumes after a tool result, pi leaves one
    -- blank line between the tool result and the new text. psi's stream
    -- deltas don't end in "\n", so we emit a leading "\n" only on the
    -- first delta of the new text block.
    local sep = render.last_event_kind() == "tool-result" and "\n" or ""
    local text = payload.text or ""
    local stream = ensure_md_stream()
    if stream then
      text = stream:feed(text)
    end
    return sep .. text
  end)

  render.register_hook("after-turn", function()
    if md_stream then
      local tail = md_stream:flush()
      -- Reset fence state across turns so a mid-turn unbalanced ``` does
      -- not bleed into the next turn.
      md_stream.state.in_code_fence = false
      if tail ~= "" then
        return tail
      end
    end
    return ""
  end)
  render.register_hook("tool-call", render.capture_frame)
  render.register_hook("tool-call", render.render_tool_call)
  render.register_hook("tool-result", render.render_tool_result)
  render.register_hook("tool-result", render.release_frame)
  render.register_hook("after-turn", function()
    return "\n"
  end)

  -- Default renderer for reasoning-model thinking in non-TUI modes.
  -- Qwen3, DeepSeek-R1, and similar models emit a separate thinking
  -- stream before (or instead of) visible content; without this hook
  -- REPL / --agent / --print would swallow it entirely and look hung.
  -- Wrap the stream in dim italics with a one-shot "thinking:" label
  -- so the reasoning is visible but visually distinct from the final
  -- answer. Opt out with PSI_SHOW_THINKING=0.
  local thinking_shown = false
  render.register_hook("thinking-delta", function(payload)
    if os.getenv("PSI_SHOW_THINKING") == "0" then
      return ""
    end
    local text = payload and payload.text or ""
    if text == "" then
      return ""
    end
    local pre = thinking_shown and "" or (psi.ansi.dim("thinking: "))
    thinking_shown = true
    return pre .. psi.ansi.dim(text)
  end)
  render.register_hook("after-turn", function()
    -- Reset the one-shot label so the next turn's thinking gets its
    -- own header. Also flush a blank line if thinking was shown, to
    -- separate it from the final answer.
    if thinking_shown then
      thinking_shown = false
      return "\n"
    end
    return ""
  end)

  -- Bridge render events onto psi.events. Extensions subscribe with
  -- psi.events.on(name, fn); the render bus is preserved untouched
  -- because each bridge handler returns nil (contributes "" to the
  -- string-concat contract).
  for _, ev in ipairs({
    "assistant-text",
    "thinking-delta",
    "tool-call",
    "tool-result",
    "before-turn",
    "after-turn",
  }) do
    render.register_hook(ev, function(payload)
      psi.events.emit(ev, payload)
      return nil
    end)
  end
end

psi.extensions = setmetatable(psi.extensions or {}, {
  __index = function(tbl, key)
    if key == "osc52_clipboard" or key == "vim_keybindings" then
      local mod = require("psi.extensions." .. key)
      rawset(tbl, key, mod)
      return mod
    end
    return nil
  end,
})

function psi.install_builtin_extensions()
  builtin_extensions_installed = true
  psi.extensions.osc52_clipboard.register(psi)
  psi.extensions.vim_keybindings.register(psi)
end

local function ensure_builtin_extensions()
  if not builtin_extensions_installed then
    psi.install_builtin_extensions()
  end
end

local function ensure_btw()
  if not btw_installed then
    btw_installed = true
    load_extension(require, "psi.extensions.btw", "packaged extension psi.extensions.btw")
  end
end

-- Wrap modules that carry boot-time side effects in package.preload so
-- both `psi.<name>` and direct `require("psi.<module>")` run their
-- one-time initialization exactly once on first access.
local function register_lazy_init(modname, psi_key, init_fn)
  package.preload[modname] = function()
    local mod = load_raw_module(modname)
    if psi_key then
      rawset(psi, psi_key, mod)
    end
    if init_fn then
      init_fn(mod)
    end
    return mod
  end
end

register_lazy_init("psi.ansi", "ansi", function(m)
  m.autodetect()
end)

register_lazy_init("psi.theme", "theme", function(m)
  m.bootstrap()
  if boot_extensions_done then
    m.apply_configured({ preserve_current = true })
  end
end)

register_lazy_init("psi.api_registry", "providers", function()
  local _ = psi.anthropic
  local _ = psi.ollama
end)

register_lazy_init("psi.render", "render", function(m)
  local _ = psi.theme
  register_default_render_hooks(m)
end)

register_lazy_init("psi.tui_status", "tui", function()
  ensure_builtin_extensions()
end)

register_lazy_init("psi.slash_commands", "commands", function()
  ensure_builtin_extensions()
  ensure_btw()
end)

register_lazy_init("psi.prompt_templates", "prompt_templates", function(m)
  m.load()
  if psi.no_prompt_templates then
    m.set_enabled(false)
  end
  if psi.prompt_template_file then
    m.load_path(psi.prompt_template_file)
  end
end)

register_lazy_init("psi.doc", "doc", function(m)
  -- Populate the registries that doc.bootstrap() harvests.
  local _ = psi.commands
  local _ = psi.tools
  local _ = psi.keybindings
  local _ = psi.providers
  m.bootstrap(psi)
end)

-- Map public psi.<key> fields to their underlying Lua module names.
local LAZY_MODULES = {
  prelude = "psi.prelude",
  platform = "psi.platform",
  path = "psi.path_utils",
  notice = "psi.notice",
  trust = "psi.trust",
  sched = "psi.sched",
  events = "psi.event_bus",
  ansi = "psi.ansi",
  diff = "psi.diff",
  records = "psi.records",
  context = "psi.context",
  settings = "psi.settings_manager",
  theme = "psi.theme",
  providers = "psi.api_registry",
  resources = "psi.resource_loader",
  session = "psi.session_manager",
  tools = "psi.tools",
  anthropic = "psi.providers.anthropic",
  ollama = "psi.providers.ollama",
  prompt = "psi.prompt",
  keybindings = "psi.keybindings",
  agent = "psi.agent_session",
  agent_runtime = "psi.agent_session_runtime",
  render = "psi.render",
  commands = "psi.slash_commands",
  prompt_templates = "psi.prompt_templates",
  tui = "psi.tui_status",
  tui_layout = "psi.tui_layout",
  modes = "psi.modes",
  markdown = "psi.markdown",
  doc = "psi.doc",
}

local function resolve_project_trust()
  local trusted = psi.trust.resolve({ interactive = psi.interactive })
  rawset(psi, "project_trusted", trusted)
  if not trusted then
    psi.trust.notice_if_skipped()
  end
  return trusted
end

setmetatable(psi, {
  __index = function(tbl, key)
    if key == "project_trusted" then
      return resolve_project_trust()
    end
    local modname = LAZY_MODULES[key]
    if modname then
      local mod = require(modname)
      rawset(tbl, key, mod)
      return mod
    end
    return nil
  end,
})

-- Convenience shim so user code can write psi.tool_call(name, input).
function psi.tool_call(name, input)
  return psi.tools.dispatch_alist(name, input)
end

-- Project-local resources are gated behind workspace trust; resolve it
-- eagerly when ./.psi exists (for interactive prompts and skip notices),
-- or defer when no project-local .psi directory is present.
do
  local dotpsi = (psi.cwd() or ".") .. "/.psi"
  if type(psi.trust_override) == "boolean" then
    rawset(psi, "project_trusted", psi.trust_override)
    if not psi.trust_override and psi.file_exists(dotpsi) then
      psi.trust.notice_if_skipped()
    end
  elseif psi.file_exists(dotpsi) then
    resolve_project_trust()
  end
end

-- Extension discovery: load Lua files from, in order,
--   $PSI_EXTENSIONS_DIR (colon-separated list)
--   ~/.config/psi/extensions/
--   ./.psi/extensions/  (only when the directory is trusted)
-- Each file is dofile'd; if it returns a function, that function is
-- invoked with the global `psi` table. Failures are logged to stderr
-- but never abort psi.
local function list_lua_files(dir)
  if not dir or dir == "" then
    return {}
  end
  local entries = psi.list_dir(dir)
  if type(entries) ~= "table" then
    return {}
  end
  local names = {}
  for _, name in ipairs(entries) do
    if type(name) == "string" and name:match("%.lua$") then
      names[#names + 1] = name
    end
  end
  table.sort(names)
  return names
end

local function load_extensions_from(dir)
  for _, name in ipairs(list_lua_files(dir)) do
    local path = psi.path.join(dir, name)
    load_extension(dofile, path, "extension " .. path)
  end
end

function psi.load_extensions()
  local env_dirs = os.getenv("PSI_EXTENSIONS_DIR") or ""
  for dir in (env_dirs .. ":"):gmatch("([^:]*):") do
    if dir ~= "" then
      load_extensions_from(dir)
    end
  end
  local home = os.getenv("HOME")
  if home and home ~= "" then
    load_extensions_from(home .. "/.config/psi/extensions")
  end
  if psi.file_exists((psi.cwd() or ".") .. "/.psi/extensions") and psi.project_trusted then
    load_extensions_from("./.psi/extensions")
  end
end

if is_reboot then
  load_extension(require, "psi.extensions.btw", "packaged extension psi.extensions.btw")
end

if psi.load_user_extensions ~= false then
  psi.load_extensions()
end
boot_extensions_done = true
if rawget(psi, "theme") then
  psi.theme.apply_configured({ preserve_current = true })
end

-- Activate configured GC mode once bootstrap finishes.
do
  local mode = os.getenv("PSI_GC_MODE")
  if mode == "off" then
    collectgarbage("stop")
  elseif mode == "incremental" then
    collectgarbage("restart")
    collectgarbage("incremental")
  else
    collectgarbage("restart")
    collectgarbage("generational")
  end
end
