use crate::session::Session;
use std::env;
use std::ffi::{CString, c_int};
use std::fs;
use std::io::{self, Write};
use std::os::unix::process::ExitStatusExt;
use std::process::Command;
use std::ptr;
use std::sync::Mutex;

const ENABLE_MOUSE: &[u8] = b"\x1b[?1000h\x1b[?1006h";
const DISABLE_MOUSE: &[u8] = b"\x1b[?1006l\x1b[?1000l";
const ENABLE_BRACKETED_PASTE: &[u8] = b"\x1b[?2004h";
const DISABLE_BRACKETED_PASTE: &[u8] = b"\x1b[?2004l";
const SYNC_BEGIN: &[u8] = b"\x1b[?2026h";
const SYNC_END: &[u8] = b"\x1b[?2026l";
const CURSOR_HIDE: &[u8] = b"\x1b[?25l";
const CURSOR_SHOW: &[u8] = b"\x1b[?25h";
const RESET_STYLE: &[u8] = b"\x1b[0m";
const CLEAR_LINE: &[u8] = b"\x1b[2K";
const CLOSE_OSC8: &[u8] = b"\x1b]8;;\x07";
const CLEAR_SCREEN: &[u8] = b"\x1b[2J\x1b[3J\x1b[H";

const DEFAULT_WIDTH: i64 = 80;
const DEFAULT_HEIGHT: i64 = 24;
const FIRST_CELL: i64 = 1;
const POLL_MAX_MS: i32 = 3_600_000;
const ESCAPE_INITIAL_TIMEOUT_MS: i32 = 25;
const ESCAPE_CONTINUE_TIMEOUT_MS: i32 = 5;
const UTF8_CONTINUE_TIMEOUT_MS: i32 = 25;
const ESCAPE_SEQUENCE_MAX: usize = 63;

struct TerminalOwner {
    orig_termios: Option<libc::termios>,
    alt_screen_active: bool,
    terminal_fd: c_int,
    guard_active: bool,
    stdout_saved: c_int,
    stderr_saved: c_int,
    log_fd: c_int,
}

impl TerminalOwner {
    const fn new() -> Self {
        Self {
            orig_termios: None,
            alt_screen_active: false,
            terminal_fd: -1,
            guard_active: false,
            stdout_saved: -1,
            stderr_saved: -1,
            log_fd: -1,
        }
    }
}

static TERMINAL: Mutex<TerminalOwner> = Mutex::new(TerminalOwner::new());

fn set_cloexec(fd: c_int) {
    if fd < 0 {
        return;
    }
    unsafe {
        let flags = libc::fcntl(fd, libc::F_GETFD);
        if flags >= 0 {
            libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC);
        }
    }
}

fn write_all_fd(fd: c_int, data: &[u8]) {
    if fd < 0 || data.is_empty() {
        return;
    }
    let mut off = 0usize;
    while off < data.len() {
        let n = unsafe {
            libc::write(
                fd,
                data[off..].as_ptr() as *const libc::c_void,
                data.len() - off,
            )
        };
        if n > 0 {
            off += n as usize;
        } else if n < 0 && std::io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
            continue;
        } else {
            break;
        }
    }
}

pub fn write_terminal(data: &[u8]) {
    let fd = TERMINAL.lock().map(|t| t.terminal_fd).unwrap_or(-1);
    write_all_fd(fd, data);
}

fn apply_raw_mode(attrs: &mut libc::termios) {
    attrs.c_iflag &= !(libc::BRKINT | libc::ICRNL | libc::INPCK | libc::ISTRIP | libc::IXON);
    attrs.c_oflag &= !(libc::OPOST);
    attrs.c_cflag |= libc::CS8;
    attrs.c_lflag &= !(libc::ECHO | libc::ICANON | libc::IEXTEN | libc::ISIG);
    attrs.c_cc[libc::VMIN] = 0;
    attrs.c_cc[libc::VTIME] = 0;
}

