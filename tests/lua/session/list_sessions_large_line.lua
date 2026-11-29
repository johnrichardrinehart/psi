--[==[psi-test
expect = "ok"
env = { XDG_STATE_HOME = "{TMP}/state", HOME = "{TMP}/home" }
]==]
local session = require("psi.session_manager")

local cwd = psi.cwd()
local dir = session.session_dir_for_cwd(cwd)
local path = dir .. "/2026-11-29T10-00-00-000Z_large-scan.jsonl"
assert(psi.mkdir_parent(path), "failed to create session dir")

local lines = {
  psi.json_encode({
    type = "session",
    version = 3,
    id = "large-scan",
    timestamp = "2026-11-29T10:00:00.000Z",
    cwd = cwd,
  }),
}

for i = 1, 6 do
  lines[#lines + 1] = psi.json_encode({
    type = "message",
    id = "m" .. tostring(i),
    timestamp = string.format("2026-11-29T10:00:%02d.000Z", i),
    message = {
      role = (i % 2 == 1) and "user" or "assistant",
      content = { { type = "text", text = "preview message " .. tostring(i) } },
    },
  })
end

lines[#lines + 1] = psi.json_encode({
  type = "message",
  id = "m7",
  timestamp = "2026-11-29T10:05:30.000Z",
  message = {
    role = "assistant",
    content = {
      {
        type = "text",
        text = '{"type":"message","timestamp":"2099-01-01T00:00:00.000Z"} '
          .. string.rep("x", 4096),
      },
    },
  },
})

lines[#lines + 1] = psi.json_encode({
  type = "custom",
  id = "c1",
  timestamp = "2026-11-29T10:05:45.000Z",
  customType = "note",
  data = {
    type = "message",
    timestamp = "2099-01-01T00:00:00.000Z",
    pad = string.rep("y", 2048),
  },
})

lines[#lines + 1] = psi.json_encode({
  type = "session_info",
  id = "info1",
  timestamp = "2026-11-29T10:06:00.000Z",
  name = "Large Session Name",
})

-- The nested fields precede the real metadata and must not be used.
lines[#lines + 1] = '{"replacement":{"type":"message","timestamp":"2099-01-01T00:00:00.000Z","pad":"'
  .. string.rep("x", 2048)
  .. '"},"type":"context_edit","timestamp":"2026-11-29T10:05:46.000Z"}'

-- Truncated trailing line (>1024 B, missing closing brace) must be ignored.
lines[#lines + 1] = '{"type":"message","timestamp":"2099-02-02T00:00:00.000Z","pad":"'
  .. string.rep("z", 2048)

assert(psi.file_write(path, table.concat(lines, "\n") .. "\n"), "failed to write session file")

local infos = session.list_sessions(cwd)
assert(#infos == 1, "expected 1 session, got " .. tostring(#infos))
local info = infos[1]
assert(info.message_count == 7, "expected 7 messages, got " .. tostring(info.message_count))
assert(info.name == "Large Session Name", "expected session name, got " .. tostring(info.name))
assert(#info.preview == 6, "expected 6 preview lines, got " .. tostring(#info.preview))
assert(
  info.modified_key == 20261129100546,
  "expected modified_key 20261129100546, got " .. tostring(info.modified_key)
)

return "ok"
