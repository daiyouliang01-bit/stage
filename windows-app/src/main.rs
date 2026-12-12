//! Stage (MacStage) Native Windows 10/11 Client entry point (`Stage.exe`).
//!
//! Supported CLI options:
//! - `--self-test`           Run full universal stranger-app engine + Win32 simulation & journal suite
//! - `--bench`               Run stranger-app tiling, capability convergence, quota & 100-app marquee benchmarks
//! - `--smoke-exit-ms <MS>`  Run real Win32 GUI startup + live desktop enumeration + 60fps loop, then exit cleanly
//! - `--restore-windows`     Restore all borrowed windows from `%LOCALAPPDATA%\Stage\journal.json`
//! - `--theme dusk|dawn`     Start with Dusk (dark) or Dawn (light) theme (default: dusk)
//! - `--columns 1|2|3`       Start in 1, 2, or 3-column strict equal-width Stage mode
//! - `--spatial`             Start in Spatial Card Wall mode (default)
//! - `--version` / `--help`  Print version or usage information

use std::env;
use std::path::PathBuf;
use std::process::ExitCode;

use macstage_core::capability::CapabilityStore;
use macstage_core::model::{ThemeTone, ViewMode};

use stage_win::app::{default_quotas_dir, LaunchConfig};
use stage_win::engine::journal::{
    default_journal_path, install_crash_and_signal_hooks, restore_windows_from_disk,
};
use stage_win::engine::tiler::default_capabilities_path;
use stage_win::platform::dpi::enable_per_monitor_v2_dpi;
use stage_win::selftest::{run_benchmarks, run_self_test};
use stage_win::ui::theme::WinPalette;

enum CliCommand {
    Help,
    Version,
    Diagnostics { run_self_test: bool, run_bench: bool },
    RestoreWindows { journal_path: PathBuf },
    ResetCapabilities {
        capabilities_path: PathBuf,
        key: Option<String>,
    },
    LaunchGui {
        config: LaunchConfig,
        smoke_exit_ms: Option<u32>,
    },
}

fn parse_args<I: IntoIterator<Item = String>>(args: I) -> Result<CliCommand, String> {
    let mut theme = ThemeTone::Dusk;
    let mut columns: usize = 2;
    let mut initial_mode = ViewMode::Spatial;
    let mut columns_explicit = false;
    let mut self_test = false;
    let mut bench = false;
    let mut restore_windows = false;
    let mut reset_capabilities = false;
    let mut reset_capabilities_key: Option<String> = None;
    let mut smoke_exit_ms: Option<u32> = None;
    let mut journal_path = default_journal_path();
    let mut capabilities_path = default_capabilities_path();
    let mut agents_config_path: Option<PathBuf> = None;

    let mut it = args.into_iter().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "-h" | "--help" => return Ok(CliCommand::Help),
            "-V" | "--version" => return Ok(CliCommand::Version),
            "--self-test" => self_test = true,
            "--bench" => bench = true,
            "--restore-windows" => restore_windows = true,
            "--reset-capabilities" => reset_capabilities = true,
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
            "--smoke-exit-ms" => {
                let val = it
                    .next()
                    .ok_or_else(|| "Missing milliseconds value for --smoke-exit-ms".to_string())?;
                let ms: u32 = val
                    .parse()
                    .map_err(|_| format!("Invalid --smoke-exit-ms '{}'; expected positive integer", val))?;
                smoke_exit_ms = Some(ms.clamp(100, 60_000));
            }
            "--journal" => {
                let val = it
                    .next()
                    .ok_or_else(|| "Missing path for --journal".to_string())?;
                journal_path = PathBuf::from(val);
            }
            "--capabilities" => {
                let val = it
                    .next()
                    .ok_or_else(|| "Missing path for --capabilities".to_string())?;
                capabilities_path = PathBuf::from(val);
            }
            "--agents-config" => {
                let val = it
                    .next()
                    .ok_or_else(|| "Missing path for --agents-config".to_string())?;
                agents_config_path = Some(PathBuf::from(val));
            }
            other => {
                if let Some(v) = other.strip_prefix("--reset-capabilities=") {
                    reset_capabilities = true;
                    let trimmed = v.trim();
                    if !trimmed.is_empty() {
                        reset_capabilities_key = Some(trimmed.to_string());
                    }
                } else if let Some(v) = other.strip_prefix("--capabilities=") {
                    capabilities_path = PathBuf::from(v);
                } else if let Some(v) = other.strip_prefix("--theme=") {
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
                } else if let Some(v) = other.strip_prefix("--smoke-exit-ms=") {
                    let ms: u32 = v.parse().map_err(|_| {
                        format!("Invalid --smoke-exit-ms='{}'; expected positive integer", v)
                    })?;
                    smoke_exit_ms = Some(ms.clamp(100, 60_000));
                } else {
                    return Err(format!("Unknown argument: {} (try --help)", other));
                }
            }
        }
    }

    if self_test || bench {
        return Ok(CliCommand::Diagnostics {
            run_self_test: self_test,
            run_bench: bench,
        });
    }
    if restore_windows {
        return Ok(CliCommand::RestoreWindows { journal_path });
    }
    if reset_capabilities {
        return Ok(CliCommand::ResetCapabilities {
            capabilities_path,
            key: reset_capabilities_key,
        });
    }
    if columns_explicit {
        initial_mode = ViewMode::Stage;
    }

    Ok(CliCommand::LaunchGui {
        config: LaunchConfig {
            theme,
            columns,
            initial_mode,
            journal_path,
            capabilities_path: Some(capabilities_path),
            agents_config_path,
            quotas_dir: default_quotas_dir(),
        },
        smoke_exit_ms,
    })
}

