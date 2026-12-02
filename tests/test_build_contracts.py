"""Build and CI contracts for the Zig host build."""
from __future__ import annotations

import os
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent


def executable(path: Path, text: str) -> Path:
    path.write_text(text.replace("#!/bin/bash", f"#!{shutil.which('bash')}"))
    path.chmod(0o755)
    return path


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
    executable(bin_dir / "zig", '#!/bin/sh\nprintf "zig %s\\n" "$*" >> "$CALL_LOG"\n')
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
    assert f"zig build --prefix {env['CI_BUILD_DIR']}" in calls
    assert f"--psi {env['CI_BUILD_DIR']}/bin/psi --no-live" in calls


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


def test_build_configs_deduplicates_only_normalized_tui(tmp_path: Path):
    tests = tmp_path / "tests"
    tests.mkdir()
    shutil.copy(ROOT / "tests/build_configs.sh", tests)
    zig_stub = executable(
        tmp_path / "zig",
        '''#!/bin/bash
shift # build
prefix=""
tui=true; ansi=true; color=true; editline=true
while [ "$#" -gt 0 ]; do
  case "$1" in
    --prefix) prefix="$2"; shift 2 ;;
    -Dtui=*) tui="${1#-Dtui=}"; shift ;;
    -Dansi=*) ansi="${1#-Dansi=}"; shift ;;
    -Dcolor=*) color="${1#-Dcolor=}"; shift ;;
    -Drepl-editline=*) editline="${1#-Drepl-editline=}"; shift ;;
    *) shift ;;
  esac
done
[ "$ansi" = false ] && tui=false
expected_color="$color"
[ "$ansi" = false ] && expected_color=false
mkdir -p "$prefix/bin"
printf '#!/bin/sh\\necho "%s|%s|%s"\\n' "$tui" "$ansi" "$expected_color" > "$prefix/bin/psi"
chmod +x "$prefix/bin/psi"
echo "$tui $ansi $color $editline" >> "$TEST_ROOT/configs"
''',
    )
    env = dict(os.environ, ZIG=str(zig_stub), TEST_ROOT=str(tmp_path), PSI_ZIG_DEP_FLAGS="")
    subprocess.run(["sh", str(tests / "build_configs.sh")], env=env, check=True, capture_output=True)
    configs = (tmp_path / "configs").read_text().splitlines()
    assert len(configs) == 13  # 12 unique builds and one normalization check.
    assert len(set(configs)) == 12
    assert configs[-1] == "false false true true"


def test_zig_manifest_and_uz801_target_contracts():
    flake = (ROOT / "flake.nix").read_text()
    build_zig = (ROOT / "build.zig").read_text()
    assert "cortex_a53+crc-crypto" in flake
    assert "cortex-a53+crc+nocrypto" in flake
    assert "psi-uz801" in flake
    assert "libghostty-vt" in flake
    assert "embedded_data" in build_zig
    assert "ghostty-vt" in build_zig
