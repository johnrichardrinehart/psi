#!/usr/bin/env bash
# Run inside the feature-matrix CI job. Reads CARGO_FLAGS and SMOKE_EXCLUDES
# from the environment, and requires an explicit target directory.

set -euo pipefail

: "${CI_BUILD_DIR:?CI_BUILD_DIR must name the target directory}"
export CARGO_FLAGS="${CARGO_FLAGS:-}" SMOKE_EXCLUDES="${SMOKE_EXCLUDES:-}"

# Variables are expanded by the inner bash inside the nix shell, not here.
# shellcheck disable=SC2016
nix develop --command bash -euxo pipefail -c '
  cargo_args=(build --release --target-dir "$CI_BUILD_DIR")
  if [ -n "$CARGO_FLAGS" ]; then
    read -r -a extra_args <<< "$CARGO_FLAGS"
    cargo_args+=("${extra_args[@]}")
  fi

  smoke_args=(--psi "$CI_BUILD_DIR/release/psi" --no-live)
  if [ -n "$SMOKE_EXCLUDES" ]; then
    IFS=, read -r -a excludes <<< "$SMOKE_EXCLUDES"
    for exclude in "${excludes[@]}"; do
      smoke_args+=(--exclude "$exclude")
    done
  fi

  cargo "${cargo_args[@]}"
  python3 tests/smoke.py "${smoke_args[@]}"
'
