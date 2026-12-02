#!/usr/bin/env bash
# Run inside the feature-matrix CI job. Reads ZIG_FLAGS and SMOKE_EXCLUDES
# from the environment (passed via the workflow step's `env:` block), and
# requires an explicit build prefix directory.

set -euo pipefail

: "${CI_BUILD_DIR:?CI_BUILD_DIR must name the build directory}"
export ZIG_FLAGS="${ZIG_FLAGS:-}" SMOKE_EXCLUDES="${SMOKE_EXCLUDES:-}"

# Variables are expanded by the inner bash inside the nix shell, not here.
# shellcheck disable=SC2016
nix develop --command bash -euxo pipefail -c '
  zig_args=()
  if [ -n "${PSI_ZIG_DEP_FLAGS:-}" ]; then
    read -r -a dep_args <<< "$PSI_ZIG_DEP_FLAGS"
    zig_args+=("${dep_args[@]}")
  fi
  if [ -n "$ZIG_FLAGS" ]; then
    read -r -a extra_args <<< "$ZIG_FLAGS"
    zig_args+=("${extra_args[@]}")
  fi

  smoke_args=(--psi "$CI_BUILD_DIR/bin/psi" --no-live)
  if [ -n "$SMOKE_EXCLUDES" ]; then
    IFS=, read -r -a excludes <<< "$SMOKE_EXCLUDES"
    for exclude in "${excludes[@]}"; do
      smoke_args+=(--exclude "$exclude")
    done
  fi

  zig build --prefix "$CI_BUILD_DIR" "${zig_args[@]}"
  python3 tests/smoke.py "${smoke_args[@]}"
'