fn print_usage() {
    println!(
        "Stage (MacStage for Windows) v{}\n\
         \n\
         USAGE:\n\
           Stage.exe [OPTIONS]\n\
         \n\
         OPTIONS:\n\
           --theme <dusk|dawn>       Select Dusk (dark) or Dawn (light) theme [default: dusk]\n\
           --columns <1|2|3>         Launch directly into 1, 2, or 3-column equal-width Stage\n\
           --spatial                 Launch into Spatial Card Wall mode (default)\n\
           --self-test               Run universal stranger-app engine, DPI, DWM & journal suite\n\
           --bench                   Run adaptive tiling, quota & 100-app marquee benchmarks\n\
           --smoke-exit-ms <MS>      Launch real Win32 GUI smoke check and auto-exit cleanly after MS\n\
           --restore-windows         Restore all borrowed windows from journal.json and exit\n\
           --reset-capabilities[=K]  Clear persisted stranger-app size cache (all or key K) and exit\n\
           --journal <PATH>          Override recovery journal path\n\
           --capabilities <PATH>     Override persistent capabilities.json path\n\
           --agents-config <PATH>    Override config/agents.json path\n\
           -V, --version             Print version\n\
           -h, --help                Print this help message",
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
        CliCommand::Diagnostics {
            run_self_test: do_test,
            run_bench: do_bench,
        } => {
            let mut ok = true;
            if do_test {
                let report = run_self_test();
                if report.is_ok() {
                    println!(
                        "Stage Windows --self-test: PASS ({} checks passed, 0 failed)",
                        report.passed
                    );
                } else {
                    ok = false;
                    eprintln!(
                        "Stage Windows --self-test: FAIL ({} passed, {} failed)",
                        report.passed,
                        report.failed.len()
                    );
                    for f in &report.failed {
                        eprintln!("  - {}", f);
                    }
                }
            }
            if do_bench {
                let bench_report = run_benchmarks();
                println!("{}", bench_report.format_table());
            }
            if ok {
                ExitCode::SUCCESS
            } else {
                ExitCode::FAILURE
            }
        }
        CliCommand::RestoreWindows { journal_path } => {
            match restore_windows_from_disk(&journal_path) {
                Ok(report) => {
                    println!(
                        "Stage Windows recovery: {} restored, {} gone, {} pending",
                        report.restored, report.gone, report.pending
                    );
                    if report.pending == 0 { ExitCode::SUCCESS } else { ExitCode::FAILURE }
                }
                Err(error) => {
                    eprintln!("Stage Windows recovery failed for {}: {}", journal_path.display(), error);
                    ExitCode::FAILURE
                }
            }
        }
        CliCommand::ResetCapabilities {
            capabilities_path,
            key,
        } => {
            let now = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_secs_f64())
                .unwrap_or(0.0);
            if let Some(target_key) = key {
                let mut store =
                    CapabilityStore::load_from_disk(&capabilities_path, now).unwrap_or_default();
                let removed = store.reset_key(&target_key);
                let _ = store.save_atomic(&capabilities_path);
                println!(
                    "Stage Windows capabilities reset: removed {} record(s) for '{}' in {}",
                    removed,
                    target_key,
                    capabilities_path.display()
                );
            } else {
                let existed = capabilities_path.exists();
                let _ = std::fs::remove_file(&capabilities_path);
                println!(
                    "Stage Windows capabilities reset: cleared cache at {} (existed={})",
                    capabilities_path.display(),
                    existed
                );
            }
            ExitCode::SUCCESS
        }
        CliCommand::LaunchGui {
            config,
            smoke_exit_ms,
        } => {
            install_crash_and_signal_hooks(config.journal_path.clone());
            run_gui(config, smoke_exit_ms)
        }
    }
}

