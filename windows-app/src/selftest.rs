//! Built-in `--self-test` verification harness and `--bench` performance benchmark suite
//! exercising Stage's full universal Windows stranger-app pipeline:
//! - Mixed-DPI 125%/150%/200% negative-origin multi-monitor layouts
//! - DWM invisible shadow-border compensation
//! - Universal Win32/UWP (`CoreWindow`)/Electron/Chromium/Qt/Java/WPF/WinForms/Terminal discovery
//! - Adaptive capability learning (`WindowCapabilities` + `fit_window_in_slot`) for Fixed-Size
//!   Settings, Aspect-Locked Video Player, Character-Grid Terminal, and Frameless Electron with
//!   zero resize ping-pong oscillation & automatic column degradation
//! - UIPI elevated admin window graceful fallback with zero journal corruption
//! - Universal child-popup/dialog safe-zone clamping & WinEventHook guardian
//! - Crash-safe borrow-and-return journal recovery
//! - Universal `quotas.d/*.json` fuzzy schema normalization & non-colliding stranger-app matching
//! - Noisy 100-app marquee fairness, live title delta extraction & click-to-focus ANY stranger app.

use std::collections::HashMap;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use macstage_core::capability::{WindowCapabilities, WindowRole};
use macstage_core::feed::{compute_marquee_frame, UniversalActivityFeed, UniversalAppSignal};
use macstage_core::layout::{BottomRailPartition, DwmBorderInsets, StageLayout};
use macstage_core::model::{CropRoi, Rect, Size, ThemeTone, ViewMode};
use macstage_core::quota::{match_entity_to_quota, parse_universal_quota_json, QuotaEntityQuery};

use crate::app::{LaunchConfig, StageApp};
use crate::engine::tiler::{
    MockWin32Ops, MockWindowState, Win32WindowOps, WinEvent, WinEventAction, WinEventKind,
};
use crate::platform::dpi::DpiScale;
use crate::platform::monitors::WinMonitor;
use crate::platform::windows::{
    classify_runtime_kind, should_manage_window, DiscoveredWindow, WindowRuntimeKind,
    WindowStyleProbe,
};
use crate::ui::chrome::{
    bottom_rail_visible_in_mode, spatial_window_rect, top_bar_visible_in_mode, BackdropColumnFrame,
    ChromeAction,
    ShelfItemKind, TopBarLayout, UnifiedMode,
};
use crate::ui::theme::{Rgba, WinPalette};
use crate::ui::spatial::{
    compute_thumbnail_projection, DwmThumbnailBackend, DwmThumbnailManager, ThumbnailProjection,
};

struct SelfTestDwmBackend {
    next_handle: isize,
    sizes: HashMap<isize, Size>,
    updates: usize,
    unregistered: usize,
}

impl SelfTestDwmBackend {
    fn new() -> Self {
        Self {
            next_handle: 1,
            sizes: HashMap::new(),
            updates: 0,
            unregistered: 0,
        }
    }
}

impl DwmThumbnailBackend for SelfTestDwmBackend {
    fn register(&mut self, _dest_hwnd: u64, _src_hwnd: u64) -> Option<isize> {
        let h = self.next_handle;
        self.next_handle += 1;
        self.sizes.insert(h, Size::new(1920.0, 1080.0));
        Some(h)
    }
    fn unregister(&mut self, handle: isize) {
        self.sizes.remove(&handle);
        self.unregistered += 1;
    }
    fn query_source_size(&self, handle: isize) -> Option<Size> {
        self.sizes.get(&handle).copied()
    }
    fn update_properties(&mut self, _handle: isize, _proj: ThumbnailProjection) -> bool {
        self.updates += 1;
        true
    }
}

#[derive(Debug)]
pub struct SelfTestReport {
    pub passed: usize,
    pub failed: Vec<String>,
}

impl SelfTestReport {
    pub fn is_ok(&self) -> bool {
        self.failed.is_empty()
    }
}

#[derive(Debug, Clone)]
pub struct BenchEntry {
    pub name: String,
    pub iterations: usize,
    pub total_ms: f64,
    pub us_per_op: f64,
    pub ops_per_sec: f64,
    pub detail: String,
}

#[derive(Debug, Clone)]
pub struct BenchReport {
    pub entries: Vec<BenchEntry>,
}

impl BenchReport {
    pub fn format_table(&self) -> String {
        let mut out = String::from("Stage Windows --bench (Universal Stranger-App Engine):\n");
        for e in &self.entries {
            out.push_str(&format!(
                "  - {:<44} {:>6} iters | {:>7.2} ms | {:>7.2} us/op | {:>10.0} ops/s | {}\n",
                e.name, e.iterations, e.total_ms, e.us_per_op, e.ops_per_sec, e.detail
            ));
        }
        out
    }
}