fn open_debug_log() -> c_int {
    let dir = if let Ok(xdg) = env::var("XDG_STATE_HOME")
        && !xdg.is_empty()
    {
        format!("{xdg}/psi")
    } else if let Ok(home) = env::var("HOME")
        && !home.is_empty()
    {
        format!("{home}/.local/state/psi")
    } else {
        return -1;
    };

    if fs::create_dir_all(&dir).is_err() {
        return -1;
    }
    let path = format!("{dir}/debug.log");
    let Ok(cpath) = CString::new(path) else {
        return -1;
    };
    let flags = libc::O_WRONLY
        | libc::O_CREAT
        | libc::O_APPEND
        | libc::O_NONBLOCK
        | libc::O_CLOEXEC
        | libc::O_NOFOLLOW;
    unsafe {
        let fd = libc::open(cpath.as_ptr(), flags, 0o600);
        if fd >= 0 {
            let mut st: libc::stat = std::mem::zeroed();
            if libc::fstat(fd, &mut st) != 0
                || (st.st_mode & libc::S_IFMT) != libc::S_IFREG
                || st.st_nlink != 1
                || libc::fchmod(fd, 0o600) != 0
            {
                libc::close(fd);
                return -1;
            }
        }
        fd
    }
}

fn stdio_guard_begin(owner: &mut TerminalOwner) -> bool {
    if owner.guard_active {
        return true;
    }
    let _ = io::stdout().flush();
    let _ = io::stderr().flush();
    let mut log_fd = open_debug_log();
    if log_fd < 0 {
        log_fd = unsafe { libc::open(c"/dev/null".as_ptr(), libc::O_WRONLY | libc::O_CLOEXEC) };
    }
    if log_fd < 0 {
        return false;
    }
    unsafe {
        let stdout_saved = libc::dup(libc::STDOUT_FILENO);
        let stderr_saved = libc::dup(libc::STDERR_FILENO);
        set_cloexec(stdout_saved);
        set_cloexec(stderr_saved);
        owner.stdout_saved = stdout_saved;
        owner.stderr_saved = stderr_saved;
        owner.log_fd = log_fd;
        if stdout_saved < 0
            || stderr_saved < 0
            || libc::dup2(log_fd, libc::STDOUT_FILENO) < 0
            || libc::dup2(log_fd, libc::STDERR_FILENO) < 0
        {
            stdio_guard_end(owner);
            return false;
        }
    }
    owner.guard_active = true;
    true
}

fn stdio_guard_end(owner: &mut TerminalOwner) {
    let _ = io::stdout().flush();
    let _ = io::stderr().flush();
    unsafe {
        if owner.stdout_saved >= 0 {
            libc::dup2(owner.stdout_saved, libc::STDOUT_FILENO);
            libc::close(owner.stdout_saved);
            owner.stdout_saved = -1;
        }
        if owner.stderr_saved >= 0 {
            libc::dup2(owner.stderr_saved, libc::STDERR_FILENO);
            libc::close(owner.stderr_saved);
            owner.stderr_saved = -1;
        }
        if owner.log_fd >= 0 {
            libc::close(owner.log_fd);
            owner.log_fd = -1;
        }
    }
    owner.guard_active = false;
}

fn emit_leave_sequence(alt_screen: bool) {
    let mut out = io::stdout().lock();
    if alt_screen {
        let _ = out.write_all(DISABLE_BRACKETED_PASTE);
        let _ = out.write_all(DISABLE_MOUSE);
        let _ = out.write_all(SYNC_END);
        let _ = out.write_all(RESET_STYLE);
        let _ = out.write_all(CURSOR_SHOW);
        let _ = out.write_all(b"\x1b[?1049l");
    } else {
        let _ = out.write_all(DISABLE_BRACKETED_PASTE);
        let _ = out.write_all(SYNC_END);
        let _ = out.write_all(RESET_STYLE);
        let _ = out.write_all(CURSOR_SHOW);
    }
    let _ = out.flush();
}

fn emit_enter_alt_sequence() {
    let mut out = io::stdout().lock();
    let _ = out.write_all(b"\x1b[?1049h");
    let _ = out.write_all(ENABLE_MOUSE);
    let _ = out.write_all(ENABLE_BRACKETED_PASTE);
    let _ = out.write_all(CURSOR_SHOW);
    let _ = out.write_all(b"\x1b[2J\x1b[H");
    let _ = out.flush();
}

