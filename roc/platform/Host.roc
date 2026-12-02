hosted [
    default_boot_file!,
    get_env!,
    is_windows_host!,
    run_mode!,
    tui_compiled_in!,
    write_stderr!,
    write_stdout!,
]

default_boot_file! : {} => Str
get_env! : Str => Str
is_windows_host! : {} => Bool
run_mode! : Str => I32
tui_compiled_in! : {} => Bool
write_stderr! : Str => {}
write_stdout! : Str => {}
