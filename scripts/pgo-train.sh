#!/usr/bin/env bash
# Deterministic offline training workload for Profile-Guided Optimization (PGO).
# Exercises startup, Lua VM bytecode loading, JSON encode/decode, TUI text width
# and wrapping, markdown rendering, session save/load, file slicing, and VT APIs.
set -euo pipefail

if [ "$#" -lt 1 ]; then
    echo "usage: $0 <psi-binary> [work-dir]" >&2
    exit 2
fi

PSI_BIN="$1"
WORK_DIR="${2:-$(mktemp -d)}"
CLEANUP_WORK=0
if [ "$#" -lt 2 ]; then
    CLEANUP_WORK=1
    trap 'rm -rf "$WORK_DIR"' EXIT
fi

export HOME="$WORK_DIR/home"
export XDG_CONFIG_HOME="$WORK_DIR/config"
export XDG_STATE_HOME="$WORK_DIR/state"
export XDG_CACHE_HOME="$WORK_DIR/cache"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"

COMMON_FLAGS=(--no-extensions --no-prompt-templates --no-context-files --no-trust)

# 1. Startup hot paths: --version and --eval 'return 1'
for _ in $(seq 1 15); do
    "$PSI_BIN" --version >/dev/null
done

for _ in $(seq 1 8); do
    "$PSI_BIN" "${COMMON_FLAGS[@]}" --eval 'return 1' >/dev/null
done

# 2. Combined deterministic VM + C host workload
"$PSI_BIN" "${COMMON_FLAGS[@]}" --eval "
local work = '${WORK_DIR}'

-- (a) JSON encode / decode hot loops (plain, escaped, nested, __jsonorder)
local sample = {
  id = 'sess-pgo-001',
  model = 'claude-sonnet',
  turn = 42,
  ratio = 0.9875,
  ok = true,
  tags = { 'alpha', 'beta', 'gamma', 'delta', 'epsilon' },
  msg = 'Line 1\\nLine 2 with \"quotes\", \\\\backslash, \\ttab, and unicode: 日本語 café',
  nested = { a = 1, b = { 1, 2, 3, 4, 5 }, c = false },
}
local batch = {}
for i = 1, 20 do batch[i] = sample end
local ordered = setmetatable({ a = 1, b = 'two', c = true }, { __jsonorder = { 'b', 'a', 'c' } })
local json_acc = 0
for _ = 1, 250 do
  local enc = psi.json_encode(batch)
  json_acc = json_acc + #enc
  local dec = psi.json_decode(enc)
  json_acc = json_acc + #dec
  local oenc = psi.json_encode(ordered)
  json_acc = json_acc + #oenc
end
assert(json_acc > 0)

-- (b) TUI text: visible_width, wrap_ansi, strip_ansi, pad_line, byte_index_for_width
local ansi_line = '\27[1;38;2;120;200;255mHello world!\27[0m This is a moderately long line with \27[32mgreen accents\27[0m and \27]8;;https://example.com\7hyperlink\27]8;;\7 text.'
local ascii_line = 'Plain ASCII line without escape sequences for SIMD fast path 0123456789 abcdefghijklmnopqrstuvwxyz'
local cjk_line = '\27[33m日本語テスト\27[0m mixed with ASCII e\204\129 combining and \27[4munderline\27[0m'
local tui_acc = 0
for _ = 1, 1200 do
  tui_acc = tui_acc + psi.tui_text_visible_width(ansi_line)
  tui_acc = tui_acc + psi.tui_text_visible_width(ascii_line)
  tui_acc = tui_acc + psi.tui_text_visible_width(cjk_line)
  local w1 = psi.tui_text_wrap_ansi(ansi_line, 40)
  local w2 = psi.tui_text_wrap_ansi(ascii_line, 40)
  local w3 = psi.tui_text_wrap_ansi(cjk_line, 24)
  tui_acc = tui_acc + #w1 + #w2 + #w3
  tui_acc = tui_acc + #psi.tui_text_pad_line(ansi_line, 80)
  tui_acc = tui_acc + #psi.tui_text_strip_ansi(ansi_line)
  tui_acc = tui_acc + psi.tui_text_byte_index_for_width(ascii_line, 30)
  tui_acc = tui_acc + psi.tui_text_byte_index_for_width(cjk_line, 10)
end
assert(tui_acc > 0)

-- (c) Markdown streaming
local md = require('psi.markdown')
local md_lines = {
  '# Heading one two three',
  'This is some **bold text** and *italic* too with \`code\` spans.',
  '- bullet one with **inline**',
  '- bullet two with [a link](https://example.com)',
  'Regular paragraph continuing onto multiple lines to exercise wrap.',
  '\`\`\`python',
  'def greet(name):',
  '    return f\"hi, {name}\"',
  '\`\`\`',
}
local md_acc = 0
for _ = 1, 3000 do
  for _, line in ipairs(md_lines) do
    md_acc = md_acc + #md.render_line(line, false)
  end
end
assert(md_acc > 0)

-- (d) Session save, append, load, and context range queries
local sm = require('psi.session_manager')
local ctx = require('psi.context')
local sess_path = work .. '/pgo-session.jsonl'
psi.session_set_path(sess_path)
for i = 1, 120 do
  sm.append_user(string.rep('pgo-session-payload-', 8) .. i)
  if i % 3 == 0 then
    sm.append_assistant('assistant reply ' .. i)
  end
end
for _ = 1, 10 do
  sm.save()
end
assert(sm.load(sess_path))
for _ = 1, 40 do
  assert(ctx.estimate_context_tokens().tokens > 0)
  assert(ctx.keep_recent_messages(20000) >= 0)
end

-- (e) read_file_slice on a multi-thousand-line file
local big_path = work .. '/pgo-lines.txt'
local f = assert(io.open(big_path, 'w'))
for i = 1, 10000 do
  f:write('line ', i, ' abcdefghijklmnopqrstuvwxyz 0123456789\n')
end
f:close()
local slice_acc = 0
for _ = 1, 40 do
  local sl = psi.read_file_slice(big_path, 4500, 150)
  slice_acc = slice_acc + #(sl and sl.text or '')
end
assert(slice_acc > 0)

-- (f) Path helpers, embedded_source, and libghostty-vt
for _ = 1, 200 do
  assert(#psi.path_resolve(work .. '/a/./b/../c') > 0)
  assert(psi.vt_paste_is_safe('hello world') == true)
  assert(psi.vt_paste_is_safe('a\nb') == false)
end
local info = psi.runtime_info()
if info['ghostty-vt'] then
  for _ = 1, 200 do
    assert(psi.vt_osc_kind('\27]8;;https://example.com\7') == 'hyperlink-start')
    assert(psi.vt_sgr_info('\27[4:3m').sets_underline == true)
    assert(psi.vt_screen_text('\27[31mhi\27[0m', 20, 5) == 'hi')
  end
end
assert(#psi.embedded_source('boot') > 0)

return 'pgo-train-ok'
" >/dev/null

if [ "$CLEANUP_WORK" -eq 0 ]; then
    rm -rf "$WORK_DIR"
fi
