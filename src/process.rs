use crate::abort::{AbortSignal, SigintGuard};
use std::ffi::{CString, c_int};
use std::ptr;
use std::thread;
use std::time::Duration;

const OUTPUT_MAX_BYTES: usize = 262_144;
const ABORT_EXIT_STATUS: i32 = 130;
const ABORT_WAIT_LIMIT_MS: i32 = 1500;
const ABORT_ESCALATE_MS: i32 = 500;
const READ_CHUNK: usize = 4096;
const DRAIN_MAX_BYTES: usize = 64 * 1024;
const POLL_DELAY_MS: i32 = 20;

pub struct ProcessResult {
    pub output: Vec<u8>,
    pub exit_status: i32,
    pub truncated: bool,
}

pub enum PollOutcome {
    Chunk(Vec<u8>),
    Timeout,
    Done,
}

pub struct ProcessHandle {
    child_pid: libc::pid_t,
    pipe_fd: c_int,
    stdin_fd: c_int,
    aborted: bool,
    reaped: bool,
    wait_status: c_int,
    output: Vec<u8>,
    truncated: bool,
    abort_signal: AbortSignal,
}

fn is_aborted(sig: &AbortSignal) -> bool {
    SigintGuard::sync_sigint(sig)
}

fn set_nonblocking(fd: c_int) {
    unsafe {
        let flags = libc::fcntl(fd, libc::F_GETFL, 0);
        if flags != -1 {
            libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK);
        }
    }
}

struct ScopedIgnoreSigpipe {
    prev: libc::sigaction,
    installed: bool,
}

impl ScopedIgnoreSigpipe {
    fn new() -> Self {
        let mut ignore: libc::sigaction = unsafe { std::mem::zeroed() };
        let mut prev: libc::sigaction = unsafe { std::mem::zeroed() };
        ignore.sa_sigaction = libc::SIG_IGN;
        unsafe { libc::sigemptyset(&mut ignore.sa_mask) };
        let installed = unsafe { libc::sigaction(libc::SIGPIPE, &ignore, &mut prev) == 0 };
        Self { prev, installed }
    }
}

impl Drop for ScopedIgnoreSigpipe {
    fn drop(&mut self) {
        if self.installed {
            unsafe {
                libc::sigaction(libc::SIGPIPE, &self.prev, ptr::null_mut());
            }
        }
    }
}