extern "C" fn atexit_restore() {
    if let Ok(mut owner) = TERMINAL.lock() {
        stdio_guard_end(&mut owner);
        if let Some(orig) = owner.orig_termios.take() {
            emit_leave_sequence(owner.alt_screen_active);
            owner.alt_screen_active = false;
            unsafe {
                libc::tcsetattr(libc::STDIN_FILENO, libc::TCSAFLUSH, &orig);
            }
        }
        if owner.terminal_fd >= 0 {
            unsafe {
                libc::close(owner.terminal_fd);
            }
            owner.terminal_fd = -1;
        }
    }
}

pub struct TuiTerminalGuard;

impl TuiTerminalGuard {
    pub fn enter() -> Result<Self, &'static str> {
        unsafe {
            libc::setlocale(libc::LC_CTYPE, c"".as_ptr());
            libc::atexit(atexit_restore);
        }
        let mut owner = TERMINAL.lock().unwrap();
        let mut orig: libc::termios = unsafe { std::mem::zeroed() };
        if unsafe { libc::tcgetattr(libc::STDIN_FILENO, &mut orig) } != 0 {
            return Err("tcgetattr failed");
        }
        let mut raw = orig;
        apply_raw_mode(&mut raw);
        if unsafe { libc::tcsetattr(libc::STDIN_FILENO, libc::TCSAFLUSH, &raw) } != 0 {
            return Err("tcsetattr failed");
        }
        owner.orig_termios = Some(orig);
        {
            let mut out = io::stdout().lock();
            let _ = out.write_all(ENABLE_BRACKETED_PASTE);
            let _ = out.flush();
        }

        let term_fd = unsafe { libc::dup(libc::STDOUT_FILENO) };
        set_cloexec(term_fd);
        owner.terminal_fd = term_fd;
        if term_fd < 0 || !stdio_guard_begin(&mut owner) {
            stdio_guard_end(&mut owner);
            emit_leave_sequence(owner.alt_screen_active);
            owner.alt_screen_active = false;
            if let Some(saved) = owner.orig_termios.take() {
                unsafe {
                    libc::tcsetattr(libc::STDIN_FILENO, libc::TCSAFLUSH, &saved);
                }
            }
            if owner.terminal_fd >= 0 {
                unsafe {
                    libc::close(owner.terminal_fd);
                }
                owner.terminal_fd = -1;
            }
            return Err("failed to establish TUI terminal ownership");
        }
        Ok(Self)
    }

    pub fn leave_now(self) {
        drop(self);
    }
}

impl Drop for TuiTerminalGuard {
    fn drop(&mut self) {
        if let Ok(mut owner) = TERMINAL.lock() {
            stdio_guard_end(&mut owner);
            if let Some(orig) = owner.orig_termios.take() {
                emit_leave_sequence(owner.alt_screen_active);
                owner.alt_screen_active = false;
                unsafe {
                    libc::tcsetattr(libc::STDIN_FILENO, libc::TCSAFLUSH, &orig);
                }
            }
            if owner.terminal_fd >= 0 {
                unsafe {
                    libc::close(owner.terminal_fd);
                }
                owner.terminal_fd = -1;
            }
        }
    }
}

pub fn set_alt_screen_active(active: bool) {
    if let Ok(mut owner) = TERMINAL.lock() {
        owner.alt_screen_active = active;
    }
}

pub fn suspend_terminal() -> bool {
    let Ok(mut owner) = TERMINAL.lock() else {
        return false;
    };
    stdio_guard_end(&mut owner);
    emit_leave_sequence(owner.alt_screen_active);
    if let Some(orig) = owner.orig_termios
        && unsafe { libc::tcsetattr(libc::STDIN_FILENO, libc::TCSAFLUSH, &orig) } != 0
    {
        return false;
    }
    true
}

pub fn resume_terminal() -> bool {
    let Ok(mut owner) = TERMINAL.lock() else {
        return false;
    };
    let Some(orig) = owner.orig_termios else {
        return false;
    };
    let mut raw = orig;
    apply_raw_mode(&mut raw);
    if unsafe { libc::tcsetattr(libc::STDIN_FILENO, libc::TCSAFLUSH, &raw) } != 0 {
        return false;
    }
    if owner.alt_screen_active {
        emit_enter_alt_sequence();
    } else {
        let mut out = io::stdout().lock();
        let _ = out.write_all(ENABLE_BRACKETED_PASTE);
        let _ = out.flush();
    }
    stdio_guard_begin(&mut owner)
}

