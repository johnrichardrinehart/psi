-- psi.ansi: ANSI color helpers.
--
-- `M.enabled` gates every wrapper. `M.color_enabled` gates color SGR
-- codes while still allowing non-color styles such as bold or dim.
-- This is useful on terminals that don't interpret CSI sequences
-- (dumb pipes and the like). Also respects the de-facto NO_COLOR env var.
--
-- Callers don't branch on M.enabled themselves; they just call M.cyan
-- / M.bold / etc. and get plain text back when ANSI is off.

local M = {}
local platform = require("psi.platform")

local ESC = string.char(27)
local code_map = {}
local code_map_generation = 0
-- Semantic slots still emit valid SGR when no theme has been installed.
local semantic_fallbacks = {
  ["md-heading"] = "33",
  ["md-link"] = "34",
  ["md-link-url"] = "2",
  ["md-bullet"] = "36",
  ["thinking-text"] = "38;5;242",
  ["bash-mode"] = "32",
}
-- Codes form a small closed set, so memoize resolve results per code
-- string; the memo is invalidated whenever the code map or color mode changes.
local resolve_cache = {}
local last_color_mode = "truecolor"

local CUBE_VALUES = { 0, 95, 135, 175, 215, 255 }
local TRUECOLOR_TERM_PROGRAMS = {
  rex = true,
  kitty = true,
  ghostty = true,
  wezterm = true,
  warpterminal = true,
  ["iterm.app"] = true,
  alacritty = true,
  vscode = true,
  zed = true,
}
local TRUECOLOR_ENV_VARS = {
  "KITTY_WINDOW_ID",
  "GHOSTTY_RESOURCES_DIR",
  "WEZTERM_PANE",
  "WARP_SESSION_ID",
  "WARP_TERMINAL_SESSION_UUID",
  "ITERM_SESSION_ID",
  "WT_SESSION",
  "ALACRITTY_WINDOW_ID",
}

M.enabled = true
M.color_enabled = true
M.color_mode = "truecolor"

local function env_nonempty(name)
  local value = os.getenv(name)
  return value ~= nil and value ~= ""
end

local function env_lower(name)
  local value = os.getenv(name)
  return value and value:lower() or ""
end

local function parse_env_bool(value)
  value = value and value:lower() or ""
  if value == "1" or value == "true" or value == "on" then
    return true
  end
  if value == "0" or value == "false" or value == "off" then
    return false
  end
  return nil
end

local function clamp_u8(value)
  return math.max(0, math.min(255, math.floor((tonumber(value) or 0) + 0.5)))
end

local function nearest_cube_index(target)
  local best_i, best_d = 1, math.huge
  for i = 1, #CUBE_VALUES do
    local d = math.abs(target - CUBE_VALUES[i])
    if d < best_d then
      best_i, best_d = i, d
    end
  end
  return best_i
end

local function color_distance(r1, g1, b1, r2, g2, b2)
  local dr, dg, db = r1 - r2, g1 - g2, b1 - b2
  return dr * dr * 0.299 + dg * dg * 0.587 + db * db * 0.114
end