#[cfg(windows)]
fn run_gui(cfg: LaunchConfig, smoke_exit_ms: Option<u32>) -> ExitCode {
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
    let mut app = StageApp::new(self_pid, cfg, RealWin32Ops);

    // Recover any windows left borrowed from a previous unclean crash before starting fresh.
    if let Err(error) = app.tiler.try_recover_crashed_session() {
        eprintln!("Cannot safely open the window journal, original retained: {error}");
        return ExitCode::FAILURE;
    }

    let monitors = enumerate_monitors();
    app.set_monitors(monitors);
    let now_unix = || {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs_f64())
            .unwrap_or(0.0)
    };
    let fg = unsafe { GetForegroundWindow() as usize as u64 };
    let window_count = app.poll_windows((fg != 0).then_some(fg), now_unix(), || enumerate_windows(self_pid));
    app.refresh_all_windows_quotas(now_unix());

    let initial_layout = app
        .active_monitor()
        .map(|m| m.compute_physical_stage_layout_with_top_bar(app.shelf_open, app.effective_top_bar_height()))
        .unwrap_or_else(|| {
            macstage_core::layout::StageLayout::compute_top_down_with_top_bar(
                Rect::new(0.0, 0.0, 1920.0, 1040.0),
                false,
                app.effective_top_bar_height(),
            )
        });
    let Some(host) = Win32ChromeHost::create(&initial_layout, app.render_snapshot()) else {
        eprintln!("Failed to initialize Win32 Stage chrome windows.");
        return ExitCode::FAILURE;
    };
    if let Some(ms) = smoke_exit_ms {
        println!(
            "Stage Windows GUI smoke check active: {} monitor(s), {} discovered window(s), {} entity(ies), auto-exit in {}ms",
            app.monitors.len(),
            window_count,
            app.entities.len(),
            ms
        );
        host.schedule_smoke_exit(ms);
    }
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
            let phys_layout = mon.compute_physical_stage_layout_with_top_bar(
                has_shelf,
                app.effective_top_bar_height(),
            );
            let is_stage = app.view_mode == macstage_core::model::ViewMode::Stage;
            let is_dark = WinPalette::for_tone(app.theme).is_dark;
            if is_stage {
                dwm_thumbs.clear();
                // Sync chrome panel geometry BEFORE tiling so backdrop is sized before the single
                // atomic `BeginDeferWindowPos` batch locks `z(tiled) > z(backdrop) > z(displaced)`!
                update_render_snapshot(app.render_snapshot());
                host.sync_perimeter_layout(
                    mon.work_area,
                    &phys_layout,
                    true,
                    !app.tiler.active_tiled_hwnds.is_empty(),
                    has_shelf,
                    is_dark,
                );
                let _ = app.sync_stage_tiling(Some(backdrop_raw));
                update_render_snapshot(app.render_snapshot());
            } else {
                app.sync_bottom_rail_layout();
                let sp_rect = stage_win::ui::spatial_window_rect(mon.work_area, &phys_layout);
                // BUG-110: spatial_hwnd is already positioned strictly between the always-visible
                // 44pt top_bar_hwnd and 44pt bottom_rail_hwnd, so its client content starts at y=0.
                let content_rect = Rect::new(
                    0.0,
                    0.0,
                    sp_rect.width,
                    sp_rect.height.max(120.0),
                );
                let cards = app.compute_spatial_cards(content_rect, 0.0);
                let _ = dwm_thumbs.sync_cards(
                    &cards,
                    content_rect,
                    &std::collections::HashMap::new(),
                );
                update_render_snapshot(app.render_snapshot());
                host.sync_perimeter_layout(
                    mon.work_area,
                    &phys_layout,
                    false,
                    false,
                    has_shelf,
                    is_dark,
                );
            }
        }
    };

    sync_ui(&mut app, &mut dwm_thumbs);
    let mut last_tick = Instant::now();
    let mut last_poll = Instant::now();

    host.run_event_loop(|actions, is_clipboard| {
        let now = now_unix();
        let dt = last_tick.elapsed().as_secs_f64();
        last_tick = Instant::now();
        if app.show_activity_marquee {
            let viewport_w = app
                .active_monitor()
                .map(|m| (m.work_area.width - 24.0).max(320.0))
                .unwrap_or(1200.0);
            let _ = app.marquee.advance_viewport(dt, viewport_w);
        }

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
                let target = app.active_entity_id.as_ref()
                    .and_then(|key| app.entities_by_id.get(key))
                    .filter(|entity| entity.pid != self_pid && app.tiler.can_target(entity));
                if let (Some(item), Some(entity)) = (app.shelf.get(id), target) {
                    match write_clipboard_and_paste(
                        host.shelf_hwnd, &item.payload, entity.window_id.unwrap_or_default(),
                        || app.tiler.can_target(entity),
                    ) {
                        Some((seq, dispatched)) => {
                            app.shelf.mark_internal_write(seq);
                            if !dispatched { eprintln!("Stage: shelf paste interrupted"); }
                        }
                        None => eprintln!("Stage: shelf paste not started"),
                    }
                }
                continue;
            }
            app.handle_action(action.clone(), now);
            needs_sync = true;
        }

        // Process WinEventHook events through `ActivationCoalescer` (bounding burst storms while
        // preventing starvation of the latest foreground event, `BUG-124`, `INV-068`).
        let mut events_to_handle: Vec<(_, bool)> = drain_win_events()
            .into_iter()
            .map(|ev| (ev, true))
            .collect();
        if let Some(pending_fg) = app.guardian.poll_coalesced_foreground(now) {
            events_to_handle.push((pending_fg, false));
        }
        for (ev, should_coalesce) in events_to_handle {
            if let Some(mon) = app.active_monitor().cloned() {
                let has_shelf = app.shelf_open && app.desired_columns == 1;
                let top_bar_h = app.effective_top_bar_height();
                let phys_layout = mon.compute_physical_stage_layout_with_top_bar(has_shelf, top_bar_h);
                let win_rect = app.tiler.ops.get_dwm_extended_frame_bounds(ev.hwnd);
                let style_probe = app.tiler.ops.probe_style(ev.hwnd);
                let parent_rect = style_probe
                    .and_then(|p| p.owner_hwnd)
                    .and_then(|oh| app.tiler.ops.get_dwm_extended_frame_bounds(oh));
                let is_manageable = !app.tiler.ops.is_cloaked(ev.hwnd)
                    && style_probe
                        .map(|p| !p.is_dialog_or_floating_hint() && !p.has_owner())
                        .unwrap_or(false);
                let action = if should_coalesce {
                    app.guardian.process_event_coalesced(
                        ev,
                        win_rect,
                        Some(mon.work_area),
                        Some(phys_layout.stage_slot),
                        style_probe,
                        parent_rect,
                        is_manageable,
                        now,
                    )
                } else {
                    app.guardian.process_event_with_adoption(
                        ev,
                        win_rect,
                        Some(mon.work_area),
                        Some(phys_layout.stage_slot),
                        style_probe,
                        parent_rect,
                        is_manageable,
                        now,
                    )
                };
                match action {
                    WinEventAction::ClampPopup { hwnd } => {
                        app.discovery_snapshot_policy.invalidate();
                        let _ = app.tiler.clamp_popup_into_safe_zone_with_top_bar(
                            hwnd, &mon, has_shelf, top_bar_h,
                        );
                    }
                    WinEventAction::AdoptExternalWindow {
                        hwnd,
                        pid,
                        entity_id,
                    } => {
                        if entity_id.is_none() {
                            let active = app.active_entity_id.clone();
                            app.poll_windows(Some(hwnd), now_unix(), || enumerate_windows(self_pid));
                            app.active_entity_id = active.filter(|id| app.entities_by_id.contains_key(id));
                        }
                        if app
                            .adopt_external_window(
                                hwnd,
                                pid,
                                entity_id.as_deref(),
                                None,
                                Some(backdrop_raw),
                                now,
                            )
                            .is_some()
                        {
                            needs_sync = true;
                        }
                    }
                    WinEventAction::SyncZOrder { foreground_hwnd } => {
                        app.discovery_snapshot_policy.invalidate();
                        if let Some(eid) = app
                            .entities
                            .iter()
                            .find(|e| e.window_id == Some(foreground_hwnd))
                            .map(|e| e.id.clone())
                        {
                            app.active_entity_id = Some(eid.clone());
                            for col in &mut app.backdrop_columns {
                                col.is_active = col.entity_id == eid;
                            }
                        }
                        let _ = app.tiler.sync_z_order_atomic(foreground_hwnd, backdrop_raw);
                    }
                    WinEventAction::PruneDestroyed { .. } => {
                        app.discovery_snapshot_policy.invalidate();
                        let fg = unsafe { GetForegroundWindow() as usize as u64 };
                        app.poll_windows((fg != 0).then_some(fg), now_unix(), || enumerate_windows(self_pid));
                        needs_sync = true;
                    }
                    WinEventAction::None => {}
                }
            }
        }

        if last_poll.elapsed().as_secs() >= 2 {
            last_poll = Instant::now();
            app.set_monitors(enumerate_monitors());
            let fg_now = unsafe { GetForegroundWindow() as usize as u64 };
            app.poll_windows((fg_now != 0).then_some(fg_now), now_unix(), || enumerate_windows(self_pid));
            if app.show_quota_strip {
                app.refresh_all_windows_quotas(now);
            }
            needs_sync = true;
        }

        if needs_sync && !app.should_quit {
            sync_ui(&mut app, &mut dwm_thumbs);
        } else {
            update_render_snapshot(app.render_snapshot());
        }
        !app.should_quit
    });

    dwm_thumbs.clear();
    let restored = app.tiler.restore_all_borrowed();
    if !app.tiler.journal.is_empty() {
        eprintln!("{} return(s) pending. Retry with --restore-windows.", app.tiler.journal.len());
        return ExitCode::FAILURE;
    }
    if smoke_exit_ms.is_some() {
        println!(
            "Stage Windows GUI smoke check PASS: cleanly exited & restored {} borrowed window(s)",
            restored
        );
    }
    ExitCode::SUCCESS
}

#[cfg(not(windows))]
fn run_gui(cfg: LaunchConfig, smoke_exit_ms: Option<u32>) -> ExitCode {
    eprintln!(
        "Stage native Win32 GUI requires Windows 10/11 (theme={}, columns={}, smoke_exit_ms={:?}).\n\
         On macOS/Linux hosts, run `--self-test`, `--bench`, or `cargo test` to verify all Windows engine invariants.",
        cfg.theme.title(),
        cfg.columns,
        smoke_exit_ms
    );
    ExitCode::SUCCESS
}