/// Runs the complete end-to-end universal Windows Stage engine self-test suite (zero OS mutation).
pub fn run_self_test() -> SelfTestReport {
    let mut passed = 0usize;
    let mut failed = Vec::new();
    let mut check = |name: &str, cond: bool, detail: &str| {
        if cond {
            passed += 1;
        } else {
            failed.push(format!("{}: {}", name, detail));
        }
    };

    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let journal_path = std::env::temp_dir().join(format!("stage-selftest-{}.json", nonce));
    let stranger_journal_path =
        std::env::temp_dir().join(format!("stage-selftest-stranger-{}.json", nonce));
    let quotas_dir = std::env::temp_dir().join(format!("stage-selftest-quotas-{}", nonce));

    // 1. Mixed-DPI triple-monitor negative-origin coordinate verification (125% / 150% / 200%).
    let left_4k_200 = WinMonitor::simulated(
        r"\\.\DISPLAY2",
        Rect::new(-3840.0, 0.0, 3840.0, 2160.0),
        72.0,
        200,
        false,
    );
    let primary_1080p_125 = WinMonitor::simulated(
        r"\\.\DISPLAY1",
        Rect::new(0.0, 0.0, 1920.0, 1080.0),
        48.0,
        125,
        true,
    );
    let top_qhd_150 = WinMonitor::simulated(
        r"\\.\DISPLAY3",
        Rect::new(-640.0, -1440.0, 2560.0, 1440.0),
        54.0,
        150,
        false,
    );
    let layout_left = left_4k_200.compute_physical_stage_layout(false);
    let layout_top = top_qhd_150.compute_physical_stage_layout(true);
    check(
        "mixed_dpi_125_150_200_negative_origin_containment",
        left_4k_200.work_area.contains_rect(layout_left.top_bar)
            && left_4k_200.work_area.contains_rect(layout_left.stage_slot)
            && left_4k_200
                .work_area
                .contains_rect(layout_left.ribbon_scroll_bar)
            && !layout_left.top_bar.overlaps_strictly(layout_left.stage_slot)
            && !layout_left
                .stage_slot
                .overlaps_strictly(layout_left.ribbon_scroll_bar)
            && top_qhd_150.work_area.contains_rect(layout_top.stage_slot)
            && !layout_top
                .stage_slot
                .overlaps_strictly(layout_top.right_drawer),
        "Stage panels escaped mixed-DPI negative-origin monitor work area or overlapped",
    );

    // 2. DWM invisible shadow-border compensation round-trip.
    let win11_insets = DwmBorderInsets {
        left: 7.0,
        top: 0.0,
        right: 7.0,
        bottom: 7.0,
    };
    let slot = Rect::new(100.0, 120.0, 600.0, 800.0);
    let outer = win11_insets.compensate_target(slot);
    let recovered = win11_insets.visible_from_outer(outer);
    check(
        "dwm_shadow_compensation_roundtrip",
        (recovered.x - slot.x).abs() < 1e-6
            && (recovered.y - slot.y).abs() < 1e-6
            && (recovered.width - slot.width).abs() < 1e-6
            && (recovered.height - slot.height).abs() < 1e-6,
        "DWM visible_from_outer(compensate_target(slot)) != slot",
    );

    // 3. Universal runtime classification & UWP CoreWindow / cloaked filtering.
    let active_uwp = DiscoveredWindow::simulated(
        901,
        501,
        "CalculatorApp",
        "Calculator",
        "ApplicationFrameWindow",
        Rect::new(40.0, 40.0, 500.0, 620.0),
        win11_insets,
        primary_1080p_125.dpi,
        WindowStyleProbe::standard_resizable(),
        false,
    );
    let mut ghost_uwp = active_uwp.clone();
    ghost_uwp.hwnd = 902;
    ghost_uwp.uwp_has_core_window = false;
    let mut cloaked_uwp = active_uwp.clone();
    cloaked_uwp.hwnd = 903;
    cloaked_uwp.is_cloaked = true;

    check(
        "universal_runtime_classification_and_uwp_core_window_filter",
        classify_runtime_kind("ApplicationFrameWindow", "CalculatorApp", false)
            == WindowRuntimeKind::Uwp
            && classify_runtime_kind("Chrome_WidgetWin_1", "Obsidian", false)
                == WindowRuntimeKind::Electron
            && classify_runtime_kind("Chrome_WidgetWin_1", "chrome", false)
                == WindowRuntimeKind::Chromium
            && classify_runtime_kind("Qt6QWindowIcon", "BlenderQt", false)
                == WindowRuntimeKind::Qt
            && classify_runtime_kind("SunAwtFrame", "idea64", false) == WindowRuntimeKind::Java
            && classify_runtime_kind("HwndWrapper[MyWpfApp;;1234]", "MyWpfApp", false)
                == WindowRuntimeKind::Wpf
            && classify_runtime_kind("WindowsForms10.Window.8.app.0.1", "LegacyTool", false)
                == WindowRuntimeKind::WinForms
            && classify_runtime_kind("CASCADIA_HOSTING_WINDOW_CLASS", "WindowsTerminal", false)
                == WindowRuntimeKind::Terminal
            && should_manage_window(&active_uwp, 9999)
            && !should_manage_window(&ghost_uwp, 9999)
            && !should_manage_window(&cloaked_uwp, 9999),
        "Failed universal runtime classification or UWP CoreWindow / cloaked filtering",
    );

    // 4. Refit three columns after learning a minimum width and leave elevated windows untouched.
    let mut ops = MockWin32Ops::default();
    let mk_win = |hwnd: u64,
                  pid: u32,
                  exe: &str,
                  title: &str,
                  cls: &str,
                  vis: Rect,
                  min_w: f64,
                  style: WindowStyleProbe,
                  elev: bool| {
        let mut st = MockWindowState::new(hwnd, vis, win11_insets);
        st.hard_min_visible_width_px = min_w;
        st.style_probe = style;
        st.is_elevated = elev;
        let dw = DiscoveredWindow::simulated(
            hwnd,
            pid,
            exe,
            title,
            cls,
            vis,
            win11_insets,
            primary_1080p_125.dpi,
            style,
            elev,
        );
        (st, dw)
    };

    let (s1, d1) = mk_win(
        1001,
        101,
        "Claude",
        "Claude Desktop",
        "Chrome_WidgetWin_1",
        Rect::new(50.0, 50.0, 900.0, 700.0),
        0.0,
        WindowStyleProbe::frameless_resizable(),
        false,
    );
    let (s2, d2) = mk_win(
        1002,
        102,
        "WeChat",
        "WeChat",
        "Chrome_WidgetWin_1",
        Rect::new(120.0, 80.0, 820.0, 680.0),
        760.0,
        WindowStyleProbe::standard_resizable(),
        false,
    );
    let (s3, d3) = mk_win(
        1003,
        103,
        "Antigravity",
        "Antigravity",
        "Chrome_WidgetWin_1",
        Rect::new(200.0, 90.0, 980.0, 720.0),
        0.0,
        WindowStyleProbe::frameless_resizable(),
        false,
    );
    let (s4, d4) = mk_win(
        1004,
        104,
        "ZTaskmgr",
        "Task Manager",
        "TaskManagerWindow",
        Rect::new(300.0, 100.0, 700.0, 500.0),
        0.0,
        WindowStyleProbe::standard_resizable(),
        true,
    );
    let orig_1001 = s1.outer_rect;
    let orig_1002 = s2.outer_rect;
    let orig_1004 = s4.outer_rect;
    ops.insert(s1);
    ops.insert(s2);
    ops.insert(s3);
    ops.insert(s4);

    let cfg = LaunchConfig {
        theme: ThemeTone::Dusk,
        columns: 3,
        initial_mode: ViewMode::Stage,
        journal_path: journal_path.clone(),
        capabilities_path: None,
        agents_config_path: None,
        quotas_dir: None,
    };
    let mut app = StageApp::new(9999, cfg, ops);
    app.set_monitors(vec![primary_1080p_125.clone(), left_4k_200.clone()]);
    app.refresh_windows(&[d1, d2, d3, d4], Some(1001), 1_700_000_000.0);
    app.handle_action(
        ChromeAction::TogglePinEntity("app-wechat".to_string()),
        1_700_000_001.0,
    );

    let tile_res = app.sync_stage_tiling(Some(8888));
    let tiled_ok = tile_res.as_ref().map(|r| {
        let vis: Vec<Rect> = r
            .plans
            .iter()
            .filter(|p| !p.skipped_elevated)
            .map(|p| p.actual_visible_rect)
            .collect();
        let zero_overlap = vis
            .windows(2)
            .all(|pair| pair[0].max_x() <= pair[1].min_x() + 1.0);
        let wide_window_fits = r
            .plans
            .iter()
            .any(|plan| plan.hwnd == 1002 && plan.actual_visible_rect.width >= 760.0);
        r.degraded_from_feedback
            && r.fitted.viewport.cap == 3
            && vis.len() == 3
            && zero_overlap
            && wide_window_fits
    });
    check(
        "atomic_tiling_min_width_learning_and_zero_overlap",
        tiled_ok == Some(true),
        "Expected three non-overlapping columns after resizing to the learned minimum width",
    );

    // Explicitly verify UIPI elevated window never touched and NEVER entered journal!
    let admin_entity_id = app
        .entities
        .iter()
        .find(|e| e.window_id == Some(1004))
        .map(|e| e.id.clone())
        .unwrap_or_default();
    check(
        "uipi_elevated_window_untouched_and_zero_journal_corruption",
        app.tiler.ops.get_window_rect(1004) == Some(orig_1004)
            && !app.tiler.journal.contains(&admin_entity_id),
        "Elevated admin window moved or corrupted journal.json",
    );

    // 5. Diverse Stranger Windows Apps: Fixed-Size Settings, Aspect-Locked 16:9 Player,
    //    Character-Grid 8x16 Terminal, Frameless Electron -> Adaptive Centering + Zero Oscillation!
    let mon_100 = WinMonitor::simulated(
        r"\\.\DISPLAY1",
        Rect::new(0.0, 0.0, 1920.0, 1080.0),
        40.0,
        100,
        true,
    );
    let mut s_ops = MockWin32Ops::default();

    // Fixed-size Settings utility (500x420, no WS_THICKFRAME).
    let mut st_fixed = MockWindowState::new(3101, Rect::new(20.0, 20.0, 500.0, 420.0), win11_insets);
    st_fixed.style_probe = WindowStyleProbe::fixed_size_window();
    st_fixed.fixed_visible_size_px = Some((500.0, 420.0));
    let dw_fixed = DiscoveredWindow::simulated(
        3101,
        301,
        "QuickSettings",
        "Device Preferences",
        "Win32SettingsClass",
        Rect::new(20.0, 20.0, 500.0, 420.0),
        win11_insets,
        mon_100.dpi,
        WindowStyleProbe::fixed_size_window(),
        false,
    );

    // Aspect-locked 16:9 stranger video player (resizable flags, enforces 16:9!).
    let mut st_aspect =
        MockWindowState::new(3102, Rect::new(80.0, 80.0, 800.0, 450.0), win11_insets);
    st_aspect.aspect_ratio = Some(16.0 / 9.0);
    let dw_aspect = DiscoveredWindow::simulated(
        3102,
        302,
        "MpvPlayer",
        "Demo.mp4 - mpv",
        "mpv_window_class",
        Rect::new(80.0, 80.0, 800.0, 450.0),
        win11_insets,
        mon_100.dpi,
        WindowStyleProbe::standard_resizable(),
        false,
    );

    // Character-grid 8x16 terminal (snaps width/height to 8x16 cell grid).
    let mut st_grid = MockWindowState::new(3103, Rect::new(140.0, 60.0, 640.0, 480.0), win11_insets);
    st_grid.grid_step_px = Some((8.0, 16.0));
    let dw_grid = DiscoveredWindow::simulated(
        3103,
        303,
        "mintty",
        "bash — ~/src",
        "mintty",
        Rect::new(140.0, 60.0, 640.0, 480.0),
        win11_insets,
        mon_100.dpi,
        WindowStyleProbe::standard_resizable(),
        false,
    );

    s_ops.insert(st_fixed);
    s_ops.insert(st_aspect);
    s_ops.insert(st_grid);

    let mut s_app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 3,
            initial_mode: ViewMode::Stage,
            journal_path: stranger_journal_path.clone(),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        },
        s_ops,
    );
    s_app.set_monitors(vec![mon_100.clone()]);
    s_app.refresh_windows(&[dw_fixed, dw_aspect, dw_grid], Some(3101), 1000.0);

    // Run 2 initial passes to settle, then 8 steady-state passes to prove ZERO ping-pong oscillation!
    let r_pass1 = s_app.sync_stage_tiling(None).unwrap();
    let _r_pass2 = s_app.sync_stage_tiling(None).unwrap();
    let moves_after_settle: HashMap<u64, usize> = [3101u64, 3102, 3103]
        .iter()
        .map(|&h| (h, s_app.tiler.ops.windows[&h].move_count))
        .collect();
    for _ in 0..8 {
        let _ = s_app.sync_stage_tiling(None);
    }
    let zero_oscillation = [3101u64, 3102, 3103]
        .iter()
        .all(|&h| s_app.tiler.ops.windows[&h].move_count == moves_after_settle[&h]);

    // Check every stranger window is strictly contained inside its equal-width column slot & centered!
    let mut all_contained = !r_pass1.plans.is_empty();
    let mut fixed_centered = false;
    let mut aspect_centered = false;
    for plan in &r_pass1.plans {
        let col_phys = mon_100.logical_to_physical(plan.logical_column_rect);
        let actual = s_app
            .tiler
            .ops
            .get_dwm_extended_frame_bounds(plan.hwnd)
            .unwrap_or(Rect::ZERO);
        let tol_col = Rect::new(
            col_phys.x - 2.0,
            col_phys.y - 2.0,
            col_phys.width + 4.0,
            col_phys.height + 4.0,
        );
        if !tol_col.contains_rect(actual) {
            all_contained = false;
        }
        if plan.hwnd == 3101 {
            let cx_diff = (actual.mid_x() - col_phys.mid_x()).abs();
            let cy_diff = (actual.mid_y() - col_phys.mid_y()).abs();
            fixed_centered = cx_diff <= 3.0 && cy_diff <= 3.0;
        }
        if plan.hwnd == 3102 {
            let cy_diff = (actual.mid_y() - col_phys.mid_y()).abs();
            aspect_centered = cy_diff <= 3.0 && actual.height < col_phys.height;
        }
    }
    let _ = s_app.tiler.restore_all_borrowed();
    let _ = std::fs::remove_file(&stranger_journal_path);
    check(
        "stranger_apps_adaptive_centering_and_zero_oscillation",
        all_contained && fixed_centered && aspect_centered && zero_oscillation,
        "Fixed-size, aspect-locked, or grid-stepped stranger app failed adaptive centering or oscillated",
    );

    // 6. Universal Child Popup/Dialog Safe-Zone Clamping + WinEventHook guardian (ZERO hardcoded app names).
    let popup_hwnd = 2001;
    let mut popup_state = MockWindowState::new(
        popup_hwnd,
        Rect::new(400.0, 10.0, 420.0, 320.0), // overlaps top bar!
        DwmBorderInsets::ZERO,
    );
    popup_state.style_probe = WindowStyleProbe::modal_dialog(1001);
    app.tiler.ops.insert(popup_state);
    let phys_layout = primary_1080p_125.compute_physical_stage_layout(false);
    let ev_action = app.guardian.process_event(
        WinEvent {
            kind: WinEventKind::LocationChange,
            hwnd: popup_hwnd,
            pid: 555,
        },
        app.tiler.ops.get_dwm_extended_frame_bounds(popup_hwnd),
        Some(primary_1080p_125.work_area),
        Some(phys_layout.stage_slot),
    );
    let clamp = app
        .tiler
        .clamp_popup_into_safe_zone(popup_hwnd, &primary_1080p_125, false);
    check(
        "universal_stranger_popup_guardian_and_safe_zone_clamp",
        matches!(ev_action, WinEventAction::ClampPopup { hwnd } if hwnd == popup_hwnd)
            && clamp
                .as_ref()
                .map(|c| {
                    c.moved
                        && matches!(c.role, WindowRole::Sheet | WindowRole::Popup)
                        && phys_layout.stage_slot.contains_rect(c.after_visible)
                })
                .unwrap_or(false),
        "Stranger app child dialog overlapping top bar was not classified or clamped into safe zone",
    );

    // 7. Crash-safe journal persistence & recovery.
    check(
        "journal_persisted_on_disk_before_crash",
        journal_path.exists() && !app.tiler.journal.is_empty(),
        "Expected active journal.json persisted on disk during stage session",
    );
    let recovered_count = app.tiler.try_recover_crashed_session().map(|r| r.restored);
    let recovered_1001 = app.tiler.ops.get_window_rect(1001);
    let recovered_1002 = app.tiler.ops.get_window_rect(1002);
    let second_recover = app.tiler.try_recover_crashed_session().map(|r| r.restored);
    check(
        "crash_journal_recovery_and_idempotence",
        recovered_count.is_ok_and(|count| count >= 2)
            && recovered_1001 == Some(orig_1001)
            && recovered_1002 == Some(orig_1002)
            && second_recover.is_ok_and(|count| count == 0)
            && !journal_path.exists(),
        "Crash recovery did not restore exact original rects or was not idempotent",
    );

    // 8. Universal `quotas.d` fuzzy JSON schemas + non-colliding stranger-app matching.
    let _ = std::fs::create_dir_all(&quotas_dir);
    let _ = std::fs::write(
        quotas_dir.join("windsurf_fuzzy.json"),
        br#"{
            "provider": "windsurf",
            "name": "Windsurf",
            "used": 350,
            "limit": 1000,
            "tok_s": 74.0,
            "matchAliases": ["windsurf"],
            "processNames": ["Windsurf"]
        }"#,
    );
    let _ = std::fs::write(
        quotas_dir.join("opencode_credits.json"),
        br#"{
            "provider": "opencode",
            "name": "OpenCode",
            "credits_used": 25,
            "credits_limit": 100,
            "processNames": ["opencode"]
        }"#,
    );
    let _ = std::fs::write(
        quotas_dir.join("wecom_custom.json"),
        br#"{
            "provider": "wecom",
            "name": "WeCom",
            "remaining": 80,
            "total": 100,
            "bundleIds": ["com.tencent.WeWork"]
        }"#,
    );

    let mut q_ops = MockWin32Ops::default();
    let mk_qwin = |hwnd: u64, pid: u32, exe: &str, title: &str| {
        let vis = Rect::new(100.0, 100.0, 900.0, 700.0);
        (
            MockWindowState::new(hwnd, vis, win11_insets),
            DiscoveredWindow::simulated(
                hwnd,
                pid,
                exe,
                title,
                "Chrome_WidgetWin_1",
                vis,
                win11_insets,
                mon_100.dpi,
                WindowStyleProbe::standard_resizable(),
                false,
            ),
        )
    };
    let (qs1, qd1) = mk_qwin(4001, 401, "Windsurf", "Windsurf — app.rs");
    let (qs2, qd2) = mk_qwin(4002, 402, "Code", "Visual Studio Code");
    let (qs3, qd3) = mk_qwin(4003, 403, "WeChat", "WeChat");
    let (qs4, qd4) = mk_qwin(4004, 404, "WXWork", "WeCom");
    q_ops.insert(qs1);
    q_ops.insert(qs2);
    q_ops.insert(qs3);
    q_ops.insert(qs4);
    let mut q_app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 2,
            initial_mode: ViewMode::Spatial,
            journal_path: std::env::temp_dir().join(format!("stage-selftest-q-{}.json", nonce)),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: Some(quotas_dir.clone()),
        },
        q_ops,
    );
    q_app.refresh_windows(&[qd1, qd2, qd3, qd4], Some(4001), 1_700_000_010.0);
    q_app.refresh_local_quotas(&quotas_dir, 1_700_000_010.0);

    let windsurf_id = q_app
        .entities
        .iter()
        .find(|e| e.window_id == Some(4001))
        .map(|e| e.id.clone())
        .unwrap_or_default();
    let vscode_id = q_app
        .entities
        .iter()
        .find(|e| e.window_id == Some(4002))
        .map(|e| e.id.clone())
        .unwrap_or_default();
    let wechat_id = q_app
        .entities
        .iter()
        .find(|e| e.window_id == Some(4003))
        .map(|e| e.id.clone())
        .unwrap_or_default();
    let wecom_id = q_app
        .entities
        .iter()
        .find(|e| e.window_id == Some(4004))
        .map(|e| e.id.clone())
        .unwrap_or_default();

    let windsurf_rem_ok = q_app
        .matched_quota_accounts
        .get(&windsurf_id)
        .and_then(|a| a.windows.first())
        .map(|w| (w.remaining_percent() - 65.0).abs() <= 0.5)
        .unwrap_or(false);
    let vscode_no_collision = !q_app.matched_quota_accounts.contains_key(&vscode_id);
    let wechat_wecom_disjoint = !q_app.matched_quota_accounts.contains_key(&wechat_id)
        && q_app.matched_quota_accounts.contains_key(&wecom_id);
    let _ = std::fs::remove_dir_all(&quotas_dir);
    check(
        "universal_quotas_fuzzy_json_and_zero_collision_matching",
        windsurf_rem_ok && vscode_no_collision && wechat_wecom_disjoint,
        "Fuzzy used/limit quota math failed or VS Code/WeChat collided with OpenCode/WeCom",
    );

    // 9. Noisy 100-app marquee fairness, live title delta extraction & click-to-focus ANY stranger app.
    let mut m_ops = MockWin32Ops::default();
    let mut m_wins = Vec::with_capacity(100);
    for i in 0..100u64 {
        let hwnd = 6000 + i;
        let exe = format!("StrangerApp{:03}", i);
        let title = format!("Workspace {:03}", i);
        let vis = Rect::new(50.0, 50.0, 800.0, 600.0);
        m_ops.insert(MockWindowState::new(hwnd, vis, win11_insets));
        m_wins.push(DiscoveredWindow::simulated(
            hwnd,
            7000 + i as u32,
            &exe,
            &title,
            "Win32AppClass",
            vis,
            win11_insets,
            mon_100.dpi,
            WindowStyleProbe::standard_resizable(),
            false,
        ));
    }
    let mut m_app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 2,
            initial_mode: ViewMode::Spatial,
            journal_path: std::env::temp_dir().join(format!("stage-selftest-m-{}.json", nonce)),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        },
        m_ops,
    );
    // Baseline scan.
    m_app.refresh_windows(&m_wins, Some(6000), 2000.0);
    // Simulate 1 noisy app (app 0) spamming 15 rapid title updates while quiet stranger apps report
    // real signals: unread `(4)`, progress `68%`, and `Build failed`!
    for tick in 1..=15 {
        m_wins[0].title = format!("Compiling chunk {}%", (tick * 5) % 95 + 1);
        if tick == 10 {
            m_wins[42].title = "(4) Inbox — StrangerApp042".to_string();
            m_wins[77].title = "Downloading update 68% — StrangerApp077".to_string();
            m_wins[91].title = "Build failed: 2 errors — StrangerApp091".to_string();
        }
        m_app.refresh_windows(&m_wins, Some(6000), 2000.0 + tick as f64);
    }

    let ticker_items = &m_app.marquee.items;
    let has_app42 = ticker_items.iter().any(|s| s.text.contains("StrangerApp042"));
    let has_app77 = ticker_items.iter().any(|s| s.text.contains("StrangerApp077"));
    let has_app91 = ticker_items.iter().any(|s| s.text.contains("StrangerApp091"));
    let noisy_count = ticker_items
        .iter()
        .filter(|s| s.text.contains("StrangerApp000"))
        .count();

    // Seamless ultrawide marquee check (5120px) + click-to-focus StrangerApp091!
    let frame_5k = m_app.marquee.advance_viewport(0.016, 5120.0);
    let target_seg = m_app
        .marquee
        .items
        .iter()
        .find(|s| s.text.contains("StrangerApp091"))
        .cloned();
    let clicked_focused = target_seg.and_then(|seg| {
        let frame = m_app.marquee.frame_for_viewport(1200.0);
        let click_x = 16.0 + frame.primary_x + seg.start_x + seg.width_px * 0.5;
        m_app.click_marquee_at(click_x, 16.0, 1200.0, 2020.0)
    });
    let expected_91_hwnd = 6091u64;
    check(
        "noisy_100_app_marquee_fairness_and_click_to_focus_stranger",
        has_app42
            && has_app77
            && has_app91
            && noisy_count <= 2
            && frame_5k.cycle_width.is_finite()
            && clicked_focused.is_some()
            && m_app.tiler.ops.foreground_hwnd == Some(expected_91_hwnd),
        "Noisy 100-app marquee fairness failed or click-to-focus did not focus StrangerApp091",
    );

    // 10. Bottom rail warm-gold pin + clipboard shelf concealed filter.
    let first_id = app.base_order_ids.first().cloned().unwrap_or_default();
    app.handle_action(
        ChromeAction::TogglePinEntity(first_id.clone()),
        1_700_000_005.0,
    );
    let pinned_ok = app.pinned_ids.contains(&first_id);
    let concealed = app.shelf.ingest_clipboard_update(
        1,
        ShelfItemKind::Text,
        "super-secret-password".to_string(),
        &["ExcludeClipboardContentFromMonitorProcessing".to_string()],
        "12:00",
    );
    let normal = app.shelf.ingest_clipboard_update(
        2,
        ShelfItemKind::Text,
        "Hello Stage Windows".to_string(),
        &["CF_UNICODETEXT".to_string()],
        "12:01",
    );
    check(
        "pin_toggle_and_clipboard_concealed_filter",
        pinned_ok && concealed.is_none() && normal.is_some() && app.shelf.len() == 1,
        "Pin toggle or concealed clipboard filtering failed",
    );

    // 11. Spatial Card Wall grid + DWM zero-permission thumbnail projection & cleanup.
    let cards = app.compute_spatial_cards(Rect::new(0.0, 0.0, 1280.0, 760.0), 0.0);
    let mut dwm_mgr = DwmThumbnailManager::new(SelfTestDwmBackend::new(), 7777);
    let visible_thumbs =
        dwm_mgr.sync_cards(&cards, Rect::new(0.0, 0.0, 1280.0, 760.0), &HashMap::new());
    let proj = compute_thumbnail_projection(
        Size::new(1920.0, 1080.0),
        CropRoi::ANTIGRAVITY_MAIN,
        Rect::new(20.0, 60.0, 360.0, 225.0),
        255,
    );
    dwm_mgr.clear();
    check(
        "spatial_dwm_thumbnail_projection_and_cleanup",
        !cards.is_empty()
            && visible_thumbs > 0
            && proj.visible
            && Rect::new(20.0, 60.0, 360.0, 225.0).contains_rect(proj.dest_rect)
            && dwm_mgr.active_count() == 0,
        "Spatial DWM thumbnail manager failed projection containment or cleanup",
    );

    // 12. DPI scale boundary sanitization + Round 3 flush outer + 4pt drawer gap + right-grouped 44pt top bar.
    let dpi_zero = DpiScale::from_dpi(0, 0);
    let dpi_huge = DpiScale::from_dpi(99_999, 99_999);
    let all_4_states_44 = [
        (true, true),
        (true, false),
        (false, true),
        (false, false),
    ]
    .iter()
    .all(|&(q, m)| {
        let h = StageLayout::effective_top_bar_height(q, m);
        let tb = TopBarLayout::compute_with_options(1440.0, h, q, m, true, false, false);
        let no_mode_or_col_dup = !tb.static_control_actions().iter().any(|(_, a)| {
            matches!(
                a,
                ChromeAction::SetColumns(_)
                    | ChromeAction::SetViewMode(_)
                    | ChromeAction::SelectUnifiedMode(_)
            )
        });
        let has_folder_utils = tb
            .static_control_actions()
            .iter()
            .any(|(_, a)| matches!(a, ChromeAction::OpenExplorer))
            && tb
                .static_control_actions()
                .iter()
                .any(|(_, a)| matches!(a, ChromeAction::OpenDownloads));
        let center_disjoint = match (tb.quota_rect, tb.marquee_rect) {
            (Some(qr), Some(mr)) => qr.max_x() <= mr.min_x() && !qr.overlaps_strictly(mr),
            _ => true,
        };
        let right_grouped = tb.utility_in_right_group
            && tb.left_rect.max_x() <= tb.right_group_rect.min_x()
            && tb.right_group_rect.contains_rect(tb.utility_rect)
            && tb.bounds.contains_rect(tb.right_group_rect);
        (h - 44.0).abs() < 1e-6
            && tb.quota_rect.is_some() == q
            && tb.marquee_rect.is_some() == m
            && no_mode_or_col_dup
            && has_folder_utils
            && center_disjoint
            && right_grouped
    });
    let l_one = primary_1080p_125.compute_logical_stage_layout_with_top_bar(
        false,
        StageLayout::effective_top_bar_height(true, true),
    );
    let l_phys = primary_1080p_125.compute_physical_stage_layout_with_top_bar(
        true,
        StageLayout::effective_top_bar_height(true, true),
    );
    let local_work = primary_1080p_125.local_logical_work_area();
    let expected_drawer_gap_px = (StageLayout::DRAWER_GAP * primary_1080p_125.dpi.factor()).floor();
    let phys_drawer_gap = l_phys.right_drawer.min_x() - l_phys.stage_slot.max_x();
    let zero_gap_ok = all_4_states_44
        && (StageLayout::COLUMN_GAP - 6.0).abs() < 1e-6
        && (StageLayout::DRAWER_GAP - 4.0).abs() < 1e-6
        && (l_one.top_bar.min_x() - 0.0).abs() < 1e-6
        && (l_one.top_bar.min_y() - 0.0).abs() < 1e-6
        && (l_one.top_bar.height - 44.0).abs() < 1e-6
        && (l_one.ribbon_scroll_bar.height - 44.0).abs() < 1e-6
        && (l_one.stage_slot.min_y() - l_one.top_bar.max_y()).abs() < 1e-6
        && (l_one.ribbon_scroll_bar.min_y() - l_one.stage_slot.max_y()).abs() < 1e-6
        && (l_one.stage_slot.height - (local_work.height - 88.0)).abs() < 1e-6
        && phys_drawer_gap >= expected_drawer_gap_px
        && (l_phys.stage_slot.min_y() - l_phys.top_bar.max_y()).abs() <= 1.0
        && app.bottom_rail.mode_buttons.len() == 4
        && app.bottom_rail.column_buttons.len() == 3;
    check(
        "dpi_sanitization_flush_outer_drawer_gap_and_right_grouped_44pt_top_bar",
        dpi_zero == DpiScale::STANDARD
            && dpi_huge.dpi_x == 768
            && StageLayout::MIN_RIBBON_COLUMN_WIDTH == 240.0
            && zero_gap_ok,
        "DPI sanitization, flush outer + 4pt drawer gap, or right-grouped 44pt 4-state top bar violated",
    );

    // 13. Round 3 INV-050: 6pt inter-column visual gutter across ALL 8 Windows DPIs (100%..300%) + focus ring.
    let all_8_dpis_gutter_ok = [100u32, 125, 150, 175, 200, 225, 250, 300]
        .iter()
        .all(|&pct| {
            let scale = pct as f64 / 100.0;
            let mon = WinMonitor::simulated(
                r"\\.\DISPLAY2",
                Rect::new(-(1920.0 * scale).round(), 0.0, (1920.0 * scale).round(), (1080.0 * scale).round()),
                (40.0 * scale).round(),
                pct,
                false,
            );
            let logical = mon.compute_logical_stage_layout(false);
            let min_phys_gap = (StageLayout::COLUMN_GAP * scale).floor();
            [2usize, 3].iter().all(|&cols| {
                let c_rects = StageLayout::ribbon_columns(logical.stage_slot, cols);
                if c_rects.len() != cols {
                    return false;
                }
                let phys_cols: Vec<(String, Rect)> = c_rects
                    .iter()
                    .enumerate()
                    .map(|(i, &r)| (format!("e-{}", i), mon.logical_to_physical(r)))
                    .collect();
                let gutter_ok = phys_cols
                    .windows(2)
                    .all(|p| p[1].1.min_x() - p[0].1.max_x() >= min_phys_gap);
                let (frames, divs) = BackdropColumnFrame::build_frames(
                    mon.work_area,
                    &phys_cols,
                    Some("e-0"),
                    &[],
                    scale,
                );
                let rings_disjoint = frames
                    .windows(2)
                    .all(|p| p[0].accent_ring_rect.max_x() <= p[1].accent_ring_rect.min_x());
                gutter_ok && rings_disjoint && frames.len() == cols && divs.len() == cols - 1
            })
        });
    check(
        "round3_6pt_mixed_dpi_physical_gutter_and_focus_rings",
        all_8_dpis_gutter_ok,
        "6pt inter-column physical gutter (< floor(6*scale)) or active focus ring overlap across 8 DPIs",
    );

    // 14. Round 3 INV-047: Persistent CapabilityStore (capabilities.json) 1-shot warm-fit + scale isolation.
    let caps_path = std::env::temp_dir().join(format!("stage-selftest-caps-{}.json", nonce));
    let j_warm1 = std::env::temp_dir().join(format!("stage-selftest-warm1-{}.json", nonce));
    let j_warm2 = std::env::temp_dir().join(format!("stage-selftest-warm2-{}.json", nonce));
    let fixed_vis = Rect::new(20.0, 20.0, 500.0, 420.0);
    let mk_warm_scene = |jpath: &std::path::PathBuf| {
        let mut w_ops = MockWin32Ops::default();
        let mut st = MockWindowState::new(8101, fixed_vis, win11_insets);
        st.style_probe = WindowStyleProbe::fixed_size_window();
        st.fixed_visible_size_px = Some((500.0, 420.0));
        w_ops.insert(st);
        let dw = DiscoveredWindow::simulated(
            8101,
            801,
            "WarmTool",
            "WarmTool Settings",
            "Win32Dlg",
            fixed_vis,
            win11_insets,
            primary_1080p_125.dpi,
            WindowStyleProbe::fixed_size_window(),
            false,
        );
        let mut w_app = StageApp::new(
            9999,
            LaunchConfig {
                theme: ThemeTone::Dusk,
                columns: 2,
                initial_mode: ViewMode::Stage,
                journal_path: jpath.clone(),
                capabilities_path: Some(caps_path.clone()),
                agents_config_path: None,
                quotas_dir: None,
            },
            w_ops,
        );
        w_app.set_monitors(vec![primary_1080p_125.clone()]);
        w_app.refresh_windows(&[dw], Some(8101), 1_700_000_500.0);
        w_app
    };
    let mut warm_app1 = mk_warm_scene(&j_warm1);
    let _ = warm_app1.sync_stage_tiling(None);
    let _ = warm_app1.tiler.restore_all_borrowed();
    let caps_saved = caps_path.exists();

    let mut warm_app2 = mk_warm_scene(&j_warm2);
    let warm_res = warm_app2.sync_stage_tiling(None).unwrap();
    let one_shot_moves = warm_app2.tiler.ops.windows[&8101].move_count;
    let warm_hit = !warm_res.warm_hit_entities.is_empty();
    let _ = warm_app2.tiler.restore_all_borrowed();
    let _ = std::fs::remove_file(&caps_path);
    let _ = std::fs::remove_file(&j_warm1);
    let _ = std::fs::remove_file(&j_warm2);
    check(
        "round3_persistent_capability_store_1shot_warm_fit",
        caps_saved && warm_hit && one_shot_moves == 1,
        "Persistent CapabilityStore failed to save or achieve 1-shot warm-fit (zero bounce on restart)",
    );

    // 15. Round 3 INV-048: Minimized (IsIconic -32000) stranger window borrow-and-return bijection.
    let j_min = std::env::temp_dir().join(format!("stage-selftest-min-{}.json", nonce));
    let normal_vis = Rect::new(180.0, 120.0, 900.0, 640.0);
    let mut min_ops = MockWin32Ops::default();
    let min_state = MockWindowState::new_minimized(8201, normal_vis, win11_insets);
    let expected_normal_outer = min_state.normal_outer_rect.unwrap();
    min_ops.insert(min_state);
    let mut min_dw = DiscoveredWindow::simulated(
        8201,
        820,
        "MiniApp",
        "MiniApp Doc",
        "Win32App",
        Rect::new(-32_000.0, -32_000.0, 160.0, 28.0),
        DwmBorderInsets::ZERO,
        mon_100.dpi,
        WindowStyleProbe::standard_resizable(),
        false,
    );
    min_dw.is_minimized = true;
    let mut min_app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 1,
            initial_mode: ViewMode::Stage,
            journal_path: j_min.clone(),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        },
        min_ops,
    );
    min_app.set_monitors(vec![mon_100.clone()]);
    min_app.refresh_windows(&[min_dw], None, 1_700_000_600.0);
    let _ = min_app.sync_stage_tiling(None);
    let min_eid = min_app.entities[0].id.clone();
    let j_entry_ok = min_app
        .tiler
        .journal
        .get(&min_eid)
        .map(|e| e.was_minimized == Some(true) && e.bounds() == expected_normal_outer)
        .unwrap_or(false);
    let restored_n = min_app.tiler.restore_all_borrowed();
    let restored_ok = restored_n == 1
        && min_app.tiler.ops.is_iconic(8201)
        && min_app.tiler.ops.get_window_rect(8201) == Some(expected_normal_outer);
    let _ = std::fs::remove_file(&j_min);
    check(
        "round3_minimized_iconic_32000_borrow_return_bijection",
        j_entry_ok && restored_ok,
        "Minimized IsIconic window recorded -32000 or failed was_minimized borrow-and-return bijection",
    );

    // 16. Round 3 INV-051: External-launch auto-adoption & displaced window sinking behind backdrop.
    let j_adopt = std::env::temp_dir().join(format!("stage-selftest-adopt-{}.json", nonce));
    let mut a_ops = MockWin32Ops::default();
    let v_a = Rect::new(40.0, 60.0, 900.0, 700.0);
    let v_b = Rect::new(500.0, 80.0, 760.0, 640.0);
    a_ops.insert(MockWindowState::new(8301, v_a, win11_insets));
    a_ops.insert(MockWindowState::new(8302, v_b, win11_insets));
    let d_a = DiscoveredWindow::simulated(
        8301, 831, "DeepSeek", "DeepSeek", "Chrome_WidgetWin_1", v_a, win11_insets, mon_100.dpi, WindowStyleProbe::standard_resizable(), false,
    );
    let d_b = DiscoveredWindow::simulated(
        8302, 832, "SystemSettings", "Settings", "ApplicationFrameWindow", v_b, win11_insets, mon_100.dpi, WindowStyleProbe::standard_resizable(), false,
    );
    let mut a_app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 1,
            initial_mode: ViewMode::Stage,
            journal_path: j_adopt.clone(),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        },
        a_ops,
    );
    a_app.set_monitors(vec![mon_100.clone()]);
    a_app.shelf_open = true;
    a_app.refresh_windows(&[d_a.clone()], Some(8301), 100.0);
    let _ = a_app.sync_stage_tiling(Some(8888));
    // User launches Settings externally at t = 105.0 -> guardian emits AdoptExternalWindow!
    let phys_1col = mon_100.compute_physical_stage_layout(true);
    let adopt_act = a_app.guardian.process_event_with_adoption(
        WinEvent { kind: WinEventKind::Foreground, hwnd: 8302, pid: 832 },
        Some(v_b),
        Some(mon_100.work_area),
        Some(phys_1col.stage_slot),
        Some(WindowStyleProbe::standard_resizable()),
        None,
        true,
        105.0,
    );
    let adopted = a_app.adopt_external_window(
        8302,
        832,
        None,
        Some(&[d_a, d_b]),
        Some(8888),
        105.0,
    );
    let b_vis = a_app.tiler.ops.get_dwm_extended_frame_bounds(8302).unwrap_or(Rect::ZERO);
    let adopt_ok = matches!(adopt_act, WinEventAction::AdoptExternalWindow { hwnd: 8302, .. })
        && adopted.is_some()
        && phys_1col.stage_slot.contains_rect(b_vis)
        && !b_vis.overlaps_strictly(phys_1col.right_drawer)
        && a_app.tiler.ops.sunk_hwnds.contains(&8301);
    let _ = a_app.tiler.restore_all_borrowed();
    let _ = std::fs::remove_file(&j_adopt);
    check(
        "round3_external_launch_auto_adoption_and_displaced_sink",
        adopt_ok,
        "External newly launched app was not auto-adopted inside stage_slot or failed to sink displaced app behind backdrop",
    );

    // 17. Round 4: 44pt top/bottom symmetry (exact integer px across all 8 DPIs) + always-visible bottom rail.
    let sym_8dpi_ok = [100u32, 125, 150, 175, 200, 225, 250, 300]
        .iter()
        .all(|&pct| {
            let scale = pct as f64 / 100.0;
            let expected_px = 44.0 * scale;
            let mon = WinMonitor::simulated(
                r"\\.\DISPLAY1",
                Rect::new(0.0, 0.0, (1920.0 * scale).round(), (1080.0 * scale).round()),
                (40.0 * scale).round(),
                pct,
                true,
            );
            let pl = mon.compute_physical_stage_layout(false);
            let sp = spatial_window_rect(mon.work_area, &pl);
            (expected_px - expected_px.round()).abs() < 1e-12
                && (pl.top_bar.height - expected_px).abs() < 1e-6
                && (pl.ribbon_scroll_bar.height - expected_px).abs() < 1e-6
                && !sp.overlaps_strictly(pl.top_bar)
                && !sp.overlaps_strictly(pl.ribbon_scroll_bar)
                && (sp.min_y() - pl.top_bar.max_y()).abs() <= 1.0
                && (sp.max_y() - pl.ribbon_scroll_bar.min_y()).abs() <= 1.0
        })
        && top_bar_visible_in_mode(ViewMode::Spatial)
        && top_bar_visible_in_mode(ViewMode::Stage)
        && bottom_rail_visible_in_mode(ViewMode::Spatial)
        && bottom_rail_visible_in_mode(ViewMode::Stage);
    check(
        "round4_44pt_top_bottom_symmetry_8_dpis_and_always_visible_rail",
        sym_8dpi_ok,
        "44pt top/bottom physical symmetry across 8 DPIs or Spatial non-overlap violated",
    );

    // 18. Round 4: Liquid Glass WCAG 2.1 AA/AAA Dusk & Dawn palette exact RGB & contrast verification.
    let dusk = WinPalette::for_tone(ThemeTone::Dusk);
    let dawn = WinPalette::for_tone(ThemeTone::Gallery);
    let palette_ok = dusk.canvas_top == Rgba::from_hex(0x0B0D13)
        && dusk.panel_bg == Rgba::from_hex(0x14161F)
        && dusk.card_bg == Rgba::from_hex(0x1A1D27)
        && dusk.card_elevated_bg == Rgba::from_hex(0x20232E)
        && dusk.text_primary == Rgba::from_hex(0xF7F6F3)
        && dusk.text_secondary == Rgba::from_hex(0xBEC2CE)
        && dusk.text_muted == Rgba::from_hex(0x9197A6)
        && dusk.accent == Rgba::from_hex(0xECC182)
        && dusk.on_accent == Rgba::from_hex(0x110F0C)
        && dusk.live_green == Rgba::from_hex(0x49DA91)
        && dusk.urgent_amber == Rgba::from_hex(0xF9B04D)
        && dusk.danger_red == Rgba::from_hex(0xFA716B)
        && dusk.ribbon_select_tint == Rgba::from_hex(0x60CDFF)
        && dusk.ribbon_pin_tint == Rgba::from_hex(0xFCBF4B)
        && dawn.canvas_top == Rgba::from_hex(0xF8F6F2)
        && dawn.panel_bg == Rgba::from_hex(0xFCFBFA)
        && dawn.card_bg == Rgba::from_hex(0xFFFDFB)
        && dawn.card_elevated_bg == Rgba::from_hex(0xFFFFFE)
        && dawn.text_primary == Rgba::from_hex(0x191A1F)
        && dawn.text_secondary == Rgba::from_hex(0x4F5057)
        && dawn.text_muted == Rgba::from_hex(0x66676E)
        && dawn.accent == Rgba::from_hex(0x935412)
        && dawn.on_accent == Rgba::from_hex(0xFFFEFC)
        && dawn.live_green == Rgba::from_hex(0x0F733D)
        && dawn.urgent_amber == Rgba::from_hex(0x975102)
        && dawn.danger_red == Rgba::from_hex(0xBC2624)
        && dawn.ribbon_select_tint == Rgba::from_hex(0x0C60BE)
        && dawn.ribbon_pin_tint == Rgba::from_hex(0x955203)
        && dusk.text_primary.contrast_ratio(dusk.card_elevated_bg) >= 7.0
        && dusk.text_muted.contrast_ratio(dusk.card_elevated_bg) >= 4.5
        && dusk.accent.contrast_ratio(dusk.on_accent) >= 7.0
        && dawn.text_primary.contrast_ratio(dawn.panel_bg) >= 7.0
        && dawn.text_muted.contrast_ratio(dawn.panel_bg) >= 4.5
        && dawn.accent.contrast_ratio(dawn.on_accent) >= 4.5;
    check(
        "round4_liquid_glass_wcag_palette_dusk_and_dawn",
        palette_ok,
        "Liquid Glass WCAG 2.1 AA/AAA palette RGB tokens or contrast ratios failed",
    );

    // 19. Round 4: Widened monotonic BottomRailPartition + unified [⊞|1|2|3] mode bijection + [Explorer|Downloads].
    let rail_mono_ok = {
        let p_no_scroll = BottomRailPartition::compute(1440.0, false, 0, false, false);
        let p_1000 = BottomRailPartition::compute(1000.0, true, 6, true, true);
        let p_1440 = BottomRailPartition::compute(1440.0, true, 6, true, true);
        !p_no_scroll.show_slider_track
            && p_no_scroll.slider_width == 0.0
            && p_1000.app_track_width >= 550.0
            && p_1440.app_track_width >= p_1000.app_track_width
    };
    app.handle_action(ChromeAction::SelectUnifiedMode(UnifiedMode::Stage(3)), 1_700_000_700.0);
    let in_stage3 = app.unified_mode() == UnifiedMode::Stage(3) && app.desired_columns == 3;
    app.handle_action(ChromeAction::SelectUnifiedMode(UnifiedMode::Spatial), 1_700_000_701.0);
    let in_spatial_kept_3 =
        app.unified_mode() == UnifiedMode::Spatial && app.desired_columns == 3;
    app.handle_action(ChromeAction::SelectUnifiedMode(UnifiedMode::Stage(2)), 1_700_000_702.0);
    let jumped_stage2 = app.unified_mode() == UnifiedMode::Stage(2) && app.desired_columns == 2;
    app.handle_action(ChromeAction::OpenExplorer, 1_700_000_703.0);
    app.handle_action(ChromeAction::OpenDownloads, 1_700_000_704.0);
    let utils_ok = app.tiler.ops.explorer_opens == 1 && app.tiler.ops.downloads_opens == 1;
    check(
        "round4_unified_mode_bijection_monotonic_rail_and_folder_utilities",
        rail_mono_ok && in_stage3 && in_spatial_kept_3 && jumped_stage2 && utils_ok,
        "Unified 4-state mode bijection, widened monotonic BottomRailPartition, or Explorer/Downloads utility failed",
    );

    // 20. Round 4: BUG-101 reconciled_with_live_window_size self-heal & safe QuitEntity (with own-PID guard).
    let mut qq_caps = WindowCapabilities::new();
    qq_caps.fixed_w = Some(320.0);
    qq_caps.fixed_h = Some(448.0);
    qq_caps.resizable_w = false;
    qq_caps.resizable_h = false;
    let mut calc_caps = WindowCapabilities::new();
    calc_caps.fixed_w = Some(230.0);
    calc_caps.fixed_h = Some(408.0);
    calc_caps.resizable_w = false;
    calc_caps.resizable_h = false;
    let mut sys_caps = WindowCapabilities::new();
    sys_caps.min_w = Some(740.0);
    let bug101_ok = qq_caps.reconciled_with_live_window_size(820.0, 580.0) == WindowCapabilities::new()
        && calc_caps.reconciled_with_live_window_size(230.0, 408.0) == calc_caps
        && sys_caps.reconciled_with_live_window_size(860.0, 620.0) == sys_caps;

    let j_quit = std::env::temp_dir().join(format!("stage-selftest-quit-{}.json", nonce));
    let mut q_ops = MockWin32Ops::default();
    let qv = Rect::new(80.0, 80.0, 800.0, 600.0);
    q_ops.insert(MockWindowState::new(8401, qv, win11_insets));
    q_ops.insert(MockWindowState::new(8402, qv, win11_insets));
    let dq_ext = DiscoveredWindow::simulated(
        8401, 841, "Notepad", "Notes", "Notepad", qv, win11_insets, mon_100.dpi, WindowStyleProbe::standard_resizable(), false,
    );
    let mut q_app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 1,
            initial_mode: ViewMode::Stage,
            journal_path: j_quit.clone(),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        },
        q_ops,
    );
    q_app.set_monitors(vec![mon_100.clone()]);
    q_app.refresh_windows(&[dq_ext], Some(8401), 200.0);
    let _ = q_app.sync_stage_tiling(None);
    let ext_eid = q_app.entities[0].id.clone();
    // Own-PID guard test: direct call with self_pid MUST refuse!
    let self_pid_refused = !q_app.tiler.quit_entity_window("own", 9999, 9999, 8402)
        && q_app.tiler.ops.is_window(8402);
    q_app.handle_action(ChromeAction::QuitEntity(ext_eid.clone()), 201.0);
    let quit_ok = self_pid_refused
        && !q_app.tiler.journal.contains(&ext_eid)
        && q_app.tiler.ops.closed_hwnds.contains(&8401)
        && !q_app.tiler.ops.is_window(8401);
    let _ = std::fs::remove_file(&j_quit);
    check(
        "round4_bug101_self_heal_and_safe_quit_entity",
        bug101_ok && quit_ok,
        "BUG-101 capability reconciliation or safe QuitEntity (own-PID guard + journal pop + WM_CLOSE) failed",
    );

    let _ = std::fs::remove_file(&journal_path);
    SelfTestReport { passed, failed }
}

