"""PTY regression tests for chunked bracketed paste across 4 KiB read boundaries."""

from __future__ import annotations

import contextlib
import fcntl
import os
import pty
import select
import struct
import subprocess
import termios
import time
from pathlib import Path

import pytest
from test_support import smoke_env

pytestmark = pytest.mark.requires("tui")


def _drain(fd: int, timeout: float, quiet: float = 0.25) -> bytes:
    out = bytearray()
    deadline = time.monotonic() + timeout
    last_rx = time.monotonic()
    while time.monotonic() < deadline:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                break
            if not chunk:
                break
            out.extend(chunk)
            last_rx = time.monotonic()
        elif out and time.monotonic() - last_rx >= quiet:
            break
    return bytes(out)


@contextlib.contextmanager
def _psi_pty(tmp_path: Path, request):
    binary = Path(request.config.getoption("--psi")).resolve()
    if not binary.exists():
        pytest.fail(f"psi binary not found at {binary}", pytrace=False)

    env = smoke_env(tmp_path)
    env["TERM"] = "xterm-256color"
    cache_dir = Path(env["XDG_CACHE_HOME"]) / "psi"
    cache_dir.mkdir(parents=True, exist_ok=True)
    (cache_dir / "openrouter_models.json").write_text("{}")

    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
    proc = subprocess.Popen(
        [str(binary)],
        stdin=slave,
        stdout=slave,
        stderr=slave,
        env=env,
        cwd=str(tmp_path),
        close_fds=True,
    )
    os.close(slave)
    try:
        _drain(master, timeout=5.0)
        yield master
    finally:
        try:
            os.write(master, b"\x03\x04")
        except OSError:
            pass
        proc.terminate()
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()
        os.close(master)


def test_bracketed_paste_chunked_pty(tmp_path: Path, request):
    # Place a 4-byte UTF-8 emoji across the 4096-byte input buffer boundary,
    # mix CRLF, tabs, and a stray BEL control byte, then type 'Z' after paste-end.
    prefix = b"a" * 4088 + "\U0001f600".encode("utf-8") + b"\t\x07\r\n"
    body = prefix + (b"line of pasted text 0123456789\n" * 200)
    payload = b"\x1b[200~" + body + b"\x1b[201~Z"

    with _psi_pty(tmp_path, request) as master:
        fl = fcntl.fcntl(master, fcntl.F_GETFL)
        fcntl.fcntl(master, fcntl.F_SETFL, fl | os.O_NONBLOCK)
        sent = 0
        out = bytearray()
        t0 = time.monotonic()
        while sent < len(payload):
            r, w, _ = select.select([master], [master], [], 1.0)
            if r:
                try:
                    out.extend(os.read(master, 65536))
                except BlockingIOError:
                    pass
            if w:
                try:
                    sent += os.write(master, payload[sent : sent + 4096])
                except BlockingIOError:
                    pass
        out.extend(_drain(master, timeout=5.0))
        elapsed = time.monotonic() - t0

    assert b"[paste #1 +202 lines]" in out, f"missing paste marker in output ({len(out)} B)"
    assert b"Z" in out, "missing follow-up keystroke after paste-end"
    assert elapsed < 5.0, f"large paste took too long: {elapsed:.2f}s"


def test_bracketed_paste_overlong_escape_discards_orphan_final(tmp_path: Path, request):
    # Overlong CSI sequence (>64 bytes after ESC) overflows the 64-byte collector
    # and sets discard_escape_final; the trailing '~' must still be discarded
    # inside bracketed paste rather than chunked as paste text.
    overlong = b"\x1b[" + b"0" * 63 + b"~"
    with _psi_pty(tmp_path, request) as master:
        os.write(master, b"\x1b[200~before" + overlong + b"after\x1b[201~")
        out = _drain(master, timeout=5.0)

    assert b"beforeafter" in out, "expected orphan final byte '~' to be discarded"
    assert b"before~after" not in out, "orphan final byte '~' leaked into paste"


def test_model_picker_paste_keeps_query_on_one_line(tmp_path: Path, request):
    with _psi_pty(tmp_path, request) as master:
        os.write(master, b"/model\r")
        opened = _drain(master, timeout=5.0)
        if b"Select model" not in opened:
            # The first Enter can accept the inline slash-command completion.
            os.write(master, b"\r")
            opened += _drain(master, timeout=5.0)
        assert b"Select model" in opened
        os.write(master, b"\x1b[200~xyz\r\n123\tabc\x1b[201~")
        out = _drain(master, timeout=5.0)

    assert b"xyz123    abc" in out, "expected a single-line model query"