impl ProcessHandle {
    fn begin_exec(
        argv: &[String],
        abort_signal: AbortSignal,
        use_stdin_pipe: bool,
        protocol_stdout: bool,
        env_pairs: &[String],
    ) -> Result<Self, ()> {
        if argv.is_empty() {
            return Err(());
        }
        let c_argv: Vec<CString> = argv
            .iter()
            .map(|s| CString::new(s.as_str()).map_err(|_| ()))
            .collect::<Result<_, _>>()?;
        let mut argv_ptrs: Vec<*const libc::c_char> = c_argv.iter().map(|s| s.as_ptr()).collect();
        argv_ptrs.push(ptr::null());

        let c_env: Vec<(CString, CString)> = env_pairs
            .iter()
            .filter_map(|pair| {
                let (k, v) = pair.split_once('=')?;
                if k.is_empty() {
                    return None;
                }
                Some((CString::new(k).ok()?, CString::new(v).ok()?))
            })
            .collect();

        let mut pipe_fds = [-1 as c_int; 2];
        let mut stdin_fds = [-1 as c_int; 2];

        unsafe {
            if libc::pipe(pipe_fds.as_mut_ptr()) != 0 {
                return Err(());
            }
            if use_stdin_pipe && libc::pipe(stdin_fds.as_mut_ptr()) != 0 {
                libc::close(pipe_fds[0]);
                libc::close(pipe_fds[1]);
                return Err(());
            }

            let pid = libc::fork();
            if pid < 0 {
                libc::close(pipe_fds[0]);
                libc::close(pipe_fds[1]);
                if stdin_fds[0] >= 0 {
                    libc::close(stdin_fds[0]);
                }
                if stdin_fds[1] >= 0 {
                    libc::close(stdin_fds[1]);
                }
                return Err(());
            }

            if pid == 0 {
                let _ = libc::setpgid(0, 0);
                libc::signal(libc::SIGPIPE, libc::SIG_DFL);
                if libc::close(pipe_fds[0]) != 0 {
                    libc::_exit(127);
                }
                if stdin_fds[1] >= 0 && libc::close(stdin_fds[1]) != 0 {
                    libc::_exit(127);
                }
                if use_stdin_pipe {
                    if libc::dup2(stdin_fds[0], 0) < 0 {
                        libc::_exit(127);
                    }
                    if stdin_fds[0] > 2 && libc::close(stdin_fds[0]) != 0 {
                        libc::_exit(127);
                    }
                } else {
                    let devnull = libc::open(c"/dev/null".as_ptr(), libc::O_RDONLY);
                    if devnull < 0 || libc::dup2(devnull, 0) < 0 {
                        libc::_exit(127);
                    }
                    if devnull > 2 && libc::close(devnull) != 0 {
                        libc::_exit(127);
                    }
                }
                if libc::dup2(pipe_fds[1], 1) < 0 {
                    libc::_exit(127);
                }
                if protocol_stdout {
                    let devnull = libc::open(c"/dev/null".as_ptr(), libc::O_WRONLY);
                    if devnull < 0 || libc::dup2(devnull, 2) < 0 {
                        libc::_exit(127);
                    }
                    if devnull > 2 && libc::close(devnull) != 0 {
                        libc::_exit(127);
                    }
                } else if libc::dup2(pipe_fds[1], 2) < 0 {
                    libc::_exit(127);
                }
                if libc::close(pipe_fds[1]) != 0 {
                    libc::_exit(127);
                }
                for (k, v) in &c_env {
                    libc::setenv(k.as_ptr(), v.as_ptr(), 1);
                }
                libc::execvp(argv_ptrs[0], argv_ptrs.as_ptr());
                libc::_exit(127);
            }

            libc::close(pipe_fds[1]);
            if stdin_fds[0] >= 0 {
                libc::close(stdin_fds[0]);
            }
            set_nonblocking(pipe_fds[0]);
            if stdin_fds[1] >= 0 {
                set_nonblocking(stdin_fds[1]);
            }
            let _ = libc::setpgid(pid, pid);

            Ok(Self {
                child_pid: pid,
                pipe_fd: pipe_fds[0],
                stdin_fd: stdin_fds[1],
                aborted: false,
                reaped: false,
                wait_status: 0,
                output: Vec::new(),
                truncated: false,
                abort_signal,
            })
        }
    }

    pub fn begin_shell(command: &str, abort_signal: AbortSignal) -> Result<Self, ()> {
        let argv = vec!["sh".to_string(), "-lc".to_string(), command.to_string()];
        Self::begin_exec(&argv, abort_signal, false, false, &[])
    }

    pub fn begin_argv(argv: &[String], abort_signal: AbortSignal) -> Result<Self, ()> {
        Self::begin_exec(argv, abort_signal, false, false, &[])
    }

    pub fn begin_stdio_argv(
        argv: &[String],
        env_pairs: &[String],
        abort_signal: AbortSignal,
    ) -> Result<Self, ()> {
        Self::begin_exec(argv, abort_signal, true, true, env_pairs)
    }

    pub fn write_all(&mut self, data: &[u8]) -> Result<(), ()> {
        if self.stdin_fd < 0 {
            return Err(());
        }
        let _sigpipe = ScopedIgnoreSigpipe::new();
        let mut written = 0usize;
        while written < data.len() {
            if is_aborted(&self.abort_signal) && !self.aborted {
                self.aborted = true;
                unsafe {
                    libc::kill(-self.child_pid, libc::SIGTERM);
                }
                return Err(());
            }
            let n = unsafe {
                libc::write(
                    self.stdin_fd,
                    data[written..].as_ptr() as *const libc::c_void,
                    data.len() - written,
                )
            };
            if n > 0 {
                written += n as usize;
                continue;
            }
            let err = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
            if n < 0 && err == libc::EINTR {
                continue;
            }
            if n < 0 && (err == libc::EAGAIN || err == libc::EWOULDBLOCK) {
                thread::sleep(Duration::from_millis(POLL_DELAY_MS as u64));
                continue;
            }
            return Err(());
        }
        Ok(())
    }

