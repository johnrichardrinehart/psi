-- psi.settings: small layered JSON settings loader.
--
-- Layers, lowest to highest precedence:
--   $XDG_CONFIG_HOME/psi/settings.json (fallback ~/.config/psi/settings.json)
--   ./.psi/settings.json
--
-- Environment variables still win where provider modules already use
-- them; settings only provide repo/global defaults.

local prelude = require("psi.prelude")
local config_paths = require("psi.config_paths")

local M = {}

local cached = nil

local function global_path()
  local dir = config_paths.config_dir()
  return dir and prelude.path_join(dir, "settings.json") or nil
end

local function merge(dst, src)
  for k, v in pairs(src or {}) do
    if type(v) == "table" and type(dst[k]) == "table" then
      merge(dst[k], v)
    else
      dst[k] = v
    end
  end
  return dst
end

local function read_json(path)
  if not psi.file_exists(path) then
    return nil
  end
  local parsed = prelude.safe_json_decode(psi.read_file(path), nil)
  if type(parsed) == "table" then
    return parsed
  end
  return nil
end

function M.reload()
  local out = {}
  local path = global_path()
  if path then
    merge(out, read_json(path))
  end
  -- Repo-local settings can reroute providers or inject terminal
  -- sequences, so they only apply to trusted directories.
  if psi.project_trusted then
    merge(out, read_json(".psi/settings.json"))
  end
  cached = out
  return cached
end

function M.all()
  return cached or M.reload()
end

function M.get(path, default)
  local cur = M.all()
  for part in tostring(path):gmatch("[^.]+") do
    if type(cur) ~= "table" then
      return default
    end
    cur = cur[part]
  end
  if cur == nil then
    return default
  end
  return cur
end

local function set_path(root, parts, value)
  local parent = root
  for i = 1, #parts - 1 do
    local part = parts[i]
    if type(parent[part]) ~= "table" then
      parent[part] = {}
    end
    parent = parent[part]
  end
  parent[parts[#parts]] = value
end

local function acquire_global_lock(lock_path)
  -- Settings can be saved directly from a TUI key handler. Cap retry
  -- sleeps at 100 ms total, and only retry for contention.
  for attempt = 1, 11 do
    local lock, err = psi.file_try_lock(lock_path)
    if lock or err ~= "busy" then
      return lock, err
    end
    if attempt < 11 then
      psi.sleep_ms(10)
    end
  end
  return nil, "settings file is busy; try again shortly"
end

local function write_global(file, parts, value)
  -- Keep the sidecar in place: the inode of settings.json changes on rename.
  local lock <close>, lock_err = acquire_global_lock(file .. ".lock")
  if not lock then
    return false, lock_err
  end
  local global = read_json(file) or {}
  set_path(global, parts, value)
  local encoded = psi.json_encode(global) .. "\n"
  local mode = psi.file_mode(file) or 384 -- 0600
  if not psi.file_write_atomic(file, encoded, mode) then
    return false, "failed to write " .. file
  end
  return true
end

-- Persist a setting in the user-level file. Project settings remain a
-- higher-precedence read layer, matching pi's global settings mutations.
function M.set_global(path, value)
  local file = global_path()
  if not file then
    return false, "no user configuration directory"
  end
  local parts = {}
  for part in tostring(path or ""):gmatch("[^.]+") do
    parts[#parts + 1] = part
  end
  if #parts == 0 then
    return false, "setting path must not be empty"
  end
  if not psi.mkdir_parent(file) then
    return false, "failed to create settings directory"
  end
  -- A failed coroutine may never be explicitly closed. Unwind the lock
  -- here before rethrowing.
  local call_ok, ok, err = pcall(write_global, file, parts, value)
  if not call_ok then
    error(ok, 0)
  end
  if not ok then
    return false, err
  end
  M.reload()
  return true
end

function M.global_path()
  return global_path()
end

return M
