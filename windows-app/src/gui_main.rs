//! Explorer entry point. Windows does not allocate a console for this binary.
#![cfg_attr(windows, windows_subsystem = "windows")]

#[path = "main.rs"]
mod stage_entry;

fn main() -> std::process::ExitCode {
    stage_entry::main()
}
