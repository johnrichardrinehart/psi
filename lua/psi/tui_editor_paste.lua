-- Large-paste compaction for the Lua-owned TUI editor.
--
-- The editor keeps a short marker in its visible input and stores the
-- normalized paste content in a private registry. Only registry-backed
-- markers are atomic; marker-like text typed by the user remains ordinary.

local tui_text = require("psi.tui_text")

local M = {}

local MAX_INLINE_LINES = 10
local MAX_INLINE_CHARS = 1000
local MARKER_PATTERN = "%[paste #(%d+) ([^%]]+)%]"

local function registry(state)
  state.editor_pastes = state.editor_pastes or {}
  return state.editor_pastes
end

local function valid_suffix(suffix)
  return suffix:match("^%+%d+ lines$") ~= nil or suffix:match("^%d+ chars$") ~= nil
end

local function utf16_length(text)
  if not text:find("[\128-\255]") then
    return #text
  end
  local ok, count = pcall(function()
    local units = 0
    for _, codepoint in utf8.codes(text) do
      units = units + (codepoint > 0xffff and 2 or 1)
    end
    return units
  end)
  return ok and count or #text
end

local function line_count(text)
  local count = 1
  local pos = 1
  while true do
    local nl = text:find("\n", pos, true)
    if nl == nil then
      return count
    end
    count = count + 1
    pos = nl + 1
  end
end

function M.clear(state)
  state.editor_pastes = {}
  state.editor_paste_counter = 0
  state.editor_paste_revision = (state.editor_paste_revision or 0) + 1
end

function M.clone(state)
  local out = {}
  for id, text in pairs(registry(state)) do
    out[id] = text
  end
  return {
    pastes = out,
    counter = tonumber(state.editor_paste_counter) or 0,
  }
end

function M.restore(state, snapshot)
  snapshot = type(snapshot) == "table" and snapshot or {}
  state.editor_pastes = {}
  for id, text in pairs(snapshot.pastes or {}) do
    state.editor_pastes[id] = text
  end
  state.editor_paste_counter = tonumber(snapshot.counter) or 0
  state.editor_paste_revision = (state.editor_paste_revision or 0) + 1
end

function M.compact(state, text)
  text = tostring(text or "")
  local lines = line_count(text)
  local chars = nil
  if lines <= MAX_INLINE_LINES then
    chars = utf16_length(text)
    if chars <= MAX_INLINE_CHARS then
      return text, false
    end
  end
  local id = (tonumber(state.editor_paste_counter) or 0) + 1
  state.editor_paste_counter = id
  registry(state)[id] = text
  state.editor_paste_revision = (state.editor_paste_revision or 0) + 1
  if lines > MAX_INLINE_LINES then
    return "[paste #" .. id .. " +" .. lines .. " lines]", true
  end
  return "[paste #" .. id .. " " .. chars .. " chars]", true
end

local function match_marker_at(valid, text, pos)
  local first, last, id_text, suffix = text:find("^" .. MARKER_PATTERN, pos)
  if first == nil then
    return nil
  end
  local id = tonumber(id_text)
  if id ~= nil and valid[id] ~= nil and valid_suffix(suffix) then
    return {
      start = first - 1,
      finish = last,
      id = id,
      suffix = suffix,
      text = text:sub(first, last),
    }
  end
  return nil
end

function M.markers(state, text)
  local valid = registry(state)
  if next(valid) == nil then
    return {}
  end
  text = tostring(text or "")
  local out = {}
  local pos = 1
  while pos <= #text do
    local first, last, id_text, suffix = text:find(MARKER_PATTERN, pos)
    if first == nil then
      break
    end
    local id = tonumber(id_text)
    if id ~= nil and valid[id] ~= nil and valid_suffix(suffix) then
      out[#out + 1] = {
        start = first - 1,
        finish = last,
        id = id,
        suffix = suffix,
        text = text:sub(first, last),
      }
    end
    pos = last + 1
  end
  return out
end