pub fn suspend_process(state: &mut TuiState) -> bool {
    if !suspend_terminal() {
        return false;
    }
    unsafe {
        let mut dfl: libc::sigaction = std::mem::zeroed();
        let mut prev: libc::sigaction = std::mem::zeroed();
        dfl.sa_sigaction = libc::SIG_DFL;
        libc::sigemptyset(&mut dfl.sa_mask);
        libc::sigaction(libc::SIGTSTP, &dfl, &mut prev);

        let mut mask: libc::sigset_t = std::mem::zeroed();
        let mut prev_mask: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut mask);
        libc::sigaddset(&mut mask, libc::SIGTSTP);
        libc::sigprocmask(libc::SIG_UNBLOCK, &mask, &mut prev_mask);
        libc::kill(libc::getpid(), libc::SIGTSTP);
        libc::sigprocmask(libc::SIG_SETMASK, &prev_mask, ptr::null_mut());
        libc::sigaction(libc::SIGTSTP, &prev, ptr::null_mut());
    }
    state.reset_input_state();
    resume_terminal()
}

fn shell_quote_arg(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('\'');
    for ch in text.chars() {
        if ch == '\'' {
            out.push_str("'\\''");
        } else {
            out.push(ch);
        }
    }
    out.push('\'');
    out
}

pub fn print_resume_command(session: &Session) {
    let target = session
        .id
        .as_deref()
        .filter(|s| !s.is_empty())
        .or_else(|| session.path.as_deref().filter(|s| !s.is_empty()));
    if let Some(t) = target {
        let mut out = io::stdout().lock();
        let _ = writeln!(out, "\nResume with: psi --session {}", shell_quote_arg(t));
        let _ = out.flush();
    }
}

pub fn run_external_editor(
    state: &mut TuiState,
    path: &str,
    editor: &str,
) -> Result<i32, &'static str> {
    if editor.is_empty() {
        return Err("No editor configured. Set VISUAL or EDITOR.");
    }
    let command = format!("{editor} {}", shell_quote_arg(path));
    if !suspend_terminal() {
        return Err("failed to release TUI terminal ownership");
    }
    let status = Command::new("sh")
        .arg("-c")
        .arg(&command)
        .status()
        .map(|s| s.into_raw())
        .unwrap_or(-1);
    if !resume_terminal() {
        return Err("failed to reclaim TUI terminal ownership");
    }
    state.reset_render_cache();
    state.reset_input_state();
    Ok(status)
}

pub fn terminal_size() -> (i64, i64) {
    let mut ws: libc::winsize = unsafe { std::mem::zeroed() };
    let mut width = DEFAULT_WIDTH;
    let mut height = DEFAULT_HEIGHT;
    if unsafe { libc::ioctl(libc::STDIN_FILENO, libc::TIOCGWINSZ, &mut ws) } == 0 {
        if ws.ws_col > 0 {
            width = ws.ws_col as i64;
        }
        if ws.ws_row > 0 {
            height = ws.ws_row as i64;
        }
    }
    (width, height)
}

pub struct KeyEvent {
    pub key: String,
    pub text: Option<Vec<u8>>,
}

pub struct TuiState {
    frame_active: bool,
    previous_lines: Vec<Vec<u8>>,
    previous_top: i64,
    previous_cursor_row: i64,
    previous_cursor_col: i64,
    previous_cursor_visible: bool,
    discard_escape_final: bool,
    input_buf: [u8; 4096],
    input_pos: usize,
    input_len: usize,
    in_paste: bool,
}

impl TuiState {
    pub fn new() -> Self {
        Self {
            frame_active: false,
            previous_lines: Vec::new(),
            previous_top: FIRST_CELL,
            previous_cursor_row: 0,
            previous_cursor_col: 0,
            previous_cursor_visible: false,
            discard_escape_final: false,
            input_buf: [0u8; 4096],
            input_pos: 0,
            input_len: 0,
            in_paste: false,
        }
    }