    pub fn try_write(&mut self, data: &[u8]) -> Result<usize, ()> {
        if self.stdin_fd < 0 {
            return Err(());
        }
        if data.is_empty() {
            return Ok(0);
        }
        if is_aborted(&self.abort_signal) && !self.aborted {
            self.aborted = true;
            unsafe {
                libc::kill(-self.child_pid, libc::SIGTERM);
            }
            return Err(());
        }
        let _sigpipe = ScopedIgnoreSigpipe::new();
        let n = unsafe {
            libc::write(
                self.stdin_fd,
                data.as_ptr() as *const libc::c_void,
                data.len(),
            )
        };
        if n > 0 {
            return Ok(n as usize);
        }
        let err = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
        if n < 0 && (err == libc::EAGAIN || err == libc::EWOULDBLOCK || err == libc::EINTR) {
            Ok(0)
        } else {
            Err(())
        }
    }

    pub fn close_stdin(&mut self) {
        if self.stdin_fd >= 0 {
            unsafe {
                libc::close(self.stdin_fd);
            }
            self.stdin_fd = -1;
        }
    }

    pub fn terminate(&mut self) {
        self.close_stdin();
        if !self.reaped {
            self.aborted = true;
            unsafe {
                libc::kill(-self.child_pid, libc::SIGTERM);
            }
        }
    }

    fn try_reap(&mut self) -> bool {
        if self.reaped {
            return true;
        }
        let r = unsafe { libc::waitpid(self.child_pid, &mut self.wait_status, libc::WNOHANG) };
        if r == self.child_pid || r < 0 {
            self.reaped = true;
            true
        } else {
            false
        }
    }

    pub fn poll(&mut self, timeout_ms: i32) -> PollOutcome {
        if is_aborted(&self.abort_signal) && !self.aborted {
            self.aborted = true;
            unsafe {
                libc::kill(-self.child_pid, libc::SIGTERM);
            }
        }

        let mut buf = [0u8; READ_CHUNK];
        let mut waited_ms: i64 = 0;
        let max_wait_ms: i64 = if timeout_ms > 0 { timeout_ms as i64 } else { 0 };

        loop {
            let mut n = unsafe {
                libc::read(
                    self.pipe_fd,
                    buf.as_mut_ptr() as *mut libc::c_void,
                    buf.len(),
                )
            };
            if n > 0 {
                let mut acc = Vec::new();
                while n > 0 {
                    let slice = &buf[..n as usize];
                    acc.extend_from_slice(slice);
                    if self.output.len() < OUTPUT_MAX_BYTES {
                        let avail = OUTPUT_MAX_BYTES - self.output.len();
                        if slice.len() > avail {
                            self.truncated = true;
                            self.output.extend_from_slice(&slice[..avail]);
                        } else {
                            self.output.extend_from_slice(slice);
                        }
                    } else {
                        self.truncated = true;
                    }
                    if acc.len() >= DRAIN_MAX_BYTES {
                        break;
                    }
                    n = unsafe {
                        libc::read(
                            self.pipe_fd,
                            buf.as_mut_ptr() as *mut libc::c_void,
                            buf.len(),
                        )
                    };
                }
                return PollOutcome::Chunk(acc);
            }
            if n == 0 {
                return PollOutcome::Done;
            }

            let err = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
            if err == libc::EAGAIN || err == libc::EWOULDBLOCK || err == libc::EINTR {
                if self.try_reap() || self.aborted {
                    return PollOutcome::Done;
                }
                if timeout_ms <= 0 {
                    return PollOutcome::Timeout;
                }
                let step = (POLL_DELAY_MS as i64).min(max_wait_ms - waited_ms);
                if step <= 0 {
                    return PollOutcome::Timeout;
                }
                let mut pfd = libc::pollfd {
                    fd: self.pipe_fd,
                    events: libc::POLLIN,
                    revents: 0,
                };
                unsafe {
                    libc::poll(&mut pfd, 1, step as c_int);
                }
                waited_ms += step;
                if is_aborted(&self.abort_signal) && !self.aborted {
                    self.aborted = true;
                    unsafe {
                        libc::kill(-self.child_pid, libc::SIGTERM);
                    }
                }
                continue;
            }
            return PollOutcome::Done;
        }
    }

