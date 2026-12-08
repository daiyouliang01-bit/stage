//! Stage (MacStage) Native Windows 10/11 Client entry point (`Stage.exe`).
//!
//! Supported CLI options:
//! - `--self-test`           Run full engine + Win32 simulation & journal recovery self-test suite
//! - `--restore-windows`     Restore all borrowed windows from `%LOCALAPPDATA%\Stage\journal.json`
//! - `--theme dusk|dawn`     Start with Dusk (dark) or Dawn (light) theme (default: dusk)
//! - `--columns 1|2|3`       Start in 1, 2, or 3-column strict equal-width Stage mode
//! - `--spatial`             Start in Spatial Card Wall mode (default)
//! - `--version` / `--help`  Print version or usage information

use std::env;
use std::path::PathBuf;
use std::process::ExitCode;

use macstage_core::model::{ThemeTone, ViewMode};

use stage_win::app::{default_quotas_dir, LaunchConfig};
use stage_win::engine::journal::{
    default_journal_path, install_crash_and_signal_hooks, trigger_emergency_restore,
};
use stage_win::platform::dpi::enable_per_monitor_v2_dpi;
use stage_win::selftest::run_self_test;
use stage_win::ui::theme::WinPalette;

enum CliCommand {
    Help,
    Version,
    SelfTest,
    RestoreWindows { journal_path: PathBuf },
    LaunchGui(LaunchConfig),
}

fn parse_args<I: IntoIterator<Item = String>>(args: I) -> Result<CliCommand, String> {
    let mut theme = ThemeTone::Dusk;
    let mut columns: usize = 2;
    let mut initial_mode = ViewMode::Spatial;
    let mut columns_explicit = false;
    let mut self_test = false;
    let mut restore_windows = false;
    let mut journal_path = default_journal_path();
    let mut agents_config_path: Option<PathBuf> = None;

    let mut it = args.into_iter().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "-h" | "--help" => return Ok(CliCommand::Help),
            "-V" | "--version" => return Ok(CliCommand::Version),
            "--self-test" => self_test = true,
            "--restore-windows" => restore_windows = true,
            "--spatial" => initial_mode = ViewMode::Spatial,
            "--theme" => {
                let val = it
                    .next()
                    .ok_or_else(|| "Missing value for --theme (expected: dusk | dawn)".to_string())?;
                theme = WinPalette::parse_theme_arg(&val)
                    .ok_or_else(|| format!("Invalid --theme '{}'; expected 'dusk' or 'dawn'", val))?;
            }
            "--columns" => {
                let val = it
                    .next()
                    .ok_or_else(|| "Missing value for --columns (expected: 1 | 2 | 3)".to_string())?;
                let parsed: usize = val
                    .parse()
                    .map_err(|_| format!("Invalid --columns '{}'; expected 1, 2, or 3", val))?;
                if !(1..=3).contains(&parsed) {
                    return Err(format!("--columns must be 1, 2, or 3 (got {})", parsed));
                }
                columns = parsed;
                columns_explicit = true;
            }
            "--journal" => {
                let val = it
                    .next()
                    .ok_or_else(|| "Missing path for --journal".to_string())?;
                journal_path = PathBuf::from(val);
            }
            "--agents-config" => {
                let val = it
                    .next()
                    .ok_or_else(|| "Missing path for --agents-config".to_string())?;
                agents_config_path = Some(PathBuf::from(val));
            }
            other => {
                if let Some(v) = other.strip_prefix("--theme=") {
                    theme = WinPalette::parse_theme_arg(v).ok_or_else(|| {
                        format!("Invalid --theme='{}'; expected 'dusk' or 'dawn'", v)
                    })?;
                } else if let Some(v) = other.strip_prefix("--columns=") {
                    let parsed: usize = v.parse().map_err(|_| {
                        format!("Invalid --columns='{}'; expected 1, 2, or 3", v)
                    })?;
                    if !(1..=3).contains(&parsed) {
                        return Err(format!("--columns must be 1, 2, or 3 (got {})", parsed));
                    }
                    columns = parsed;
                    columns_explicit = true;
                } else {
                    return Err(format!("Unknown argument: {} (try --help)", other));
                }
            }
        }
    }

    if self_test {
        return Ok(CliCommand::SelfTest);
    }
    if restore_windows {
        return Ok(CliCommand::RestoreWindows { journal_path });
    }
    if columns_explicit {
        initial_mode = ViewMode::Stage;
    }

    Ok(CliCommand::LaunchGui(LaunchConfig {
        theme,
        columns,
        initial_mode,
        journal_path,
        agents_config_path,
        quotas_dir: default_quotas_dir(),
    }))
}