    pub fn reset_input_state(&mut self) {
        self.input_pos = 0;
        self.input_len = 0;
        self.in_paste = false;
        self.discard_escape_final = false;
    }

    pub fn reset_render_cache(&mut self) {
        self.previous_lines.clear();
        self.previous_top = FIRST_CELL;
        self.previous_cursor_row = 0;
        self.previous_cursor_col = 0;
        self.previous_cursor_visible = false;
    }

    fn fill_input(&mut self, timeout_ms: i32) -> bool {
        if self.input_pos < self.input_len {
            return true;
        }
        let mut pfd = libc::pollfd {
            fd: libc::STDIN_FILENO,
            events: libc::POLLIN,
            revents: 0,
        };
        let res = unsafe { libc::poll(&mut pfd, 1, timeout_ms) };
        if res <= 0 || (pfd.revents & libc::POLLIN) == 0 {
            return false;
        }
        let n = unsafe {
            libc::read(
                libc::STDIN_FILENO,
                self.input_buf.as_mut_ptr() as *mut libc::c_void,
                self.input_buf.len(),
            )
        };
        if n <= 0 {
            return false;
        }
        self.input_pos = 0;
        self.input_len = n as usize;
        true
    }

    fn read_byte(&mut self, timeout_ms: i32) -> Option<u8> {
        if !self.fill_input(timeout_ms) {
            return None;
        }
        let b = self.input_buf[self.input_pos];
        self.input_pos += 1;
        Some(b)
    }

    fn utf8_tail_len(lead: u8) -> usize {
        match lead {
            0xc2..=0xdf => 1,
            0xe0..=0xef => 2,
            0xf0..=0xf4 => 3,
            _ => 0,
        }
    }

    fn scan_paste_chunk(&self, start: usize) -> usize {
        let mut cursor = start;
        while cursor < self.input_len {
            let b = self.input_buf[cursor];
            if (0x20..=0x7e).contains(&b) || matches!(b, b'\r' | b'\n' | b'\t') {
                cursor += 1;
            } else if b >= 0xc2 {
                let tail = Self::utf8_tail_len(b);
                if tail == 0 || cursor + 1 + tail > self.input_len {
                    break;
                }
                let mut valid = true;
                for k in 1..=tail {
                    if (self.input_buf[cursor + k] & 0xc0) != 0x80 {
                        valid = false;
                        break;
                    }
                }
                if !valid {
                    return cursor;
                }
                cursor += 1 + tail;
            } else {
                break;
            }
        }
        cursor
    }

    fn is_csi_final(ch: u8) -> bool {
        (0x40..=0x7e).contains(&ch)
    }

    fn is_orphan_escape_final(ch: u8) -> bool {
        ch == b'~' || ch.is_ascii_alphabetic()
    }

    fn escape_sequence_complete(seq: &[u8]) -> bool {
        if seq.is_empty() {
            return true;
        }
        if seq[0] == b'[' {
            return seq[1..].iter().any(|&b| Self::is_csi_final(b));
        }
        if seq[0] == b'O' {
            return seq.len() >= 2;
        }
        true
    }

    fn collect_escape_sequence(&mut self) -> Vec<u8> {
        let mut seq = Vec::with_capacity(16);
        let mut timeout = ESCAPE_INITIAL_TIMEOUT_MS;
        while let Some(ch) = self.read_byte(timeout) {
            if seq.len() >= ESCAPE_SEQUENCE_MAX {
                break;
            }
            seq.push(ch);
            if Self::escape_sequence_complete(&seq) {
                break;
            }
            timeout = ESCAPE_CONTINUE_TIMEOUT_MS;
        }
        seq
    }

