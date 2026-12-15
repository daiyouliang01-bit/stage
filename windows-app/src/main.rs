//! Shared entry point for `Stage.exe` and the `Stage-cli.exe` terminal command.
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
#[cfg(windows)]
use stage_win::platform::single_instance::{show_existing_space_wall, SessionInstance};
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
           Stage.exe [GUI OPTIONS]\n\
           Stage-cli.exe [OPTIONS]\n\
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

pub fn main() -> ExitCode {
    let _dpi_status = enable_per_monitor_v2_dpi();

    let cmd = match parse_args(env::args()) {
        Ok(c) => c,
        Err(msg) => {
            #[cfg(windows)]
            attach_parent_console();
            eprintln!("error: {}", msg);
            return ExitCode::from(2);
        }
    };

    #[cfg(windows)]
    if !matches!(&cmd, CliCommand::LaunchGui { smoke_exit_ms: None, .. }) {
        attach_parent_console();
    }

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
            #[cfg(windows)]
            let _instance = match SessionInstance::try_acquire() {
                Ok(Some(instance)) => instance,
                Ok(None) => {
                    eprintln!("Stage Windows restore failed: Stage is already running. Quit Stage or use Ctrl+Alt+R in the running instance.");
                    return ExitCode::FAILURE;
                }
                Err(err) => {
                    eprintln!("Stage Windows restore failed: could not reserve the Windows session: {err}");
                    return ExitCode::FAILURE;
                }
            };
            match restore_windows_from_disk(&journal_path) {
                Ok(report) if report.pending == 0 => {
                    println!("Stage Windows restore complete: {} restored, {} gone",
                        report.restored, report.gone);
                    ExitCode::SUCCESS
                }
                Ok(report) => {
                    eprintln!("Stage Windows restore failed: {} window(s) pending", report.pending);
                    ExitCode::FAILURE
                }
                Err(error) => {
                    eprintln!("Stage Windows restore failed for {}: {}", journal_path.display(), error);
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
            #[cfg(windows)]
            let _instance = match SessionInstance::try_acquire() {
                Ok(Some(instance)) => instance,
                Ok(None) => {
                    show_existing_space_wall();
                    println!("Stage is already running.");
                    return ExitCode::SUCCESS;
                }
                Err(err) => {
                    report_gui_startup_error(&format!(
                        "Stage Windows startup: could not reserve the Windows session: {err}"
                    ));
                    return ExitCode::FAILURE;
                }
            };
            install_crash_and_signal_hooks(config.journal_path.clone());
            run_gui(config, smoke_exit_ms)
        }
    }
}

/// Keep redirected streams and use an existing parent console for missing streams.
/// A normal GUI startup skips this path entirely.
#[cfg(windows)]
fn attach_parent_console() {
    use windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE;
    use windows_sys::Win32::System::Console::{
        AttachConsole, GetStdHandle, SetStdHandle, ATTACH_PARENT_PROCESS, STD_ERROR_HANDLE,
        STD_INPUT_HANDLE, STD_OUTPUT_HANDLE,
    };

    let present = |handle: windows_sys::Win32::Foundation::HANDLE| {
        !handle.is_null() && handle != INVALID_HANDLE_VALUE
    };
    unsafe {
        let output = GetStdHandle(STD_OUTPUT_HANDLE);
        let error = GetStdHandle(STD_ERROR_HANDLE);
        if present(output) && present(error) {
            return;
        }
        let input = GetStdHandle(STD_INPUT_HANDLE);
        if AttachConsole(ATTACH_PARENT_PROCESS) != 0 {
            for (slot, handle) in [
                (STD_INPUT_HANDLE, input),
                (STD_OUTPUT_HANDLE, output),
                (STD_ERROR_HANDLE, error),
            ] {
                if present(handle) {
                    SetStdHandle(slot, handle);
                }
            }
        }
    }
}