-- Nearest xterm-256 index for an sRGB triple (matches pi's rgbToAnsi256).
local function rgb_to_ansi256(r, g, b)
  r, g, b = clamp_u8(r), clamp_u8(g), clamp_u8(b)
  local ri, gi, bi = nearest_cube_index(r), nearest_cube_index(g), nearest_cube_index(b)
  local cr, cg, cb = CUBE_VALUES[ri], CUBE_VALUES[gi], CUBE_VALUES[bi]
  local gray = math.floor(0.299 * r + 0.587 * g + 0.114 * b + 0.5)
  local gray_offset = math.min(23, math.max(0, math.floor((gray - 4) / 10)))
  local gv = 8 + gray_offset * 10
  if
    math.max(r, g, b) - math.min(r, g, b) < 10
    and color_distance(r, g, b, gv, gv, gv) < color_distance(r, g, b, cr, cg, cb)
  then
    return 232 + gray_offset
  end
  return 16 + 36 * (ri - 1) + 6 * (gi - 1) + (bi - 1)
end

local function downgrade_truecolor(code)
  if not code:find("38;2;", 1, true) and not code:find("48;2;", 1, true) then
    return code
  end
  return (";" .. code)
    :gsub(";([34]8);2;(%d+);(%d+);(%d+)%f[;%z]", function(prefix, r, g, b)
      return ";" .. prefix .. ";5;" .. tostring(rgb_to_ansi256(r, g, b))
    end)
    :sub(2)
end

local function sync_color_mode()
  local mode = M.color_mode == "256color" and "256color" or "truecolor"
  if mode ~= last_color_mode then
    last_color_mode = mode
    code_map_generation = code_map_generation + 1
    resolve_cache = {}
  end
  return mode
end

-- Detect whether the terminal supports 24-bit truecolor or should downgrade
-- RGB SGR codes to xterm-256 (mirrors pi's detectCapabilitiesFromEnvironment).
function M.detect_color_mode()
  for _, name in ipairs({ "PSI_TRUE_COLOR", "PI_TRUE_COLOR" }) do
    local raw = os.getenv(name)
    local forced = parse_env_bool(raw)
    if forced ~= nil then
      return forced and "truecolor" or "256color"
    end
    if raw and raw:lower() == "auto" then
      break
    end
  end

  local term_program = env_lower("TERM_PROGRAM")
  local term = env_lower("TERM")
  local color_term = env_lower("COLORTERM")
  local has_hint = color_term == "truecolor" or color_term == "24bit" or term:sub(-7) == "-direct"
  local in_mux = env_nonempty("TMUX") or env_nonempty("RMUX")

  -- Check multiplexers before outer-terminal env vars that can leak into panes.
  if term:sub(1, 6) == "screen" and not in_mux then
    return term:sub(-7) == "-direct" and "truecolor" or "256color"
  end
  if in_mux or term:sub(1, 4) == "tmux" or term_program == "rmux" or term_program == "herdr" then
    return has_hint and "truecolor" or "256color"
  end

  if
    TRUECOLOR_TERM_PROGRAMS[term_program]
    or (term_program == "orca" and os.getenv("ORCA_IMAGE_PROTOCOL") == "kitty")
    or term:find("ghostty", 1, true) ~= nil
    or term:sub(1, 9) == "alacritty"
    or env_lower("TERMINAL_EMULATOR") == "jetbrains-jediterm"
    or platform.is_windows()
  then
    return "truecolor"
  end
  for i = 1, #TRUECOLOR_ENV_VARS do
    if env_nonempty(TRUECOLOR_ENV_VARS[i]) then
      return "truecolor"
    end
  end

  return has_hint and "truecolor" or "256color"
end

local function is_color_code(code)
  code = tostring(code or "")
  return code:match("^3[0-7]$") ~= nil
    or code:match("^9[0-7]$") ~= nil
    or code:match("^4[0-7]$") ~= nil
    or code:match("^10[0-7]$") ~= nil
    or code:match("^38;5;%d+$") ~= nil
    or code:match("^48;5;%d+$") ~= nil
    or code:match("^38;2;%d+;%d+;%d+$") ~= nil
    or code:match("^48;2;%d+;%d+;%d+$") ~= nil
    or code:match("38;5;%d+") ~= nil
    or code:match("48;5;%d+") ~= nil
    or code:match("38;2;%d+;%d+;%d+") ~= nil
    or code:match("48;2;%d+;%d+;%d+") ~= nil
    or code:match("^%d+;3[0-7]$") ~= nil
    or code:match("^%d+;9[0-7]$") ~= nil
    or code:match("^%d+;4[0-7]$") ~= nil
    or code:match("^%d+;10[0-7]$") ~= nil
end

local function resolve_code(code)
  local mode = sync_color_mode()
  local key = tostring(code or "")
  local cached = resolve_cache[key]
  if cached ~= nil then
    return cached
  end

  local resolved = code_map[key]
  if resolved == nil then
    local mapped = semantic_fallbacks[key] or key
    resolved = code_map[mapped]
    if resolved == nil then
      local parts = {}
      local values = {}
      for part in mapped:gmatch("[^;]+") do
        values[#values + 1] = part
      end
      local i = 1
      while i <= #values do
        local part = values[i]
        local next_part = values[i + 1]
        if (part == "38" or part == "48") and next_part == "5" and values[i + 2] ~= nil then
          local extended = part .. ";" .. next_part .. ";" .. values[i + 2]
          parts[#parts + 1] = code_map[extended] or extended
          i = i + 3
        elseif
          (part == "38" or part == "48")
          and next_part == "2"
          and values[i + 2] ~= nil
          and values[i + 3] ~= nil
          and values[i + 4] ~= nil
        then
          local truecolor = part
            .. ";"
            .. next_part
            .. ";"
            .. values[i + 2]
            .. ";"
            .. values[i + 3]
            .. ";"
            .. values[i + 4]
          parts[#parts + 1] = code_map[truecolor] or truecolor
          i = i + 5
        else
          parts[#parts + 1] = code_map[part] or part
          i = i + 1
        end
      end
      resolved = #parts > 0 and table.concat(parts, ";") or mapped
    end
  end

  if mode ~= "truecolor" then
    resolved = downgrade_truecolor(resolved)
  end
  resolve_cache[key] = resolved
  return resolved
end

function M.resolve(code)
  return resolve_code(code)
end

function M.generation()
  sync_color_mode()
  return code_map_generation
end

function M.set_code_map(next_map)
  code_map_generation = code_map_generation + 1
  code_map = {}
  resolve_cache = {}
  for key, value in pairs(next_map or {}) do
    if value ~= nil then
      code_map[tostring(key)] = tostring(value)
    end
  end
end

function M.color(code, text)
  if not M.enabled then
    return text
  end
  local resolved = resolve_code(code)
  if not M.color_enabled and is_color_code(resolved) then
    return text
  end
  return ESC .. "[" .. resolved .. "m" .. text .. ESC .. "[0m"
end
function M.bold(text)
  return M.color("1", text)
end
function M.dim(text)
  return M.color("2", text)
end
function M.cyan(text)
  return M.color("36", text)
end
function M.green(text)
  return M.color("32", text)
end
function M.red(text)
  return M.color("31", text)
end
function M.yellow(text)
  return M.color("33", text)
end
function M.gray(text)
  return M.color("38;5;242", text)
end
function M.italic(text)
  return M.color("3", M.gray(text))
end
function M.inverse(text)
  return M.color("7", text)
end

-- Autodetect environments that can't render ANSI. Called from
-- boot.lua after psi.* primitives are available.
function M.autodetect()
  M.color_mode = M.detect_color_mode()
  sync_color_mode()
  local info = type(psi) == "table" and psi.runtime_info and psi.runtime_info() or {}
  local compiled_ansi = info.ansi ~= false
  local compiled_color = info.color ~= false
  if info.ansi == false then
    M.enabled = false
  end
  if info.color == false then
    M.color_enabled = false
  end
  -- Plain output when stdout is not a terminal (pi print-mode parity); the force flags below still win.
  if type(psi) == "table" and type(psi.stdout_is_tty) == "function" and not psi.stdout_is_tty() then
    M.enabled = false
    M.color_enabled = false
  end
  local no_color = env_nonempty("NO_COLOR")
  if no_color then
    M.color_enabled = false
  end
  local force_ansi = parse_env_bool(os.getenv("PSI_ANSI"))
  if force_ansi == false then
    M.enabled = false
    M.color_enabled = false
    return
  end
  if compiled_ansi and force_ansi == true then
    M.enabled = true
  elseif compiled_ansi and not platform.windows_ansi_supported() then
    M.enabled = false
    M.color_enabled = false
    return
  end
  if no_color then
    return
  end
  local force_color = parse_env_bool(os.getenv("PSI_COLOR"))
  if force_color == false then
    M.color_enabled = false
    return
  end
  if compiled_color and force_color == true then
    M.color_enabled = true
    return
  end
end

return M