    fn escape_sequence_key(seq: &[u8]) -> Option<&'static str> {
        if seq.is_empty() {
            return Some("escape");
        }
        match seq {
            b"b" | b"B" => return Some("alt-b"),
            b"f" | b"F" => return Some("alt-f"),
            b"d" | b"D" => return Some("alt-d"),
            b"y" | b"Y" => return Some("alt-y"),
            b"\x08" | b"\x7f" => return Some("alt-backspace"),
            b"\r" | b"\n" => return Some("alt-enter"),
            b"[A" | b"OA" => return Some("up"),
            b"[B" | b"OB" => return Some("down"),
            b"[C" | b"OC" => return Some("right"),
            b"[D" | b"OD" => return Some("left"),
            b"[Z" => return Some("shift-tab"),
            b"[H" | b"OH" | b"[1~" | b"[7~" => return Some("home"),
            b"[F" | b"OF" | b"[4~" | b"[8~" => return Some("end"),
            b"[3~" => return Some("delete"),
            b"[200~" => return Some("paste-start"),
            b"[201~" => return Some("paste-end"),
            b"[5~" => return Some("page-up"),
            b"[6~" => return Some("page-down"),
            _ => {}
        }

        let s = std::str::from_utf8(seq).ok()?;
        let body = s.strip_prefix('[')?;
        let final_ch = body.bytes().last()?;
        let params_str = &body[..body.len() - 1];

        // SGR mouse: ESC [ < button ; col ; row M/m
        if let Some(mouse) = params_str.strip_prefix('<')
            && (final_ch == b'M' || final_ch == b'm')
        {
            let parts: Vec<u32> = mouse.split(';').filter_map(|p| p.parse().ok()).collect();
            if parts.len() == 3 && final_ch == b'M' && (parts[0] & 64) != 0 {
                let alt = (parts[0] & 8) != 0;
                return match parts[0] & 3 {
                    0 => Some(if alt { "alt-wheel-up" } else { "wheel-up" }),
                    1 => Some(if alt { "alt-wheel-down" } else { "wheel-down" }),
                    _ => None,
                };
            }
            return None;
        }

        let nums: Vec<u32> = params_str
            .split(';')
            .filter_map(|p| p.parse().ok())
            .collect();

        if nums.len() == 2 {
            let (first, second) = (nums[0], nums[1]);
            if first == 1 && second == 5 {
                return match final_ch {
                    b'A' => Some("ctrl-up"),
                    b'B' => Some("ctrl-down"),
                    b'C' => Some("ctrl-right"),
                    b'D' => Some("ctrl-left"),
                    b'H' => Some("ctrl-home"),
                    b'F' => Some("ctrl-end"),
                    _ => None,
                };
            }
            if first == 1 && second == 3 {
                return match final_ch {
                    b'A' => Some("alt-up"),
                    b'B' => Some("alt-down"),
                    b'C' => Some("alt-right"),
                    b'D' => Some("alt-left"),
                    _ => None,
                };
            }
            if first == 3 && second == 3 && final_ch == b'~' {
                return Some("alt-delete");
            }
            if first == 5 && second == 5 && final_ch == b'~' {
                return Some("ctrl-page-up");
            }
            if first == 6 && second == 5 && final_ch == b'~' {
                return Some("ctrl-page-down");
            }
            if (final_ch == b'u' || final_ch == b'~')
                && (first == 13 || first == 57414)
                && second >= 2
            {
                return Some(if second == 3 || second == 4 {
                    "alt-enter"
                } else {
                    "shift-enter"
                });
            }
            if final_ch == b'u' && first == 9 && second == 2 {
                return Some("shift-tab");
            }
            if final_ch == b'u' && first == 112 && second == 6 {
                return Some("shift-ctrl-p");
            }
            if final_ch == b'u' && first == 45 && second == 5 {
                return Some("ctrl--");
            }
        } else if nums.len() == 3
            && final_ch == b'~'
            && nums[0] == 27
            && nums[2] == 13
            && nums[1] >= 2
        {
            return Some(if nums[1] == 3 || nums[1] == 4 {
                "alt-enter"
            } else {
                "shift-enter"
            });
        }

