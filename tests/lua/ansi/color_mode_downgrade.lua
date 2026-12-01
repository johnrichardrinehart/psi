--[==[psi-test
requires = ["ansi", "color"]
expect = "true"
]==]
local ansi = require("psi.ansi")
local theme = require("psi.theme")
local startup = require("psi.tui_startup")
local te = require("psi.tui_components.tool_execution")
local platform = require("psi.platform")

-- 1. Environment detection parity with pi's detectCapabilitiesFromEnvironment.
local orig_getenv, orig_is_windows = os.getenv, platform.is_windows
local cases = {
  { { TERM = "xterm-256color" }, "256color" },
  { { TERM = "linux" }, "256color" },
  { { TERM = "xterm-256color", COLORTERM = "truecolor" }, "truecolor" },
  { { TERM = "xterm-256color", COLORTERM = "24bit" }, "truecolor" },
  { { TERM = "xterm-direct" }, "truecolor" },
  { { TERM = "tmux-256color", KITTY_WINDOW_ID = "1" }, "256color" },
  { { TMUX = "/tmp/tmux/default,1,0", TERM_PROGRAM = "ghostty" }, "256color" },
  { { RMUX = "/tmp/rmux/default,1,0", TERM = "tmux-256color", TERM_PROGRAM = "rmux" }, "256color" },
  { { RMUX = "/tmp/rmux/default,1,0", TERM = "tmux-256color", COLORTERM = "truecolor" }, "truecolor" },
  { { TERM = "tmux-direct", TMUX = "/tmp/tmux/default,1,0" }, "truecolor" },
  { { TERM = "screen.xterm-256color", COLORTERM = "truecolor" }, "256color" },
  { { TERM = "screen-direct" }, "truecolor" },
  { { TERM_PROGRAM = "herdr", KITTY_WINDOW_ID = "1" }, "256color" },
  { { TERM_PROGRAM = "herdr", COLORTERM = "truecolor" }, "truecolor" },
  { { TERM_PROGRAM = "ghostty" }, "truecolor" },
  { { KITTY_WINDOW_ID = "1" }, "truecolor" },
  { { WEZTERM_PANE = "0" }, "truecolor" },
  { { ITERM_SESSION_ID = "w0t0p0" }, "truecolor" },
  { { WT_SESSION = "1" }, "truecolor" },
  { { ALACRITTY_WINDOW_ID = "1" }, "truecolor" },
  { { TERM_PROGRAM = "vscode" }, "truecolor" },
  { { TERM_PROGRAM = "zed" }, "truecolor" },
  { { TERMINAL_EMULATOR = "JetBrains-JediTerm" }, "truecolor" },
  { { TERM = "xterm-256color" }, "truecolor", true },
  { { TERM = "xterm-256color", PI_TRUE_COLOR = "1" }, "truecolor" },
  { { TERM_PROGRAM = "iterm.app", PI_TRUE_COLOR = "0" }, "256color" },
  { { TERM_PROGRAM = "ghostty", PI_TRUE_COLOR = "auto" }, "truecolor" },
  { { TERM = "xterm-256color", PI_TRUE_COLOR = "1", PSI_TRUE_COLOR = "0" }, "256color" },
  { { TERM = "xterm-256color", PI_TRUE_COLOR = "1", PSI_TRUE_COLOR = "auto" }, "256color" },
  { { TERM = "screen-256color", PSI_TRUE_COLOR = "1" }, "truecolor" },
}
for i, c in ipairs(cases) do
  os.getenv = function(key)
    return c[1][key]
  end
  platform.is_windows = function()
    return c[3] == true
  end
  local ok, mode = pcall(ansi.detect_color_mode)
  os.getenv, platform.is_windows = orig_getenv, orig_is_windows
  assert(ok and mode == c[2], ("case %d: got %s, expected %s"):format(i, tostring(mode), c[2]))
end

-- 2. RGB-to-xterm256 conversion, cache invalidation, and zero 24-bit leaks.
assert(ansi.color_mode == "256color")
ansi.enabled, ansi.color_enabled = true, true
theme.use("pi-dark")

for _, mode in ipairs({ "truecolor", "256color" }) do
  local gen = ansi.generation()
  ansi.color_mode = mode
  assert(ansi.generation() > gen)
end

for slot, expected in pairs({
  ["2"] = "38;5;241",
  ["48;5;238"] = "48;5;59",
  ["48;5;236"] = "48;5;17",
  ["48;5;22"] = "48;5;22",
  ["48;5;52"] = "48;5;52",
  ["1;36"] = "1;38;5;109",
  ["1;38;2;212;212;212;48;2;40;40;50"] = "1;38;5;188;48;5;17",
}) do
  assert(ansi.resolve(slot) == expected, slot .. " -> " .. tostring(ansi.resolve(slot)))
end

for _, rendered in ipairs({ startup.render(), te.render_call("bash", { command = "ls" }) }) do
  assert(not rendered:find("38;2;", 1, true) and not rendered:find("48;2;", 1, true))
end
assert(startup.render():find("\27[1;38;5;109mpsi", 1, true))
assert(startup.render():find("\27[38;5;241mEsc", 1, true))
assert(te.render_call("bash", { command = "ls" }):find("\27[48;5;17m", 1, true))

theme.use("pi-light")
assert(ansi.resolve("48;5;238") == "48;5;254")
assert(ansi.resolve("37") == "38;5;235")

ansi.color_mode = "truecolor"
theme.use("pi-dark")
assert(ansi.resolve("2") == "38;2;102;102;102")
assert(ansi.resolve("48;5;238") == "48;2;52;53;65")

return true