/// Runs deterministic micro-benchmarks for `Stage.exe --bench` measuring stranger-app adaptive
/// tiling, universal `quotas.d` fuzzy JSON parsing/matching, 100-app noisy marquee fairness, and
/// mixed-DPI virtual desktop geometry.
pub fn run_benchmarks() -> BenchReport {
    let mut entries = Vec::with_capacity(4);
    let insets = DwmBorderInsets {
        left: 7.0,
        top: 0.0,
        right: 7.0,
        bottom: 7.0,
    };

    // Bench 1: Adaptive stranger-app tiling + zero-oscillation steady state across 5 archetypes.
    {
        let iters = 500usize;
        let mon = WinMonitor::simulated(
            r"\\.\DISPLAY1",
            Rect::new(0.0, 0.0, 2560.0, 1440.0),
            48.0,
            125,
            true,
        );
        let jpath = std::env::temp_dir().join("stage-win-bench-tile.json");
        let mut ops = MockWin32Ops::default();
        let mut wins = Vec::new();

        // 1) Frameless Electron, 2) Fixed-size Settings, 3) 16:9 Aspect Player,
        // 4) 8x16 Grid Terminal, 5) UIPI Admin
        let mut s1 = MockWindowState::new(7001, Rect::new(10.0, 10.0, 900.0, 700.0), insets);
        s1.style_probe = WindowStyleProbe::frameless_resizable();
        let mut s2 = MockWindowState::new(7002, Rect::new(20.0, 20.0, 500.0, 400.0), insets);
        s2.style_probe = WindowStyleProbe::fixed_size_window();
        s2.fixed_visible_size_px = Some((500.0, 400.0));
        let mut s3 = MockWindowState::new(7003, Rect::new(30.0, 30.0, 800.0, 450.0), insets);
        s3.aspect_ratio = Some(16.0 / 9.0);
        let mut s4 = MockWindowState::new(7004, Rect::new(40.0, 40.0, 640.0, 480.0), insets);
        s4.grid_step_px = Some((8.0, 16.0));
        let mut s5 = MockWindowState::new(7005, Rect::new(50.0, 50.0, 700.0, 500.0), insets);
        s5.is_elevated = true;

        wins.push(DiscoveredWindow::simulated(
            7001, 1, "Obsidian", "Vault", "Chrome_WidgetWin_1", s1.visible_rect(), insets, mon.dpi, s1.style_probe, false,
        ));
        wins.push(DiscoveredWindow::simulated(
            7002, 2, "SettingsTool", "Settings", "Win32Dlg", s2.visible_rect(), insets, mon.dpi, s2.style_probe, false,
        ));
        wins.push(DiscoveredWindow::simulated(
            7003, 3, "VlcPlayer", "Clip.mkv", "Qt6QWindowIcon", s3.visible_rect(), insets, mon.dpi, s3.style_probe, false,
        ));
        wins.push(DiscoveredWindow::simulated(
            7004, 4, "WindowsTerminal", "PowerShell", "CASCADIA_HOSTING_WINDOW_CLASS", s4.visible_rect(), insets, mon.dpi, s4.style_probe, false,
        ));
        wins.push(DiscoveredWindow::simulated(
            7005, 5, "Regedit", "Registry Editor", "RegEdit_RegEdit", s5.visible_rect(), insets, mon.dpi, s5.style_probe, true,
        ));
        for s in [s1, s2, s3, s4, s5] {
            ops.insert(s);
        }

        let mut app = StageApp::new(
            9999,
            LaunchConfig {
                theme: ThemeTone::Dusk,
                columns: 3,
                initial_mode: ViewMode::Stage,
                journal_path: jpath.clone(),
                capabilities_path: None,
                agents_config_path: None,
                quotas_dir: None,
            },
            ops,
        );
        app.set_monitors(vec![mon]);
        app.refresh_windows(&wins, Some(7001), 100.0);
        // Settle once, then measure steady-state adaptive tiling cycles.
        let _ = app.sync_stage_tiling(None);
        let _ = app.sync_stage_tiling(None);
        let moves_before: usize = app.tiler.ops.windows.values().map(|w| w.move_count).sum();

        let t0 = Instant::now();
        for _ in 0..iters {
            let _ = app.sync_stage_tiling(None);
        }
        let elapsed = t0.elapsed();
        let moves_after: usize = app.tiler.ops.windows.values().map(|w| w.move_count).sum();
        let _ = app.tiler.restore_all_borrowed();
        let _ = std::fs::remove_file(&jpath);

        let total_ms = elapsed.as_secs_f64() * 1000.0;
        let us_per_op = (total_ms * 1000.0) / (iters as f64);
        entries.push(BenchEntry {
            name: "adaptive_stranger_tiling_5_archetypes".to_string(),
            iterations: iters,
            total_ms,
            us_per_op,
            ops_per_sec: (iters as f64) / elapsed.as_secs_f64().max(1e-9),
            detail: format!("steady_state_extra_moves={}", moves_after - moves_before),
        });
    }

    // Bench 2: Universal fuzzy quotas.d JSON parsing + non-colliding stranger-app matching.
    {
        let iters = 1_000usize;
        let payload = br#"{
            "provider": "windsurf",
            "name": "Windsurf AI",
            "used": 350,
            "limit": 1000,
            "tok_s": 82.4,
            "matchAliases": ["windsurf", "codeium"],
            "processNames": ["Windsurf"]
        }"#;
        let query = QuotaEntityQuery {
            bundle_id: Some("com.codeium.windsurf"),
            process_name: Some("Windsurf"),
            app_name: "Windsurf",
            window_title: Some("Windsurf — main.rs"),
            bound_provider: None,
        };
        let mut matched_total = 0usize;
        let t0 = Instant::now();
        for i in 0..iters {
            let bundle = parse_universal_quota_json(payload, Some(1_700_000_000.0 + i as f64), "windsurf.json");
            matched_total += match_entity_to_quota(&query, &bundle.accounts).len();
        }
        let elapsed = t0.elapsed();
        let total_ms = elapsed.as_secs_f64() * 1000.0;
        entries.push(BenchEntry {
            name: "universal_quota_fuzzy_parse_and_match".to_string(),
            iterations: iters,
            total_ms,
            us_per_op: (total_ms * 1000.0) / (iters as f64),
            ops_per_sec: (iters as f64) / elapsed.as_secs_f64().max(1e-9),
            detail: format!("matched={}", matched_total),
        });
    }

    // Bench 3: Noisy 100-app marquee fairness ingestion + ticker + 60fps frame math.
    {
        let iters = 400usize;
        let mut feed = UniversalActivityFeed::new();
        let mut signals: Vec<UniversalAppSignal> = (0..100)
            .map(|i| UniversalAppSignal {
                entity_id: format!("app-stranger-{:03}", i),
                app_name: format!("Stranger{:03}", i),
                window_title: format!("Doc {}", i),
                badge_label: None,
                progress_pct: None,
                is_busy: false,
                is_streaming: false,
                unread_count: 0,
                last_turn_id: None,
                last_turn_role: None,
                last_assistant_preview: String::new(),
                session_updated_at: 1000.0,
            })
            .collect();
        feed.ingest(&signals, 1000.0);

        let mut emitted = 0usize;
        let t0 = Instant::now();
        for i in 0..iters {
            signals[0].window_title = format!("Compiling {}%", i % 100);
            signals[i % 100].unread_count = (i % 7) + 1;
            let now = 1001.0 + (i as f64) * 0.5;
            feed.ingest(&signals, now);
            let items = feed.ticker_items(&signals, now, 12);
            let frame = compute_marquee_frame(2560.0, 1480.0, 64.0, (i as f64) * 0.016, 42.0);
            if frame.should_scroll {
                emitted += items.len();
            }
        }
        let elapsed = t0.elapsed();
        let total_ms = elapsed.as_secs_f64() * 1000.0;
        entries.push(BenchEntry {
            name: "noisy_100_app_marquee_fairness_60fps".to_string(),
            iterations: iters,
            total_ms,
            us_per_op: (total_ms * 1000.0) / (iters as f64),
            ops_per_sec: (iters as f64) / elapsed.as_secs_f64().max(1e-9),
            detail: format!("ticker_items_emitted={}", emitted),
        });
    }

    // Bench 4: Mixed-DPI negative-origin virtual desktop layout + DWM inset round-trip.
    {
        let iters = 10_000usize;
        let mon = WinMonitor::simulated(
            r"\\.\DISPLAY2",
            Rect::new(-3840.0, -1440.0, 3840.0, 2160.0),
            72.0,
            200,
            false,
        );
        let mut acc = 0.0f64;
        let t0 = Instant::now();
        for i in 0..iters {
            let layout = mon.compute_physical_stage_layout((i & 1) == 0);
            let out = insets.compensate_target(layout.stage_slot);
            acc += insets.visible_from_outer(out).width;
        }
        let elapsed = t0.elapsed();
        let total_ms = elapsed.as_secs_f64() * 1000.0;
        entries.push(BenchEntry {
            name: "mixed_dpi_virtual_desktop_and_dwm_insets".to_string(),
            iterations: iters,
            total_ms,
            us_per_op: (total_ms * 1000.0) / (iters as f64),
            ops_per_sec: (iters as f64) / elapsed.as_secs_f64().max(1e-9),
            detail: format!("checksum={:.0}", acc.rem_euclid(100_000.0)),
        });
    }

    // Bench 5: Warm-cache 1-shot stranger fit + zero-waste DeferWindowPos skip & neighbor pre-warm.
    {
        let iters = 1_000usize;
        let mon = WinMonitor::simulated(
            r"\\.\DISPLAY1",
            Rect::new(0.0, 0.0, 2560.0, 1440.0),
            48.0,
            150,
            true,
        );
        let jpath = std::env::temp_dir().join("stage-win-bench-warm.json");
        let cpath = std::env::temp_dir().join("stage-win-bench-warm-caps.json");
        let mut ops = MockWin32Ops::default();
        let mut wins = Vec::new();
        for i in 0..5u64 {
            let hwnd = 7500 + i;
            let vis = Rect::new(40.0 + i as f64 * 20.0, 40.0, 640.0, 480.0);
            let mut st = MockWindowState::new(hwnd, vis, insets);
            if i == 0 {
                st.style_probe = WindowStyleProbe::fixed_size_window();
                st.fixed_visible_size_px = Some((640.0, 480.0));
            }
            wins.push(DiscoveredWindow::simulated(
                hwnd,
                500 + i as u32,
                &format!("WarmApp{}", i),
                &format!("Doc {}", i),
                "Win32App",
                vis,
                insets,
                mon.dpi,
                st.style_probe,
                false,
            ));
            ops.insert(st);
        }
        let mut app = StageApp::new(
            9999,
            LaunchConfig {
                theme: ThemeTone::Dusk,
                columns: 2,
                initial_mode: ViewMode::Stage,
                journal_path: jpath.clone(),
                capabilities_path: Some(cpath.clone()),
                agents_config_path: None,
                quotas_dir: None,
            },
            ops,
        );
        app.set_monitors(vec![mon]);
        app.refresh_windows(&wins, Some(7500), 100.0);
        let _ = app.sync_stage_tiling(Some(8888));
        let batches_before = app.tiler.ops.batch_count;
        let mut prewarm_hits = 0usize;
        let t0 = Instant::now();
        for _ in 0..iters {
            if let Some(res) = app.sync_stage_tiling(Some(8888)) {
                prewarm_hits += res.prewarmed_neighbor_ids.len();
            }
        }
        let elapsed = t0.elapsed();
        let extra_batches = app.tiler.ops.batch_count - batches_before;
        let _ = app.tiler.restore_all_borrowed();
        let _ = std::fs::remove_file(&jpath);
        let _ = std::fs::remove_file(&cpath);

        let total_ms = elapsed.as_secs_f64() * 1000.0;
        entries.push(BenchEntry {
            name: "warm_cache_zero_waste_defer_pos_and_prewarm".to_string(),
            iterations: iters,
            total_ms,
            us_per_op: (total_ms * 1000.0) / (iters as f64),
            ops_per_sec: (iters as f64) / elapsed.as_secs_f64().max(1e-9),
            detail: format!("extra_defer_batches={}, prewarmed={}", extra_batches, prewarm_hits),
        });
    }

    BenchReport { entries }
}
