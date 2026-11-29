"""Exercise global settings writes with independent Psi processes."""

from __future__ import annotations

import json
import subprocess
import time
from contextlib import contextmanager
from pathlib import Path

from test_support import smoke_env


WAIT_FOR_MARKER = r"""
local function wait_for(marker)
  for i = 1, 500 do
    if psi.file_exists(marker) then return end
    psi.sleep_ms(10)
  end
  error('timed out waiting for ' .. marker)
end
"""


@contextmanager
def start_psi(binary, body, cwd, env):
    process = subprocess.Popen(
        [str(binary), "--eval", body], cwd=cwd, env=env, text=True,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    try:
        yield process
    finally:
        if process.poll() is None:
            process.kill()
        process.communicate(timeout=5)


def finish_psi(process):
    out, err = process.communicate(timeout=10)
    assert process.returncode == 0, out + err


def test_set_global_serializes_across_processes(tmp_path: Path, pytestconfig):
    binary = Path(pytestconfig.getoption("--psi")).resolve()
    env = smoke_env(tmp_path)
    settings = Path(env["XDG_CONFIG_HOME"]) / "psi" / "settings.json"
    settings.parent.mkdir()
    settings.write_text('{"nested":{"original":true}}')
    first = WAIT_FOR_MARKER + r"""
local settings = require('psi.settings_manager')
local atomic_write = psi.file_write_atomic
psi.file_write_atomic = function(...)
  assert(psi.file_write('before-rename', ''))
  wait_for('allow-rename')
  assert(atomic_write(...))
  assert(psi.file_write('after-rename', ''))
  wait_for('allow-unlock')
  return true
end
assert(settings.set_global('nested.first', 1))
assert(psi.file_write('unlocked', ''))
wait_for('second-done')
"""
    second = WAIT_FOR_MARKER + r"""
local settings = require('psi.settings_manager')
wait_for('before-rename')
local try_lock = psi.file_try_lock
local first_attempt = true
psi.file_try_lock = function(path)
  if first_attempt then
    first_attempt = false
    local lock <close>, err = try_lock(path)
    assert(lock == nil and err == 'busy', 'expected lock before rename')
    assert(psi.file_write('allow-rename', ''))
    wait_for('after-rename')
    local after <close>, after_err = try_lock(path)
    assert(after == nil and after_err == 'busy', 'expected same lock after rename')
    assert(psi.file_write('allow-unlock', ''))
    -- Arrange a retry after the writer returns, independent of scheduling.
    wait_for('unlocked')
    return nil, err
  end
  return try_lock(path)
end
assert(settings.set_global('nested.second', 2))
assert(psi.file_write('second-done', ''))
"""
    with start_psi(binary, first, tmp_path, env) as writer:
        with start_psi(binary, second, tmp_path, env) as contender:
            finish_psi(contender)
        finish_psi(writer)
    assert json.loads(settings.read_text()) == {
        "nested": {"original": True, "first": 1, "second": 2},
    }


def test_set_global_recovers_when_lock_owner_dies(tmp_path: Path, pytestconfig):
    binary = Path(pytestconfig.getoption("--psi")).resolve()
    env = smoke_env(tmp_path)
    settings = Path(env["XDG_CONFIG_HOME"]) / "psi" / "settings.json"
    holder = r"""
local file = require('psi.settings_manager').global_path()
assert(psi.mkdir_parent(file))
local lock <close> = assert(psi.file_try_lock(file .. '.lock'))
assert(psi.file_write('locked', ''))
while true do psi.sleep_ms(100) end
"""
    busy = r"""
local settings = require('psi.settings_manager')
local wait_ms = 0
psi.sleep_ms = function(ms)
  wait_ms = wait_ms + ms
  assert(wait_ms <= 100, 'settings contention wait budget exceeded')
end
local ok, err = settings.set_global('value', 'blocked')
assert(ok == false and err and err:find('busy', 1, true),
  'expected busy settings error, got ' .. tostring(err))
"""
    with start_psi(binary, holder, tmp_path, env) as owner:
        deadline = time.monotonic() + 5
        ready = tmp_path / "locked"
        while not ready.exists() and owner.poll() is None and time.monotonic() < deadline:
            time.sleep(0.01)
        assert ready.exists(), "settings lock owner did not become ready"
        with start_psi(binary, busy, tmp_path, env) as contender:
            finish_psi(contender)
        assert not settings.exists()
        assert owner.poll() is None
        owner.kill()
        owner.communicate(timeout=5)

    # Reuse the same sidecar without any stale-lock cleanup.
    assert settings.with_suffix(".json.lock").exists()
    update = "assert(require('psi.settings_manager').set_global('value', 'written'))"
    with start_psi(binary, update, tmp_path, env) as contender:
        finish_psi(contender)
    assert json.loads(settings.read_text()) == {"value": "written"}
