mod abort;
mod cli;
mod embedded;
mod fs_ops;
mod ghostty_vt;
mod http;
mod json;
mod lua_ffi;
mod process;
mod repl;
mod session;
mod simd;
mod tui;
mod tui_text;
mod vm;

use crate::abort::{AbortSignal, SigintGuard};
use crate::cli::{CliMode, CliOptions, PSI_VERSION};
use crate::session::Session;
use crate::tui::TuiTerminalGuard;
use crate::vm::PsiVm;
use std::env;
use std::process::ExitCode;

fn run_cli_mode(options: &CliOptions) -> bool {
    let Some(mode_name) = options.mode.lua_name() else {
        return false;
    };
    let mut session = Session::new();
    let interactive = options.mode == CliMode::Repl
        && unsafe {
            libc::isatty(libc::STDIN_FILENO) != 0 && libc::isatty(libc::STDOUT_FILENO) != 0
        };
    let Ok(mut vm) = PsiVm::init(
        options.boot_file.as_deref(),
        options.load_extensions,
        interactive,
        options.trust_override,
    ) else {
        return false;
    };
    vm.bind_session(&mut session);
    let abort = AbortSignal::new();
    vm.set_abort_signal(abort.clone());
    let _sigint = SigintGuard::install(abort);
    vm.run_lua_mode(mode_name, options)
}

fn run_tui_mode(options: &CliOptions) -> bool {
    if !cfg!(feature = "tui") {
        eprintln!("TUI mode is not compiled in");
        return false;
    }
    let is_tty =
        unsafe { libc::isatty(libc::STDIN_FILENO) != 0 && libc::isatty(libc::STDOUT_FILENO) != 0 };
    if !is_tty {
        eprintln!("TUI mode requires a terminal");
        return false;
    }

    let mut session = Session::new();
    let Ok(mut vm) = PsiVm::init(
        options.boot_file.as_deref(),
        options.load_extensions,
        true,
        options.trust_override,
    ) else {
        return false;
    };
    vm.bind_session(&mut session);
    let abort = AbortSignal::new();
    vm.set_abort_signal(abort);

    let guard = match TuiTerminalGuard::enter() {
        Ok(g) => g,
        Err(msg) => {
            eprintln!("{msg}");
            return false;
        }
    };

    vm.set_tui_active(true);
    let ok = vm.run_lua_mode("tui", options);
    vm.set_tui_active(false);

    guard.leave_now();
    if !options.no_session {
        tui::print_resume_command(&session);
    }
    drop(vm);
    ok
}

fn main() -> ExitCode {
    // Rust's runtime ignores SIGPIPE before main(); restore Unix default so
    // child processes and os.execute() inherit SIG_DFL like the C host.
    unsafe {
        libc::signal(libc::SIGPIPE, libc::SIG_DFL);
    }

    let args: Vec<String> = env::args().collect();
    let prog = args.first().map(String::as_str).unwrap_or("psi");

    let options = match cli::parse_args(&args) {
        Ok(opts) => opts,
        Err(msg) => {
            eprintln!("{msg}");
            cli::print_usage(prog);
            return ExitCode::FAILURE;
        }
    };

    match options.mode {
        CliMode::Help => {
            cli::print_usage(prog);
            ExitCode::SUCCESS
        }
        CliMode::Version => {
            println!("{PSI_VERSION}");
            ExitCode::SUCCESS
        }
        CliMode::Tui => {
            if run_tui_mode(&options) {
                ExitCode::SUCCESS
            } else {
                ExitCode::FAILURE
            }
        }
        CliMode::Print
        | CliMode::Eval
        | CliMode::Repl
        | CliMode::SystemPrompt
        | CliMode::Agent
        | CliMode::Compact => {
            if run_cli_mode(&options) {
                ExitCode::SUCCESS
            } else {
                ExitCode::FAILURE
            }
        }
    }
}