#[cfg(windows)]
fn report_gui_startup_error(message: &str) {
    use windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE;
    use windows_sys::Win32::System::Console::{GetStdHandle, STD_ERROR_HANDLE};
    use windows_sys::Win32::UI::WindowsAndMessaging::{MessageBoxW, MB_ICONERROR, MB_OK};

    let handle = unsafe { GetStdHandle(STD_ERROR_HANDLE) };
    if !handle.is_null() && handle != INVALID_HANDLE_VALUE {
        eprintln!("{message}");
    } else {
        let title: Vec<u16> = "Stage".encode_utf16().chain([0]).collect();
        let text: Vec<u16> = message.encode_utf16().chain([0]).collect();
        unsafe { MessageBoxW(std::ptr::null_mut(), text.as_ptr(), title.as_ptr(), MB_OK | MB_ICONERROR) };
    }
}

// The desktop itself clips a single display. Only borrow a window region
// where an edge would otherwise cover a pin or leak onto another display.
#[cfg(windows)]
mod edge_clip {
    use std::ptr::null_mut;
    use windows_sys::Win32::Foundation::{HWND, RECT};
    use windows_sys::Win32::Graphics::Gdi::{
        CombineRgn, CreateRectRgn, DeleteObject, EqualRgn, GetWindowRgn, SetWindowRgn,
        HRGN, RGN_COPY,
    };
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        GetWindowRect, GetWindowThreadProcessId, RemovePropW, SetPropW,
    };
    use macstage_core::model::Rect;
    use stage_win::platform::windows::EDGE_CLIP_PROP;

    pub struct Clip {
        hwnd: HWND,
        pid: u32,
        applied: HRGN,
        bounds: RECT,
    }

    impl Clip {
        pub fn install(id: u64, area: Rect, screen: Rect, multi: bool) -> Option<Self> {
            let hwnd = id as usize as HWND;
            unsafe {
                let mut bounds: RECT = std::mem::zeroed();
                let mut pid = 0;
                if GetWindowRect(hwnd, &mut bounds) == 0 || GetWindowThreadProcessId(hwnd, &mut pid) == 0 { return None; }
                let left = if multi || area.x > screen.x { (area.x.round() as i32 - bounds.left).max(0) } else { 0 };
                let width = bounds.right - bounds.left;
                let right = if multi { (area.max_x().round() as i32 - bounds.left).min(width) } else { width };
                if left >= right || (left <= 12 && width - right <= 12) { return None; }
                // 自带窗口区域的应用不裁剪：它的原始区域无法脱离 Stage 进程保存，
                // Stage 异常退出后就还原不了。
                let existing = CreateRectRgn(0, 0, 0, 0);
                if existing.is_null() { return None; }
                let has_region = GetWindowRgn(hwnd, existing) != 0;
                DeleteObject(existing);
                if has_region { return None; }
                let applied = CreateRectRgn(left, 0, right, bounds.bottom - bounds.top);
                let region = CreateRectRgn(0, 0, 0, 0);
                if applied.is_null() || region.is_null()
                    || CombineRgn(region, applied, null_mut(), RGN_COPY) == 0
                    || SetPropW(hwnd, EDGE_CLIP_PROP, 1 as _) == 0
                {
                    for r in [applied, region] { if !r.is_null() { DeleteObject(r); } }
                    return None;
                }
                if SetWindowRgn(hwnd, region, 1) == 0 {
                    RemovePropW(hwnd, EDGE_CLIP_PROP);
                    for r in [applied, region] { DeleteObject(r); }
                    return None;
                }
                Some(Self { hwnd, pid, applied, bounds })
            }
        }

        pub fn unchanged(&self) -> bool {
            unsafe {
                let mut b: RECT = std::mem::zeroed();
                GetWindowRect(self.hwnd, &mut b) != 0
                    && (b.left, b.top, b.right, b.bottom) ==
                       (self.bounds.left, self.bounds.top, self.bounds.right, self.bounds.bottom)
            }
        }
    }

    impl Drop for Clip {
        fn drop(&mut self) {
            unsafe {
                let mut pid = 0;
                let now = CreateRectRgn(0, 0, 0, 0);
                if GetWindowThreadProcessId(self.hwnd, &mut pid) != 0 && pid == self.pid {
                    if !now.is_null() && GetWindowRgn(self.hwnd, now) != 0
                        && EqualRgn(now, self.applied) != 0
                    {
                        SetWindowRgn(self.hwnd, null_mut(), 1);
                    }
                    RemovePropW(self.hwnd, EDGE_CLIP_PROP);
                }
                for r in [now, self.applied] { if !r.is_null() { DeleteObject(r); } }
            }
        }
    }
}

