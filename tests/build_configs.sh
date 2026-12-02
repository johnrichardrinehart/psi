#!/usr/bin/env sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
zig_bin="${ZIG:-zig}"

for tui in false true; do
  for ansi in false true; do
    # -Dansi=false normalizes -Dtui=true to false at compile time.
    if [ "$tui" = true ] && [ "$ansi" = false ]; then
      continue
    fi
    for color in false true; do
      for editline in false true; do
        build_dir="build-configs/tui-${tui}-ansi-${ansi}-color-${color}-editline-${editline}"
        echo "==> -Dtui=${tui} -Dansi=${ansi} -Dcolor=${color} -Drepl-editline=${editline}"
        # shellcheck disable=SC2086
        "$zig_bin" build \
          --prefix "$root/$build_dir" \
          -Dtui="$tui" \
          -Dansi="$ansi" \
          -Dcolor="$color" \
          -Drepl-editline="$editline" \
          ${PSI_ZIG_DEP_FLAGS:-}
        expected_tui=$tui
        if [ "$ansi" = false ]; then
          expected_tui=false
        fi
        expected_color=$color
        if [ "$ansi" = false ]; then
          expected_color=false
        fi
        actual=$("$root/$build_dir/bin/psi" --eval 'local i=psi.runtime_info(); return tostring(i.tui).."|"..tostring(i.ansi).."|"..tostring(i.color)')
        expected="${expected_tui}|${ansi}|${expected_color}"
        if [ "$actual" != "$expected" ]; then
          echo "feature gate mismatch: expected $expected, got $actual" >&2
          exit 1
        fi
      done
    done
  done
done

# Exercise the requested-but-normalized value without another effective build.
normalized_dir="build-configs/tui-false-ansi-false-color-true-editline-true"
# shellcheck disable=SC2086
"$zig_bin" build \
  --prefix "$root/$normalized_dir" \
  -Dtui=true \
  -Dansi=false \
  -Dcolor=true \
  -Drepl-editline=true \
  ${PSI_ZIG_DEP_FLAGS:-}
actual=$("$root/$normalized_dir/bin/psi" --eval 'local i=psi.runtime_info(); return tostring(i.tui).."|"..tostring(i.ansi).."|"..tostring(i.color)')
if [ "$actual" != "false|false|false" ]; then
  echo "ANSI=false must normalize TUI=true: got $actual" >&2
  exit 1
fi
