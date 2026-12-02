#pragma once

#include <optional>
#include <string>

namespace psi::repl {

/* Read one line using a raw-TTY line editor (when interactive and enabled) or fgets fallback.
 * Returns std::nullopt on EOF. */
std::optional<std::string> readline(const char *prompt);

/* Append a non-empty line to the in-memory REPL history. */
void add_history(const char *line);

} // namespace psi::repl