#[cfg(windows)]
fn run_gui(cfg: LaunchConfig, smoke_exit_ms: Option<u32>) -> ExitCode {
    use std::time::{Instant, SystemTime, UNIX_EPOCH};

    use macstage_core::model::Rect;
    use stage_win::app::StageApp;
    use stage_win::engine::tiler::{
        win_event_hooks::{completed_moves, drain_win_events, ActiveWinEventHooks},
        RealWin32Ops, Win32WindowOps, WinEventAction, WinEventKind,
    };
    use stage_win::platform::monitors::enumerate_monitors;
    use stage_win::platform::windows::enumerate_windows;
    use stage_win::ui::chrome::win32::{
        read_system_clipboard_text, write_clipboard_and_paste,
        Win32ChromeHost,
    };
    use stage_win::ui::chrome::{ChromeAction, ShelfItemKind, UnifiedMode};
    use stage_win::ui::spatial::{DwmThumbnailManager, Win32DwmThumbnailBackend};
    use stage_win::ui::theme::WinPalette;
    use windows_sys::Win32::System::Threading::GetCurrentProcessId;
    use windows_sys::Win32::UI::WindowsAndMessaging::GetForegroundWindow;

    // Give the shell a stable identity even when launched through a shortcut or a host process.
    unsafe {
        let _ = windows::Win32::UI::Shell::SetCurrentProcessExplicitAppUserModelID(
            windows::core::w!("MacStage.Stage.Windows"),
        );
    }

    // Do not start a new tiling session that could overwrite an unresolved recovery journal.
    if let Err(err) = restore_windows_from_disk(&cfg.journal_path).and_then(|r| {
        if r.pending == 0 { Ok(()) } else {
            Err(std::io::Error::other(format!("{} window(s) pending", r.pending)))
        }
    }) {
        report_gui_startup_error(&format!(
            "Stage Windows startup: restore failed for {}: {err}",
            cfg.journal_path.display()
        ));
        return ExitCode::FAILURE;
    }
    let self_pid = unsafe { GetCurrentProcessId() };
    let mut app = StageApp::new(self_pid, cfg, RealWin32Ops);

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
        report_gui_startup_error("Failed to initialize Win32 Stage chrome windows.");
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
    let mut clips = Vec::<edge_clip::Clip>::new();
    let present_wall = |app: &mut StageApp<RealWin32Ops>,
                        dwm: &mut DwmThumbnailManager<Win32DwmThumbnailBackend>,
                        viewport: Rect, dragging: bool| {
        app.update_spatial_cards(viewport);
        host.present_wall(app.render_snapshot(), viewport, dwm, dragging);
    };
    let sync_ui = |clips: &mut Vec<edge_clip::Clip>, app: &mut StageApp<RealWin32Ops>,
                   dwm_thumbs: &mut DwmThumbnailManager<Win32DwmThumbnailBackend>, columns_changed: bool, committing_pan: bool| {
        clips.clear();
        if let Some(mon) = app.active_monitor().cloned() {
            let has_shelf = app.shelf_open && app.desired_columns == 1;
            let phys_layout = mon.compute_physical_stage_layout_with_top_bar(
                has_shelf,
                app.effective_top_bar_height(),
            );
            let is_stage = app.view_mode == macstage_core::model::ViewMode::Stage;
            let is_dark = WinPalette::for_tone(app.theme).is_dark;
            if is_stage {
                host.end_wall_drag();
                dwm_thumbs.clear();
                // Sync chrome panel geometry BEFORE tiling so backdrop is sized before the single
                // atomic `BeginDeferWindowPos` batch locks `z(tiled) > z(backdrop) > z(displaced)`!
                if !committing_pan {
                    host.update_render_snapshot(app.render_snapshot());
                    host.sync_perimeter_layout(
                        mon.work_area,
                        &phys_layout,
                        true,
                        !app.tiler.active_tiled_hwnds.is_empty(),
                        has_shelf,
                        is_dark,
                    );
                }
                let transitioning = !committing_pan && (columns_changed || app.has_pending_ribbon_scroll())
                    && !app.tiler.active_tiled_hwnds.is_empty();
                let multi = transitioning && (columns_changed || app.tiler.active_tiled_hwnds.len() > 1);
                let frames = |app: &StageApp<RealWin32Ops>| -> Vec<(u64, Rect)> {
                    app.tiler.active_tiled_hwnds.iter().filter_map(|&hwnd| {
                        let rect = app.tiler.ops.get_dwm_extended_frame_bounds(hwnd)
                            .or_else(|| app.tiler.ops.get_window_rect(hwnd))?;
                        Some((hwnd, rect.intersection(phys_layout.stage_slot)?))
                    }).collect()
                };
                let pane_animation = transitioning && host.begin_pane_transition(phys_layout.stage_slot, &frames(app), !multi);
                let previous = (transitioning && !pane_animation && !multi).then(|| app.tiler.active_tiled_hwnds.clone());
                if previous.is_some() {
                    host.begin_wheel_transition(phys_layout.stage_slot);
                }
                app.tiler.moving_strip = committing_pan && host.is_panning();
                let layout = app.sync_stage_tiling(Some(backdrop_raw));
                // SW_SHOWMINNOACTIVE can leave keyboard focus on the minimized wall.
                // Hand it to a verified visible pane only while Stage still owns it.
                if unsafe { GetForegroundWindow() } == host.spatial_hwnd {
                    if let Some(batch) = layout {
                        let target = batch.plans.iter().filter(|p| !p.skipped_elevated)
                            .min_by_key(|p| app.active_entity_id.as_ref() != Some(&p.entity_id));
                        if let Some(plan) = target {
                            if app.entities_by_id.get(&plan.entity_id).is_some_and(|e| app.tiler.can_target(e))
                                && app.tiler.ops.set_foreground(plan.hwnd) {
                                app.active_entity_id = Some(plan.entity_id.clone());
                            }
                        }
                    }
                }
                app.tiler.moving_strip = false;
                if !host.is_panning() || app.monitors.len() > 1 {
                    clips.extend(app.pan_edges().into_iter().filter_map(|(h, area)|
                        edge_clip::Clip::install(h, area, mon.physical_bounds, app.monitors.len() > 1)));
                }

                if pane_animation {
                    host.finish_pane_transition(&frames(app));
                } else if let Some(previous) = previous {
                    if previous != app.tiler.active_tiled_hwnds && !app.tiler.active_tiled_hwnds.is_empty() {
                        host.finish_wheel_transition();
                    } else {
                        host.cancel_wheel_transition();
                    }
                }
                if let Some(hwnd) = app.take_ribbon_activation_retry() {
                    host.retry_ribbon_focus(hwnd);
                }
                host.update_render_snapshot(app.render_snapshot());
            } else {
                host.cancel_wheel_transition();
                app.prune_closed_spatial_peek();
                app.sync_bottom_rail_layout();
                let sp_rect = stage_win::ui::spatial_window_rect(mon.work_area, &phys_layout);
                // BUG-110: spatial_hwnd is already positioned strictly between the always-visible
                // 44pt top_bar_hwnd and 44pt bottom_rail_hwnd, so its client content starts at y=0.
                let content_rect = Rect::new(0.0, 0.0, sp_rect.width, sp_rect.height);
                present_wall(app, dwm_thumbs, content_rect, false);
                host.sync_perimeter_layout(
                    mon.work_area,
                    &phys_layout,
                    false,
                    false,
                    has_shelf,
                    is_dark,
                );
            }
            host.sync_application_chrome_order();
            if is_stage {
                host.restore_bar_hits(&app.tiler.active_tiled_hwnds);
            }
        }
    };

    sync_ui(&mut clips, &mut app, &mut dwm_thumbs, false, false);
    let mut last_tick = Instant::now();
    let mut last_poll = Instant::now();
    let mut poll_after_pan = last_poll;
    let mut last_backdrop_check = Instant::now();
    let mut yielded = false;
    let mut border_press = None;
    let mut was_down = false;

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

        // Card edits affect only the wall. Avoid full desktop discovery and panel
        // layout on every mouse move. Timer ticks still service other events.
        if let [edit @ ChromeAction::EditSpatialCard { .. }] = actions {
            if app.view_mode == macstage_core::model::ViewMode::Spatial {
                if let Some(mon) = app.active_monitor() {
                    let layout = mon.compute_physical_stage_layout_with_top_bar(false, app.effective_top_bar_height());
                    let r = stage_win::ui::spatial_window_rect(mon.work_area, &layout);
                    app.handle_action(edit.clone(), now);
                    present_wall(&mut app, &mut dwm_thumbs, Rect::new(0.0, 0.0, r.width, r.height), true);
                    return true;
                }
            }
        }

        clips.retain(edge_clip::Clip::unchanged);
        let started_in_stage = app.view_mode == macstage_core::model::ViewMode::Stage;
        let explicit = actions.iter().any(|a| matches!(a,
            ChromeAction::ResumeWorkspace | ChromeAction::SelectUnifiedMode(_)
            | ChromeAction::SetViewMode(_) | ChromeAction::SetColumns(_)
            | ChromeAction::SelectEntity(_) | ChromeAction::SelectRailEntity(_)
            | ChromeAction::OpenSpatialCard(_) | ChromeAction::PeekSpatialCard(_)
            | ChromeAction::ScrollRibbon(_) | ChromeAction::ScrollRibbonToFront
            | ChromeAction::PanRibbon { .. } | ChromeAction::CycleMonitor
            | ChromeAction::ReorderRibbon { .. } | ChromeAction::TogglePinEntity(_)));
        let foreground = unsafe { GetForegroundWindow() as usize as u64 };
        let in_tiles = app.tiler.active_tiled_hwnds.contains(&foreground);
        let in_chrome = [host.top_bar_hwnd, host.bottom_rail_hwnd, host.shelf_hwnd,
            host.notification_hwnd, host.backdrop_hwnd, host.spatial_hwnd]
            .iter().any(|&h| foreground != 0 && h as usize as u64 == foreground);
        let minimized = app.tiler.active_tiled_hwnds.iter().any(|&h| app.tiler.ops.is_iconic(h));
        let was_yielded = yielded;
        yielded = started_in_stage && !explicit && (minimized || (!in_tiles && !in_chrome));
        host.yield_desktop(yielded && !in_tiles && !in_chrome);
        // Only an explicit Stage gesture may bring the entire group back in front.
        if explicit && was_yielded { app.tiler.last_tiled_z_order.clear(); }
        let mut needs_sync = app.release_spatial_peek_on_other_monitor() || app.release_moved_tiles();
        // Custom-framed apps can resize with pointer capture without entering
        // the system move/size loop. Only track a press on an actual side edge.
        let mut finished = completed_moves();
        let down = unsafe {
            use windows_sys::Win32::UI::Input::KeyboardAndMouse::{GetAsyncKeyState, VK_LBUTTON};
            GetAsyncKeyState(i32::from(VK_LBUTTON)) < 0
        };
        if down && !was_down && started_in_stage && !host.is_panning() {
            use windows_sys::Win32::UI::WindowsAndMessaging::{GetAncestor, GetCursorPos, WindowFromPoint, GA_ROOT};
            let mut pt = windows_sys::Win32::Foundation::POINT { x: 0, y: 0 };
            if unsafe { GetCursorPos(&mut pt) } != 0 {
                let h = unsafe { GetAncestor(WindowFromPoint(pt), GA_ROOT) as usize as u64 };
                if app.tiler.active_tiled_hwnds.contains(&h) && app.tiler.ops.get_window_rect(h)
                    .is_some_and(|r| (r.x - pt.x as f64).abs().min((r.max_x() - pt.x as f64).abs()) <= 18.0) {
                    border_press = Some(h);
                }
            }
        }
        if !down {
            if let Some(h) = border_press.take() {
                if foreground == h && !finished.contains(&h) { finished.push(h); }
            }
        }
        was_down = down;
        for h in finished {
            if !host.is_panning() { needs_sync |= app.remember_resize(h); }
        }
        let mut refresh_list = false;
        let mut show_spatial = false;
        let old_columns = app.desired_columns;
        let mut committing_pan = false;
        if let [ChromeAction::PanRibbon { units, finish: false }] = actions {
            if !needs_sync && !was_yielded && clips.is_empty() && app.monitors.len() == 1
                && app.translate_row(*units) {
                host.update_render_snapshot(app.render_snapshot());
                return true;
            }
        }
        for action in actions {
            if let Some(units) = app.pan_step(action) {
                app.handle_action(ChromeAction::PanRibbon { units, finish: true }, now);
                committing_pan = true;
                needs_sync = true;
                continue;
            }
            if let ChromeAction::PanRibbon { .. } = *action {
                // No preview/real-window swap. Move the actual row as one Win32 batch.
                host.cancel_wheel_transition();
                committing_pan = true;
                app.handle_action(action.clone(), now);
                needs_sync = true;
                continue;
            }
            if !matches!(action, ChromeAction::ScrollRibbon(_) | ChromeAction::ScrollRibbonToFront
                | ChromeAction::SetColumns(_) | ChromeAction::SelectUnifiedMode(UnifiedMode::Stage(_))) {
                host.cancel_wheel_transition();
            }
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
            if matches!(
                action,
                ChromeAction::ResumeWorkspace
                    | ChromeAction::SelectUnifiedMode(UnifiedMode::Spatial)
                    | ChromeAction::SetViewMode(macstage_core::model::ViewMode::Spatial)
                    | ChromeAction::CloseSpatialPeek
                    | ChromeAction::RestoreAllWindows
            ) {
                show_spatial = true;
            }
            let previous_offset = app.ribbon_offset;
            app.handle_action(action.clone(), now);
            needs_sync |= !matches!(action, ChromeAction::ScrollRibbon(_) | ChromeAction::ScrollRibbonToFront)
                || previous_offset != app.ribbon_offset || old_columns != app.desired_columns;
        }

        // Process WinEventHook events through `ActivationCoalescer` (bounding burst storms while
        // preventing starvation of the latest foreground event, `BUG-124`, `INV-068`).
        let mut focus_changed = false;
        let mut events_to_handle: Vec<(_, bool)> = drain_win_events()
            .into_iter()
            .map(|ev| (ev, true))
            .collect();
        if let Some(pending_fg) = app.guardian.poll_coalesced_foreground(now) {
            events_to_handle.push((pending_fg, false));
        }
        for (ev, should_coalesce) in events_to_handle {
            // A foreground event queued before this ribbon click must not replace the user's
            // pending slot selection. The new foreground event will follow the tiling pass.
            focus_changed |= ev.kind == WinEventKind::Foreground;
            if ev.kind == WinEventKind::Foreground && (app.has_pending_stage_focus()
                || ev.hwnd != unsafe { GetForegroundWindow() as usize as u64 })
            {
                continue;
            }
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
                        if yielded { continue; }
                        let _ = app.tiler.clamp_popup_into_safe_zone_with_top_bar(
                            hwnd, &mon, has_shelf, top_bar_h,
                        );
                    }
                    WinEventAction::AdoptExternalWindow { hwnd, .. } => {
                        // Foreground changes are observations, never a request to move
                        // the new window. It becomes eligible through an explicit click.
                        refresh_list |= !app.entities.iter().any(|e| e.window_id == Some(hwnd));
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
                        // Windows already raised the clicked tile. Do not raise its
                        // siblings over other apps or restore an iconic neighbour.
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

        let returned_to_wall = started_in_stage && app.view_mode == macstage_core::model::ViewMode::Spatial;
        // Keep enumeration and synchronous title/icon probes out of a live pan.
        // Close detection below still runs even if the pointer is held down.
        if committing_pan { poll_after_pan = Instant::now() + std::time::Duration::from_millis(150); }
        let poll_due = !host.is_panning() && Instant::now() >= poll_after_pan && last_poll.elapsed().as_secs() >= 2;
        let check_stack = last_backdrop_check.elapsed().as_millis() >= 100;
        let closed = (needs_sync || check_stack || poll_due) && app.prune_closed_windows();
        if poll_due || returned_to_wall || closed || (refresh_list && !host.is_panning()) {
            if poll_due {
                last_poll = Instant::now();
                app.set_monitors(enumerate_monitors());
            }
            // Drop the discovery snapshot taken while the Stage had borrowed and resized windows.
            if closed || returned_to_wall || refresh_list { app.discovery_snapshot_policy.invalidate(); }
            let fg_now = unsafe { GetForegroundWindow() as usize as u64 };
            // A periodic scan can run between tile placement and foreground activation.
            // External windows are adopted by foreground events, not by this scan.
            let has_tiles = app.view_mode == macstage_core::model::ViewMode::Stage
                && !app.tiler.active_tiled_hwnds.is_empty();
            let foreground = (fg_now != 0 && (!has_tiles || app.tiler.active_tiled_hwnds.contains(&fg_now)))
                .then_some(fg_now);
            app.poll_windows(foreground, now, || enumerate_windows(self_pid));
            if poll_due && app.show_quota_strip {
                app.refresh_all_windows_quotas(now);
            }
            // Discovery updates labels/order only. It must not set window bounds,
            // restore minimized apps or change foreground every two seconds.
            needs_sync |= closed || returned_to_wall || app.view_mode == macstage_core::model::ViewMode::Spatial;
        }
        let stage_now = app.view_mode == macstage_core::model::ViewMode::Stage;
        if !stage_now { host.yield_desktop(false); }
        let passive = stage_now && !explicit && (yielded || unsafe {
            GetForegroundWindow() as usize as u64 != foreground
        });
        if needs_sync && !app.should_quit && !passive {
            let raise_spatial = show_spatial && app.view_mode == macstage_core::model::ViewMode::Spatial;
            let columns_changed = started_in_stage && old_columns != app.desired_columns;
            sync_ui(&mut clips, &mut app, &mut dwm_thumbs, columns_changed, committing_pan);
            if raise_spatial {
                host.focus_space_wall();
            }
        } else {
            host.update_render_snapshot(app.render_snapshot());
        }
        if stage_now && !app.should_quit && (needs_sync || check_stack || focus_changed) {
            app.protect_pin_frames(backdrop_raw);
        }
        if (needs_sync || check_stack) && !host.is_panning() {
            if stage_now && !app.should_quit && !passive && (explicit || in_tiles) {
                app.tiler.uncover_tiles(backdrop_raw);
                app.uncover_borrowed_tiles(backdrop_raw);
            }
            last_backdrop_check = Instant::now();
        }
        !app.should_quit
    });

    clips.clear();
    dwm_thumbs.clear();
    app.release_spatial_peek_on_other_monitor();
    app.release_moved_tiles();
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
