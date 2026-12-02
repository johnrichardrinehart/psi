use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

#[derive(Clone, Default)]
pub struct AbortSignal {
    flag: Arc<AtomicBool>,
}

impl AbortSignal {
    pub fn new() -> Self {
        Self {
            flag: Arc::new(AtomicBool::new(false)),
        }
    }

    pub fn trigger(&self) {
        self.flag.store(true, Ordering::SeqCst);
    }

    pub fn reset(&self) {
        self.flag.store(false, Ordering::SeqCst);
    }

    pub fn is_triggered(&self) -> bool {
        self.flag.load(Ordering::SeqCst)
    }
}

static SIGINT_FLAG: AtomicBool = AtomicBool::new(false);

extern "C" fn sigint_handler(_sig: libc::c_int) {
    SIGINT_FLAG.store(true, Ordering::SeqCst);
}

pub struct SigintGuard {
    prev: libc::sigaction,
    installed: bool,
    signal: AbortSignal,
}

impl SigintGuard {
    pub fn install(signal: AbortSignal) -> Self {
        SIGINT_FLAG.store(false, Ordering::SeqCst);
        let mut sa: libc::sigaction = unsafe { std::mem::zeroed() };
        sa.sa_sigaction = sigint_handler as *const () as usize;
        unsafe { libc::sigemptyset(&mut sa.sa_mask) };
        // No SA_RESTART: blocking syscalls return EINTR so abort polling reacts promptly.
        sa.sa_flags = 0;
        let mut prev: libc::sigaction = unsafe { std::mem::zeroed() };
        let installed = unsafe { libc::sigaction(libc::SIGINT, &sa, &mut prev) == 0 };
        Self {
            prev,
            installed,
            signal,
        }
    }

    pub fn sync_sigint(signal: &AbortSignal) -> bool {
        if SIGINT_FLAG.load(Ordering::SeqCst) {
            signal.trigger();
            true
        } else {
            signal.is_triggered()
        }
    }
}

impl Drop for SigintGuard {
    fn drop(&mut self) {
        if self.installed {
            unsafe {
                libc::sigaction(libc::SIGINT, &self.prev, std::ptr::null_mut());
            }
        }
        SIGINT_FLAG.store(false, Ordering::SeqCst);
        let _ = &self.signal;
    }
}

pub fn clear_sigint() {
    SIGINT_FLAG.store(false, Ordering::SeqCst);
}