    pub fn finish(mut self) -> ProcessResult {
        self.close_stdin();
        if self.pipe_fd >= 0 {
            unsafe {
                libc::close(self.pipe_fd);
            }
            self.pipe_fd = -1;
        }

        if !self.reaped {
            let mut waited_ms = 0i32;
            let mut sigkilled = false;
            loop {
                let r =
                    unsafe { libc::waitpid(self.child_pid, &mut self.wait_status, libc::WNOHANG) };
                if r == self.child_pid || r < 0 {
                    self.reaped = true;
                    break;
                }
                if !self.aborted && is_aborted(&self.abort_signal) {
                    self.aborted = true;
                    unsafe {
                        libc::kill(-self.child_pid, libc::SIGTERM);
                    }
                }
                if self.aborted {
                    if !sigkilled && waited_ms >= ABORT_ESCALATE_MS {
                        unsafe {
                            libc::kill(-self.child_pid, libc::SIGKILL);
                        }
                        sigkilled = true;
                    }
                    if waited_ms >= ABORT_WAIT_LIMIT_MS {
                        unsafe {
                            libc::waitpid(self.child_pid, &mut self.wait_status, 0);
                        }
                        self.reaped = true;
                        break;
                    }
                }
                thread::sleep(Duration::from_millis(POLL_DELAY_MS as u64));
                waited_ms += POLL_DELAY_MS;
            }
        }

        let exit_status = if self.aborted {
            ABORT_EXIT_STATUS
        } else if libc::WIFEXITED(self.wait_status) {
            libc::WEXITSTATUS(self.wait_status)
        } else if libc::WIFSIGNALED(self.wait_status) {
            128 + libc::WTERMSIG(self.wait_status)
        } else {
            -1
        };

        let output = std::mem::take(&mut self.output);
        let truncated = self.truncated;
        ProcessResult {
            output,
            exit_status,
            truncated,
        }
    }
}

impl Drop for ProcessHandle {
    fn drop(&mut self) {
        if !self.reaped && self.pipe_fd >= 0 {
            self.terminate();
            unsafe {
                libc::close(self.pipe_fd);
            }
            self.pipe_fd = -1;
            let mut waited = 0;
            while waited < ABORT_WAIT_LIMIT_MS {
                if self.try_reap() {
                    return;
                }
                if waited >= ABORT_ESCALATE_MS {
                    unsafe {
                        libc::kill(-self.child_pid, libc::SIGKILL);
                    }
                }
                thread::sleep(Duration::from_millis(POLL_DELAY_MS as u64));
                waited += POLL_DELAY_MS;
            }
            unsafe {
                libc::waitpid(self.child_pid, &mut self.wait_status, 0);
            }
            self.reaped = true;
        }
    }
}

pub fn run_shell(command: &str, abort_signal: AbortSignal) -> Result<ProcessResult, ()> {
    let mut h = ProcessHandle::begin_shell(command, abort_signal)?;
    while !matches!(h.poll(20), PollOutcome::Done) {}
    Ok(h.finish())
}

pub fn run_argv(argv: &[String], abort_signal: AbortSignal) -> Result<ProcessResult, ()> {
    let mut h = ProcessHandle::begin_argv(argv, abort_signal)?;
    while !matches!(h.poll(20), PollOutcome::Done) {}
    Ok(h.finish())
}