fn print_usage() {
    println!(
        "Stage (MacStage for Windows) v{}\n\
         \n\
         USAGE:\n\
           Stage.exe [OPTIONS]\n\
         \n\
         OPTIONS:\n\
           --theme <dusk|dawn>    Select Dusk (dark) or Dawn (light) theme [default: dusk]\n\
           --columns <1|2|3>      Launch directly into 1, 2, or 3-column equal-width Stage\n\
           --spatial              Launch into Spatial Card Wall mode (default)\n\
           --self-test            Run built-in engine, DPI, DWM & journal verification suite\n\
           --restore-windows      Restore all borrowed windows from journal.json and exit\n\
           --journal <PATH>       Override recovery journal path\n\
           --agents-config <PATH> Override config/agents.json path\n\
           -V, --version          Print version\n\
           -h, --help             Print this help message",
        env!("CARGO_PKG_VERSION")
    );
}

fn main() -> ExitCode {
    let _dpi_status = enable_per_monitor_v2_dpi();

    let cmd = match parse_args(env::args()) {
        Ok(c) => c,
        Err(msg) => {
            eprintln!("error: {}", msg);
            return ExitCode::from(2);
        }
    };

    match cmd {
        CliCommand::Help => {
            print_usage();
            ExitCode::SUCCESS
        }
        CliCommand::Version => {
            println!("Stage {} (stage-win / macstage-core)", env!("CARGO_PKG_VERSION"));
            ExitCode::SUCCESS
        }
        CliCommand::SelfTest => {
            let report = run_self_test();
            if report.is_ok() {
                println!(
                    "Stage Windows --self-test: PASS ({} checks passed, 0 failed)",
                    report.passed
                );
                ExitCode::SUCCESS
            } else {
                eprintln!(
                    "Stage Windows --self-test: FAIL ({} passed, {} failed)",
                    report.passed,
                    report.failed.len()
                );
                for f in &report.failed {
                    eprintln!("  - {}", f);
                }
                ExitCode::FAILURE
            }
        }
        CliCommand::RestoreWindows { journal_path } => {
            stage_win::engine::journal::register_emergency_journal_path(journal_path.clone());
            let restored = trigger_emergency_restore();
            println!(
                "Stage Windows restore complete: {} window(s) processed from {}",
                restored,
                journal_path.display()
            );
            ExitCode::SUCCESS
        }
        CliCommand::LaunchGui(cfg) => {
            install_crash_and_signal_hooks(cfg.journal_path.clone());
            run_gui(cfg)
        }
    }
}

