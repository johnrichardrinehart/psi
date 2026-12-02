"""Build/CI contracts for the Rust/Cargo/Nix host."""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import tomllib
from pathlib import Path

import pytest
from test_support import smoke_env

ROOT = Path(__file__).resolve().parent.parent


def executable(path: Path, text: str) -> Path:
    path.write_text(text.replace("#!/bin/bash", f"#!{shutil.which('bash')}"))
    path.chmod(0o755)
    return path


def test_cargo_release_profile_and_features():
    manifest = tomllib.loads((ROOT / "Cargo.toml").read_text())
    release = manifest["profile"]["release"]
    assert release["opt-level"] == 3
    assert release["lto"] == "fat"
    assert release["codegen-units"] == 1
    assert release["strip"] is True
    assert release["panic"] == "abort"

    features = manifest["features"]
    for name in ("tui", "ansi", "color", "mcp", "repl-editline", "ghostty-vt"):
        assert name in features
    assert "ansi" in features["tui"]
    assert "ansi" in features["color"]


def test_flake_exposes_treefmt_and_rust_package():
    flake = (ROOT / "flake.nix").read_text()
    assert "treefmt-nix" in flake
    assert "programs.rustfmt.enable = true" in flake
    assert "programs.nixfmt.enable = true" in flake
    assert "programs.stylua.enable = true" in flake
    assert "buildRustPackage" in flake
    assert "libghostty-vt" in flake
    assert "psi-uz801" in flake
    assert "cortex-a53" in flake
    assert "psi-build-native" in flake


def test_embedded_assets_cover_lua_and_docs(tmp_path: Path, pytestconfig):
    binary = Path(pytestconfig.getoption("--psi")).resolve()
    if not binary.exists():
        pytest.fail(f"psi binary not found at {binary}", pytrace=False)
    res = subprocess.run(
        [
            str(binary),
            "--no-extensions",
            "--no-trust",
            "--eval",
            "return psi.json_encode({ lua = psi.embedded_source_names(), docs = psi.embedded_doc_names(), info = psi.runtime_info() })",
        ],
        env=smoke_env(tmp_path),
        cwd=ROOT,
        text=True,
        capture_output=True,
        check=True,
        timeout=15,
    )
    payload = json.loads(res.stdout)
    assert "boot" in payload["lua"]
    assert "psi.modes" in payload["lua"]
    assert "psi.tui_runtime" in payload["lua"]
    assert "README.md" in payload["docs"]
    assert "docs/architecture.md" in payload["docs"]
    assert isinstance(payload["info"]["ghostty-vt"], bool)
    assert payload["info"]["lua-bytecode"] is True


@pytest.fixture
def ci_tools(tmp_path: Path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    env = dict(
        os.environ,
        PATH=f"{bin_dir}:{os.environ['PATH']}",
        CALL_LOG=str(tmp_path / "calls"),
        PACKAGE_OUT=str(tmp_path / "package"),
    )
    executable(
        bin_dir / "nix",
        '''#!/bin/bash
if [ "$1" = build ]; then echo "$PACKAGE_OUT"; exit; fi
shift
[ "$1" = --command ] && shift
exec "$@"
''',
    )
    executable(bin_dir / "cargo", '#!/bin/sh\nprintf "cargo %s\\n" "$*" >> "$CALL_LOG"\n')
    executable(bin_dir / "python3", '#!/bin/sh\nprintf "python %s\\n" "$*" >> "$CALL_LOG"\n')
    return tmp_path, env


def test_ci_build_smokes_requested_build_directory(ci_tools):
    path, env = ci_tools
    env["CI_BUILD_DIR"] = str(path / "non-default")
    subprocess.run(
        ["bash", "scripts/ci/build-and-smoke.sh"],
        cwd=ROOT,
        env=env,
        check=True,
        capture_output=True,
    )
    calls = (path / "calls").read_text()
    assert f"cargo build --release --target-dir {env['CI_BUILD_DIR']}" in calls
    assert f"--psi {env['CI_BUILD_DIR']}/release/psi --no-live" in calls


@pytest.mark.parametrize(
    "expect,exists,status",
    [("true", False, 1), ("false", False, 0), ("true", True, 0), ("invalid", False, 1)],
)
def test_ci_package_expected_executable_policy(ci_tools, expect, exists, status):
    path, env = ci_tools
    env.update(PACKAGE_ATTR="test-package", EXPECT_PSI=expect)
    if exists:
        (path / "package/bin").mkdir(parents=True)
        executable(path / "package/bin/psi", "#!/bin/sh\nexit 0\n")
    result = subprocess.run(
        ["bash", "scripts/ci/package-smoke.sh"],
        check=False,
        cwd=ROOT,
        env=env,
        capture_output=True,
    )
    assert result.returncode == status
    assert (path / "calls").exists() == (expect == "true" and exists)
