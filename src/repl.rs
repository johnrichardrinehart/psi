use std::io::{self, BufRead, Write};
use std::sync::Mutex;

static HISTORY: Mutex<Vec<String>> = Mutex::new(Vec::new());

pub fn add_history(line: &str) {
    if line.is_empty() {
        return;
    }
    if let Ok(mut hist) = HISTORY.lock() {
        hist.push(line.to_string());
    }
}

pub fn readline(prompt: &str) -> Option<String> {
    let is_tty =
        unsafe { libc::isatty(libc::STDIN_FILENO) != 0 && libc::isatty(libc::STDOUT_FILENO) != 0 };
    if !is_tty || !cfg!(feature = "repl-editline") {
        let mut out = io::stdout().lock();
        let _ = out.write_all(prompt.as_bytes());
        let _ = out.flush();
        drop(out);

        let mut line = String::new();
        let n = io::stdin().lock().read_line(&mut line).ok()?;
        if n == 0 {
            return None;
        }
        while line.ends_with('\n') || line.ends_with('\r') {
            line.pop();
        }
        return Some(line);
    }

    readline_tty(prompt)
}

fn readline_tty(prompt: &str) -> Option<String> {
    let mut orig: libc::termios = unsafe { std::mem::zeroed() };
    if unsafe { libc::tcgetattr(libc::STDIN_FILENO, &mut orig) } != 0 {
        let mut line = String::new();
        let n = io::stdin().lock().read_line(&mut line).ok()?;
        if n == 0 {
            return None;
        }
        while line.ends_with('\n') || line.ends_with('\r') {
            line.pop();
        }
        return Some(line);
    }

    let mut raw = orig;
    raw.c_iflag &= !(libc::BRKINT | libc::ICRNL | libc::INPCK | libc::ISTRIP | libc::IXON);
    raw.c_lflag &= !(libc::ECHO | libc::ICANON | libc::IEXTEN);
    raw.c_cc[libc::VMIN] = 1;
    raw.c_cc[libc::VTIME] = 0;

    let _ = unsafe { libc::tcsetattr(libc::STDIN_FILENO, libc::TCSAFLUSH, &raw) };

    let result = edit_line_raw(prompt);

    let _ = unsafe { libc::tcsetattr(libc::STDIN_FILENO, libc::TCSAFLUSH, &orig) };
    result
}

fn redraw_line(prompt: &str, buf: &str, cursor: usize) {
    let mut out = io::stdout().lock();
    let _ = write!(out, "\r{prompt}{buf}\x1b[K");
    let tail_chars = buf[cursor..].chars().count();
    if tail_chars > 0 {
        let _ = write!(out, "\x1b[{tail_chars}D");
    }
    let _ = out.flush();
}

fn read_byte() -> Option<u8> {
    let mut b = 0u8;
    let n = unsafe { libc::read(libc::STDIN_FILENO, &mut b as *mut u8 as *mut _, 1) };
    (n == 1).then_some(b)
}

fn edit_line_raw(prompt: &str) -> Option<String> {
    let hist_snapshot = HISTORY.lock().map(|h| h.clone()).unwrap_or_default();
    let mut hist_idx = hist_snapshot.len();
    let mut saved_draft = String::new();
    let mut buf = String::new();
    let mut cursor = 0usize; // byte offset in buf (always at char boundary)

    redraw_line(prompt, &buf, cursor);

    while let Some(b) = read_byte() {
        match b {
            b'\r' | b'\n' => {
                let mut out = io::stdout().lock();
                let _ = out.write_all(b"\r\n");
                let _ = out.flush();
                return Some(buf);
            }
            4 => {
                // Ctrl-D
                if buf.is_empty() {
                    let mut out = io::stdout().lock();
                    let _ = out.write_all(b"\r\n");
                    let _ = out.flush();
                    return None;
                }
                if cursor < buf.len() {
                    let ch_len = buf[cursor..].chars().next().map_or(0, char::len_utf8);
                    buf.drain(cursor..cursor + ch_len);
                }
            }
            3 => {
                // Ctrl-C
                let mut out = io::stdout().lock();
                let _ = out.write_all(b"^C\r\n");
                let _ = out.flush();
                return Some(String::new());
            }
            127 | 8 => {
                // Backspace
                if cursor > 0 {
                    let prev = buf[..cursor]
                        .char_indices()
                        .next_back()
                        .map_or(0, |(idx, _)| idx);
                    buf.drain(prev..cursor);
                    cursor = prev;
                }
            }
            1 => cursor = 0,            // Ctrl-A
            5 => cursor = buf.len(),    // Ctrl-E
            11 => buf.truncate(cursor), // Ctrl-K
            21 => {
                // Ctrl-U
                buf.drain(..cursor);
                cursor = 0;
            }
            23 => {
                // Ctrl-W
                let mut pos = cursor;
                while pos > 0 && buf.as_bytes()[pos - 1].is_ascii_whitespace() {
                    pos -= 1;
                }
                while pos > 0 && !buf.as_bytes()[pos - 1].is_ascii_whitespace() {
                    pos -= 1;
                }
                while pos > 0 && !buf.is_char_boundary(pos) {
                    pos -= 1;
                }
                buf.drain(pos..cursor);
                cursor = pos;
            }
            27 => {
                // Escape sequence
                if read_byte() == Some(b'[')
                    && let Some(code) = read_byte()
                {
                    match code {
                        b'A' => {
                            if hist_idx > 0 {
                                if hist_idx == hist_snapshot.len() {
                                    saved_draft = buf.clone();
                                }
                                hist_idx -= 1;
                                buf = hist_snapshot[hist_idx].clone();
                                cursor = buf.len();
                            }
                        }
                        b'B' => {
                            if hist_idx < hist_snapshot.len() {
                                hist_idx += 1;
                                buf = if hist_idx == hist_snapshot.len() {
                                    saved_draft.clone()
                                } else {
                                    hist_snapshot[hist_idx].clone()
                                };
                                cursor = buf.len();
                            }
                        }
                        b'C' => {
                            if cursor < buf.len() {
                                cursor += buf[cursor..].chars().next().map_or(0, char::len_utf8);
                            }
                        }
                        b'D' => {
                            if cursor > 0 {
                                cursor = buf[..cursor]
                                    .char_indices()
                                    .next_back()
                                    .map_or(0, |(idx, _)| idx);
                            }
                        }
                        b'H' => cursor = 0,
                        b'F' => cursor = buf.len(),
                        b'3' => {
                            let _ = read_byte(); // '~'
                            if cursor < buf.len() {
                                let ch_len = buf[cursor..].chars().next().map_or(0, char::len_utf8);
                                buf.drain(cursor..cursor + ch_len);
                            }
                        }
                        _ => {}
                    }
                }
            }
            0x20..=0x7e => {
                buf.insert(cursor, b as char);
                cursor += 1;
            }
            0xc2..=0xf4 => {
                let tail = match b {
                    0xc2..=0xdf => 1,
                    0xe0..=0xef => 2,
                    _ => 3,
                };
                let mut utf8 = [b, 0, 0, 0];
                let mut ok = true;
                for slot in &mut utf8[1..=tail] {
                    if let Some(next) = read_byte() {
                        *slot = next;
                    } else {
                        ok = false;
                        break;
                    }
                }
                if ok && let Ok(s) = std::str::from_utf8(&utf8[..=tail]) {
                    buf.insert_str(cursor, s);
                    cursor += s.len();
                }
            }
            _ => {}
        }
        redraw_line(prompt, &buf, cursor);
    }

    None
}