function M.containing(state, text, cursor)
  if next(registry(state)) == nil then
    return nil
  end
  text = tostring(text or "")
  cursor = math.max(0, math.min(#text, tonumber(cursor) or 0))
  local cache = state.editor_paste_index
  if cache == nil or cache.text ~= text or cache.revision ~= state.editor_paste_revision then
    cache =
      { text = text, revision = state.editor_paste_revision, markers = M.markers(state, text) }
    state.editor_paste_index = cache
  end
  local lo, hi = 1, #cache.markers
  while lo <= hi do
    local mid = (lo + hi) // 2
    local marker = cache.markers[mid]
    if cursor < marker.start then
      hi = mid - 1
    elseif cursor >= marker.finish then
      lo = mid + 1
    else
      return marker
    end
  end
  return nil
end

function M.starting_at(state, text, cursor)
  local valid = registry(state)
  if next(valid) == nil then
    return nil
  end
  text = tostring(text or "")
  if cursor < 0 or text:byte(cursor + 1) ~= 91 then
    return nil
  end
  return match_marker_at(valid, text, cursor + 1)
end

function M.ending_at(state, text, cursor)
  if next(registry(state)) == nil then
    return nil
  end
  text = tostring(text or "")
  if cursor <= 0 or text:byte(cursor) ~= 93 then
    return nil
  end
  local marker = M.containing(state, text, cursor - 1)
  return marker and marker.finish == cursor and marker or nil
end

function M.next_index(state, text, cursor)
  text = tostring(text or "")
  cursor = math.max(0, math.min(#text, tonumber(cursor) or 0))
  local marker = M.containing(state, text, cursor)
  if marker ~= nil then
    return marker.finish
  end
  return tui_text.next_grapheme_index(text, cursor)
end

function M.previous_index(state, text, cursor)
  text = tostring(text or "")
  cursor = math.max(0, math.min(#text, tonumber(cursor) or 0))
  local marker = M.ending_at(state, text, cursor)
  if marker ~= nil then
    return marker.start
  end
  if cursor > 0 then
    marker = M.containing(state, text, cursor - 1)
    if marker ~= nil then
      return marker.start
    end
  end
  return tui_text.previous_grapheme_index(text, cursor)
end

function M.index_at_or_before(state, text, cursor)
  text = tostring(text or "")
  cursor = math.max(0, math.min(#text, tonumber(cursor) or 0))
  local marker = M.containing(state, text, cursor)
  if marker ~= nil then
    return marker.start
  end
  return tui_text.grapheme_index_at_or_before(text, cursor)
end

function M.expand(state, text)
  text = tostring(text or "")
  local pastes = registry(state)
  local markers = M.markers(state, text)
  if #markers == 0 then
    return text
  end
  local out = {}
  local pos = 0
  for _, marker in ipairs(markers) do
    out[#out + 1] = text:sub(pos + 1, marker.start)
    out[#out + 1] = pastes[marker.id]
    pos = marker.finish
  end
  out[#out + 1] = text:sub(pos + 1)
  return table.concat(out)
end

-- Drop registry entries whose markers no longer exist, compact IDs in
-- ascending order, and update marker text/cursor offsets to match.
function M.reconcile(state)
  local text = tostring(state.input or "")
  local old_pastes = registry(state)
  local present = {}
  for _, marker in ipairs(M.markers(state, text)) do
    present[marker.id] = true
  end
  local ids = {}
  for id in pairs(old_pastes) do
    if present[id] then
      ids[#ids + 1] = id
    end
  end
  table.sort(ids)
  local mapping = {}
  local new_pastes = {}
  for new_id, old_id in ipairs(ids) do
    mapping[old_id] = new_id
    new_pastes[new_id] = old_pastes[old_id]
  end

  local markers = M.markers(state, text)
  local out = {}
  local pos = 0
  local cursor = tonumber(state.cursor) or #text
  local new_cursor = cursor
  for _, marker in ipairs(markers) do
    local new_id = mapping[marker.id]
    if new_id ~= nil then
      local replacement = "[paste #" .. new_id .. " " .. marker.suffix .. "]"
      out[#out + 1] = text:sub(pos + 1, marker.start)
      out[#out + 1] = replacement
      local delta = #replacement - (marker.finish - marker.start)
      if marker.finish <= cursor then
        new_cursor = new_cursor + delta
      elseif marker.start < cursor then
        new_cursor = marker.start
      end
      pos = marker.finish
    end
  end
  out[#out + 1] = text:sub(pos + 1)
  state.input = table.concat(out)
  state.cursor = math.max(0, math.min(new_cursor, #state.input))
  state.editor_pastes = new_pastes
  state.editor_paste_counter = #ids
  state.editor_paste_revision = (state.editor_paste_revision or 0) + 1
  state.input_wrap_cache = nil
end

function M.thresholds()
  return MAX_INLINE_LINES, MAX_INLINE_CHARS
end

return M