#[cfg(windows)]
fn run_gui(cfg: LaunchConfig) -> ExitCode {
    use std::time::{Instant, SystemTime, UNIX_EPOCH};

    use macstage_core::model::Rect;
    use stage_win::app::StageApp;
    use stage_win::engine::tiler::{
        win_event_hooks::{drain_win_events, ActiveWinEventHooks},
        RealWin32Ops, Win32WindowOps, WinEventAction,
    };
    use stage_win::platform::monitors::enumerate_monitors;
    use stage_win::platform::windows::enumerate_windows;
    use stage_win::ui::chrome::win32::{
        read_system_clipboard_text, update_render_snapshot, write_clipboard_and_paste,
        Win32ChromeHost,
    };
    use stage_win::ui::chrome::{ChromeAction, ShelfItemKind};
    use stage_win::ui::spatial::{DwmThumbnailManager, Win32DwmThumbnailBackend};
    use stage_win::ui::theme::WinPalette;
    use windows_sys::Win32::System::Threading::GetCurrentProcessId;
    use windows_sys::Win32::UI::WindowsAndMessaging::GetForegroundWindow;

    let self_pid = unsafe { GetCurrentProcessId() };
    let quotas_dir = cfg.quotas_dir.clone();
    let mut app = StageApp::new(self_pid, cfg, RealWin32Ops);

    // Recover any windows left borrowed from a previous unclean crash before starting fresh.
    let _ = app.tiler.recover_crashed_session();

    let monitors = enumerate_monitors();
    app.set_monitors(monitors);
    let now_unix = || {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs_f64())
            .unwrap_or(0.0)
    };
    let windows = enumerate_windows(self_pid);
    let fg = unsafe { GetForegroundWindow() as usize as u64 };
    app.refresh_windows(&windows, if fg != 0 { Some(fg) } else { None }, now_unix());
    if let Some(ref qdir) = quotas_dir {
        app.refresh_local_quotas(qdir, now_unix());
    }

    let initial_layout = app
        .active_monitor()
        .map(|m| m.compute_physical_stage_layout(app.shelf_open))
        .unwrap_or_else(|| {
            macstage_core::layout::StageLayout::compute_top_down(
                Rect::new(0.0, 0.0, 1920.0, 1040.0),
                false,
            )
        });
    let Some(host) = Win32ChromeHost::create(&initial_layout, app.render_snapshot()) else {
        eprintln!("Failed to initialize Win32 Stage chrome windows.");
        return ExitCode::FAILURE;
    };
    let _win_event_hooks = ActiveWinEventHooks::install();
    let mut dwm_thumbs = DwmThumbnailManager::new(
        Win32DwmThumbnailBackend,
        host.spatial_hwnd as usize as u64,
    );

    let backdrop_raw = host.backdrop_hwnd as usize as u64;
    let sync_ui = |app: &mut StageApp<RealWin32Ops>,
                   dwm_thumbs: &mut DwmThumbnailManager<Win32DwmThumbnailBackend>| {
        if let Some(mon) = app.active_monitor().cloned() {
            let has_shelf = app.shelf_open && app.desired_columns == 1;
            let phys_layout = mon.compute_physical_stage_layout(has_shelf);
            let is_stage = app.view_mode == macstage_core::model::ViewMode::Stage;
            let is_dark = WinPalette::for_tone(app.theme).is_dark;
            if is_stage {
                dwm_thumbs.clear();
                let _ = app.sync_stage_tiling(Some(backdrop_raw));
            } else {
                let cards = app.compute_spatial_cards(
                    Rect::new(0.0, 0.0, mon.work_area.width, mon.work_area.height),
                    0.0,
                );
                let _ = dwm_thumbs.sync_cards(
                    &cards,
                    Rect::new(0.0, 0.0, mon.work_area.width, mon.work_area.height),
                    &std::collections::HashMap::new(),
                );
            }
            update_render_snapshot(app.render_snapshot());
            host.sync_perimeter_layout(mon.work_area, &phys_layout, is_stage, has_shelf, is_dark);
        }
    };

    sync_ui(&mut app, &mut dwm_thumbs);
    let mut last_tick = Instant::now();
    let mut last_poll = Instant::now();

    host.run_event_loop(|actions, is_clipboard| {
        let now = now_unix();
        let dt = last_tick.elapsed().as_secs_f64();
        last_tick = Instant::now();
        app.marquee.advance(dt, 960.0);

        if is_clipboard {
            if let Some((seq, text, fmts)) = read_system_clipboard_text() {
                let _ = app.shelf.ingest_clipboard_update(
                    seq,
                    ShelfItemKind::Text,
                    text,
                    &fmts,
                    "now",
                );
            }
        }

        let mut needs_sync = false;
        for action in actions {
            if let ChromeAction::PasteShelfItem(ref id) = action {
                if let Some(item) = app.shelf.get(id) {
                    if let Some(seq) = write_clipboard_and_paste(&item.payload, true) {
                        app.shelf.mark_internal_write(seq);
                    }
                }
                continue;
            }
            app.handle_action(action.clone(), now);
            needs_sync = true;
        }

        // Process WinEventHook events for Z-order and popup safe-zone clamping.
        for ev in drain_win_events() {
            if let Some(mon) = app.active_monitor().cloned() {
                let has_shelf = app.shelf_open && app.desired_columns == 1;
                let phys_layout = mon.compute_physical_stage_layout(has_shelf);
                let win_rect = app.tiler.ops.get_dwm_extended_frame_bounds(ev.hwnd);
                match app.guardian.process_event(
                    ev,
                    win_rect,
                    Some(mon.work_area),
                    Some(phys_layout.stage_slot),
                ) {
                    WinEventAction::ClampPopup { hwnd } => {
                        let _ = app.tiler.clamp_popup_into_safe_zone(hwnd, &mon, has_shelf);
                    }
                    WinEventAction::SyncZOrder { .. } => {
                        if let Some(&last_tiled) = app.tiler.active_tiled_hwnds.last() {
                            let _ = app.tiler.ops.bring_backdrop_behind(backdrop_raw, last_tiled);
                        }
                    }
                    WinEventAction::PruneDestroyed { .. } => {
                        needs_sync = true;
                    }
                    WinEventAction::None => {}
                }
            }
        }

        if last_poll.elapsed().as_secs() >= 2 {
            last_poll = Instant::now();
            app.set_monitors(enumerate_monitors());
            let wins = enumerate_windows(self_pid);
            let fg_now = unsafe { GetForegroundWindow() as usize as u64 };
            app.refresh_windows(&wins, if fg_now != 0 { Some(fg_now) } else { None }, now);
            if let Some(ref qdir) = quotas_dir {
                app.refresh_local_quotas(qdir, now);
            }
            needs_sync = true;
        }

        if needs_sync && !app.should_quit {
            sync_ui(&mut app, &mut dwm_thumbs);
        } else {
            update_render_snapshot(app.render_snapshot());
        }
    });

    dwm_thumbs.clear();
    let _ = app.tiler.restore_all_borrowed();
    ExitCode::SUCCESS
}

#[cfg(not(windows))]
fn run_gui(cfg: LaunchConfig) -> ExitCode {
    eprintln!(
        "Stage native Win32 GUI requires Windows 10/11 (theme={}, columns={}).\n\
         On macOS/Linux hosts, run `--self-test` or `cargo test` to verify all Windows engine invariants.",
        cfg.theme.title(),
        cfg.columns
    );
    ExitCode::SUCCESS
}