        None
    }

    fn read_utf8_tail(&mut self, lead: u8) -> Option<Vec<u8>> {
        let expected = Self::utf8_tail_len(lead);
        if expected == 0 {
            return None;
        }
        let mut out = Vec::with_capacity(expected + 1);
        out.push(lead);
        for _ in 0..expected {
            let ch = self.read_byte(UTF8_CONTINUE_TIMEOUT_MS)?;
            if (ch & 0xc0) != 0x80 {
                return None;
            }
            out.push(ch);
        }
        Some(out)
    }

    pub fn poll_key(&mut self, timeout_ms: i32) -> Option<KeyEvent> {
        let timeout_ms = timeout_ms.clamp(-1, POLL_MAX_MS);

        if self.in_paste && !self.discard_escape_final {
            if !self.fill_input(timeout_ms) {
                return None;
            }
            let start = self.input_pos;
            let cursor = self.scan_paste_chunk(start);
            if cursor > start {
                self.input_pos = cursor;
                return Some(KeyEvent {
                    key: "text".to_string(),
                    text: Some(self.input_buf[start..cursor].to_vec()),
                });
            }
        }

        let ch = self.read_byte(timeout_ms)?;
        if self.discard_escape_final && Self::is_orphan_escape_final(ch) {
            self.discard_escape_final = false;
            return None;
        }
        self.discard_escape_final = false;

        let event = match ch {
            27 => {
                let seq = self.collect_escape_sequence();
                if !Self::escape_sequence_complete(&seq) {
                    self.discard_escape_final = true;
                    return None;
                }
                let key_name = Self::escape_sequence_key(&seq)?;
                if key_name == "paste-start" {
                    self.in_paste = true;
                } else if key_name == "paste-end" {
                    self.in_paste = false;
                }
                KeyEvent {
                    key: key_name.to_string(),
                    text: None,
                }
            }
            127 | 8 => KeyEvent {
                key: "backspace".to_string(),
                text: None,
            },
            b'\t' => KeyEvent {
                key: "tab".to_string(),
                text: Some(vec![b'\t']),
            },
            b'\r' => KeyEvent {
                key: "enter".to_string(),
                text: Some(vec![b'\r']),
            },
            b'\n' => KeyEvent {
                key: "ctrl-j".to_string(),
                text: Some(vec![b'\n']),
            },
            31 => KeyEvent {
                key: "ctrl--".to_string(),
                text: None,
            },
            1..=26 => {
                let c = (b'a' + ch - 1) as char;
                KeyEvent {
                    key: format!("ctrl-{c}"),
                    text: None,
                }
            }
            0xc2..=0xff => {
                let bytes = self.read_utf8_tail(ch)?;
                KeyEvent {
                    key: "text".to_string(),
                    text: Some(bytes),
                }
            }
            0x20..=0x7e => KeyEvent {
                key: "text".to_string(),
                text: Some(vec![ch]),
            },
            _ => return None,
        };
        Some(event)
    }

    pub fn clear(&mut self, force_physical: bool) {
        if force_physical {
            self.reset_render_cache();
            write_terminal(CLEAR_SCREEN);
        }
    }

    fn write_frame_line_text(buf: &mut Vec<u8>, text: &[u8]) {
        let mut i = 0;
        let mut chunk_start = 0;
        while i < text.len() {
            if text[i] == b'\r' || text[i] == b'\n' {
                if i > chunk_start {
                    buf.extend_from_slice(&text[chunk_start..i]);
                }
                buf.push(b' ');
                if text[i] == b'\r' && i + 1 < text.len() && text[i + 1] == b'\n' {
                    i += 2;
                } else {
                    i += 1;
                }
                chunk_start = i;
            } else {
                i += 1;
            }
        }
        if i > chunk_start {
            buf.extend_from_slice(&text[chunk_start..i]);
        }
    }

    pub fn draw_raw_line(&mut self, row: i64, text: &[u8]) {
        let row = row.max(FIRST_CELL);
        let mut out = Vec::with_capacity(text.len() + 32);
        let _ = write!(out, "\x1b[{row};{FIRST_CELL}H");
        out.extend_from_slice(CLEAR_LINE);
        Self::write_frame_line_text(&mut out, text);
        out.extend_from_slice(RESET_STYLE);
        write_terminal(&out);
    }

    fn append_frame_line(out: &mut Vec<u8>, row: i64, text: &[u8]) {
        let _ = write!(out, "\x1b[{row};{FIRST_CELL}H");
        out.extend_from_slice(CLEAR_LINE);
        Self::write_frame_line_text(out, text);
        out.extend_from_slice(RESET_STYLE);
        out.extend_from_slice(CLOSE_OSC8);
    }

    pub fn render_frame(&mut self, frame: &[u8], row: i64, col: i64, visible: bool) {
        let row = row.max(FIRST_CELL);
        let col = col.max(FIRST_CELL);
        let mut out = Vec::with_capacity(frame.len() + 64);
        out.extend_from_slice(SYNC_BEGIN);
        out.extend_from_slice(CURSOR_HIDE);
        out.extend_from_slice(frame);
        out.extend_from_slice(RESET_STYLE);
        if visible {
            let _ = write!(out, "\x1b[{row};{col}H");
            out.extend_from_slice(CURSOR_SHOW);
        }
        out.extend_from_slice(SYNC_END);
        write_terminal(&out);
        self.frame_active = false;
    }

    pub fn render_lines(
        &mut self,
        lines: Vec<Vec<u8>>,
        cursor_row: i64,
        cursor_col: i64,
        cursor_visible: bool,
        force_full: bool,
        top: i64,
    ) {
        let lines = if lines.is_empty() {
            vec![Vec::new()]
        } else {
            lines
        };
        let line_count = lines.len();
        let top = top.max(FIRST_CELL);
        let cursor_row = cursor_row.max(FIRST_CELL).min(line_count as i64);
        let cursor_col = cursor_col.max(FIRST_CELL);
        let physical_cursor_row = top + cursor_row - FIRST_CELL;

        let reuse = !self.previous_lines.is_empty() && self.previous_lines.len() == line_count;
        let mut changed_mask = Vec::new();
        let mut lines_changed = false;
        if reuse {
            changed_mask.resize(line_count, false);
            for (i, line) in lines.iter().enumerate() {
                if &self.previous_lines[i] != line {
                    changed_mask[i] = true;
                    lines_changed = true;
                }
            }
        } else {
            lines_changed = true;
        }

        let full_redraw = force_full || !reuse || self.previous_top != top;
        let cursor_changed = self.previous_cursor_row != cursor_row
            || self.previous_cursor_col != cursor_col
            || self.previous_cursor_visible != cursor_visible;
        let any_output = full_redraw || cursor_changed || lines_changed;

        if any_output {
            let mut out = Vec::with_capacity(line_count * 64 + 64);
            out.extend_from_slice(SYNC_BEGIN);
            out.extend_from_slice(CURSOR_HIDE);
            if full_redraw
                && !self.previous_lines.is_empty()
                && (self.previous_top != top || self.previous_lines.len() != line_count)
            {
                for i in 0..self.previous_lines.len() {
                    let _ = write!(out, "\x1b[{};{FIRST_CELL}H", self.previous_top + i as i64);
                    out.extend_from_slice(CLEAR_LINE);
                }
            }
            if full_redraw {
                for (i, line) in lines.iter().enumerate() {
                    Self::append_frame_line(&mut out, top + i as i64, line);
                }
            } else {
                for (i, line) in lines.iter().enumerate() {
                    if changed_mask[i] {
                        Self::append_frame_line(&mut out, top + i as i64, line);
                    }
                }
            }
            if cursor_visible {
                let _ = write!(out, "\x1b[{physical_cursor_row};{cursor_col}H");
                out.extend_from_slice(CURSOR_SHOW);
            } else {
                out.extend_from_slice(CURSOR_HIDE);
            }
            out.extend_from_slice(SYNC_END);
            write_terminal(&out);
        }

        self.previous_lines = lines;
        self.previous_top = top;
        self.previous_cursor_row = cursor_row;
        self.previous_cursor_col = cursor_col;
        self.previous_cursor_visible = cursor_visible;
        self.frame_active = false;
    }

    pub fn set_cursor(&mut self, row: i64, col: i64, visible: bool) {
        let row = row.max(FIRST_CELL);
        let col = col.max(FIRST_CELL);
        let mut out = Vec::with_capacity(48);
        if !visible && !self.frame_active {
            out.extend_from_slice(SYNC_BEGIN);
            self.frame_active = true;
        }
        out.extend_from_slice(if visible { CURSOR_SHOW } else { CURSOR_HIDE });
        let _ = write!(out, "\x1b[{row};{col}H");
        write_terminal(&out);
    }

    pub fn refresh(&mut self) {
        if self.frame_active {
            write_terminal(SYNC_END);
            self.frame_active = false;
        }
    }
}
