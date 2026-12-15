//! Comprehensive host-runnable unit & property-based tests for `stage-win` (`windows-app`).
//!
//! Verifies Per-Monitor V2 DPI math, multi-monitor negative-origin layouts, DWM invisible
//! shadow-border compensation, universal Win32/UWP/Electron/elevated window filtering,
//! atomic 1/2/3-col tiling with min-width learning & auto-degradation, popup clamping,
//! WinEventHook Z-order/clamp guardian, crash-safe borrow-and-return journal recovery,
//! 40pt bottom rail drag/pin, clipboard shelf concealed filtering, DWM live thumbnails,
//! Dusk/Dawn theme parity, and quotas.d ambient marquee integration.

use std::collections::{HashMap, HashSet};
use std::time::{SystemTime, UNIX_EPOCH};

use macstage_core::capability::{
    CapabilityCacheKey, CapabilityStore, SlotReservationReason, WindowCapabilities, WindowClass,
    WindowRole,
};
use macstage_core::feed::SystemNotificationItem;
use macstage_core::journal::JournalEntry;
use macstage_core::layout::{
    BackdropTransitionAction, BottomRailPartition, DwmBorderInsets, StageLayout,
};
use macstage_core::model::{CropRoi, Point, Rect, Size, ThemeTone, ViewMode};
use macstage_core::ribbon::RibbonStrip;

use stage_win::app::{discover_windows_quota_dirs, LaunchConfig, StageApp};
use stage_win::engine::tiler::{
    DeferPosRole, DeferZOrder, MockWin32Ops, MockWindowState, StageTiler, Win32WindowOps, WinEvent,
    WinEventAction, WinEventGuardian, WinEventKind,
};
use stage_win::platform::dpi::DpiScale;
use stage_win::platform::monitors::{
    friendly_display_name, monitor_for_rect, next_stage_monitor, resolve_stage_monitor,
    stable_display_id, WinMonitor,
};
use stage_win::platform::windows::{
    canonical_bundle_id, classify_discovered_windows, classify_runtime_kind,
    classify_win32_window_class, process_stem_from_path, should_manage_window,
    windows_to_running_apps, DiscoveredWindow, WindowRuntimeKind, WindowStyleProbe,
};
use stage_win::selftest::{run_benchmarks, run_self_test};
use stage_win::ui::chrome::{
    bottom_rail_visible_in_mode, spatial_window_rect, top_bar_visible_in_mode, BackdropColumnFrame,
    BottomRailState, ChromeAction, ChromePanelKind, ClipboardShelf, HotkeyId, MarqueeState,
    NotificationPopoverLayout, ShelfItemKind, TopBarLayout, UnifiedMode, MAX_SHELF_HISTORY,
    NON_ACTIVATING_PANEL_EX_STYLE,
};
use stage_win::ui::spatial::{
    compute_spatial_grid, compute_thumbnail_projection, hit_test_card, DwmThumbnailBackend,
    DwmThumbnailManager, SpatialGridConfig, ThumbnailProjection,
};
use stage_win::ui::theme::{Rgba, WinPalette};

/// Deterministic SplitMix64 PRNG for zero-dependency property-based tests.
struct Prng(u64);

impl Prng {
    fn new(seed: u64) -> Self {
        Self(seed)
    }

    fn next_u64(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }

    fn range_f64(&mut self, lo: f64, hi: f64) -> f64 {
        let u = (self.next_u64() >> 11) as f64 / ((1u64 << 53) as f64);
        lo + u * (hi - lo)
    }

    fn range_usize(&mut self, lo: usize, hi_inclusive: usize) -> usize {
        lo + (self.next_u64() as usize) % (hi_inclusive - lo + 1)
    }
}

fn temp_journal(tag: &str) -> std::path::PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    std::env::temp_dir().join(format!("stage-win-test-{}-{}.json", tag, nanos))
}

fn make_discovered(
    hwnd: u64,
    pid: u32,
    exe: &str,
    title: &str,
    class_name: &str,
    vis: Rect,
    insets: DwmBorderInsets,
    dpi: DpiScale,
) -> DiscoveredWindow {
    let style = WindowStyleProbe::standard_resizable();
    DiscoveredWindow {
        app_display_name: None,
        hwnd,
        pid,
        title: title.to_string(),
        class_name: class_name.to_string(),
        process_path: format!(r"C:\Program Files\{}\{}.exe", exe, exe),
        process_name: exe.to_string(),
        bundle_id: canonical_bundle_id(exe, title),
        outer_rect: insets.compensate_target(vis),
        visible_rect: vis,
        dwm_insets: insets,
        is_cloaked: false,
        is_visible: true,
        is_minimized: false,
        is_maximized: false,
        is_tool_window: false,
        is_app_window: true,
        is_topmost: false,
        is_elevated: false,
        has_owner: false,
        owner_hwnd: None,
        style_probe: style,
        uwp_has_core_window: true,
        uwp_child_pid: None,
        runtime_kind: classify_runtime_kind(class_name, exe, false),
        dpi,
    }
}

// ============================================================================
// 1. Per-Monitor V2 DPI & Mixed-DPI Multi-Monitor Geometry Properties
// ============================================================================

#[test]
fn prop_dpi_scaling_and_negative_origin_containment() {
    let mut rng = Prng::new(0xD91_5CA1E);
    let dpi_presets = [100u32, 125, 150, 175, 200, 225, 250];

    for case in 0..300 {
        let dpi_pct = dpi_presets[rng.range_usize(0, dpi_presets.len() - 1)];
        let scale = (dpi_pct as f64) / 100.0;
        let logical_w = rng.range_f64(900.0, 2560.0).round();
        let logical_h = rng.range_f64(600.0, 1600.0).round();
        let phys_w = (logical_w * scale).round();
        let phys_h = (logical_h * scale).round();
        let origin_x = rng.range_f64(-5120.0, 5120.0).round();
        let origin_y = rng.range_f64(-2160.0, 2160.0).round();
        let taskbar = (40.0 * scale).round();

        let mon = WinMonitor::simulated(
            format!(r"\\.\DISPLAY{}", (case % 4) + 1),
            Rect::new(origin_x, origin_y, phys_w, phys_h),
            taskbar,
            dpi_pct,
            case % 3 == 0,
        );
        let has_drawer = case % 2 == 0;
        let phys_layout = mon.compute_physical_stage_layout(has_drawer);

        // Allow 1px rounding tolerance at monitor boundary for fractional scales (125%, 175%).
        let work_tol = Rect::new(
            mon.work_area.x - 1.0,
            mon.work_area.y - 1.0,
            mon.work_area.width + 2.0,
            mon.work_area.height + 2.0,
        );
        assert!(
            work_tol.contains_rect(phys_layout.top_bar),
            "case {} top_bar {:?} escaped work_area {:?}",
            case,
            phys_layout.top_bar,
            mon.work_area
        );
        assert!(
            work_tol.contains_rect(phys_layout.stage_slot),
            "case {} stage_slot {:?} escaped work_area {:?}",
            case,
            phys_layout.stage_slot,
            mon.work_area
        );
        assert!(
            work_tol.contains_rect(phys_layout.ribbon_scroll_bar),
            "case {} bottom rail {:?} escaped work_area {:?}",
            case,
            phys_layout.ribbon_scroll_bar,
            mon.work_area
        );
        assert!(
            !phys_layout.top_bar.overlaps_strictly(phys_layout.stage_slot),
            "case {} top bar overlapped stage slot",
            case
        );
        assert!(
            !phys_layout
                .stage_slot
                .overlaps_strictly(phys_layout.ribbon_scroll_bar),
            "case {} stage slot overlapped bottom rail",
            case
        );
        if has_drawer {
            assert!(
                !phys_layout
                    .stage_slot
                    .overlaps_strictly(phys_layout.right_drawer),
                "case {} stage slot overlapped right drawer",
                case
            );
        }

        // Round-trip local logical -> virtual physical -> local logical within 1 DIP.
        let local_sample = Rect::new(24.0, 120.0, 400.0, 300.0);
        let phys = mon.logical_to_physical(local_sample);
        let back = mon.physical_to_logical(phys);
        assert!((back.x - local_sample.x).abs() <= 1.0);
        assert!((back.y - local_sample.y).abs() <= 1.0);
        assert!((back.width - local_sample.width).abs() <= 1.0);
        assert!((back.height - local_sample.height).abs() <= 1.0);
    }
}

#[test]
fn unit_dpi_sanitization_and_monitor_resolution() {
    assert_eq!(DpiScale::from_dpi(0, 0), DpiScale::STANDARD);
    assert_eq!(DpiScale::from_dpi(10, 10).dpi_x, 48);
    assert_eq!(DpiScale::from_dpi(5000, 5000).dpi_x, 768);
    assert_eq!(DpiScale::from_percent(150).dpi_x, 144);
    assert_eq!(DpiScale::from_percent(200).percent(), 200);
    assert_eq!(friendly_display_name(r"\\.\DISPLAY2", 1), "Display 2");
    assert_ne!(
        stable_display_id(r"\\.\DISPLAY1"),
        stable_display_id(r"\\.\DISPLAY2")
    );

    let m1 = WinMonitor::simulated(r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 1920.0, 1080.0), 40.0, 100, true);
    let m2 = WinMonitor::simulated(r"\\.\DISPLAY2", Rect::new(-2560.0, 0.0, 2560.0, 1440.0), 48.0, 150, false);
    let mons = vec![m1.clone(), m2.clone()];

    // Preferred key wins over pinned & primary.
    let pref = resolve_stage_monitor(&mons, &m2.to_display_descriptor().persistence_key(), "", Some(m1.id), Some(m1.id), Some(m1.id));
    assert_eq!(pref.map(|m| m.id), Some(m2.id));

    // Cycling displays alternates cleanly.
    assert_eq!(next_stage_monitor(&mons, Some(m1.id)).map(|m| m.id), Some(m2.id));
    assert_eq!(next_stage_monitor(&mons, Some(m2.id)).map(|m| m.id), Some(m1.id));
    assert_eq!(next_stage_monitor(&[m1.clone()], Some(m1.id)), None);

    // Point-in-monitor resolution on negative secondary monitor.
    let found = monitor_for_rect(&mons, Rect::new(-1800.0, 200.0, 600.0, 400.0));
    assert_eq!(found.map(|m| m.id), Some(m2.id));
}

// ============================================================================
// 2. DWM Invisible Shadow-Border Compensation Properties
// ============================================================================

#[test]
fn prop_dwm_border_compensation_exact_inverse_and_zero_visual_overlap() {
    let mut rng = Prng::new(0xD00_B04D);

    for _ in 0..500 {
        let insets = DwmBorderInsets {
            left: rng.range_f64(0.0, 16.0).round(),
            top: rng.range_f64(0.0, 8.0).round(),
            right: rng.range_f64(0.0, 16.0).round(),
            bottom: rng.range_f64(0.0, 16.0).round(),
        };
        let slot = Rect::new(
            rng.range_f64(-3000.0, 3000.0).round(),
            rng.range_f64(-1000.0, 1000.0).round(),
            rng.range_f64(300.0, 1800.0).round(),
            rng.range_f64(240.0, 1200.0).round(),
        );
        let outer = insets.compensate_target(slot);
        let recovered = insets.visible_from_outer(outer);
        assert_eq!(recovered, slot);

        let extracted = DwmBorderInsets::from_outer_and_visible(outer, slot);
        assert_eq!(extracted, insets);
    }

    // Verify 3 adjacent columns compensated by 7px Win11 DWM shadows NEVER overlap visually!
    let slot = Rect::new(12.0, 124.0, 1896.0, 850.0);
    let cols = StageLayout::fit_ribbon_columns_zero_overlap(slot, &[0.0, 0.0, 0.0], 240.0).unwrap();
    let shadow = DwmBorderInsets {
        left: 7.0,
        top: 0.0,
        right: 7.0,
        bottom: 7.0,
    };
    let visible_after: Vec<Rect> = cols
        .iter()
        .map(|&c| shadow.visible_from_outer(shadow.compensate_target(c)))
        .collect();
    for pair in visible_after.windows(2) {
        assert!(pair[0].max_x() <= pair[1].min_x());
        assert_eq!(pair[0].width, pair[1].width);
    }
}

// ============================================================================
// 3. Universal Window Discovery & Filter Rules
// ============================================================================

#[test]
fn unit_window_discovery_filters_cloaked_shell_tiny_and_classifies_runtimes() {
    let dpi = DpiScale::from_percent(150);
    let insets = DwmBorderInsets { left: 7.0, top: 0.0, right: 7.0, bottom: 7.0 };

    let good_electron = make_discovered(1, 100, "Claude", "Claude", "Chrome_WidgetWin_1", Rect::new(0.0, 0.0, 1200.0, 800.0), insets, dpi);
    let mut cloaked_other_desktop = good_electron.clone();
    cloaked_other_desktop.hwnd = 2;
    cloaked_other_desktop.is_cloaked = true;

    let mut shell_taskbar = good_electron.clone();
    shell_taskbar.hwnd = 3;
    shell_taskbar.class_name = "Shell_TrayWnd".to_string();

    let mut tiny_tooltip = good_electron.clone();
    tiny_tooltip.hwnd = 4;
    // 180x100 physical @ 150% = 120x66 logical -> below 220x150 threshold!
    tiny_tooltip.visible_rect = Rect::new(100.0, 100.0, 180.0, 100.0);

    let mut self_window = good_electron.clone();
    self_window.hwnd = 5;
    self_window.pid = 7777;

    let mut uwp_settings = make_discovered(6, 200, "ApplicationFrameHost", "Settings", "ApplicationFrameWindow", Rect::new(20.0, 20.0, 1000.0, 700.0), insets, dpi);
    let mut minimized_win = make_discovered(7, 300, "Code", "VS Code", "Chrome_WidgetWin_1", Rect::new(-32000.0, -32000.0, 160.0, 28.0), DwmBorderInsets::ZERO, dpi);
    minimized_win.is_minimized = true;

    let mut elevated = make_discovered(8, 400, "ElevatedApp", "Administrator: PowerShell", "ConsoleWindowClass", Rect::new(50.0, 50.0, 900.0, 600.0), insets, dpi);
    elevated.is_elevated = true;
    elevated.runtime_kind = classify_runtime_kind(&elevated.class_name, &elevated.process_name, true);

    assert_eq!(good_electron.runtime_kind, WindowRuntimeKind::Electron);
    assert_eq!(uwp_settings.runtime_kind, WindowRuntimeKind::Uwp);
    assert_eq!(elevated.runtime_kind, WindowRuntimeKind::Elevated);
    assert_eq!(process_stem_from_path(r"C:\Users\dev\AppData\Local\Claude\Claude.exe"), "Claude");
    assert_eq!(canonical_bundle_id("Claude", "Claude"), "com.anthropic.claudefordesktop");
    assert_eq!(canonical_bundle_id("WeChat.exe", "WeChat"), "com.tencent.xinWeChat");
    assert_eq!(uwp_settings.bundle_id, "uwp.settings");

    assert!(should_manage_window(&good_electron, 7777));
    assert!(!should_manage_window(&cloaked_other_desktop, 7777));
    assert!(!should_manage_window(&shell_taskbar, 7777));
    assert!(!should_manage_window(&tiny_tooltip, 7777));
    assert!(!should_manage_window(&self_window, 7777));
    assert!(should_manage_window(&uwp_settings, 7777));
    assert!(should_manage_window(&minimized_win, 7777));
    assert!(should_manage_window(&elevated, 7777));

    uwp_settings.is_tool_window = true;
    uwp_settings.is_app_window = false;
    assert!(!should_manage_window(&uwp_settings, 7777));

    let apps = windows_to_running_apps(
        &[good_electron, cloaked_other_desktop, shell_taskbar, tiny_tooltip, self_window, minimized_win],
        7777,
        Some(1),
    );
    assert_eq!(apps.len(), 2);
    assert!(apps.iter().any(|a| a.bundle_id == "com.anthropic.claudefordesktop" && a.is_active));
}

// ============================================================================
// 4. Atomic Tiler, Min-Width Learning, Auto-Degradation & Crash-Safe Journal
// ============================================================================

#[test]
fn prop_atomic_tiler_zero_overlap_and_adaptive_column_width() {
    let mut rng = Prng::new(0x711E_0001);
    let win11_insets = DwmBorderInsets { left: 7.0, top: 0.0, right: 7.0, bottom: 7.0 };

    for trial in 0..80 {
        let jpath = temp_journal(&format!("prop-tile-{}", trial));
        let dpi_pct = [100u32, 125, 150, 200][rng.range_usize(0, 3)];
        let scale = dpi_pct as f64 / 100.0;
        let logical_w = rng.range_f64(1080.0, 2400.0).round();
        let logical_h = rng.range_f64(720.0, 1440.0).round();
        let mon = WinMonitor::simulated(
            r"\\.\DISPLAY1",
            Rect::new(0.0, 0.0, (logical_w * scale).round(), (logical_h * scale).round()),
            (40.0 * scale).round(),
            dpi_pct,
            true,
        );

        let mut ops = MockWin32Ops::default();
        let mut discovered = Vec::new();
        let names = ["Claude", "WeChat", "Code", "Chrome"];
        for (i, exe) in names.iter().enumerate() {
            let hwnd = 5000 + i as u64;
            let vis = Rect::new(40.0 + i as f64 * 30.0, 60.0, (700.0 * scale).round(), (500.0 * scale).round());
            let mut st = MockWindowState::new(hwnd, vis, win11_insets);
            // Inject hard WM_GETMINMAXINFO min width (420..680 DIPs) on random windows.
            if i == 1 {
                let min_dip = rng.range_f64(420.0, 680.0).round();
                st.hard_min_visible_width_px = (min_dip * scale).round();
            }
            ops.insert(st);
            discovered.push(make_discovered(
                hwnd,
                1000 + i as u32,
                exe,
                exe,
                "Chrome_WidgetWin_1",
                vis,
                win11_insets,
                mon.dpi,
            ));
        }

        let desired_cols = rng.range_usize(1, 3);
        let cfg = LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: desired_cols,
            initial_mode: ViewMode::Stage,
            journal_path: jpath.clone(),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        };
        let mut app = StageApp::new(9999, cfg, ops);
        app.set_monitors(vec![mon.clone()]);
        app.refresh_windows(&discovered, Some(5000), 100.0);

        let res = app.sync_stage_tiling(Some(9000)).expect("stage tiling should run");
        let vis_rects: Vec<Rect> = res
            .plans
            .iter()
            .filter(|p| !p.skipped_elevated)
            .map(|p| p.actual_visible_rect)
            .collect();
        assert!(!vis_rects.is_empty());

        // Keep equal widths whenever the minimum window sizes allow it. Wider windows
        // may get additional space, while the remaining columns stay non-overlapping.
        for pair in vis_rects.windows(2) {
            assert!(
                pair[0].max_x() <= pair[1].min_x() + 1.0,
                "trial {} visible columns overlapped: {:?} vs {:?}",
                trial,
                pair[0],
                pair[1]
            );
        }
        let equal_width = (logical_w - StageLayout::COLUMN_GAP * vis_rects.len().saturating_sub(1) as f64)
            / vis_rects.len() as f64;
        let requires_adaptation = res.plans.iter().any(|plan| plan.hwnd == 5001
            && app.tiler.ops.windows[&5001].hard_min_visible_width_px > equal_width.floor() * scale);
        if !requires_adaptation {
            assert!(vis_rects.windows(2).all(|pair| (pair[0].width - pair[1].width).abs() <= 2.0));
        }

        // Cleanup restore & verify idempotence.
        let restored = app.tiler.restore_all_borrowed();
        assert_eq!(restored, vis_rects.len());
        assert_eq!(app.tiler.restore_all_borrowed(), 0);
        assert!(!jpath.exists());
    }
}

#[test]
fn stage_keeps_three_columns_when_one_window_needs_more_width() {
    let journal = temp_journal("stage-three-mixed-widths");
    let mon = WinMonitor::simulated(r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 1920.0, 1080.0), 0.0, 100, true);
    let mut ops = MockWin32Ops::default();
    let bounds = Rect::new(100.0, 120.0, 1050.0, 620.0);
    let mut windows = Vec::new();
    for (index, name) in ["Alpha", "Wide", "Gamma", "Delta"].into_iter().enumerate() {
        let hwnd = 5050 + index as u64;
        let mut state = MockWindowState::new(hwnd, bounds, DwmBorderInsets::ZERO);
        if name == "Wide" { state.hard_min_visible_width_px = 990.0; }
        ops.insert(state);
        windows.push(make_discovered(hwnd, 510 + index as u32, name, name, "Chrome_WidgetWin_1", bounds,
            DwmBorderInsets::ZERO, mon.dpi));
    }
    let mut app = StageApp::new(9999, LaunchConfig {
        theme: ThemeTone::Dusk, columns: 3, initial_mode: ViewMode::Stage, journal_path: journal,
        capabilities_path: None, agents_config_path: None, quotas_dir: None,
    }, ops);
    app.set_monitors(vec![mon]);
    app.refresh_windows(&windows, Some(5050), 100.0);
    app.base_order_ids = (5050..5054).map(|hwnd| app.entities.iter()
        .find(|entity| entity.window_id == Some(hwnd)).unwrap().id.clone()).collect();
    let mut result = app.sync_stage_tiling(Some(9080)).unwrap();
    for index in 0..3 {
        assert_eq!(result.plans.len(), 3, "step {index} fitted {:?}", result.fitted.viewport.visible_ids);
        let wide = result.plans.iter().find(|plan| plan.hwnd == 5051).unwrap();
        assert!(wide.actual_visible_rect.width >= 990.0);
        assert!(result.plans.windows(2).all(|pair| pair[0].actual_visible_rect.max_x() <= pair[1].actual_visible_rect.x));
        if index < 2 {
            app.handle_action(ChromeAction::ScrollRibbon(if index == 0 { 1 } else { -1 }), 101.0 + index as f64);
            result = app.sync_stage_tiling(Some(9080)).unwrap();
        }
    }
    app.tiler.restore_all_borrowed();
}

#[test]
fn unit_maximized_window_borrow_and_crash_recovery_preserves_state() {
    let jpath = temp_journal("max-crash-recover");
    let mon = WinMonitor::simulated(r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 1920.0, 1080.0), 40.0, 100, true);
    let insets = DwmBorderInsets { left: 7.0, top: 0.0, right: 7.0, bottom: 7.0 };

    let orig_vis = Rect::new(120.0, 80.0, 1100.0, 760.0);
    let mut win_state = MockWindowState::new(3001, orig_vis, insets);
    win_state.is_zoomed = true;
    let orig_outer = win_state.outer_rect;

    let mut ops = MockWin32Ops::default();
    ops.insert(win_state);
    let dw = make_discovered(3001, 301, "Code", "VS Code", "Chrome_WidgetWin_1", orig_vis, insets, mon.dpi);

    let cfg = LaunchConfig {
        theme: ThemeTone::Dusk,
        columns: 1,
        initial_mode: ViewMode::Stage,
        journal_path: jpath.clone(),
        capabilities_path: None,
        agents_config_path: None,
        quotas_dir: None,
    };
    let mut app = StageApp::new(9999, cfg, ops);
    app.set_monitors(vec![mon.clone()]);
    app.refresh_windows(&[dw], Some(3001), 1.0);

    // Tile twice: borrow-once invariant MUST preserve original outer rect & maximized=true!
    let _ = app.sync_stage_tiling(None);
    assert!(!app.tiler.ops.is_zoomed(3001), "maximized window should be restored before tiling");
    let _ = app.sync_stage_tiling(None);
    assert!(jpath.exists());

    // Simulate process crash: extract MockWin32Ops without calling restore, spin up fresh tiler!
    let crashed_ops = app.tiler.ops;
    let mut fresh_tiler = StageTiler::new(crashed_ops, jpath.clone());
    let recovered = fresh_tiler.try_recover_crashed_session().unwrap().restored;
    assert_eq!(recovered, 1);
    assert_eq!(fresh_tiler.ops.get_window_rect(3001), Some(orig_outer));
    assert!(fresh_tiler.ops.is_zoomed(3001), "maximized state must be restored after crash recovery");
    assert!(!jpath.exists());
}

// ============================================================================
// 5. Popup Safe-Zone Clamping & WinEventHook Guardian
// ============================================================================

#[test]
fn prop_popup_clamp_idempotent_and_guardian_transitions() {
    let mut rng = Prng::new(0xC1A0_9090);
    let mon = WinMonitor::simulated(r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 1920.0, 1080.0), 40.0, 100, true);
    let phys_layout = mon.compute_physical_stage_layout(false);
    let safe = phys_layout.stage_slot;
    let insets = DwmBorderInsets { left: 7.0, top: 0.0, right: 7.0, bottom: 7.0 };

    let mut tiler = StageTiler::new(MockWin32Ops::default(), temp_journal("popup"));
    for i in 0..100 {
        let hwnd = 7000 + i as u64;
        let popup_vis = Rect::new(
            rng.range_f64(-400.0, 2200.0).round(),
            rng.range_f64(-100.0, 1150.0).round(),
            rng.range_f64(240.0, 1600.0).round(),
            rng.range_f64(180.0, 1000.0).round(),
        );
        tiler.ops.insert(MockWindowState::new(hwnd, popup_vis, insets));
        let first = tiler.clamp_popup_into_safe_zone(hwnd, &mon, false).unwrap();
        assert!(
            safe.contains_rect(first.after_visible),
            "clamped popup {:?} not contained in safe {:?}",
            first.after_visible,
            safe
        );
        // Second clamp must be an idempotent no-op!
        let second = tiler.clamp_popup_into_safe_zone(hwnd, &mon, false).unwrap();
        assert!(!second.moved, "popup clamp must be idempotent");
        assert_eq!(second.after_visible, first.after_visible);
    }

    // Guardian event transitions.
    let mut g = WinEventGuardian::new(9999);
    g.update_active_sets(true, [101, 102], [501, 502]);
    assert_eq!(
        g.process_event(WinEvent { kind: WinEventKind::Foreground, hwnd: 501, pid: 1 }, None, None, None),
        WinEventAction::None,
        "chrome HWND must be ignored"
    );
    assert_eq!(
        g.process_event(WinEvent { kind: WinEventKind::Foreground, hwnd: 101, pid: 10 }, None, None, None),
        WinEventAction::SyncZOrder { foreground_hwnd: 101 }
    );
    assert_eq!(
        g.process_event(
            WinEvent { kind: WinEventKind::LocationChange, hwnd: 888, pid: 20 },
            Some(Rect::new(300.0, 20.0, 400.0, 300.0)),
            Some(mon.work_area),
            Some(safe),
        ),
        WinEventAction::ClampPopup { hwnd: 888 }
    );
    assert_eq!(
        g.process_event(WinEvent { kind: WinEventKind::Destroy, hwnd: 102, pid: 10 }, None, None, None),
        WinEventAction::PruneDestroyed { hwnd: 102 }
    );
    // Second destroy of same hwnd is a no-op.
    assert_eq!(
        g.process_event(WinEvent { kind: WinEventKind::Destroy, hwnd: 102, pid: 10 }, None, None, None),
        WinEventAction::None
    );
}

// ============================================================================
// 6. Non-Activating Chrome, 40pt Rail Drag/Pin, Clipboard Shelf & DWM Spatial Wall
// ============================================================================

#[test]
fn unit_chrome_non_activating_bottom_rail_drag_pin_and_shelf() {
    // Verify WS_EX_NOACTIVATE (0x08000000) | WS_EX_TOOLWINDOW (0x80) | WS_EX_TOPMOST (0x8).
    assert_eq!(NON_ACTIVATING_PANEL_EX_STYLE, 0x0800_0088);
    assert!(ChromePanelKind::TopBar.is_non_activating());
    assert!(ChromePanelKind::BottomRail.is_non_activating());
    assert!(ChromePanelKind::RightShelf.is_non_activating());
    assert!(!ChromePanelKind::SpatialWall.is_non_activating());
    assert_eq!(HotkeyId::ALL.len(), 12);
    for &hk in HotkeyId::ALL {
        assert_eq!(HotkeyId::from_raw(hk as i32), Some(hk));
    }

    // Dusk & Dawn theme RGB + COLORREF / ARGB verification.
    let dusk = WinPalette::for_tone(ThemeTone::Dusk);
    let dawn = WinPalette::for_tone(ThemeTone::Gallery);
    assert!(dusk.is_dark && !dawn.is_dark);
    assert_ne!(dusk.ribbon_pin_tint, dusk.ribbon_select_tint);
    assert_eq!(Rgba::new(0x12, 0x34, 0x56, 0xFF).to_colorref(), 0x0056_3412);
    assert_eq!(Rgba::new(0x12, 0x34, 0x56, 0xAB).to_argb(), 0xAB12_3456);
    assert_eq!(WinPalette::parse_theme_arg("dusk"), Some(ThemeTone::Dusk));
    assert_eq!(WinPalette::parse_theme_arg("dawn"), Some(ThemeTone::Gallery));

    // 44pt symmetric bottom rail single-click, double-click warm-gold pin, unified [⊞|1|2|3] & drag-to-reorder.
    let all = vec!["a".to_string(), "b".to_string(), "c".to_string(), "d".to_string()];
    let pinned = vec!["a".to_string()];
    let vp = RibbonStrip::viewport(&all, &pinned, 3, 0);
    let mut rail = BottomRailState::default();
    let labels: HashMap<String, String> = all.iter().map(|s| (s.clone(), s.to_uppercase())).collect();
    rail.layout_pills(Rect::new(0.0, 0.0, 900.0, 44.0), &vp, &labels, Some("a"), &HashSet::new());
    assert_eq!(rail.mode_buttons.len(), 4);
    assert_eq!(rail.column_buttons.len(), 3);
    assert_eq!(rail.items.len(), 4);
    // Bottom-left unified [⊞ | 1 | 2 | 3] switcher sits strictly left of entity pills and emits SelectUnifiedMode!
    for &(mode, mode_rect) in &rail.mode_buttons {
        for it in &rail.items {
            assert!(
                !mode_rect.overlaps_strictly(it.rect) && mode_rect.max_x() <= it.rect.min_x(),
                "bottom-rail mode button {:?} overlapped entity pill",
                mode
            );
        }
    }
    let spatial_center = rail.mode_buttons[0].1.center();
    assert_eq!(rail.on_pointer_down(spatial_center), None);
    assert_eq!(
        rail.on_pointer_up(spatial_center, 40),
        Some(ChromeAction::SelectUnifiedMode(UnifiedMode::Spatial))
    );
    let col2_center = rail.column_buttons[1].1.center();
    assert_eq!(rail.on_pointer_down(col2_center), None);
    assert_eq!(
        rail.on_pointer_up(col2_center, 50),
        Some(ChromeAction::SelectUnifiedMode(UnifiedMode::Stage(2)))
    );

    // Double-click item "b" -> TogglePinEntity("b")
    let b_center = rail.items[1].rect.center();
    rail.on_pointer_down(b_center);
    assert_eq!(rail.on_pointer_up(b_center, 100), Some(ChromeAction::SelectEntity("b".to_string())));
    rail.on_pointer_down(b_center);
    assert_eq!(rail.on_pointer_up(b_center, 250), Some(ChromeAction::TogglePinEntity("b".to_string())));

    // Drag item "d" across into pin slot 0 -> ReorderRibbon + zero-bounce invariant via core!
    let d_center = rail.items[3].rect.center();
    let a_left = Point::new(rail.items[0].rect.min_x() + 2.0, rail.items[0].rect.mid_y());
    rail.on_pointer_down(d_center);
    assert!(rail.on_pointer_move(a_left));
    let action = rail.on_pointer_up(a_left, 600);
    assert_eq!(
        action,
        Some(ChromeAction::ReorderRibbon {
            from_id: "d".to_string(),
            to_index: 0,
        })
    );
    let reordered = BottomRailState::apply_reorder(&all, &pinned, "d", 0);
    assert_eq!(reordered.base_order_ids[0], "d");
    assert!(reordered.pinned_ids.contains(&"d".to_string()));
    assert_eq!(
        RibbonStrip::viewport(&reordered.base_order_ids, &reordered.pinned_ids, 3, 0).ordered_ids,
        reordered.base_order_ids
    );

    // Clipboard shelf: concealed filter, internal-write suppression, pin retention under cap.
    let mut shelf = ClipboardShelf::new();
    assert!(shelf
        .ingest_clipboard_update(
            1,
            ShelfItemKind::Text,
            "secret".into(),
            &["CanIncludeInClipboardHistory".into()],
            "10:00",
        )
        .is_none());
    shelf.mark_internal_write(2);
    assert!(shelf
        .ingest_clipboard_update(2, ShelfItemKind::Text, "echo".into(), &[], "10:00")
        .is_none());
    let pinned_id = shelf
        .ingest_clipboard_update(3, ShelfItemKind::Text, "keep me".into(), &[], "10:01")
        .unwrap();
    assert_eq!(shelf.toggle_pin(&pinned_id), Some(true));
    for seq in 4..(4 + MAX_SHELF_HISTORY as u32 + 10) {
        let _ = shelf.ingest_clipboard_update(
            seq,
            ShelfItemKind::Text,
            format!("clip-{}", seq),
            &[],
            "10:02",
        );
    }
    assert!(shelf.get(&pinned_id).is_some(), "pinned item must survive history eviction");
    assert_eq!(shelf.len(), MAX_SHELF_HISTORY + 1);
    shelf.clear_unpinned();
    assert_eq!(shelf.len(), 1);
}

#[test]
fn prop_spatial_dwm_thumbnail_projection_containment_and_lifecycle() {
    struct RecBackend {
        next: isize,
        sizes: HashMap<isize, Size>,
        unregistered: usize,
        projections: Vec<ThumbnailProjection>,
    }
    impl DwmThumbnailBackend for RecBackend {
        fn register(&mut self, _dest: u64, _src: u64) -> Option<isize> {
            let h = self.next;
            self.next += 1;
            self.sizes.insert(h, Size::new(1600.0, 900.0));
            Some(h)
        }
        fn unregister(&mut self, handle: isize) {
            self.sizes.remove(&handle);
            self.unregistered += 1;
        }
        fn query_source_size(&self, handle: isize) -> Option<Size> {
            self.sizes.get(&handle).copied()
        }
        fn update_properties(&mut self, _handle: isize, proj: ThumbnailProjection) -> bool {
            self.projections.push(proj);
            true
        }
    }

    let mut rng = Prng::new(0xD00_740B);
    for _ in 0..200 {
        let src = Size::new(rng.range_f64(200.0, 3840.0), rng.range_f64(150.0, 2160.0));
        let roi = CropRoi {
            x: rng.range_f64(-0.2, 0.9),
            y: rng.range_f64(-0.2, 0.9),
            width: rng.range_f64(0.05, 1.2),
            height: rng.range_f64(0.05, 1.2),
        };
        let dst = Rect::new(
            rng.range_f64(0.0, 800.0),
            rng.range_f64(0.0, 600.0),
            rng.range_f64(120.0, 600.0),
            rng.range_f64(80.0, 400.0),
        );
        let proj = compute_thumbnail_projection(src, roi, dst, 255);
        assert!(proj.visible);
        assert!(dst.contains_rect(proj.dest_rect));
        assert!(proj.source_rect.max_x() <= src.width + 1e-6);
        assert!(proj.source_rect.max_y() <= src.height + 1e-6);
    }

    // Grid layout zero-overlap + hit-test + DwmThumbnailManager diff cleanup.
    let mon = WinMonitor::simulated(r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 1920.0, 1080.0), 40.0, 100, true);
    let mut app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 2,
            initial_mode: ViewMode::Spatial,
            journal_path: temp_journal("spatial"),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        },
        MockWin32Ops::default(),
    );
    app.set_monitors(vec![mon.clone()]);
    let wins: Vec<DiscoveredWindow> = (0..6)
        .map(|i| {
            make_discovered(
                900 + i,
                400 + i as u32,
                &format!("App{}", i),
                &format!("Window {}", i),
                "Win32Class",
                Rect::new(0.0, 0.0, 1000.0, 700.0),
                DwmBorderInsets::ZERO,
                mon.dpi,
            )
        })
        .collect();
    app.refresh_windows(&wins, None, 10.0);

    let viewport = Rect::new(0.0, 0.0, 1400.0, 820.0);
    let cards = compute_spatial_grid(viewport, &app.entities, None, &[], 0.0, SpatialGridConfig::default());
    assert_eq!(cards.len(), 6);
    for i in 0..cards.len() {
        for j in (i + 1)..cards.len() {
            assert!(!cards[i].card_rect.overlaps_strictly(cards[j].card_rect));
        }
    }
    assert_eq!(hit_test_card(&cards, cards[2].card_rect.center()).map(|c| &c.entity_id), Some(&cards[2].entity_id));

    let mut mgr = DwmThumbnailManager::new(RecBackend {
        next: 1, sizes: HashMap::new(), unregistered: 0, projections: Vec::new(),
    }, 12345);
    assert_eq!(mgr.sync_cards(&cards, viewport, &HashMap::new()), 6);
    assert_eq!(mgr.active_count(), 6);
    // Shrink to 2 cards -> 4 stale DWM thumbnails unregistered cleanly!
    assert_eq!(mgr.sync_cards(&cards[..2], viewport, &HashMap::new()), 2);
    assert_eq!(mgr.active_count(), 2);
    assert_eq!(mgr.backend().unregistered, 4);
    let full_projection = compute_thumbnail_projection(
        Size::new(1600.0, 900.0), CropRoi::FULL, cards[0].preview_rect, 255,
    );
    let dst = full_projection.dest_rect;
    let clip = Rect::new(dst.x, dst.y + dst.height / 2.0, dst.width, dst.height / 2.0);
    assert_eq!(mgr.sync_cards(&cards, clip, &HashMap::new()), 1);
    assert_eq!(mgr.active_count(), 1);
    let clipped = mgr.backend().projections.last().unwrap();
    assert_eq!(clipped.dest_rect, clip);
    assert_eq!(clipped.source_rect.x, 0.0);
    assert_eq!(clipped.source_rect.width, 1600.0);
    assert!((clipped.source_rect.y - 450.0).abs() < 1e-9);
    assert!((clipped.source_rect.height - 450.0).abs() < 1e-9);
    // A card covering the upper right must leave both the left and bottom
    // of the original preview visible, without stretching either fragment.
    let mut stack = cards[..2].to_vec();
    let cover = Rect::new(dst.center().x, dst.y, dst.width, dst.height * 0.5);
    stack[1].set_rect(cover);
    for _ in 0..2 {
        let first = mgr.backend().projections.len();
        assert_eq!(mgr.sync_cards(&stack, viewport, &HashMap::new()), 2);
        assert_eq!(mgr.backend().sizes.len(), 3);
        let exposed: Vec<_> = mgr.backend().projections[first..].iter()
            .filter(|p| !p.dest_rect.overlaps_strictly(cover)).collect();
        assert_eq!(exposed.len(), 2);
        for expected in [Rect::new(0.0, 0.0, 800.0, 450.0), Rect::new(0.0, 450.0, 1600.0, 450.0)] {
            assert!(exposed.iter().any(|p| {
                let r = p.source_rect;
                (r.x - expected.x).abs() < 1e-6 && (r.y - expected.y).abs() < 1e-6
                    && (r.width - expected.width).abs() < 1e-6 && (r.height - expected.height).abs() < 1e-6
            }), "{exposed:?}");
        }
    }
    assert_eq!(mgr.sync_cards(&cards[..2], viewport, &HashMap::new()), 2);
    assert_eq!(mgr.backend().sizes.len(), 2);
    mgr.clear();
    assert!(mgr.backend().sizes.is_empty());
    assert_eq!(mgr.active_count(), 0);
}

#[test]
fn unit_quotas_drop_dir_feeds_ambient_marquee_and_self_test_passes() {
    let dir = std::env::temp_dir().join(format!(
        "stage-win-quotas-{}",
        SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(
        dir.join("workbuddy.json"),
        br#"{
            "provider": "workbuddy",
            "name": "WorkBuddy",
            "plan": "Pro",
            "isActive": true,
            "updatedAt": 1700000000,
            "windows": [{ "label": "5h", "remainingPercent": 82 }],
            "tokensPerSecond": 64.0
        }"#,
    )
    .unwrap();

    let mut app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 2,
            initial_mode: ViewMode::Spatial,
            journal_path: temp_journal("quota"),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: Some(dir.clone()),
        },
        MockWin32Ops::default(),
    );
    app.refresh_local_quotas(&dir, 1_700_000_010.0);
    let ticker = app.marquee.ticker_text();
    assert!(
        (ticker.contains("WB") || ticker.contains("WorkBuddy"))
            && ticker.contains("82%")
            && ticker.contains("64t/s"),
        "expected marquee to contain WorkBuddy quota + tok/s, got: {}",
        ticker
    );

    let mut m = MarqueeState::new(40.0);
    m.advance(1.5, 200.0);
    assert!((m.scroll_offset_px - 60.0).abs() < 1e-6);

    let _ = std::fs::remove_dir_all(&dir);

    // Run full built-in --self-test harness.
    let report = run_self_test();
    assert!(report.is_ok(), "self-test failed: {:?}", report.failed);
    assert!(report.passed >= 8);
}

#[test]
fn unit_elevated_window_graceful_skip_and_journal_generation_race_guard() {
    let jpath = temp_journal("elevated-and-gen");
    let mon = WinMonitor::simulated(r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 1920.0, 1080.0), 40.0, 100, true);
    let insets = DwmBorderInsets { left: 7.0, top: 0.0, right: 7.0, bottom: 7.0 };

    let mut ops = MockWin32Ops::default();
    let vis1 = Rect::new(50.0, 60.0, 700.0, 500.0);
    let vis2 = Rect::new(100.0, 80.0, 700.0, 500.0);
    let s1 = MockWindowState::new(8001, vis1, insets);
    let mut s2 = MockWindowState::new(8002, vis2, insets);
    s2.is_elevated = true;
    let orig_s2_outer = s2.outer_rect;
    ops.insert(s1);
    ops.insert(s2);

    let d1 = make_discovered(8001, 801, "Claude", "Claude", "Chrome_WidgetWin_1", vis1, insets, mon.dpi);
    let mut d2 = make_discovered(8002, 802, "ElevatedTool", "Admin Tool", "Win32Class", vis2, insets, mon.dpi);
    d2.is_elevated = true;
    d2.runtime_kind = WindowRuntimeKind::Elevated;

    let mut app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 2,
            initial_mode: ViewMode::Stage,
            journal_path: jpath.clone(),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        },
        ops,
    );
    app.set_monitors(vec![mon.clone()]);
    app.refresh_windows(&[d1, d2], Some(8001), 100.0);

    let res = app.sync_stage_tiling(None).unwrap();
    assert_eq!(res.skipped_elevated_hwnds, vec![8002]);
    // Elevated window untouched; normal sibling tiled cleanly!
    assert_eq!(app.tiler.ops.get_window_rect(8002), Some(orig_s2_outer));
    assert_eq!(app.tiler.active_tiled_hwnds, vec![8001]);
    let snapshot = app.render_snapshot();
    assert_eq!(snapshot.stage_visible_columns, Some(1));
    assert_eq!(snapshot.rail_items.iter().filter(|item| item.is_visible_in_stage).count(), 1);
    assert_eq!(snapshot.rail_items.iter().filter(|item| item.is_active).count(), 1);
    app.tiler.ops.windows.get_mut(&8001).unwrap().is_iconic = true;
    let snapshot = app.render_snapshot();
    assert_eq!(snapshot.stage_visible_columns, Some(0));
    assert!(snapshot.rail_items.iter().all(|item| !item.is_visible_in_stage && !item.is_active));
    app.tiler.ops.windows.get_mut(&8001).unwrap().is_iconic = false;

    // Generation-guarded journal cleanup (ADR-0006 race protection):
    // Re-tiling bumps generation; stale older generation cannot drop active journal entry!
    let old_gen = res.generation;
    let res2 = app.sync_stage_tiling(None).unwrap();
    assert!(res2.generation > old_gen);
    let ent_id = res.plans[0].entity_id.clone();
    let stale_drop = app
        .tiler
        .journal
        .mark_returned_if_generation(&ent_id, old_gen)
        .unwrap();
    assert!(stale_drop.is_none(), "stale generation must NEVER delete active journal entry");
    assert!(app.tiler.journal.contains(&ent_id));

    let _ = app.tiler.restore_all_borrowed();
    let _ = std::fs::remove_file(&jpath);
}

#[test]
fn unit_app_actions_cycle_monitor_theme_columns_and_shelf() {
    let jpath = temp_journal("actions");
    let m1 = WinMonitor::simulated(r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 1920.0, 1080.0), 40.0, 100, true);
    let m2 = WinMonitor::simulated(r"\\.\DISPLAY2", Rect::new(1920.0, 0.0, 2560.0, 1440.0), 48.0, 150, false);

    let mut app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 2,
            initial_mode: ViewMode::Spatial,
            journal_path: jpath.clone(),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        },
        MockWin32Ops::default(),
    );
    app.set_monitors(vec![m1.clone(), m2.clone()]);
    assert_eq!(app.active_monitor().map(|m| m.id), Some(m1.id));

    // Toggle theme Dusk -> Gallery -> Dusk.
    app.handle_action(ChromeAction::ToggleTheme, 1.0);
    assert_eq!(app.theme, ThemeTone::Gallery);
    app.handle_action(ChromeAction::ToggleTheme, 2.0);
    assert_eq!(app.theme, ThemeTone::Dusk);

    // Shelf only opens in 1-column Stage mode; switching to 2-column closes shelf.
    app.handle_action(ChromeAction::SetColumns(1), 3.0);
    assert_eq!(app.view_mode, ViewMode::Stage);
    app.handle_action(ChromeAction::ToggleShelf, 4.0);
    assert!(app.shelf_open);
    app.handle_action(ChromeAction::SetColumns(2), 5.0);
    assert!(!app.shelf_open);

    // Cycle monitor moves Stage cleanly to secondary monitor.
    app.handle_action(ChromeAction::CycleMonitor, 6.0);
    assert_eq!(app.active_monitor().map(|m| m.id), Some(m2.id));

    let snap = app.render_snapshot();
    assert!(snap.monitor_label.contains("150%"));
    assert_eq!(snap.columns, 2);

    app.handle_action(ChromeAction::Quit, 7.0);
    assert!(app.should_quit);
    let _ = std::fs::remove_file(&jpath);
}

#[cfg(windows)]
static SESSION_ENTRY_TEST_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

#[cfg(windows)]
#[test]
fn native_normal_window_bounds_use_screen_coordinates() {
    use stage_win::engine::tiler::{RealWin32Ops, Win32WindowOps};
    use stage_win::platform::monitors::enumerate_monitors;
    use windows_sys::core::w;
    use windows_sys::Win32::Foundation::HWND;
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        CreateWindowExW, DestroyWindow, ShowWindow, SW_SHOWMINNOACTIVE, WS_EX_TOOLWINDOW,
        WS_OVERLAPPEDWINDOW,
    };

    struct TestWindow(HWND);
    impl Drop for TestWindow {
        fn drop(&mut self) {
            unsafe { DestroyWindow(self.0) };
        }
    }

    let monitors = enumerate_monitors();
    assert!(!monitors.is_empty());
    for monitor in monitors {
        for extended_style in [0, WS_EX_TOOLWINDOW] {
            let window = TestWindow(unsafe {
                CreateWindowExW(
                    extended_style,
                    w!("STATIC"),
                    w!("Stage journal coordinate test"),
                    WS_OVERLAPPEDWINDOW,
                    monitor.work_area.x as i32 + 110,
                    monitor.work_area.y as i32 + 120,
                    540,
                    390,
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                    std::ptr::null(),
                )
            });
            assert!(!window.0.is_null());
            let hwnd = window.0 as usize as u64;
            let original = RealWin32Ops.get_window_rect(hwnd).unwrap();
            unsafe { ShowWindow(window.0, SW_SHOWMINNOACTIVE) };
            assert!(RealWin32Ops.is_iconic(hwnd));
            assert_eq!(RealWin32Ops.get_normal_window_rect(hwnd), Some(original));
        }
    }
}

#[test]
fn spatial_scroll_reaches_last_preview_and_clamps_after_windows_close() {
    let viewport = Rect::new(0.0, 0.0, 1050.0, 470.0);
    let monitor = WinMonitor::simulated(
        r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 1050.0, 558.0), 0.0, 100, true,
    );
    let mut ops = MockWin32Ops::default();
    let rect = Rect::new(50.0, 70.0, 700.0, 500.0);
    let windows: Vec<_> = (0..14).map(|index| {
        let hwnd = 6500 + index;
        ops.insert(MockWindowState::new(hwnd, rect, DwmBorderInsets::ZERO));
        make_discovered(hwnd, 250 + index as u32, &format!("Demo{index}"), "Demo fixture",
            "Win32App", rect, DwmBorderInsets::ZERO, monitor.dpi)
    }).collect();
    let mut app = StageApp::new(9999, LaunchConfig {
        theme: ThemeTone::Dusk, columns: 2, initial_mode: ViewMode::Spatial,
        journal_path: temp_journal("spatial-scroll"), capabilities_path: None,
        agents_config_path: None, quotas_dir: None,
    }, ops);
    app.set_monitors(vec![monitor]);
    app.refresh_windows(&windows, None, 100.0);
    let all = app.compute_spatial_cards(viewport, 0.0);
    let first = all.first().unwrap().clone();
    let last = all.last().unwrap().clone();
    assert!(!app.update_spatial_cards(viewport).iter().any(|card| card.entity_id == last.entity_id));

    app.handle_action(ChromeAction::ScrollSpatial(-30), 101.0);
    let shifted = app.update_spatial_cards(viewport).iter()
        .find(|card| card.entity_id == first.entity_id).unwrap();
    assert_eq!(shifted.card_rect.y, first.card_rect.y - 36.0);

    app.handle_action(ChromeAction::ScrollSpatial(i16::MIN), 102.0);
    let bottom = app.update_spatial_cards(viewport).last().unwrap().clone();
    assert_eq!(bottom.entity_id, last.entity_id);
    assert!(viewport.contains_rect(bottom.card_rect));
    assert_eq!(app.render_snapshot().spatial_window_at(bottom.preview_rect.center()), last.window());
    app.handle_action(ChromeAction::ScrollSpatial(i16::MAX), 103.0);
    assert_eq!(app.update_spatial_cards(viewport)[0].card_rect, first.card_rect);

    app.handle_action(ChromeAction::ScrollSpatial(i16::MIN), 104.0);
    app.update_spatial_cards(viewport);
    app.refresh_windows(&windows[..1], None, 105.0);
    let remaining = app.update_spatial_cards(viewport);
    assert_eq!(remaining.len(), 1);
    assert!((remaining[0].card_rect.max_y() - (viewport.max_y() - 18.0)).abs() <= 0.5);
    let expanded = Rect::new(0.0, 0.0, viewport.width, 900.0);
    assert_eq!(app.update_spatial_cards(expanded)[0].card_rect.y, first.card_rect.y);
}

#[test]
fn spatial_preview_and_header_open_the_matching_live_window() {
    let path = temp_journal("spatial-card");
    let caps = temp_journal("spatial-card-caps");
    let monitor = WinMonitor::simulated(
        r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 1920.0, 1080.0), 40.0, 100, true,
    );
    let rect = Rect::new(120.0, 160.0, 760.0, 520.0);
    let hwnd = 6543;
    let insets = DwmBorderInsets::ZERO;
    let mut ops = MockWin32Ops::default();
    ops.insert(MockWindowState::new(hwnd, rect, insets));
    let mut app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 3,
            initial_mode: ViewMode::Spatial,
            journal_path: path,
            capabilities_path: Some(caps.clone()),
            agents_config_path: None,
            quotas_dir: None,
        },
        ops,
    );
    let window = make_discovered(
        hwnd, 213, "Card", "(4) Spatial fixture", "Win32App", rect, insets, monitor.dpi,
    );
    app.set_monitors(vec![monitor]);
    app.refresh_windows(&[window], Some(hwnd), 100.0);
    let card = app.update_spatial_cards(Rect::new(0.0, 0.0, 1920.0, 900.0))[0].clone();
    assert!(card.is_running);
    assert_eq!(card.unread_count, 4);
    app.sync_bottom_rail_layout();
    let snapshot = app.render_snapshot();
    assert_eq!(snapshot.rail_items.len(), 1);
    assert!(!snapshot.rail_items[0].is_active && !snapshot.rail_items[0].is_visible_in_stage);
    let header = Point::new(card.header_rect.x + 5.0, card.header_rect.y + 5.0);
    let preview = Point::new(card.preview_rect.x + 5.0, card.preview_rect.y + 5.0);
    let window = card.window().unwrap();
    let action = ChromeAction::OpenSpatialCard(window);
    assert_eq!(snapshot.spatial_window_at(header), Some(window));
    assert_eq!(snapshot.spatial_window_at(preview), Some(window));
    assert_eq!(snapshot.spatial_window_at(Point::new(1.0, 1.0)), None);

    let stale = stage_win::ui::spatial::SpatialWindow { pid: window.pid + 1, ..window };
    app.handle_action(ChromeAction::PeekSpatialCard(stale), 100.4);
    assert!(app.spatial_peek_entity.is_none());
    app.handle_action(ChromeAction::PeekSpatialCard(window), 100.5);
    assert_eq!(app.view_mode, ViewMode::Spatial);
    assert_eq!(app.spatial_peek_entity.as_deref(), Some(card.entity_id.as_str()));
    let snapshot = app.render_snapshot();
    assert!(snapshot.rail_items[0].is_active && !snapshot.rail_items[0].is_visible_in_stage);
    assert!(app.tiler.ops.get_window_rect(hwnd).unwrap().width > rect.width);
    assert!(app.tiler.journal.contains(&card.entity_id));
    app.handle_action(ChromeAction::CloseSpatialPeek, 100.6);
    assert!(app.spatial_peek_entity.is_none());
    assert_eq!(app.tiler.ops.get_window_rect(hwnd), Some(rect));
    assert!(app.tiler.journal.is_empty());
    app.tiler.ops.foreground_hwnd = None;

    app.handle_action(ChromeAction::OpenSpatialCard(stale), 101.0);
    assert_eq!(app.view_mode, ViewMode::Spatial);
    app.handle_action(ChromeAction::PeekSpatialCard(window), 101.5);
    let peek_bounds = app.tiler.ops.get_window_rect(hwnd);
    let peek_moves = app.tiler.ops.windows[&hwnd].move_count;
    app.tiler.ops.foreground_hwnd = None;
    app.handle_action(action, 102.0);
    assert_eq!(app.view_mode, ViewMode::Stage);
    assert_eq!(app.desired_columns, 1);
    assert_eq!(app.tiler.ops.foreground_hwnd, None);
    assert!(app.spatial_peek_entity.is_none());
    assert_eq!(app.tiler.ops.get_window_rect(hwnd), peek_bounds);
    assert_eq!(app.tiler.ops.windows[&hwnd].move_count, peek_moves);
    assert_eq!(app.tiler.journal.get(&card.entity_id).unwrap().bounds(), rect);
    let tiled = app.sync_stage_tiling(None).unwrap();
    assert_eq!(tiled.plans[0].hwnd, hwnd);
    assert_eq!(app.tiler.ops.foreground_hwnd, Some(hwnd));
    assert_eq!(app.render_snapshot().spatial_window_at(preview), None);
    app.handle_action(ChromeAction::SelectUnifiedMode(UnifiedMode::Spatial), 103.0);
    assert_eq!(app.view_mode, ViewMode::Spatial);
    assert_eq!(app.tiler.ops.get_window_rect(hwnd), Some(rect));
    assert!(app.tiler.journal.is_empty());

    app.handle_action(ChromeAction::OpenSpatialCard(window), 104.0);
    app.sync_stage_tiling(None).unwrap();
    app.tiler.ops.windows.get_mut(&hwnd).unwrap().is_elevated = true;
    app.handle_action(ChromeAction::SelectUnifiedMode(UnifiedMode::Spatial), 105.0);
    assert!(app.tiler.journal.contains(&card.entity_id));
    assert!(app.tiler.journal.path().exists());
    app.tiler.ops.windows.get_mut(&hwnd).unwrap().is_elevated = false;
    app.handle_action(ChromeAction::RestoreAllWindows, 106.0);
    assert_eq!(app.tiler.ops.get_window_rect(hwnd), Some(rect));
    assert!(app.tiler.journal.is_empty());

    app.monitors.push(WinMonitor::simulated(
        r"\\.\DISPLAY2", Rect::new(-1600.0, 0.0, 1600.0, 900.0), 40.0, 125, false,
    ));
    let stage_monitor = app.active_monitor().unwrap().id;
    app.handle_action(ChromeAction::PeekSpatialCard(window), 107.0);
    let same_monitor = Rect::new(360.0, 210.0, 980.0, 680.0);
    app.tiler.ops.set_window_rect_single(hwnd, same_monitor, true);
    assert!(!app.release_spatial_peek_on_other_monitor());
    assert!(app.tiler.journal.contains(&card.entity_id));

    let dropped = Rect::new(-1300.0, 135.0, 980.0, 680.0);
    app.tiler.ops.set_window_rect_single(hwnd, dropped, true);
    assert!(app.release_spatial_peek_on_other_monitor());
    assert!(app.spatial_peek_entity.is_none());
    assert!(app.tiler.journal.is_empty());
    assert!(!app.tiler.journal.path().exists());
    assert_eq!(app.active_monitor().unwrap().id, stage_monitor);
    assert_eq!(app.tiler.ops.get_window_rect(hwnd), Some(dropped));

    app.handle_action(ChromeAction::PeekSpatialCard(window), 108.0);
    assert_eq!(app.tiler.journal.get(&card.entity_id).unwrap().bounds(), dropped);
    app.handle_action(ChromeAction::CloseSpatialPeek, 109.0);
    app.handle_action(ChromeAction::Quit, 110.0);
    assert_eq!(app.tiler.ops.get_window_rect(hwnd), Some(dropped));
    let _ = std::fs::remove_file(caps);
}

#[test]
fn rail_click_replaces_only_the_rightmost_slot_and_keeps_the_rail_order() {
    let original = Rect::new(100.0, 120.0, 500.0, 400.0);
    let monitor = WinMonitor::simulated(
        r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 2400.0, 1200.0), 40.0, 100, true,
    );
    let mut ops = MockWin32Ops::default();
    let mut windows = Vec::new();
    for hwnd in 5100..5106 {
        ops.insert(MockWindowState::new(hwnd, original, DwmBorderInsets::ZERO));
        windows.push(make_discovered(
            hwnd, hwnd as u32, "RailFixture", &format!("Window {hwnd}"), "Win32App",
            original, DwmBorderInsets::ZERO, monitor.dpi,
        ));
    }
    let capabilities = temp_journal("rail-slots-caps");
    let mut app = StageApp::new(9999, LaunchConfig {
        theme: ThemeTone::Dusk,
        columns: 3,
        initial_mode: ViewMode::Stage,
        journal_path: temp_journal("rail-slots"),
        capabilities_path: Some(capabilities.clone()),
        agents_config_path: None,
        quotas_dir: None,
    }, ops);
    app.set_monitors(vec![monitor]);
    app.refresh_windows(&windows, None, 100.0);
    let order = app.base_order_ids.clone();
    app.desired_columns = 2;
    app.active_entity_id = Some(order[0].clone());
    app.sync_stage_tiling(None).unwrap();
    app.handle_action(ChromeAction::SelectRailEntity(order[4].clone()), 100.5);
    app.sync_stage_tiling(None).unwrap();
    assert_eq!(app.tiler.active_tiled_entity_ids, [order[0].clone(), order[4].clone()]);
    app.handle_action(ChromeAction::SetColumns(3), 100.8);
    app.ribbon_offset = 0;
    app.pinned_ids = vec![order[0].clone()];
    app.active_entity_id = Some(order[1].clone());
    app.sync_stage_tiling(None).unwrap();
    for (click, expected) in [(5, [0, 1, 5]), (0, [0, 1, 5]), (4, [0, 1, 4]), (1, [0, 1, 4])] {
        app.handle_action(ChromeAction::SelectRailEntity(order[click].clone()), 101.0);
        app.sync_stage_tiling(None).unwrap();
        app.sync_stage_tiling(None).unwrap();
        assert_eq!(app.tiler.active_tiled_entity_ids, expected.map(|i| order[i].clone()));
        assert_eq!(app.bottom_rail.items.iter().map(|item| &item.entity_id).collect::<Vec<_>>(),
                   order.iter().collect::<Vec<_>>());
        assert_eq!(app.tiler.ops.foreground_hwnd, app.entities_by_id[&order[click]].window_id);
    }
    // Both slots pinned. Selecting another window expands instead of evicting a pin.
    app.handle_action(ChromeAction::SetColumns(2), 102.0);
    app.handle_action(ChromeAction::TogglePinEntity(order[1].clone()), 102.1);
    app.sync_stage_tiling(None).unwrap();
    for (click, expected) in [(5, [0, 1, 5]), (3, [0, 1, 3]), (1, [0, 1, 3])] {
        app.handle_action(ChromeAction::SelectRailEntity(order[click].clone()), 102.2);
        app.sync_stage_tiling(None).unwrap();
        assert_eq!(app.desired_columns, 3);
        assert_eq!(app.tiler.active_tiled_entity_ids, expected.map(|i| order[i].clone()));
    }
    let range = app.bottom_rail.range.unwrap();
    assert_eq!(range.offset_at(range.track.x), 0);
    assert_eq!(range.offset_at(range.track.max_x()), 3);
    app.handle_action(ChromeAction::ScrollRibbon(2), 103.0);
    app.sync_stage_tiling(None).unwrap();
    assert_eq!(app.tiler.active_tiled_entity_ids, [0, 1, 5].map(|i| order[i].clone()));
    app.handle_action(ChromeAction::TogglePinEntity(order[5].clone()), 104.0);
    app.sync_stage_tiling(None).unwrap();
    for (delta, expected) in [(1, [1, 5, 2]), (2, [2, 3, 4]), (-3, [0, 1, 5])] {
        app.handle_action(ChromeAction::ScrollRibbon(delta), 105.0);
        app.sync_stage_tiling(None).unwrap();
        app.sync_stage_tiling(None).unwrap();
        assert_eq!(app.tiler.active_tiled_entity_ids, expected.map(|i| order[i].clone()));
        assert_eq!(app.bottom_rail.items.iter().filter(|item| item.is_pinned)
            .map(|item| item.entity_id.clone()).collect::<Vec<_>>(), [0, 1, 5].map(|i| order[i].clone()));
    }
    app.handle_action(ChromeAction::SelectRailEntity(order[4].clone()), 106.0);
    app.sync_stage_tiling(None).unwrap();
    app.sync_stage_tiling(None).unwrap();
    assert_eq!(app.tiler.active_tiled_entity_ids, [0, 1, 4].map(|i| order[i].clone()));
    assert_eq!(app.pinned_ids, [0, 1, 5].map(|i| order[i].clone()));
    app.tiler.restore_all_borrowed();
    let _ = std::fs::remove_file(capabilities);
}

#[test]
fn stage_reselect_retiles_window_that_changed_and_then_focuses_it() {
    let journal = temp_journal("reselect-tile");
    let capabilities = temp_journal("reselect-caps");
    let monitor = WinMonitor::simulated(
        r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 1920.0, 1080.0), 40.0, 100, true,
    );
    let original = Rect::new(100.0, 140.0, 650.0, 450.0);
    let insets = DwmBorderInsets::ZERO;
    let hwnd = 5123;
    let mut ops = MockWin32Ops::default();
    ops.insert(MockWindowState::new(hwnd, original, insets));
    let mut app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 1,
            initial_mode: ViewMode::Stage,
            journal_path: journal,
            capabilities_path: Some(capabilities.clone()),
            agents_config_path: None,
            quotas_dir: None,
        },
        ops,
    );
    let discovered = make_discovered(
        hwnd, 321, "LayoutFixture", "Test window", "Win32App", original, insets, monitor.dpi,
    );
    app.set_monitors(vec![monitor]);
    app.refresh_windows(&[discovered], None, 100.0);
    let id = app.entities[0].id.clone();
    app.sync_stage_tiling(None).unwrap();
    let tiled = app.tiler.ops.get_window_rect(hwnd).unwrap();
    assert!(tiled.width > original.width);
    let warm = app.sync_stage_tiling(None).unwrap();
    assert!(warm.skipped_settled_hwnds.contains(&hwnd));

    assert!(app.tiler.ops.set_window_rect_single(hwnd, original, true));
    app.handle_action(ChromeAction::SelectEntity(id), 101.0);
    assert_eq!(app.tiler.ops.foreground_hwnd, None);
    assert_eq!(app.tiler.ops.get_window_rect(hwnd), Some(original));
    app.sync_stage_tiling(None).unwrap();
    assert_eq!(app.tiler.ops.get_window_rect(hwnd), Some(tiled));
    assert_eq!(app.tiler.ops.foreground_hwnd, Some(hwnd));

    assert_eq!(app.tiler.restore_all_borrowed(), 1);
    let _ = std::fs::remove_file(capabilities);
}

#[test]
fn integration_cli_self_test_version_and_restore_windows() {
    #[cfg(windows)]
    let _serial = SESSION_ENTRY_TEST_LOCK.lock().unwrap();
    let bin = env!("CARGO_BIN_EXE_Stage");

    let ver = std::process::Command::new(bin)
        .arg("--version")
        .output()
        .expect("failed to execute Stage --version");
    assert!(ver.status.success());
    let ver_stdout = String::from_utf8_lossy(&ver.stdout);
    assert!(ver_stdout.contains("Stage 0.1.0"));

    let st = std::process::Command::new(bin)
        .arg("--self-test")
        .output()
        .expect("failed to execute Stage --self-test");
    assert!(
        st.status.success(),
        "Stage --self-test failed: {}",
        String::from_utf8_lossy(&st.stderr)
    );
    assert!(String::from_utf8_lossy(&st.stdout).contains("PASS"));

    let jpath = temp_journal("cli-restore");
    std::fs::write(
        &jpath,
        br#"{"app-test":{"entityId":"app-test","pid":123,"bundleId":"win32.test","windowHandle":999,"windowTitle":"Test","x":10.0,"y":20.0,"width":800.0,"height":600.0}}"#,
    )
    .unwrap();
    let before = std::fs::read(&jpath).unwrap();
    let res = std::process::Command::new(bin)
        .arg("--restore-windows")
        .arg("--journal")
        .arg(&jpath)
        .output()
        .expect("failed to execute Stage --restore-windows");
    if cfg!(windows) {
        assert!(res.status.success());
        assert!(
            !jpath.exists(),
            "--restore-windows must clear recovered journal.json"
        );
    } else {
        // A non-Win32 process cannot establish that HWND 999 is gone on Windows.
        assert!(!res.status.success());
        assert!(String::from_utf8_lossy(&res.stderr).contains("requires Windows"));
        assert_eq!(std::fs::read(&jpath).unwrap(), before);
        let mut ops = MockWin32Ops::default();
        let result = StageTiler::recover_with_ops(&mut ops, &jpath).unwrap();
        assert_eq!((result.gone, result.restored, result.pending), (1, 0, 0));
        assert!(!jpath.exists());
    }

    // Also verify combined `--self-test --bench` CLI invocation!
    let sb = std::process::Command::new(bin)
        .arg("--self-test")
        .arg("--bench")
        .output()
        .expect("failed to execute Stage --self-test --bench");
    assert!(
        sb.status.success(),
        "Stage --self-test --bench failed: {}",
        String::from_utf8_lossy(&sb.stderr)
    );
    let sb_out = String::from_utf8_lossy(&sb.stdout);
    assert!(sb_out.contains("PASS"));
    assert!(sb_out.contains("adaptive_stranger_tiling_5_archetypes"));
    assert!(sb_out.contains("noisy_100_app_marquee_fairness_60fps"));
}

#[test]
fn integration_cli_retains_corrupt_and_failed_recovery_journals() {
    #[cfg(windows)]
    let _serial = SESSION_ENTRY_TEST_LOCK.lock().unwrap();
    let bin = env!("CARGO_BIN_EXE_Stage");
    let jpath = temp_journal("cli-restore-failure");
    let cases: &[&[u8]] = &[
        br#"{"entries":["#,
        br#"{"entityId":"fixture","pid":0,"windowHandle":0,"windowTitle":"Fixture","x":10,"y":20,"width":800,"height":600}"#,
    ];
    for bytes in cases {
        std::fs::write(&jpath, bytes).unwrap();
        let result = std::process::Command::new(bin)
            .arg("--restore-windows")
            .arg("--journal")
            .arg(&jpath)
            .output()
            .unwrap();
        assert!(!result.status.success());
        assert!(result.stdout.is_empty());
        assert!(String::from_utf8_lossy(&result.stderr).contains("restore failed"));
        assert_eq!(std::fs::read(&jpath).unwrap(), *bytes);
    }

    #[cfg(windows)]
    {
        let result = std::process::Command::new(bin)
            .arg("--spatial")
            .arg("--smoke-exit-ms")
            .arg("100")
            .arg("--journal")
            .arg(&jpath)
            .output()
            .unwrap();
        assert!(!result.status.success());
        assert!(String::from_utf8_lossy(&result.stderr).contains("startup: restore failed"));
        assert_eq!(std::fs::read(&jpath).unwrap(), cases[1]);
    }
    std::fs::remove_file(&jpath).unwrap();
}

#[cfg(windows)]
#[test]
fn integration_windows_gui_and_terminal_use_the_correct_subsystems() {
    let _serial = SESSION_ENTRY_TEST_LOCK.lock().unwrap();
    let gui = env!("CARGO_BIN_EXE_Stage");
    let cli = env!("CARGO_BIN_EXE_Stage-cli");
    let subsystem = |path| {
        let image = std::fs::read(path).unwrap();
        assert_eq!(&image[..2], b"MZ");
        let pe = u32::from_le_bytes(image[0x3c..0x40].try_into().unwrap()) as usize;
        assert_eq!(&image[pe..pe + 4], b"PE\0\0");
        let field = pe + 24 + 68;
        u16::from_le_bytes(image[field..field + 2].try_into().unwrap())
    };
    assert_eq!(subsystem(gui), 2, "Stage.exe must start as a Windows GUI");
    assert_eq!(subsystem(cli), 3, "Stage-cli.exe must behave as a console tool");

    let test = std::process::Command::new(cli)
        .arg("--self-test")
        .output()
        .unwrap();
    assert!(test.status.success());
    assert!(String::from_utf8_lossy(&test.stdout).contains("PASS"));

    let path = temp_journal("console-entry-restore");
    let corrupt = b"{";
    std::fs::write(&path, corrupt).unwrap();
    let failure = std::process::Command::new(cli)
        .arg("--restore-windows")
        .arg("--journal")
        .arg(&path)
        .output()
        .unwrap();
    assert_eq!(failure.status.code(), Some(1));
    assert!(failure.stdout.is_empty());
    assert!(String::from_utf8_lossy(&failure.stderr).contains("restore failed"));
    assert_eq!(std::fs::read(&path).unwrap(), corrupt);

    std::fs::write(&path, b"{}").unwrap();
    let success = std::process::Command::new(cli)
        .arg("--restore-windows")
        .arg("--journal")
        .arg(&path)
        .output()
        .unwrap();
    assert!(success.status.success());
    assert!(String::from_utf8_lossy(&success.stdout).contains("restore complete"));
    assert!(!path.exists());
}

#[cfg(windows)]
#[test]
fn integration_session_reservation_rejects_duplicate_launch_and_concurrent_restore() {
    use stage_win::platform::single_instance::SessionInstance;

    let _serial = SESSION_ENTRY_TEST_LOCK.lock().unwrap();
    let instance = SessionInstance::try_acquire().unwrap().expect("unused session");
    let path = temp_journal("guarded-recovery");
    let payload = b"{}";
    std::fs::write(&path, payload).unwrap();

    let cli = env!("CARGO_BIN_EXE_Stage-cli");
    let duplicate = std::process::Command::new(env!("CARGO_BIN_EXE_Stage"))
        .arg("--spatial")
        .arg("--smoke-exit-ms=150")
        .arg("--journal")
        .arg(&path)
        .output()
        .unwrap();
    assert!(duplicate.status.success());
    assert_eq!(String::from_utf8_lossy(&duplicate.stdout).trim(), "Stage is already running.");
    assert_eq!(std::fs::read(&path).unwrap(), payload);

    let try_recovery = || {
        std::process::Command::new(cli)
            .arg("--restore-windows")
            .arg("--journal")
            .arg(&path)
            .output()
            .unwrap()
    };
    let busy = try_recovery();
    assert_eq!(busy.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&busy.stderr).contains("Stage is already running"));
    assert_eq!(std::fs::read(&path).unwrap(), payload);

    let self_test = std::process::Command::new(cli)
        .arg("--self-test")
        .output()
        .unwrap();
    assert!(self_test.status.success());

    drop(instance);
    assert!(try_recovery().status.success());
    assert!(!path.exists());
}

// ============================================================================
// 8. Round 2 Universal Stranger-App Discovery, Style Probes & UWP CoreWindow
// ============================================================================

#[test]
fn unit_universal_stranger_runtime_style_probes_and_uwp_core_window() {
    let dpi = DpiScale::from_percent(125);
    let insets = DwmBorderInsets { left: 7.0, top: 0.0, right: 7.0, bottom: 7.0 };

    // Runtime classification across all major Windows UI frameworks.
    assert_eq!(classify_runtime_kind("Chrome_WidgetWin_1", "Notion", false), WindowRuntimeKind::Electron);
    assert_eq!(classify_runtime_kind("Chrome_WidgetWin_1", "chrome", false), WindowRuntimeKind::Chromium);
    assert_eq!(classify_runtime_kind("Chrome_WidgetWin_1", "msedge", false), WindowRuntimeKind::Chromium);
    assert_eq!(classify_runtime_kind("Qt5QWindowIcon", "qBittorrent", false), WindowRuntimeKind::Qt);
    assert_eq!(classify_runtime_kind("Qt6QWindow", "Telegram", false), WindowRuntimeKind::Qt);
    assert_eq!(classify_runtime_kind("SunAwtFrame", "idea64", false), WindowRuntimeKind::Java);
    assert_eq!(classify_runtime_kind("HwndWrapper[LinQPad;;abcd]", "LINQPad", false), WindowRuntimeKind::Wpf);
    assert_eq!(classify_runtime_kind("WindowsForms10.Window.8.app.0.33c0d9d", "KeePass", false), WindowRuntimeKind::WinForms);
    assert_eq!(classify_runtime_kind("CASCADIA_HOSTING_WINDOW_CLASS", "WindowsTerminal", false), WindowRuntimeKind::Terminal);
    assert_eq!(classify_runtime_kind("mintty", "mintty", false), WindowRuntimeKind::Terminal);
    assert_eq!(classify_runtime_kind("ApplicationFrameWindow", "CalculatorApp", false), WindowRuntimeKind::Uwp);
    assert_eq!(classify_runtime_kind("Win32Class", "AdminTool", true), WindowRuntimeKind::Elevated);

    // Style probe decoding.
    let fixed_probe = WindowStyleProbe::fixed_size_window();
    assert!(!fixed_probe.is_resizable_hint());
    assert!(fixed_probe.has_caption);
    assert!(!fixed_probe.is_dialog_or_floating_hint());

    let modal_probe = WindowStyleProbe::modal_dialog(1001);
    assert!(modal_probe.has_owner());
    assert!(modal_probe.is_dlg_modal_frame);
    assert!(modal_probe.is_dialog_or_floating_hint());

    let overlay_probe = WindowStyleProbe::floating_overlay(None);
    assert!(overlay_probe.is_no_activate);
    assert!(overlay_probe.is_tool_window);

    // UWP ApplicationFrameWindow with live CoreWindow vs suspended ghost frame vs cloaked.
    let active_uwp = DiscoveredWindow::simulated(
        9001, 501, "CalculatorApp", "Calculator", "ApplicationFrameWindow",
        Rect::new(50.0, 50.0, 480.0, 620.0), insets, dpi, WindowStyleProbe::standard_resizable(), false,
    );
    let mut ghost_uwp = active_uwp.clone();
    ghost_uwp.hwnd = 9002;
    ghost_uwp.uwp_has_core_window = false;
    let mut cloaked_uwp = active_uwp.clone();
    cloaked_uwp.hwnd = 9003;
    cloaked_uwp.is_cloaked = true;

    // Owned modal dialog & WS_EX_NOACTIVATE overlay must NOT be managed as main columns.
    let modal_dlg = DiscoveredWindow::simulated(
        9004, 502, "Blender", "Export FBX", "GHOST_WindowClass",
        Rect::new(200.0, 200.0, 520.0, 400.0), insets, dpi, modal_probe, false,
    );
    let osd_overlay = DiscoveredWindow::simulated(
        9005, 503, "VolumeOSD", "Volume", "NativeHWNDHost",
        Rect::new(50.0, 50.0, 400.0, 300.0), insets, dpi, overlay_probe, false,
    );

    assert!(should_manage_window(&active_uwp, 9999));
    assert!(!should_manage_window(&ghost_uwp, 9999));
    assert!(!should_manage_window(&cloaked_uwp, 9999));
    assert!(!should_manage_window(&modal_dlg, 9999));
    assert!(!should_manage_window(&osd_overlay, 9999));
    assert_eq!(active_uwp.classify_role(None), WindowRole::Main);
    assert!(matches!(modal_dlg.classify_role(None), WindowRole::Sheet | WindowRole::Popup));

    // Bundle ID non-collision checks.
    assert_ne!(canonical_bundle_id("WeChat", "WeChat"), canonical_bundle_id("WXWork", "WeCom"));
    assert_ne!(canonical_bundle_id("Code", "VS Code"), canonical_bundle_id("Cursor", "Cursor"));
    assert_ne!(canonical_bundle_id("Code", "VS Code"), canonical_bundle_id("Windsurf", "Windsurf"));
}

// ============================================================================
// 9. Round 2 Adaptive Stranger-App Tiling, Centering & Zero-Oscillation PBT
// ============================================================================

#[test]
fn prop_adaptive_stranger_tiling_centering_and_zero_oscillation() {
    let mut rng = Prng::new(0x57A6E_2026);
    let insets = DwmBorderInsets { left: 7.0, top: 0.0, right: 7.0, bottom: 7.0 };

    for trial in 0..60 {
        let jpath = temp_journal(&format!("prop-stranger-{}", trial));
        let dpi_pct = [100u32, 125, 150, 200][rng.range_usize(0, 3)];
        let scale = dpi_pct as f64 / 100.0;
        let logical_w = rng.range_f64(1360.0, 2560.0).round();
        let logical_h = rng.range_f64(820.0, 1440.0).round();
        let origin_x = if trial % 2 == 0 { 0.0 } else { -(logical_w * scale).round() };
        let mon = WinMonitor::simulated(
            r"\\.\DISPLAY1",
            Rect::new(origin_x, 0.0, (logical_w * scale).round(), (logical_h * scale).round()),
            (40.0 * scale).round(),
            dpi_pct,
            true,
        );

        let mut ops = MockWin32Ops::default();
        let mut discovered = Vec::new();

        // Archetype 0: Fixed-size Settings window (smaller than 2-col slot)
        let fw = rng.range_f64(360.0, 500.0).round() * scale;
        let fh = rng.range_f64(320.0, 480.0).round() * scale;
        let mut s_fixed = MockWindowState::new(9100, Rect::new(origin_x + 40.0, 40.0, fw, fh), insets);
        s_fixed.style_probe = WindowStyleProbe::fixed_size_window();
        s_fixed.fixed_visible_size_px = Some((fw, fh));
        discovered.push(DiscoveredWindow::simulated(
            9100, 1001, "ControlPanelTool", "Device Settings", "Win32DialogMain",
            s_fixed.visible_rect(), insets, mon.dpi, s_fixed.style_probe, false,
        ));
        ops.insert(s_fixed);

        // Archetype 1: Aspect-locked Video Player (16:9 or 4:3)
        let ar = if trial % 2 == 0 { 16.0 / 9.0 } else { 4.0 / 3.0 };
        let mut s_aspect = MockWindowState::new(
            9101,
            Rect::new(origin_x + 80.0, 60.0, (640.0 * scale).round(), (360.0 * scale).round()),
            insets,
        );
        s_aspect.aspect_ratio = Some(ar);
        discovered.push(DiscoveredWindow::simulated(
            9101, 1002, "MpvPlayer", "Sample.mkv", "mpv",
            s_aspect.visible_rect(), insets, mon.dpi, s_aspect.style_probe, false,
        ));
        ops.insert(s_aspect);

        // Archetype 2: Character-grid Terminal (8x16 or 10x20 cell snapping)
        let cell = if trial % 2 == 0 { (8.0, 16.0) } else { (10.0, 20.0) };
        let mut s_grid = MockWindowState::new(
            9102,
            Rect::new(origin_x + 120.0, 80.0, (640.0 * scale).round(), (480.0 * scale).round()),
            insets,
        );
        s_grid.grid_step_px = Some((cell.0 * scale, cell.1 * scale));
        discovered.push(DiscoveredWindow::simulated(
            9102, 1003, "PuTTY", "prod-box — PuTTY", "PuTTY",
            s_grid.visible_rect(), insets, mon.dpi, s_grid.style_probe, false,
        ));
        ops.insert(s_grid);

        let desired_cols = rng.range_usize(1, 3);
        let mut app = StageApp::new(
            9999,
            LaunchConfig {
                theme: ThemeTone::Dusk,
                columns: desired_cols,
                initial_mode: ViewMode::Stage,
                journal_path: jpath.clone(),
                capabilities_path: None,
                agents_config_path: None,
                quotas_dir: None,
            },
            ops,
        );
        app.set_monitors(vec![mon.clone()]);
        app.refresh_windows(&discovered, Some(9100), 100.0);

        // Allow up to 2 passes to observe + adaptively center, then run 6 steady-state passes.
        let _ = app.sync_stage_tiling(None).unwrap();
        let res_settled = app.sync_stage_tiling(None).unwrap();
        let move_counts_after_settle: HashMap<u64, usize> = app
            .tiler
            .ops
            .windows
            .iter()
            .map(|(&h, w)| (h, w.move_count))
            .collect();

        for _ in 0..6 {
            let _ = app.sync_stage_tiling(None).unwrap();
        }

        // Invariant 1: ZERO resize ping-pong oscillation after convergence!
        for (&h, w) in &app.tiler.ops.windows {
            assert_eq!(
                w.move_count, move_counts_after_settle[&h],
                "trial {} hwnd {} oscillated after settling ({} -> {})",
                trial, h, move_counts_after_settle[&h], w.move_count
            );
        }

        // Invariant 2: Strict containment inside each equal-width column slot & zero neighbor overlap!
        let mut visible_rects = Vec::new();
        for plan in &res_settled.plans {
            let col_phys = mon.logical_to_physical(plan.logical_column_rect);
            let actual = app.tiler.ops.get_dwm_extended_frame_bounds(plan.hwnd).unwrap();
            let tol = Rect::new(col_phys.x - 3.0, col_phys.y - 3.0, col_phys.width + 6.0, col_phys.height + 6.0);
            assert!(
                tol.contains_rect(actual),
                "trial {} hwnd {} actual {:?} escaped column {:?}",
                trial, plan.hwnd, actual, col_phys
            );
            // If window is noticeably smaller than its column, verify adaptive centering!
            if actual.width + 16.0 < col_phys.width {
                assert!(
                    (actual.mid_x() - col_phys.mid_x()).abs() <= 4.0 * scale,
                    "trial {} hwnd {} not horizontally centered: actual {:?} vs col {:?}",
                    trial, plan.hwnd, actual, col_phys
                );
            }
            if actual.height + 16.0 < col_phys.height {
                assert!(
                    (actual.mid_y() - col_phys.mid_y()).abs() <= 4.0 * scale,
                    "trial {} hwnd {} not vertically centered: actual {:?} vs col {:?}",
                    trial, plan.hwnd, actual, col_phys
                );
            }
            visible_rects.push(actual);
        }
        visible_rects.sort_by(|a, b| a.x.total_cmp(&b.x));
        for pair in visible_rects.windows(2) {
            assert!(
                pair[0].max_x() <= pair[1].min_x() + 2.0,
                "trial {} stranger windows overlapped: {:?} vs {:?}",
                trial, pair[0], pair[1]
            );
        }

        // The original 16:9 rectangle is impossible while the video player
        // enforces 4:3. Require an outstanding original until that constraint lifts.
        let video_id = app.entities.iter().find(|e| e.window_id == Some(9101)).unwrap().id.clone();
        let video = app.tiler.journal.get(&video_id).cloned();
        let count = app.tiler.journal.len();
        let pending = usize::from(trial % 2 == 1 && video.is_some());
        assert_eq!(app.tiler.restore_all_borrowed(), count - pending);
        assert_eq!(app.tiler.journal.len(), pending);
        if pending == 1 {
            let disk = stage_win::engine::journal::StageJournal::open_or_new(jpath.clone()).unwrap();
            assert_eq!(disk.get(&video_id), video.as_ref());
            app.tiler.ops.windows.get_mut(&9101).unwrap().aspect_ratio = None;
            assert_eq!(app.tiler.restore_all_borrowed(), 1);
        }
        if let Some(original) = video {
            assert_eq!(app.tiler.ops.windows[&9101].outer_rect, original.bounds());
        }
        assert!(!jpath.exists());
    }
}

// ============================================================================
// 10. Round 2 UIPI Zero Journal Corruption & Universal Child-Popup Clamping PBT
// ============================================================================

#[test]
fn unit_uipi_elevated_access_denied_never_stalls_or_corrupts_journal() {
    let jpath = temp_journal("uipi-clean-journal");
    let mon = WinMonitor::simulated(r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 1920.0, 1080.0), 40.0, 100, true);
    let insets = DwmBorderInsets { left: 7.0, top: 0.0, right: 7.0, bottom: 7.0 };

    let mut ops = MockWin32Ops::default();
    let vis1 = Rect::new(50.0, 50.0, 800.0, 600.0);
    let vis2 = Rect::new(150.0, 80.0, 750.0, 550.0);
    ops.insert(MockWindowState::new(9201, vis1, insets));
    let mut s_uipi = MockWindowState::new(9202, vis2, insets);
    s_uipi.is_elevated = true;
    let orig_uipi = s_uipi.outer_rect;
    ops.insert(s_uipi);

    // Note: Intentionally mark `is_elevated = false` on d2 to simulate runtime UIPI surprise
    // (OpenProcess succeeded or wasn't flagged, then SetWindowPos returns ERROR_ACCESS_DENIED)!
    let d1 = make_discovered(9201, 201, "NotepadPP", "notes.txt", "Notepad++", vis1, insets, mon.dpi);
    let d2 = make_discovered(9202, 202, "Regedit", "Registry Editor", "RegEdit_RegEdit", vis2, insets, mon.dpi);

    let mut app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 2,
            initial_mode: ViewMode::Stage,
            journal_path: jpath.clone(),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        },
        ops,
    );
    app.set_monitors(vec![mon]);
    app.refresh_windows(&[d1, d2], Some(9201), 100.0);

    let res = app.sync_stage_tiling(None).unwrap();
    assert_eq!(res.skipped_elevated_hwnds, vec![9202]);
    assert_eq!(app.tiler.ops.get_window_rect(9202), Some(orig_uipi));
    // Crucial invariant: failed UIPI move MUST roll back its newly created journal entry!
    let uipi_eid = app.entities.iter().find(|e| e.window_id == Some(9202)).unwrap().id.clone();
    assert!(
        !app.tiler.journal.contains(&uipi_eid),
        "UIPI-blocked window must NEVER corrupt journal.json!"
    );
    assert_eq!(app.tiler.journal.len(), 1);
    assert!(app.tiler.uipi_blocked_hwnds.contains(&9202));

    let restored = app.tiler.restore_all_borrowed();
    assert_eq!(restored, 1);
    let _ = std::fs::remove_file(&jpath);
}

#[test]
fn prop_universal_stranger_child_popup_safe_zone_clamping() {
    let mut rng = Prng::new(0x9090_C1A0);
    let insets = DwmBorderInsets { left: 7.0, top: 0.0, right: 7.0, bottom: 7.0 };

    for trial in 0..80 {
        let dpi_pct = [100u32, 125, 150, 200][rng.range_usize(0, 3)];
        let scale = dpi_pct as f64 / 100.0;
        let origin_x = if trial % 2 == 0 { 0.0 } else { -(1920.0 * scale).round() };
        let mon = WinMonitor::simulated(
            r"\\.\DISPLAY1",
            Rect::new(origin_x, 0.0, (1920.0 * scale).round(), (1080.0 * scale).round()),
            (40.0 * scale).round(),
            dpi_pct,
            true,
        );
        let has_drawer = trial % 3 == 0;
        let phys_layout = mon.compute_physical_stage_layout(has_drawer);
        let safe = phys_layout.stage_slot;

        let mut ops = MockWin32Ops::default();
        // Parent stranger app window (any unfamiliar app).
        let parent_hwnd = 9300;
        ops.insert(MockWindowState::new(parent_hwnd, safe, insets));

        // Child popup/dialog/sheet overlapping top bar or bottom 40pt rail!
        let pw = rng.range_f64(260.0, 560.0).round() * scale;
        let ph = rng.range_f64(180.0, 420.0).round() * scale;
        let px = origin_x + rng.range_f64(20.0, 1400.0).round() * scale;
        let py = if trial % 2 == 0 {
            rng.range_f64(0.0, 40.0).round() * scale // infringes top bar!
        } else {
            mon.work_area.max_y() - ph + 30.0 * scale // infringes bottom 40pt rail!
        };
        let popup_hwnd = 9301;
        let mut pstate = MockWindowState::new(popup_hwnd, Rect::new(px, py, pw, ph), insets);
        pstate.style_probe = if trial % 2 == 0 {
            WindowStyleProbe::modal_dialog(parent_hwnd)
        } else {
            WindowStyleProbe::floating_overlay(Some(parent_hwnd))
        };
        ops.insert(pstate);

        let jpath = temp_journal(&format!("popup-{}", trial));
        let mut tiler = StageTiler::new(ops, jpath.clone());
        let outcome = tiler
            .clamp_popup_into_safe_zone(popup_hwnd, &mon, has_drawer)
            .expect("popup clamp outcome expected");
        assert!(
            matches!(outcome.role, WindowRole::Sheet | WindowRole::Popup | WindowRole::Utility),
            "trial {} unexpected role {:?}", trial, outcome.role
        );
        let tol_safe = Rect::new(safe.x - 2.0, safe.y - 2.0, safe.width + 4.0, safe.height + 4.0);
        assert!(
            tol_safe.contains_rect(outcome.after_visible),
            "trial {} clamped popup {:?} escaped safe_rect {:?}",
            trial, outcome.after_visible, safe
        );
        let _ = std::fs::remove_file(&jpath);
    }
}

// ============================================================================
// 11. Round 2 Universal Windows Quotas & Noisy 100-App Marquee Fairness PBT
// ============================================================================

#[test]
fn unit_universal_windows_quotas_fuzzy_json_symlinks_and_non_collision() {
    assert!(!discover_windows_quota_dirs().is_empty());

    let dir = std::env::temp_dir().join(format!(
        "stage-win-univ-quotas-{}",
        SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
    ));
    let target_dir = dir.join("linked_source");
    std::fs::create_dir_all(&target_dir).unwrap();

    // Fuzzy schema 1: used / limit (BUG-059 regression check: 350/1000 => 65% remaining, NEVER 0%!)
    std::fs::write(
        dir.join("windsurf.json"),
        br#"{"provider":"windsurf","name":"Windsurf","used":350,"limit":1000,"tok_s":88.5,"processNames":["Windsurf"]}"#,
    )
    .unwrap();
    // Fuzzy schema 2: credits_used / credits_limit for opencode (must NOT match VS Code "Code"!)
    std::fs::write(
        dir.join("opencode.json"),
        br#"{"provider":"opencode","name":"OpenCode","credits_used":20,"credits_limit":100,"processNames":["opencode"]}"#,
    )
    .unwrap();
    // Fuzzy schema 3: symlinked JSON file (BUG-060 symlink support!)
    let target_json = target_dir.join("custom_llm_real.json");
    std::fs::write(
        &target_json,
        br#"{"provider":"ollamagui","name":"OllamaGUI","remaining":72,"total":100,"matchAliases":["ollamagui"]}"#,
    )
    .unwrap();
    #[cfg(unix)]
    {
        let _ = std::os::unix::fs::symlink(&target_json, dir.join("ollamagui_link.json"));
    }
    #[cfg(windows)]
    {
        let _ = std::fs::copy(&target_json, dir.join("ollamagui_link.json"));
    }

    let dpi = DpiScale::STANDARD;
    let insets = DwmBorderInsets::ZERO;
    let mon = WinMonitor::simulated(r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 1920.0, 1080.0), 40.0, 100, true);
    let mut ops = MockWin32Ops::default();
    let vis = Rect::new(40.0, 40.0, 900.0, 650.0);
    for h in [9401u64, 9402, 9403] {
        ops.insert(MockWindowState::new(h, vis, insets));
    }
    let w1 = make_discovered(9401, 401, "Windsurf", "Windsurf — lib.rs", "Chrome_WidgetWin_1", vis, insets, dpi);
    let w2 = make_discovered(9402, 402, "Code", "Visual Studio Code", "Chrome_WidgetWin_1", vis, insets, dpi);
    let w3 = make_discovered(9403, 403, "OllamaGUI", "OllamaGUI — Llama 3", "Qt6QWindowIcon", vis, insets, dpi);

    let jpath = temp_journal("univ-quota-match");
    let mut app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 2,
            initial_mode: ViewMode::Stage,
            journal_path: jpath.clone(),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: Some(dir.clone()),
        },
        ops,
    );
    app.set_monitors(vec![mon]);
    app.refresh_windows(&[w1, w2, w3], Some(9401), 1_700_000_050.0);
    app.refresh_local_quotas(&dir, 1_700_000_050.0);
    let _ = app.sync_stage_tiling(None);

    let ws_id = app.entities.iter().find(|e| e.window_id == Some(9401)).unwrap().id.clone();
    let code_id = app.entities.iter().find(|e| e.window_id == Some(9402)).unwrap().id.clone();
    let ollama_id = app.entities.iter().find(|e| e.window_id == Some(9403)).unwrap().id.clone();

    let ws_rem = app.matched_quota_accounts[&ws_id].windows[0].remaining_percent();
    assert!((ws_rem - 65.0).abs() <= 0.5, "used:350/limit:1000 must yield 65% remaining, got {}", ws_rem);
    assert!(
        !app.matched_quota_accounts.contains_key(&code_id),
        "VS Code ('Code') MUST NOT collide with OpenCode!"
    );
    assert!(
        app.matched_quota_accounts.contains_key(&ollama_id),
        "Symlinked universal quota JSON must match stranger app OllamaGUI"
    );
    // Bottom rail pills expose matched universal quota badges!
    let ws_pill = app.bottom_rail.items.iter().find(|p| p.entity_id == ws_id).unwrap();
    assert!(ws_pill.quota_badge.as_deref().unwrap_or("").contains("65%"));

    let _ = app.tiler.restore_all_borrowed();
    let _ = std::fs::remove_dir_all(&dir);
    let _ = std::fs::remove_file(&jpath);
}

#[test]
fn prop_noisy_100_app_marquee_fairness_wraparound_and_click_to_focus() {
    let dpi = DpiScale::STANDARD;
    let insets = DwmBorderInsets::ZERO;
    let mut ops = MockWin32Ops::default();
    let mut wins = Vec::with_capacity(100);
    for i in 0..100u64 {
        let hwnd = 9500 + i;
        let vis = Rect::new(40.0, 40.0, 800.0, 600.0);
        ops.insert(MockWindowState::new(hwnd, vis, insets));
        wins.push(make_discovered(
            hwnd,
            5000 + i as u32,
            &format!("App{:03}", i),
            &format!("Project {:03}", i),
            "Win32App",
            vis,
            insets,
            dpi,
        ));
    }

    let jpath = temp_journal("marquee-100");
    let mut app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 2,
            initial_mode: ViewMode::Spatial,
            journal_path: jpath.clone(),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        },
        ops,
    );
    app.refresh_windows(&wins, Some(9500), 3000.0);

    // Noisy App000 spams 20 updates; quiet stranger apps emit real events.
    for t in 1..=20 {
        wins[0].title = format!("Compiling module {}%", (t * 4) % 90 + 1);
        if t == 12 {
            wins[15].title = "(5) Messages — App015".to_string();
            wins[63].title = "Downloading archive 74% — App063".to_string();
            wins[88].title = "Error: build failed — App088".to_string();
        }
        app.refresh_windows(&wins, Some(9500), 3000.0 + t as f64);
    }

    // Anti-spam fairness: quiet apps appear; spammer cannot monopolize ticker.
    assert!(app.marquee.items.iter().any(|s| s.text.contains("App015")));
    assert!(app.marquee.items.iter().any(|s| s.text.contains("App063")));
    assert!(app.marquee.items.iter().any(|s| s.text.contains("App088")));
    let spam_slots = app.marquee.items.iter().filter(|s| s.text.contains("App000")).count();
    assert!(spam_slots <= 2, "Noisy app monopolized {} marquee slots", spam_slots);

    // Seamless wraparound frame math across [640, 10000] viewport widths + hover pause!
    for vw in [640.0, 1280.0, 1920.0, 3840.0, 5120.0, 10000.0] {
        let f = app.marquee.advance_viewport(0.016, vw);
        assert!(f.cycle_width.is_finite() && f.cycle_width > 0.0);
        assert!(f.primary_x.is_finite() && f.secondary_x.is_finite());
        if f.should_scroll {
            assert!((f.repeat_count as f64) * f.cycle_width >= vw + f.cycle_width - 1.0);
        }
    }
    let before_pause = app.marquee.elapsed_secs;
    app.marquee.paused_on_hover = true;
    let _ = app.marquee.advance_viewport(0.5, 1920.0);
    assert_eq!(app.marquee.elapsed_secs, before_pause);
    app.marquee.paused_on_hover = false;

    // Click-to-focus ANY stranger window from marquee (App088)!
    let seg88 = app
        .marquee
        .items
        .iter()
        .find(|s| s.text.contains("App088"))
        .cloned()
        .expect("App088 must be present in marquee");
    let frame = app.marquee.frame_for_viewport(1600.0);
    let click_x = 16.0 + frame.primary_x + seg88.start_x + seg88.width_px * 0.5;
    let focused_id = app.click_marquee_at(click_x, 16.0, 1600.0, 3030.0);
    assert!(focused_id.is_some());
    assert_eq!(app.tiler.ops.foreground_hwnd, Some(9588));

    // Also verify run_benchmarks() completes cleanly with finite ops/sec.
    let bench = run_benchmarks();
    assert_eq!(bench.entries.len(), 5);
    for e in &bench.entries {
        assert!(e.ops_per_sec.is_finite() && e.ops_per_sec > 0.0);
    }

    let _ = std::fs::remove_file(&jpath);
}

// ============================================================================
// 12. Z3 Counterexample Regression PBTs (INV-041a/b/c, INV-038a, INV-040b)
// ============================================================================

#[test]
fn prop_z3_round2_counterexamples_all_fixed() {
    // INV-041a: Endpoint rounding guarantees ZERO 1px physical overlap on adjacent logical
    // columns across ALL 8 Windows DPIs (100%..300%) and negative virtual-desktop origins!
    let dpis = [100u32, 125, 150, 175, 200, 225, 250, 300];
    let origins = [-3840.0, -1920.0, -640.0, 0.0, 1920.0];
    // Exact Z3 counterexample at 150% DPI: col1=(429, 417) and col2=(846, 417).
    let d150 = DpiScale::from_percent(150);
    let p1 = d150.local_logical_to_virtual_physical(Rect::new(429.0, 100.0, 417.0, 800.0), 0.0, 0.0);
    let p2 = d150.local_logical_to_virtual_physical(Rect::new(846.0, 100.0, 417.0, 800.0), 0.0, 0.0);
    assert!(
        p1.max_x() <= p2.min_x(),
        "INV-041a regression at 150% DPI: p1 {:?} overlapped p2 {:?}",
        p1, p2
    );
    let mut rng = Prng::new(0x041A_2300);
    for &dpi_pct in &dpis {
        let dpi = DpiScale::from_percent(dpi_pct);
        for &ox in &origins {
            for _ in 0..40 {
                let x0 = rng.range_f64(0.0, 600.0).round();
                let w1 = rng.range_f64(240.0, 700.0).round();
                let w2 = rng.range_f64(240.0, 700.0).round();
                let c1 = dpi.local_logical_to_virtual_physical(Rect::new(x0, 96.0, w1, 600.0), ox, -100.0);
                let c2 = dpi.local_logical_to_virtual_physical(Rect::new(x0 + w1, 96.0, w2, 600.0), ox, -100.0);
                assert!(
                    c1.max_x() <= c2.min_x(),
                    "INV-041a overlap at {}% DPI ox={}: {:?} vs {:?}",
                    dpi_pct, ox, c1, c2
                );
            }
        }
    }

    // INV-041c: CJK UWP apps ("设置" vs "计算器") hosted under shared ApplicationFrameHost
    // MUST NEVER collide on canonical_bundle_id!
    let b_settings_zh = canonical_bundle_id("ApplicationFrameHost", "设置");
    let b_calc_zh = canonical_bundle_id("ApplicationFrameHost", "计算器");
    let b_settings_en = canonical_bundle_id("ApplicationFrameHost", "Settings");
    assert_ne!(b_settings_zh, b_calc_zh);
    assert_ne!(b_settings_zh, "uwp.app");
    assert_ne!(b_calc_zh, "uwp.app");
    assert_eq!(b_settings_en, "uwp.settings");

    // INV-038a: WinEventGuardian MUST NOT hijack an unrelated foreign foreground main window,
    // while still clamping actual owned child dialogs/popups!
    let mon = WinMonitor::simulated(r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 1920.0, 1080.0), 40.0, 100, true);
    let safe = mon.compute_physical_stage_layout(false).stage_slot;
    let mut g = WinEventGuardian::new(9999);
    g.update_active_sets(true, [101, 102], [501, 502]);
    let foreign_main_rect = Rect::new(200.0, 20.0, 1000.0, 700.0);
    assert_eq!(
        g.process_event_with_role(
            WinEvent { kind: WinEventKind::Foreground, hwnd: 777, pid: 77 },
            Some(foreign_main_rect),
            Some(mon.work_area),
            Some(safe),
            Some(WindowStyleProbe::standard_resizable()),
            None,
        ),
        WinEventAction::None,
        "INV-038a: unrelated foreign foreground main window must NOT be clamped!"
    );
    assert_eq!(
        g.process_event_with_role(
            WinEvent { kind: WinEventKind::Foreground, hwnd: 778, pid: 10 },
            Some(Rect::new(300.0, 15.0, 420.0, 300.0)),
            Some(mon.work_area),
            Some(safe),
            Some(WindowStyleProbe::modal_dialog(101)),
            Some(safe),
        ),
        WinEventAction::ClampPopup { hwnd: 778 },
        "INV-038a: owned child modal dialog overlapping top bar MUST be clamped!"
    );

    // INV-040b: MarqueeState NaN speed & extreme dt (1e308) immunity!
    let mut m_nan = MarqueeState::new(f64::NAN);
    assert!(m_nan.speed_px_per_sec.is_finite() && m_nan.speed_px_per_sec >= 8.0);
    m_nan.advance(1e308, 500.0);
    assert!(
        m_nan.scroll_offset_px.is_finite()
            && m_nan.scroll_offset_px >= 0.0
            && m_nan.scroll_offset_px < 500.0,
        "INV-040b: extreme dt produced non-finite or out-of-range offset {}",
        m_nan.scroll_offset_px
    );
    m_nan.advance(f64::INFINITY, 500.0);
    m_nan.advance(f64::NAN, 500.0);
    assert!(m_nan.scroll_offset_px.is_finite() && m_nan.elapsed_secs.is_finite());
}

// ============================================================================
// 13. Zero-Edge-Gap Flush Geometry & Unified Single 44pt Top Bar (Req #116 / INV-044)
// ============================================================================

#[test]
fn prop_zero_edge_gap_flush_layout_and_4state_top_bar_toggles() {
    let mut rng = Prng::new(0x0044_7600);
    let dpis = [100u32, 125, 150, 175, 200, 225, 250, 300];

    // Verify ALL 4 toggle states stay at unified single 44pt top bar height (NO Row 2)!
    for &(q, m) in &[(true, true), (true, false), (false, true), (false, false)] {
        assert_eq!(StageLayout::effective_top_bar_height(q, m), 44.0);
        assert_eq!(stage_win::ui::chrome::effective_top_bar_height(q, m), 44.0);
    }

    // Verify TopBarLayout center partition across [640..5120]pt × all 4 toggle states:
    // strict containment, zero overlap, exact 4-state center slots, NO duplicate SetColumns in top bar!
    for &w in &[640.0, 660.0, 860.0, 1024.0, 1440.0, 1920.0, 2560.0, 3840.0, 5120.0] {
        for &(q, m) in &[(true, true), (true, false), (false, true), (false, false)] {
            let tb = stage_win::ui::TopBarLayout::compute(w, 44.0, q, m);
            assert_eq!(tb.bounds, Rect::new(0.0, 0.0, w, 44.0));
            assert_eq!(tb.quota_rect.is_some(), q);
            assert_eq!(tb.marquee_rect.is_some(), m);
            assert!(
                !tb.static_control_actions()
                    .iter()
                    .any(|(_, a)| matches!(a, ChromeAction::SetColumns(_))),
                "TopBar must NEVER host duplicate 1/2/3 SetColumns switcher!"
            );
            let mut zones = vec![tb.left_rect, tb.quota_toggle_rect, tb.feed_toggle_rect];
            if let Some(qr) = tb.quota_rect {
                zones.push(qr);
            }
            if let Some(mr) = tb.marquee_rect {
                zones.push(mr);
            }
            for &z in &zones {
                assert!(
                    tb.bounds.contains_rect(z),
                    "TopBar zone {:?} escaped bounds {:?} (q={}, m={})",
                    z,
                    tb.bounds,
                    q,
                    m
                );
            }
            for i in 0..zones.len() {
                for j in (i + 1)..zones.len() {
                    assert!(
                        !zones[i].overlaps_strictly(zones[j]),
                        "TopBar zones overlapped at width={} (q={}, m={}): {:?} vs {:?}",
                        w,
                        q,
                        m,
                        zones[i],
                        zones[j]
                    );
                }
            }
        }
    }

    for trial in 0..80 {
        let dpi_pct = dpis[rng.range_usize(0, dpis.len() - 1)];
        let scale = dpi_pct as f64 / 100.0;
        let logical_w = rng.range_f64(900.0, 2560.0).round();
        let logical_h = rng.range_f64(640.0, 1600.0).round();
        let ox = if trial % 2 == 0 { 0.0 } else { -(logical_w * scale).round() };
        let mon = WinMonitor::simulated(
            r"\\.\DISPLAY1",
            Rect::new(ox, 0.0, (logical_w * scale).round(), (logical_h * scale).round()),
            (40.0 * scale).round(),
            dpi_pct,
            true,
        );
        let has_drawer = trial % 2 == 0;
        let l44 = mon.compute_logical_stage_layout_with_top_bar(has_drawer, 44.0);
        let l_def = mon.compute_logical_stage_layout(has_drawer);
        assert_eq!(l44, l_def);
        let local_w = mon.local_logical_work_area();

        // Exact flush zero-edge-gap & 2D area conservation on symmetric 44pt top/bottom logical layout!
        assert_eq!(l44.top_bar.min_x(), 0.0);
        assert_eq!(l44.top_bar.min_y(), 0.0);
        assert_eq!(l44.top_bar.height, 44.0);
        assert_eq!(l44.top_bar.max_x(), local_w.width);
        assert_eq!(l44.stage_slot.min_x(), 0.0);
        assert_eq!(l44.stage_slot.min_y(), l44.top_bar.max_y());
        assert_eq!(l44.stage_slot.height, local_w.height - 88.0);
        assert_eq!(l44.ribbon_scroll_bar.min_x(), 0.0);
        assert_eq!(l44.ribbon_scroll_bar.height, 44.0);
        assert_eq!(l44.ribbon_scroll_bar.min_y(), l44.stage_slot.max_y());
        assert_eq!(l44.ribbon_scroll_bar.max_x(), local_w.width);
        assert_eq!(l44.ribbon_scroll_bar.max_y(), local_w.height);
        if has_drawer {
            assert_eq!(
                l44.right_drawer.min_x() - l44.stage_slot.max_x(),
                StageLayout::DRAWER_GAP
            );
            assert_eq!(l44.right_drawer.max_x(), local_w.width);
        } else {
            assert_eq!(l44.stage_slot.max_x(), local_w.width);
        }

        // Endpoint-rounded physical flush adjacency + crisp 4pt drawer gap (ZERO overlap, ZERO 1px seam)!
        let p44 = mon.compute_physical_stage_layout_with_top_bar(has_drawer, 44.0);
        assert_eq!(p44.top_bar.max_y(), p44.stage_slot.min_y());
        assert_eq!(p44.stage_slot.max_y(), p44.ribbon_scroll_bar.min_y());
        if has_drawer {
            let expected_drawer_gap = (StageLayout::DRAWER_GAP * scale).floor();
            assert!(
                p44.right_drawer.min_x() - p44.stage_slot.max_x() >= expected_drawer_gap,
                "physical drawer gap {} < {} at {}% DPI",
                p44.right_drawer.min_x() - p44.stage_slot.max_x(),
                expected_drawer_gap,
                dpi_pct
            );
            assert!(!p44.stage_slot.overlaps_strictly(p44.right_drawer));
        }
    }

    // Verify StageApp 4-state ToggleQuotaStrip / ToggleActivityMarquee transitions:
    // top bar stays uniformly 44pt across ALL 4 states while toggling Quota/Marquee cleanly.
    let jpath = temp_journal("4state-app");
    let mon = WinMonitor::simulated(r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 1920.0, 1080.0), 40.0, 100, true);
    let mut ops = MockWin32Ops::default();
    let vis = Rect::new(50.0, 50.0, 800.0, 600.0);
    ops.insert(MockWindowState::new(9601, vis, DwmBorderInsets::ZERO));
    let dw = make_discovered(9601, 601, "Windsurf", "Windsurf", "Chrome_WidgetWin_1", vis, DwmBorderInsets::ZERO, mon.dpi);

    let mut app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 1,
            initial_mode: ViewMode::Stage,
            journal_path: jpath.clone(),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        },
        ops,
    );
    app.set_monitors(vec![mon]);
    app.refresh_windows(&[dw], Some(9601), 100.0);
    assert_eq!(app.effective_top_bar_height(), 44.0);
    let r_both = app.sync_stage_tiling(None).unwrap();
    let h_both = r_both.plans[0].logical_column_rect.height;
    assert_eq!(h_both, 1040.0 - 88.0);

    // Toggle Quota OFF -> stays 44pt (Marquee fills center)
    app.handle_action(ChromeAction::ToggleQuotaStrip, 101.0);
    assert!(!app.show_quota_strip && app.show_activity_marquee);
    assert_eq!(app.effective_top_bar_height(), 44.0);
    assert!(app.quota_segments.is_empty());

    // Toggle Marquee OFF -> BOTH OFF -> stays 44pt (clean empty center spacer)
    app.handle_action(ChromeAction::ToggleActivityMarquee, 102.0);
    assert!(!app.show_quota_strip && !app.show_activity_marquee);
    assert_eq!(app.effective_top_bar_height(), 44.0);
    assert!(app.marquee.items.is_empty());
    let r_none = app.sync_stage_tiling(None).unwrap();
    assert!((r_none.plans[0].logical_column_rect.height - h_both).abs() < 1e-6);

    // Toggle Quota ON -> stays 44pt (Quota fills center, Marquee OFF)
    app.handle_action(ChromeAction::ToggleQuotaStrip, 103.0);
    assert!(app.show_quota_strip && !app.show_activity_marquee);
    assert_eq!(app.effective_top_bar_height(), 44.0);
    assert!(app.activity_segments.is_empty());

    let _ = app.tiler.restore_all_borrowed();
    let _ = std::fs::remove_file(&jpath);
}

// ============================================================================
// 14. Round 3 Shrinking PBTs: INV-050 (6pt Mixed-DPI Gutter), INV-046 (Right-Grouped
//     Top Bar & Non-Overflow Bottom Rail), INV-047 (Persistent CapabilityStore),
//     INV-048 (Minimized/Maximized/Cloaked/Elevated Borrow-Return), INV-051 (Auto-Adoption)
// ============================================================================

/// Shrinking helper for Round 3 PBTs: finds the smallest failing `(width, height)` or parameter
/// tuple so any failure immediately pinpoints a minimal reproducible counterexample.
fn assert_shrinking_2d<F>(name: &str, seed: u64, cases: usize, mut check: F)
where
    F: FnMut(f64, f64, usize) -> Result<(), String>,
{
    let mut rng = Prng::new(seed);
    for idx in 0..cases {
        let w = rng.range_f64(660.0, 5120.0).round();
        let h = rng.range_f64(480.0, 2160.0).round();
        if let Err(initial_err) = check(w, h, idx) {
            // Deterministic binary shrink on (w, h) to isolate minimal counterexample!
            let mut best_w = w;
            let mut best_h = h;
            let mut best_err = initial_err;
            for _ in 0..24 {
                let cand_w = (660.0 + (best_w - 660.0) * 0.5).floor();
                if cand_w < best_w {
                    if let Err(e) = check(cand_w, best_h, idx) {
                        best_w = cand_w;
                        best_err = e;
                        continue;
                    }
                }
                let cand_h = (480.0 + (best_h - 480.0) * 0.5).floor();
                if cand_h < best_h {
                    if let Err(e) = check(best_w, cand_h, idx) {
                        best_h = cand_h;
                        best_err = e;
                        continue;
                    }
                }
                break;
            }
            panic!(
                "PBT '{}' failed! Minimal shrunk counterexample: w={}, h={}, case={}: {}",
                name, best_w, best_h, idx, best_err
            );
        }
    }
}

#[test]
fn prop_inv050_6pt_mixed_dpi_physical_gutter_and_active_focus_rings() {
    assert_eq!(StageLayout::OUTER_PAD, 0.0);
    assert_eq!(StageLayout::BAR_GAP, 0.0);
    assert_eq!(StageLayout::COLUMN_GAP, 6.0);
    assert_eq!(StageLayout::DRAWER_GAP, 4.0);

    let dpis = [100u32, 125, 150, 175, 200, 225, 250, 300];
    let origins = [-3840.0, -2560.0, -1920.0, -640.0, 0.0, 1920.0];
    let shadow = DwmBorderInsets {
        left: 7.0,
        top: 0.0,
        right: 7.0,
        bottom: 7.0,
    };

    assert_shrinking_2d(
        "INV-050 6pt mixed-DPI physical gutter & focus rings",
        0x0050_6000,
        240,
        |logical_w, logical_h, idx| {
            let dpi_pct = dpis[idx % dpis.len()];
            let ox = origins[(idx / dpis.len()) % origins.len()];
            let scale = dpi_pct as f64 / 100.0;
            let phys_w = (logical_w * scale).round();
            let phys_h = (logical_h * scale).round();
            let taskbar = (40.0 * scale).round();
            let mon = WinMonitor::simulated(
                format!(r"\\.\DISPLAY{}", (idx % 3) + 1),
                Rect::new(ox, -120.0, phys_w, phys_h),
                taskbar,
                dpi_pct,
                idx % 2 == 0,
            );
            let local_work = mon.local_logical_work_area();

            // 1. Flush outer edges + 4pt drawer gap in 1-col mode.
            let l_drawer = mon.compute_logical_stage_layout(true);
            let p_drawer = mon.compute_physical_stage_layout(true);
            if l_drawer.shows_right_drawer {
                let lg = l_drawer.right_drawer.min_x() - l_drawer.stage_slot.max_x();
                if (lg - StageLayout::DRAWER_GAP).abs() > 1e-6 {
                    return Err(format!("logical drawer gap {} != 4.0", lg));
                }
                if (l_drawer.right_drawer.max_x() - local_work.width).abs() > 1e-6 {
                    return Err(format!(
                        "right_drawer max_x {} != flush {}",
                        l_drawer.right_drawer.max_x(),
                        local_work.width
                    ));
                }
                let pg = p_drawer.right_drawer.min_x() - p_drawer.stage_slot.max_x();
                let min_pg = (StageLayout::DRAWER_GAP * scale).floor();
                if pg < min_pg {
                    return Err(format!(
                        "physical drawer gap {} < {} at {}% DPI",
                        pg, min_pg, dpi_pct
                    ));
                }
            }

            // 2. 2-col and 3-col strict >= floor(6 * scale) physical gutter + DWM roundtrip + focus rings.
            let l_stage = mon.compute_logical_stage_layout(false);
            let min_phys_gutter = (StageLayout::COLUMN_GAP * scale).floor();
            for cols in [2usize, 3] {
                let col_rects = StageLayout::ribbon_columns(l_stage.stage_slot, cols);
                if col_rects.len() != cols {
                    continue;
                }
                // Flush outer edges in logical space!
                if (col_rects[0].min_x() - l_stage.stage_slot.min_x()).abs() > 1e-6 {
                    return Err(format!("left outer edge not flush: {:?}", col_rects[0]));
                }
                if (col_rects[cols - 1].max_x() - l_stage.stage_slot.max_x()).abs() > 1e-6 {
                    return Err(format!(
                        "right outer edge not flush: {:?} vs {:?}",
                        col_rects[cols - 1],
                        l_stage.stage_slot
                    ));
                }
                let mut phys_visible = Vec::with_capacity(cols);
                let mut phys_pairs = Vec::with_capacity(cols);
                for (i, &cr) in col_rects.iter().enumerate() {
                    let pr = mon.logical_to_physical(cr);
                    // Simulate Win32 DWM shadow expand + readback round-trip!
                    let vis_after_dwm = shadow.visible_from_outer(shadow.compensate_target(pr));
                    phys_visible.push(vis_after_dwm);
                    phys_pairs.push((format!("ent-{}", i), pr));
                }
                for pair in phys_visible.windows(2) {
                    let gutter = pair[1].min_x() - pair[0].max_x();
                    if gutter < min_phys_gutter {
                        return Err(format!(
                            "cols={} dpi={}% ox={} phys gutter {} < floor(6*scale)={}: {:?} vs {:?}",
                            cols, dpi_pct, ox, gutter, min_phys_gutter, pair[0], pair[1]
                        ));
                    }
                    if pair[0].overlaps_strictly(pair[1]) {
                        return Err(format!("physical overlap at {}% DPI", dpi_pct));
                    }
                }
                // Backdrop active-column focus rings must stay strictly disjoint & inside backdrop!
                let (frames, divs) = BackdropColumnFrame::build_frames(
                    mon.work_area,
                    &phys_pairs,
                    Some("ent-0"),
                    &["ent-1".to_string()],
                    scale,
                );
                if frames.len() != cols || divs.len() != cols - 1 {
                    return Err(format!("backdrop frames/dividers count mismatch for {} cols", cols));
                }
                let bd_bounds = Rect::new(0.0, 0.0, mon.work_area.width, mon.work_area.height);
                for f in &frames {
                    if !bd_bounds.contains_rect(f.accent_ring_rect) {
                        return Err(format!("accent ring {:?} escaped backdrop {:?}", f.accent_ring_rect, bd_bounds));
                    }
                }
                for pair in frames.windows(2) {
                    if pair[0].accent_ring_rect.overlaps_strictly(pair[1].accent_ring_rect) {
                        return Err(format!(
                            "adjacent active focus rings overlapped: {:?} vs {:?}",
                            pair[0].accent_ring_rect, pair[1].accent_ring_rect
                        ));
                    }
                }
            }
            Ok(())
        },
    );
}

#[test]
fn prop_inv046_right_grouped_44pt_top_bar_and_non_overflow_bottom_rail() {
    assert_shrinking_2d(
        "INV-046 right-grouped 44pt top bar & non-overflow bottom rail",
        0x0046_0820,
        240,
        |bar_w, _h, idx| {
            let is_stage = idx % 2 == 0;
            let multi_display = (idx / 2) % 2 == 0;
            let quota_empty = (idx / 4) % 2 == 0;

            for &(q, m) in &[(true, true), (true, false), (false, true), (false, false)] {
                let tb_h = StageLayout::effective_top_bar_height(q, m);
                if (tb_h - 44.0).abs() > 1e-6 {
                    return Err(format!("effective_top_bar_height != 44.0 (got {})", tb_h));
                }
                let tb = TopBarLayout::compute_with_options(
                    bar_w,
                    tb_h,
                    q,
                    m,
                    is_stage,
                    multi_display,
                    quota_empty,
                );
                if !tb.utility_in_right_group {
                    return Err("utility_in_right_group must ALWAYS be true".to_string());
                }
                if !tb.bounds.contains_rect(tb.left_rect)
                    || !tb.bounds.contains_rect(tb.right_group_rect)
                    || !tb.right_group_rect.contains_rect(tb.utility_rect)
                    || !tb.utility_rect.contains_rect(tb.explorer_button_rect)
                    || !tb.utility_rect.contains_rect(tb.downloads_button_rect)
                {
                    return Err(format!(
                        "top bar overflow or folder utility escaped right group at w={}",
                        bar_w
                    ));
                }
                if tb.left_rect.max_x() > tb.right_group_rect.min_x() {
                    return Err(format!(
                        "left_rect {:?} overlapped right_group_rect {:?}",
                        tb.left_rect, tb.right_group_rect
                    ));
                }
                if tb.quota_rect.is_some() != q || tb.marquee_rect.is_some() != m {
                    return Err(format!(
                        "4-state quota/marquee visibility mismatch at w={} (q={}, m={})",
                        bar_w, q, m
                    ));
                }
                // Every static action must be right-grouped, pairwise disjoint, include [Explorer | Downloads],
                // and NEVER duplicate mode/column switching!
                let actions = tb.static_control_actions();
                let mut has_explorer = false;
                let mut has_downloads = false;
                for (r, act) in &actions {
                    if matches!(
                        act,
                        ChromeAction::SetColumns(_)
                            | ChromeAction::SetViewMode(_)
                            | ChromeAction::SelectUnifiedMode(_)
                    ) {
                        return Err("TopBar duplicated mode/column switcher!".to_string());
                    }
                    if matches!(act, ChromeAction::OpenExplorer) {
                        has_explorer = true;
                    }
                    if matches!(act, ChromeAction::OpenDownloads) {
                        has_downloads = true;
                    }
                    if !tb.right_group_rect.contains_rect(*r) {
                        return Err(format!("control {:?} not inside right_group_rect", act));
                    }
                }
                if !has_explorer || !has_downloads {
                    return Err("Missing [Explorer | Downloads] utility pill in right group".to_string());
                }
                for i in 0..actions.len() {
                    for j in (i + 1)..actions.len() {
                        if actions[i].0.overlaps_strictly(actions[j].0) {
                            return Err(format!(
                                "right-group controls overlapped: {:?} vs {:?}",
                                actions[i].1, actions[j].1
                            ));
                        }
                    }
                }
            }

            // BUG-082 / Round 4 symmetric 44pt Bottom rail non-overflow check with 1..35 open apps on `[660..5120]pt`!
            let app_count = 1 + (idx % 35);
            let ordered: Vec<String> = (0..app_count).map(|i| format!("app-{}", i)).collect();
            let vp = RibbonStrip::viewport(&ordered, &[], 2, idx % app_count);
            let labels: HashMap<String, String> = ordered
                .iter()
                .map(|id| (id.clone(), format!("StrangerApp {}", id)))
                .collect();
            let mut rail = BottomRailState::default();
            let rail_client = Rect::new(0.0, 0.0, bar_w, 44.0);
            rail.layout_pills(
                rail_client,
                &vp,
                &labels,
                vp.visible_ids.first().map(String::as_str),
                &HashSet::new(),
            );
            if rail.mode_buttons.len() != 4 || rail.column_buttons.len() != 3 {
                return Err("Bottom rail must host unified [⊞|1|2|3] 4-state switcher".to_string());
            }
            for item in &rail.items {
                if !rail_client.contains_rect(item.rect) {
                    return Err(format!(
                        "Bottom rail pill {:?} overflowed rail {:?} (apps={})",
                        item.rect, rail_client, app_count
                    ));
                }
                for &(_, mode_r) in &rail.mode_buttons {
                    if mode_r.overlaps_strictly(item.rect) {
                        return Err("Bottom rail unified mode button overlapped entity pill".to_string());
                    }
                }
            }
            for pair in rail.items.windows(2) {
                if pair[0].rect.overlaps_strictly(pair[1].rect) {
                    return Err("Bottom rail entity pills overlapped".to_string());
                }
            }
            Ok(())
        },
    );
}

#[test]
fn prop_inv047_persistent_capability_store_1shot_warm_fit_corruption_and_reset() {
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let caps_path = std::env::temp_dir().join(format!("stage-pbt-inv047-caps-{}.json", nonce));
    let j1 = temp_journal("inv047-cold");
    let j2 = temp_journal("inv047-warm");
    let j3 = temp_journal("inv047-scale");
    let insets = DwmBorderInsets {
        left: 7.0,
        top: 0.0,
        right: 7.0,
        bottom: 7.0,
    };

    // 1. Corrupt / adversarial JSON sanitization immunity (`INV-047`).
    let corrupt_payloads: &[&[u8]] = &[
        b"{not valid json",
        br#"{"version":1,"records":[{"appKey":"","displayScaleMilli":1000,"updatedAt":1,"confidence":1,"capabilities":{}}]}"#,
        br#"{"version":1,"records":[{"appKey":"bad","displayScaleMilli":50,"updatedAt":-5,"confidence":9.0,"capabilities":{"fixedW":-10,"consecutiveMismatches":99,"converged":false}}]}"#,
    ];
    for payload in corrupt_payloads {
        let store = CapabilityStore::from_json_bytes(payload, 1_700_000_000.0);
        assert!(
            store.is_empty(),
            "corrupt/invalid record must be sanitized away cleanly"
        );
    }

    // 2. Cold learn on 125% DPI -> atomic persistence -> restart 1-shot warm-fit (ZERO bounce!).
    let mon_125 = WinMonitor::simulated(
        r"\\.\DISPLAY1",
        Rect::new(0.0, 0.0, 2400.0, 1350.0),
        50.0,
        125,
        true,
    );
    let mon_200 = WinMonitor::simulated(
        r"\\.\DISPLAY2",
        Rect::new(0.0, 0.0, 3840.0, 2160.0),
        80.0,
        200,
        true,
    );
    let mk_app = |jpath: &std::path::PathBuf, mon: &WinMonitor| {
        let scale = mon.dpi.factor();
        let mut ops = MockWin32Ops::default();
        // Fixed-size stranger utility + 16:9 aspect-locked player + 8x16 grid terminal.
        let mut s_fix = MockWindowState::new(
            6101,
            Rect::new(20.0, 20.0, (480.0 * scale).round(), (400.0 * scale).round()),
            insets,
        );
        s_fix.style_probe = WindowStyleProbe::fixed_size_window();
        s_fix.fixed_visible_size_px = Some(((480.0 * scale).round(), (400.0 * scale).round()));

        let mut s_ar = MockWindowState::new(
            6102,
            Rect::new(40.0, 40.0, (640.0 * scale).round(), (360.0 * scale).round()),
            insets,
        );
        s_ar.aspect_ratio = Some(16.0 / 9.0);

        let d1 = DiscoveredWindow::simulated(
            6101, 611, "MiniCalc", "MiniCalc", "Win32Dlg", s_fix.visible_rect(), insets, mon.dpi, s_fix.style_probe, false,
        );
        let d2 = DiscoveredWindow::simulated(
            6102, 612, "MpvClip", "Clip.mp4", "mpv", s_ar.visible_rect(), insets, mon.dpi, s_ar.style_probe, false,
        );
        ops.insert(s_fix);
        ops.insert(s_ar);

        let mut app = StageApp::new(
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
            ops,
        );
        app.set_monitors(vec![mon.clone()]);
        app.refresh_windows(&[d1, d2], Some(6101), 1_700_000_000.0);
        app
    };

    // Cold session learns & atomically persists capabilities.json at scale_milli = 1250.
    let mut cold = mk_app(&j1, &mon_125);
    let _ = cold.sync_stage_tiling(None).unwrap();
    let _ = cold.sync_stage_tiling(None).unwrap();
    assert!(caps_path.exists(), "capabilities.json must be persisted atomically");
    assert!(!cold.tiler.capability_store.is_empty());
    let _ = cold.tiler.restore_all_borrowed();

    // Restart session on SAME 125% DPI -> 1-shot warm hit with ZERO bounce & 0 extra DeferWindowPos!
    let mut warm = mk_app(&j2, &mon_125);
    let r_warm = warm.sync_stage_tiling(None).unwrap();
    assert!(
        r_warm.warm_hit_entities.len() >= 2,
        "expected warm cache hits on restart, got {:?}",
        r_warm.warm_hit_entities
    );
    assert_eq!(
        warm.tiler.ops.windows[&6101].move_count, 1,
        "fixed-size stranger app must land in 1 shot on warm restart (zero bounce!)"
    );
    assert_eq!(
        warm.tiler.ops.windows[&6102].move_count, 1,
        "aspect-locked stranger app must land in 1 shot on warm restart (zero bounce!)"
    );
    // Steady-state zero-waste DeferWindowPos: subsequent passes emit ZERO batches!
    let batches_after_1shot = warm.tiler.ops.batch_count;
    for _ in 0..5 {
        let r_ss = warm.sync_stage_tiling(None).unwrap();
        assert_eq!(r_ss.skipped_settled_hwnds.len(), 2);
    }
    assert_eq!(
        warm.tiler.ops.batch_count, batches_after_1shot,
        "zero-waste DeferWindowPos must not invoke Win32 batches when settled"
    );

    // 3. Per-DPI scale-bucket isolation (1250 vs 2000): switching to 200% DPI must NOT reuse 125% bucket!
    let mut diff_scale = mk_app(&j3, &mon_200);
    assert_eq!(CapabilityCacheKey::scale_to_milli(mon_200.dpi.factor()), 2000);
    let r_200 = diff_scale.sync_stage_tiling(None).unwrap();
    assert!(
        r_200.warm_hit_entities.is_empty(),
        "200% DPI must be isolated from 125% DPI capability bucket"
    );
    let _ = diff_scale.tiler.restore_all_borrowed();

    // 4. Right-click single-entity ResetCapability + CLI `--reset-capabilities` verification.
    let eid_fix = warm
        .entities
        .iter()
        .find(|e| e.window_id == Some(6101))
        .unwrap()
        .id
        .clone();
    warm.handle_action(ChromeAction::ResetCapability(eid_fix.clone()), 1_700_000_010.0);
    assert!(warm
        .tiler
        .capability_store
        .get_warm(&eid_fix, 1250, 1_700_000_010.0)
        .is_none());
    let _ = warm.tiler.restore_all_borrowed();

    let bin = env!("CARGO_BIN_EXE_Stage");
    let out = std::process::Command::new(bin)
        .arg("--reset-capabilities")
        .arg("--capabilities")
        .arg(&caps_path)
        .output()
        .expect("Stage --reset-capabilities failed");
    assert!(out.status.success());
    assert!(
        !caps_path.exists(),
        "--reset-capabilities must clear capabilities.json on disk"
    );
    let _ = std::fs::remove_file(&j1);
    let _ = std::fs::remove_file(&j2);
    let _ = std::fs::remove_file(&j3);
}

#[test]
fn prop_inv048_minimized_maximized_cloaked_elevated_borrow_return_bijection() {
    let mut rng = Prng::new(0x0048_B1EC);
    let insets = DwmBorderInsets {
        left: 7.0,
        top: 0.0,
        right: 7.0,
        bottom: 7.0,
    };

    for trial in 0..48 {
        let jpath = temp_journal(&format!("inv048-{}", trial));
        let dpi_pct = [100u32, 125, 150, 200][rng.range_usize(0, 3)];
        let scale = dpi_pct as f64 / 100.0;
        let mon = WinMonitor::simulated(
            r"\\.\DISPLAY1",
            Rect::new(0.0, 0.0, (1920.0 * scale).round(), (1080.0 * scale).round()),
            (40.0 * scale).round(),
            dpi_pct,
            true,
        );

        let normal_min_vis = Rect::new(
            rng.range_f64(60.0, 400.0).round(),
            rng.range_f64(60.0, 240.0).round(),
            rng.range_f64(640.0, 1000.0).round(),
            rng.range_f64(480.0, 720.0).round(),
        );
        let normal_max_vis = Rect::new(
            rng.range_f64(100.0, 350.0).round(),
            rng.range_f64(80.0, 200.0).round(),
            rng.range_f64(700.0, 1050.0).round(),
            rng.range_f64(500.0, 740.0).round(),
        );
        let cloaked_vis = Rect::new(200.0, 150.0, 800.0, 600.0);

        let mut ops = MockWin32Ops::default();
        // 1. Minimized (IsIconic) with real Win32 (-32000, -32000, 160, 28) sentinel!
        let st_min = MockWindowState::new_minimized(7101, normal_min_vis, insets);
        let expected_min_outer = st_min.normal_outer_rect.unwrap();
        // 2. Maximized (IsZoomed)
        let mut st_max = MockWindowState::new(7102, normal_max_vis, insets);
        st_max.is_zoomed = true;
        let expected_max_outer = st_max.outer_rect;
        // 3. Cloaked (moved onto another Virtual Desktop after discovery)
        let mut st_cloak = MockWindowState::new(7103, cloaked_vis, insets);
        st_cloak.is_cloaked = true;
        let orig_cloak_outer = st_cloak.outer_rect;
        // 4. Elevated (UIPI) minimized window -> restore_window fails -> ZERO journal corruption!
        let mut st_elev = MockWindowState::new_minimized(7104, normal_min_vis, insets);
        st_elev.is_elevated = true;

        ops.insert(st_min);
        ops.insert(st_max);
        ops.insert(st_cloak);
        ops.insert(st_elev);

        let mut d_min = make_discovered(
            7101, 701, "App0Mini", "Notes", "Win32App", Rect::new(-32_000.0, -32_000.0, 160.0, 28.0), DwmBorderInsets::ZERO, mon.dpi,
        );
        d_min.is_minimized = true;
        let mut d_max = make_discovered(7102, 702, "App1Max", "IDE", "Win32App", normal_max_vis, insets, mon.dpi);
        d_max.is_maximized = true;
        let d_cloak = make_discovered(7103, 703, "App2Cloak", "Other Desktop", "Win32App", cloaked_vis, insets, mon.dpi);
        let mut d_elev = make_discovered(
            7104, 704, "App3Elev", "Admin", "Win32App", Rect::new(-32_000.0, -32_000.0, 160.0, 28.0), DwmBorderInsets::ZERO, mon.dpi,
        );
        d_elev.is_minimized = true;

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
        app.set_monitors(vec![mon.clone()]);
        app.refresh_windows(&[d_min, d_max, d_cloak, d_elev], None, 100.0);

        let eid_min = app.entities.iter().find(|e| e.window_id == Some(7101)).unwrap().id.clone();
        let eid_max = app.entities.iter().find(|e| e.window_id == Some(7102)).unwrap().id.clone();
        let eid_cloak = app.entities.iter().find(|e| e.window_id == Some(7103)).unwrap().id.clone();
        let eid_elev = app.entities.iter().find(|e| e.window_id == Some(7104)).unwrap().id.clone();

        // On even trials, focus the minimized window via SelectEntity BEFORE sync_stage_tiling!
        if trial % 2 == 0 {
            app.handle_action(ChromeAction::SelectEntity(eid_min.clone()), 101.0);
        }
        let _ = app.sync_stage_tiling(Some(8888)).unwrap();
        // Also scroll to bring elevated minimized window into viewport so we verify zero journal corruption!
        app.handle_action(ChromeAction::SelectEntity(eid_elev.clone()), 102.0);
        let _ = app.sync_stage_tiling(Some(8888)).unwrap();

        // Check journal invariants: ZERO -32000 sentinel, exact was_minimized/was_maximized,
        // cloaked & elevated windows never touched or journaled!
        let j_min = app.tiler.journal.get(&eid_min).expect("minimized window must be journaled");
        assert!(!JournalEntry::is_win32_minimized_sentinel(j_min.bounds()));
        assert_eq!(j_min.bounds(), expected_min_outer);
        assert_eq!(j_min.was_minimized, Some(true));
        assert_eq!(j_min.was_maximized, Some(false));
        assert!(!app.tiler.ops.is_iconic(7101), "minimized window should be restored for Stage");

        let j_max = app.tiler.journal.get(&eid_max).expect("maximized window must be journaled");
        assert_eq!(j_max.bounds(), expected_max_outer);
        assert_eq!(j_max.was_maximized, Some(true));
        assert_eq!(j_max.was_minimized, Some(false));
        assert!(!app.tiler.ops.is_zoomed(7102), "maximized window should be restored for Stage");

        assert!(!app.tiler.journal.contains(&eid_cloak), "cloaked window must not be journaled");
        assert_eq!(app.tiler.ops.get_window_rect(7103), Some(orig_cloak_outer));
        assert!(!app.tiler.journal.contains(&eid_elev), "elevated minimized window must not corrupt journal");

        // Borrow-and-Return bijection: test both graceful restore AND crash-recovery restore!
        if trial % 3 == 0 {
            let crashed_ops = app.tiler.ops;
            let mut recovered_tiler = StageTiler::new(crashed_ops, jpath.clone());
            let n = recovered_tiler.try_recover_crashed_session().unwrap().restored;
            assert_eq!(n, 2);
            assert!(recovered_tiler.ops.is_iconic(7101), "crash recovery must re-minimize was_minimized window");
            assert_eq!(recovered_tiler.ops.get_window_rect(7101), Some(expected_min_outer));
            assert!(recovered_tiler.ops.is_zoomed(7102), "crash recovery must re-maximize was_maximized window");
            assert_eq!(recovered_tiler.ops.get_window_rect(7102), Some(expected_max_outer));
        } else {
            let n = app.tiler.restore_all_borrowed();
            assert_eq!(n, 2);
            assert!(app.tiler.ops.is_iconic(7101), "exit restore must re-minimize was_minimized window");
            assert_eq!(app.tiler.ops.get_window_rect(7101), Some(expected_min_outer));
            assert!(app.tiler.ops.is_zoomed(7102), "exit restore must re-maximize was_maximized window");
            assert_eq!(app.tiler.ops.get_window_rect(7102), Some(expected_max_outer));
        }
        assert!(!jpath.exists());
    }
}

#[test]
fn prop_inv051_external_launch_auto_adoption_displaced_sink_and_neighbor_prewarm() {
    let insets = DwmBorderInsets {
        left: 7.0,
        top: 0.0,
        right: 7.0,
        bottom: 7.0,
    };
    let mon = WinMonitor::simulated(
        r"\\.\DISPLAY1",
        Rect::new(0.0, 0.0, 1920.0, 1080.0),
        40.0,
        100,
        true,
    );
    let jpath = temp_journal("inv051-adopt");
    let mut ops = MockWin32Ops::default();
    let mut wins = Vec::new();
    for i in 0..5u64 {
        let hwnd = 8600 + i;
        let vis = Rect::new(80.0 + i as f64 * 40.0, 80.0, 880.0, 680.0);
        ops.insert(MockWindowState::new(hwnd, vis, insets));
        wins.push(make_discovered(
            hwnd,
            860 + i as u32,
            &format!("WorkspaceApp{}", i),
            &format!("Doc {}", i),
            "Chrome_WidgetWin_1",
            vis,
            insets,
            mon.dpi,
        ));
    }
    // External newly launched app (not in initial poll!) floating raw across stage & right_drawer!
    let new_hwnd = 8699u64;
    let new_raw_vis = Rect::new(800.0, 90.0, 960.0, 720.0);
    ops.insert(MockWindowState::new(new_hwnd, new_raw_vis, insets));
    let d_new = make_discovered(
        new_hwnd,
        899,
        "SystemSettings",
        "Settings",
        "ApplicationFrameWindow",
        new_raw_vis,
        insets,
        mon.dpi,
    );

    let mut app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 1,
            initial_mode: ViewMode::Stage,
            journal_path: jpath.clone(),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        },
        ops,
    );
    app.set_monitors(vec![mon.clone()]);
    app.shelf_open = true;
    app.refresh_windows(&wins, Some(8600), 100.0);
    let first_tile = app.sync_stage_tiling(Some(8888)).unwrap();
    // Predictive neighbor pre-warm must have populated adjacent off-viewport ribbon neighbor!
    assert!(
        !first_tile.prewarmed_neighbor_ids.is_empty(),
        "expected predictive neighbor pre-warm on 5-app ribbon"
    );
    assert!(!app.tiler.prewarmed_dwm_insets.is_empty());

    let phys_layout = mon.compute_physical_stage_layout(true);
    let initial_tiled_hwnd = app.tiler.active_tiled_hwnds[0];

    // 1. System shell overlays & windows on OTHER displays must NEVER hijack Stage!
    let start_menu = DiscoveredWindow::simulated(
        9901, 991, "StartMenuExperienceHost", "Start", "Windows.UI.Core.CoreWindow",
        Rect::new(0.0, 400.0, 600.0, 600.0), DwmBorderInsets::ZERO, mon.dpi, WindowStyleProbe::floating_overlay(None), false,
    );
    assert!(!should_manage_window(&start_menu, 9999));
    assert_eq!(
        app.guardian.process_event_with_adoption(
            WinEvent { kind: WinEventKind::Foreground, hwnd: 9901, pid: 991 },
            Some(Rect::new(0.0, 400.0, 600.0, 600.0)),
            Some(mon.work_area),
            Some(phys_layout.stage_slot),
            Some(WindowStyleProbe::floating_overlay(None)),
            None,
            false,
            105.0,
        ),
        WinEventAction::None
    );
    // Window on secondary monitor (-1920..0) must NOT be adopted onto primary Stage monitor!
    assert_eq!(
        app.guardian.process_event_with_adoption(
            WinEvent { kind: WinEventKind::Foreground, hwnd: 9902, pid: 992 },
            Some(Rect::new(-1600.0, 100.0, 900.0, 700.0)),
            Some(mon.work_area),
            Some(phys_layout.stage_slot),
            Some(WindowStyleProbe::standard_resizable()),
            None,
            true,
            105.0,
        ),
        WinEventAction::None
    );

    // 2. Newly launched regular app on Stage display -> AdoptExternalWindow!
    let decision = app.guardian.process_event_with_adoption(
        WinEvent { kind: WinEventKind::Foreground, hwnd: new_hwnd, pid: 899 },
        Some(new_raw_vis),
        Some(mon.work_area),
        Some(phys_layout.stage_slot),
        Some(WindowStyleProbe::standard_resizable()),
        None,
        true,
        106.0,
    );
    assert_eq!(
        decision,
        WinEventAction::AdoptExternalWindow {
            hwnd: new_hwnd,
            pid: 899,
            entity_id: None,
        }
    );

    // Execute auto-adoption: new app fits cleanly in `stage_slot` (ZERO overlap with `right_drawer`)
    // AND displaced app is deterministically sunk strictly behind `backdrop_hwnd` (`BUG-083`)!
    let mut all_wins = wins.clone();
    all_wins.push(d_new);
    let adopted_eid = app
        .adopt_external_window(new_hwnd, 899, None, Some(&all_wins), Some(8888), 106.0)
        .expect("cold-launched app must be adopted immediately");
    assert_eq!(app.active_entity_id.as_deref(), Some(adopted_eid.as_str()));
    assert_eq!(app.auto_adopted_count, 1);

    let adopted_vis = app
        .tiler
        .ops
        .get_dwm_extended_frame_bounds(new_hwnd)
        .unwrap();
    assert!(
        phys_layout.stage_slot.contains_rect(adopted_vis),
        "adopted app {:?} escaped stage_slot {:?}",
        adopted_vis,
        phys_layout.stage_slot
    );
    assert!(
        !adopted_vis.overlaps_strictly(phys_layout.right_drawer),
        "adopted app {:?} overlapped right_drawer {:?}",
        adopted_vis,
        phys_layout.right_drawer
    );
    assert!(
        app.tiler.ops.sunk_hwnds.contains(&initial_tiled_hwnd),
        "displaced tiled window {} must be deterministically sunk behind backdrop!",
        initial_tiled_hwnd
    );

    // 3. Anti-recursion programmatic grace window: immediate focus echo at t=106.05 MUST NOT re-adopt!
    assert_eq!(
        app.guardian.process_event_with_adoption(
            WinEvent { kind: WinEventKind::Foreground, hwnd: 8602, pid: 862 },
            Some(Rect::new(100.0, 100.0, 880.0, 680.0)),
            Some(mon.work_area),
            Some(phys_layout.stage_slot),
            Some(WindowStyleProbe::standard_resizable()),
            None,
            true,
            106.05,
        ),
        WinEventAction::None,
        "programmatic grace window must suppress recursive external-activation adoption!"
    );

    // 4. Single-window ReturnEntity restores only that window without losing remaining journals.
    app.handle_action(ChromeAction::ReturnEntity(adopted_eid.clone()), 107.0);
    assert!(!app.tiler.journal.contains(&adopted_eid));
    assert!(!app.tiler.journal.is_empty());

    let _ = app.tiler.restore_all_borrowed();
    let _ = std::fs::remove_file(&jpath);
}

// ============================================================================
// 15. Round 4 PBTs: 44pt Symmetry Across All 8 DPIs, Widened Monotonic Bottom Rail,
//     Liquid Glass WCAG Palette, Unified [⊞|1|2|3] Bijection, BUG-101 & Safe QuitEntity
// ============================================================================

#[test]
fn prop_round4_44pt_symmetry_across_all_8_dpis_and_always_visible_bottom_rail() {
    let dpis = [100u32, 125, 150, 175, 200, 225, 250, 300];
    let origins = [-3840.0, -1920.0, 0.0, 1920.0];
    assert!(bottom_rail_visible_in_mode(ViewMode::Spatial));
    assert!(bottom_rail_visible_in_mode(ViewMode::Stage));

    assert_shrinking_2d(
        "Round4 44pt top/bottom symmetry across all 8 Windows DPIs",
        0x4444_0008,
        240,
        |logical_w, logical_h, idx| {
            let dpi_pct = dpis[idx % dpis.len()];
            let ox = origins[(idx / dpis.len()) % origins.len()];
            let scale = dpi_pct as f64 / 100.0;
            let expected_bar_px = 44.0 * scale;
            if (expected_bar_px - expected_bar_px.round()).abs() > 1e-12 {
                return Err(format!("44 * {}% is not integer px: {}", dpi_pct, expected_bar_px));
            }
            let mon = WinMonitor::simulated(
                r"\\.\DISPLAY1",
                Rect::new(ox, 0.0, (logical_w * scale).round(), (logical_h * scale).round()),
                (40.0 * scale).round(),
                dpi_pct,
                true,
            );
            for has_drawer in [false, true] {
                let l = mon.compute_logical_stage_layout(has_drawer);
                let p = mon.compute_physical_stage_layout(has_drawer);
                if (l.top_bar.height - 44.0).abs() > 1e-9
                    || (l.ribbon_scroll_bar.height - 44.0).abs() > 1e-9
                {
                    return Err(format!("logical bars not symmetric 44pt: {:?}", l));
                }
                if (p.top_bar.height - expected_bar_px).abs() > 1e-9
                    || (p.ribbon_scroll_bar.height - expected_bar_px).abs() > 1e-9
                {
                    return Err(format!(
                        "physical 44pt bar symmetry mismatch at {}% DPI: top={} bot={} exp={}",
                        dpi_pct, p.top_bar.height, p.ribbon_scroll_bar.height, expected_bar_px
                    ));
                }
                if p.top_bar.max_y() != p.stage_slot.min_y()
                    || p.stage_slot.max_y() != p.ribbon_scroll_bar.min_y()
                {
                    return Err("vertical seam detected between 44pt bars and stage_slot".to_string());
                }
                // BUG-110 / INV-059: Spatial Card Wall sits flush strictly BETWEEN the always-visible
                // 44pt top bar and 44pt bottom rail so BOTH chrome bars stay invariant across Spatial <-> Stage!
                assert!(top_bar_visible_in_mode(ViewMode::Spatial));
                assert!(top_bar_visible_in_mode(ViewMode::Stage));
                let sp = spatial_window_rect(mon.work_area, &p);
                if sp.overlaps_strictly(p.top_bar) || sp.overlaps_strictly(p.ribbon_scroll_bar) {
                    return Err(format!(
                        "Spatial window {:?} overlapped 44pt chrome top={:?} bot={:?}",
                        sp, p.top_bar, p.ribbon_scroll_bar
                    ));
                }
                if (sp.min_y() - p.top_bar.max_y()).abs() > 1e-6
                    || (sp.max_y() - p.ribbon_scroll_bar.min_y()).abs() > 1e-6
                {
                    return Err(format!(
                        "Spatial window {:?} not flush between top={:?} and bot={:?}",
                        sp, p.top_bar, p.ribbon_scroll_bar
                    ));
                }
                let spanned_h = p.ribbon_scroll_bar.max_y() - p.top_bar.min_y();
                if (p.top_bar.height + sp.height + p.ribbon_scroll_bar.height - spanned_h).abs() > 1e-6
                    || (mon.work_area.height - spanned_h).abs() > scale.ceil()
                {
                    return Err("top bar + Spatial window + bottom rail did not conserve monitor work_area height".to_string());
                }
            }
            Ok(())
        },
    );
}

#[test]
fn prop_round4_widened_monotonic_bottom_rail_partition_and_liquid_glass_wcag() {
    // 1. Verify exact Liquid Glass WCAG 2.1 AA/AAA Dusk & Dawn palette tokens and contrast ratios.
    let dusk = WinPalette::for_tone(ThemeTone::Dusk);
    assert_eq!(dusk.canvas_top, Rgba::from_hex(0x0B0D13));
    assert_eq!(dusk.panel_bg, Rgba::from_hex(0x14161F));
    assert_eq!(dusk.card_bg, Rgba::from_hex(0x1A1D27));
    assert_eq!(dusk.card_elevated_bg, Rgba::from_hex(0x20232E));
    assert_eq!(dusk.text_primary, Rgba::from_hex(0xF7F6F3));
    assert_eq!(dusk.text_secondary, Rgba::from_hex(0xBEC2CE));
    assert_eq!(dusk.text_muted, Rgba::from_hex(0x9197A6));
    assert_eq!(dusk.accent, Rgba::from_hex(0xECC182));
    assert_eq!(dusk.on_accent, Rgba::from_hex(0x110F0C));
    assert_eq!(dusk.live_green, Rgba::from_hex(0x49DA91));
    assert_eq!(dusk.urgent_amber, Rgba::from_hex(0xF9B04D));
    assert_eq!(dusk.danger_red, Rgba::from_hex(0xFA716B));
    assert_eq!(dusk.ribbon_select_tint, Rgba::from_hex(0x60CDFF));
    assert_eq!(dusk.ribbon_pin_tint, Rgba::from_hex(0xFCBF4B));

    for bg in [dusk.canvas_top, dusk.panel_bg, dusk.card_bg, dusk.card_elevated_bg] {
        assert!(dusk.text_primary.contrast_ratio(bg) >= 7.0);
        assert!(dusk.text_secondary.contrast_ratio(bg) >= 7.0);
        assert!(dusk.text_muted.contrast_ratio(bg) >= 4.5);
        assert!(dusk.live_green.contrast_ratio(bg) >= 7.0);
        assert!(dusk.urgent_amber.contrast_ratio(bg) >= 7.0);
        assert!(dusk.danger_red.contrast_ratio(bg) >= 4.5);
        assert!(dusk.ribbon_select_tint.contrast_ratio(bg) >= 7.0);
        assert!(dusk.ribbon_pin_tint.contrast_ratio(bg) >= 7.0);
    }
    assert!(dusk.accent.contrast_ratio(dusk.on_accent) >= 7.0);

    let dawn = WinPalette::for_tone(ThemeTone::Gallery);
    assert_eq!(dawn.canvas_top, Rgba::from_hex(0xF8F6F2));
    assert_eq!(dawn.panel_bg, Rgba::from_hex(0xFCFBFA));
    assert_eq!(dawn.card_bg, Rgba::from_hex(0xFFFDFB));
    assert_eq!(dawn.card_elevated_bg, Rgba::from_hex(0xFFFFFE));
    assert_eq!(dawn.text_primary, Rgba::from_hex(0x191A1F));
    assert_eq!(dawn.text_secondary, Rgba::from_hex(0x4F5057));
    assert_eq!(dawn.text_muted, Rgba::from_hex(0x66676E));
    assert_eq!(dawn.accent, Rgba::from_hex(0x935412));
    assert_eq!(dawn.on_accent, Rgba::from_hex(0xFFFEFC));
    assert_eq!(dawn.live_green, Rgba::from_hex(0x0F733D));
    assert_eq!(dawn.urgent_amber, Rgba::from_hex(0x975102));
    assert_eq!(dawn.danger_red, Rgba::from_hex(0xBC2624));
    assert_eq!(dawn.ribbon_select_tint, Rgba::from_hex(0x0C60BE));
    assert_eq!(dawn.ribbon_pin_tint, Rgba::from_hex(0x955203));

    for bg in [dawn.canvas_top, dawn.panel_bg, dawn.card_bg, dawn.card_elevated_bg] {
        assert!(dawn.text_primary.contrast_ratio(bg) >= 7.0);
        assert!(dawn.text_secondary.contrast_ratio(bg) >= 7.0);
        assert!(dawn.text_muted.contrast_ratio(bg) >= 4.5);
        assert!(dawn.live_green.contrast_ratio(bg) >= 4.5);
        assert!(dawn.urgent_amber.contrast_ratio(bg) >= 4.5);
        assert!(dawn.danger_red.contrast_ratio(bg) >= 4.5);
        assert!(dawn.ribbon_select_tint.contrast_ratio(bg) >= 4.5);
        assert!(dawn.ribbon_pin_tint.contrast_ratio(bg) >= 4.5);
    }
    assert!(dawn.accent.contrast_ratio(dawn.on_accent) >= 4.5);

    // 2. Shrinking PBT for widened strictly-monotonic BottomRailPartition across [660, 5120]!
    let mut rng = Prng::new(0x44B1_0004);
    for _ in 0..400 {
        let w1 = rng.range_f64(660.0, 5120.0);
        let w2 = rng.range_f64(w1, 5120.0);
        let dock_enabled = rng.next_u64() % 2 == 0;
        let max_inline = rng.range_usize(0, 10);
        let has_scroll = rng.next_u64() % 2 == 0;
        let has_ret = rng.next_u64() % 2 == 0;

        let p1 = BottomRailPartition::compute(w1, dock_enabled, max_inline, has_scroll, has_ret);
        let p2 = BottomRailPartition::compute(w2, dock_enabled, max_inline, has_scroll, has_ret);
        assert_eq!(p1.height, 44.0);
        assert!(p1.app_track_width >= 240.0);
        if w1 >= 1000.0 {
            assert!(p1.app_track_width + 1e-9 >= (240.0_f64).max(0.55 * w1));
        }
        assert!(
            p2.app_track_width + 1e-9 >= p1.app_track_width,
            "BottomRailPartition not monotonic: w1={} ({}) > w2={} ({})",
            w1,
            p1.app_track_width,
            w2,
            p2.app_track_width
        );
        if !has_scroll {
            assert!(!p1.show_slider_track && p1.slider_width == 0.0);
        }
        assert!((p1.fixed_chrome_width + p1.app_track_width - p1.total_width).abs() < 1e-9);
    }
}

#[test]
fn prop_round4_unified_4state_mode_bijection_and_top_bar_explorer_downloads() {
    let jpath = temp_journal("r4-unified-mode");
    let mon = WinMonitor::simulated(r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 1920.0, 1080.0), 40.0, 100, true);
    let mut ops = MockWin32Ops::default();
    let vis = Rect::new(60.0, 60.0, 820.0, 620.0);
    ops.insert(MockWindowState::new(9701, vis, DwmBorderInsets::ZERO));
    let dw = make_discovered(9701, 701, "Cursor", "Cursor", "Chrome_WidgetWin_1", vis, DwmBorderInsets::ZERO, mon.dpi);

    let mut app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 2,
            initial_mode: ViewMode::Spatial,
            journal_path: jpath.clone(),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        },
        ops,
    );
    app.set_monitors(vec![mon]);
    app.refresh_windows(&[dw], Some(9701), 100.0);
    // Always-visible 44pt bottom rail is populated even in Spatial mode!
    assert_eq!(app.unified_mode(), UnifiedMode::Spatial);
    assert_eq!(app.bottom_rail.mode_buttons.len(), 4);
    assert_eq!(app.bottom_rail.items.len(), 1);

    let mut rng = Prng::new(0x4412_3400);
    let mut expected_cols = 2usize;
    for step in 0..200 {
        let target = UnifiedMode::ALL[rng.range_usize(0, 3)];
        app.handle_action(ChromeAction::SelectUnifiedMode(target), 200.0 + step as f64);
        assert_eq!(app.unified_mode(), target);
        match target {
            UnifiedMode::Spatial => {
                assert_eq!(app.view_mode, ViewMode::Spatial);
                // Switching to Spatial MUST preserve `desired_columns` (`ribbon_max_columns`)!
                assert_eq!(app.desired_columns, expected_cols);
                assert_eq!(app.bottom_rail.mode_buttons.len(), 4);
            }
            UnifiedMode::Stage(cols) => {
                expected_cols = cols;
                assert_eq!(app.view_mode, ViewMode::Stage);
                assert_eq!(app.desired_columns, cols);
                assert_eq!(app.bottom_rail.mode_buttons.len(), 4);
            }
        }
    }

    // Top bar `[Explorer | Downloads]` utility pill actions execute cleanly!
    let tb = TopBarLayout::compute(1440.0, 44.0, true, true);
    let acts = tb.static_control_actions();
    assert!(acts.iter().any(|(_, a)| matches!(a, ChromeAction::OpenExplorer)));
    assert!(acts.iter().any(|(_, a)| matches!(a, ChromeAction::OpenDownloads)));
    app.handle_action(ChromeAction::OpenExplorer, 500.0);
    app.handle_action(ChromeAction::OpenDownloads, 501.0);
    assert_eq!(app.tiler.ops.explorer_opens, 1);
    assert_eq!(app.tiler.ops.downloads_opens, 1);

    let _ = app.tiler.restore_all_borrowed();
    let _ = std::fs::remove_file(&jpath);
}

#[test]
fn prop_round4_bug101_live_window_reconciliation_and_safe_quit_entity() {
    // 1. Live tiling BUG-101 self-heal: cached 320x448 login window replaced by 820x580 main window!
    let jpath = temp_journal("r4-bug101-quit");
    let mon = WinMonitor::simulated(r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 1920.0, 1080.0), 40.0, 100, true);
    let mut ops = MockWin32Ops::default();
    let main_vis = Rect::new(100.0, 100.0, 820.0, 580.0);
    let own_vis = Rect::new(200.0, 120.0, 700.0, 500.0);
    ops.insert(MockWindowState::new(9801, main_vis, DwmBorderInsets::ZERO));
    ops.insert(MockWindowState::new(9802, own_vis, DwmBorderInsets::ZERO));

    let dw_qq = make_discovered(9801, 801, "QQ", "QQ Main", "Chrome_WidgetWin_1", main_vis, DwmBorderInsets::ZERO, mon.dpi);
    let mut app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 1,
            initial_mode: ViewMode::Stage,
            journal_path: jpath.clone(),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        },
        ops,
    );
    app.set_monitors(vec![mon.clone()]);
    app.refresh_windows(&[dw_qq], Some(9801), 100.0);
    let qq_eid = app.entities[0].id.clone();

    // Inject stale 320x448 login splash capability into both CapabilityStore and registry!
    let mut stale_login = WindowCapabilities::new();
    stale_login.fixed_w = Some(320.0);
    stale_login.fixed_h = Some(448.0);
    stale_login.resizable_w = false;
    stale_login.resizable_h = false;
    stale_login.converged = true;
    app.tiler.capability_store.put(&qq_eid, 1000, stale_login, 95.0, 1.0);

    // Tiling MUST self-heal stale 320x448 login cap and expand 820x580 main window to full 1-col slot!
    let batch = app.sync_stage_tiling(None).unwrap();
    assert_eq!(batch.plans.len(), 1);
    assert!(
        batch.plans[0].logical_fitted_rect.width >= 1900.0,
        "BUG-101 self-heal failed: fitted width was {} instead of full slot!",
        batch.plans[0].logical_fitted_rect.width
    );
    assert!(app.tiler.journal.contains(&qq_eid));

    // 2. Safe QuitEntity: own-PID guard refuses to close self_pid (9999), while external PID (801)
    //    cleanly pops journal & posts WM_CLOSE!
    assert!(!app.tiler.quit_entity_window("self-stage", 9999, 9999, 9802));
    assert!(app.tiler.ops.is_window(9802));
    assert!(!app.tiler.ops.closed_hwnds.contains(&9802));

    app.handle_action(ChromeAction::QuitEntity(qq_eid.clone()), 105.0);
    assert!(!app.tiler.journal.contains(&qq_eid), "QuitEntity must pop journal entry!");
    assert!(app.tiler.ops.closed_hwnds.contains(&9801), "QuitEntity must send WM_CLOSE to external HWND!");
    assert!(!app.tiler.ops.is_window(9801));
    assert!(!app.entities_by_id.contains_key(&qq_eid));

    // Re-quitting already-closed entity is an idempotent no-op.
    app.handle_action(ChromeAction::QuitEntity(qq_eid), 106.0);
    assert_eq!(app.tiler.ops.closed_hwnds.len(), 1);

    let _ = std::fs::remove_file(&jpath);
}

// ============================================================================
// 19. Round 5: Win32 5-Class Smart Filtering, Media Lightbox & Notification Center
// (`BUG-111..118`, `INV-060..065`)
// ============================================================================

#[test]
fn prop_round5_bug111_to_115_win32_5class_filtering_lightbox_tiler_and_guardian() {
    let jpath = temp_journal("r5-win32-5class");
    let mon = WinMonitor::simulated(r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 1920.0, 1080.0), 40.0, 100, true);
    let phys_layout = mon.compute_physical_stage_layout(false);
    let safe = phys_layout.stage_slot;

    let chrome_main = DiscoveredWindow::simulated(
        4001,
        400,
        "chrome",
        "GitHub - Google Chrome",
        "Chrome_WidgetWin_1",
        Rect::new(40.0, 80.0, 1280.0, 800.0),
        DwmBorderInsets::ZERO,
        mon.dpi,
        WindowStyleProbe::standard_resizable(),
        false,
    );
    let chrome_menu = DiscoveredWindow::simulated(
        4002,
        400,
        "chrome",
        "Chrome Menu",
        "Chrome_WidgetWin_2",
        Rect::new(900.0, 90.0, 280.0, 360.0),
        DwmBorderInsets::ZERO,
        mon.dpi,
        WindowStyleProbe::transient_menu(),
        false,
    );
    let win32_menu = DiscoveredWindow::simulated(
        4003,
        400,
        "chrome",
        "Context",
        "#32768",
        Rect::new(500.0, 200.0, 220.0, 240.0),
        DwmBorderInsets::ZERO,
        mon.dpi,
        WindowStyleProbe::transient_menu(),
        false,
    );
    let chrome_untitled_popup = DiscoveredWindow::simulated(
        4004,
        400,
        "chrome",
        "",
        "Chrome_WidgetWin_1",
        Rect::new(100.0, 90.0, 1100.0, 160.0),
        DwmBorderInsets::ZERO,
        mon.dpi,
        WindowStyleProbe::from_raw(
            stage_win::platform::windows::STYLE_WS_POPUP,
            0,
            None,
        ),
        false,
    );
    let toast_overlay = DiscoveredWindow::simulated(
        4005,
        500,
        "ShellExperienceHost",
        "New Notification",
        "Windows.UI.Notifications.Toast",
        Rect::new(1500.0, 860.0, 360.0, 110.0),
        DwmBorderInsets::ZERO,
        mon.dpi,
        WindowStyleProbe::floating_overlay(None),
        false,
    );
    let wechat_main = DiscoveredWindow::simulated(
        4010,
        410,
        "WeChat",
        "WeChat",
        "WeChatMainWndForPC",
        Rect::new(100.0, 100.0, 960.0, 680.0),
        DwmBorderInsets::ZERO,
        mon.dpi,
        WindowStyleProbe::standard_resizable(),
        false,
    );
    let wechat_img_lightbox = DiscoveredWindow::simulated(
        4011,
        410,
        "WeChat",
        "图片查看 - screenshot.png",
        "ImagePreviewWnd",
        Rect::new(-60.0, 10.0, 720.0, 540.0),
        DwmBorderInsets::ZERO,
        mon.dpi,
        WindowStyleProbe::media_lightbox(Some(4010)),
        false,
    );
    let wechat_close_only_video = DiscoveredWindow::simulated(
        4012,
        410,
        "WeChat",
        "Attachment",
        "VideoPlayerWnd",
        Rect::new(200.0, 120.0, 2600.0, 1500.0),
        DwmBorderInsets::ZERO,
        mon.dpi,
        WindowStyleProbe::media_lightbox(None),
        false,
    );
    let calc_fixed = DiscoveredWindow::simulated(
        4020,
        420,
        "Calculator",
        "Calculator",
        "CalcFrame",
        Rect::new(300.0, 200.0, 320.0, 480.0),
        DwmBorderInsets::ZERO,
        mon.dpi,
        WindowStyleProbe::fixed_size_window(),
        false,
    );

    let all = vec![
        chrome_main.clone(),
        chrome_menu.clone(),
        win32_menu.clone(),
        chrome_untitled_popup.clone(),
        toast_overlay.clone(),
        wechat_main.clone(),
        wechat_img_lightbox.clone(),
        wechat_close_only_video.clone(),
        calc_fixed.clone(),
    ];

    let classes = classify_discovered_windows(&all, 9999);
    assert_eq!(classes[&4001], WindowClass::AdaptiveMain);
    assert_eq!(classes[&4002], WindowClass::TransientMenuOrPopover);
    assert_eq!(classes[&4003], WindowClass::TransientMenuOrPopover);
    assert_eq!(classes[&4004], WindowClass::TransientMenuOrPopover);
    assert_eq!(classes[&4005], WindowClass::SystemOverlayOrNotification);
    assert_eq!(classes[&4010], WindowClass::AdaptiveMain);
    assert_eq!(classes[&4011], WindowClass::MediaLightbox);
    assert_eq!(classes[&4012], WindowClass::MediaLightbox);
    assert_eq!(classes[&4020], WindowClass::FixedConstraintMain);

    assert!(!should_manage_window(&chrome_menu, 9999));
    assert!(!should_manage_window(&win32_menu, 9999));
    assert!(!should_manage_window(&chrome_untitled_popup, 9999));
    assert!(!should_manage_window(&toast_overlay, 9999));
    assert_eq!(
        classify_win32_window_class(&wechat_close_only_video, 9999, true, Some(wechat_main.visible_rect)),
        WindowClass::MediaLightbox
    );

    // `windows_to_running_apps` emits ONLY the 3 real main windows (zero menus, overlays, or lightboxes!)
    let running = windows_to_running_apps(&all, 9999, Some(4001));
    let emitted_hwnds: HashSet<u64> = running
        .iter()
        .flat_map(|a| a.windows.iter().flatten().map(|w| w.window_id))
        .collect();
    assert_eq!(emitted_hwnds, HashSet::from([4001, 4010, 4020]));

    // Tiler + Guardian 5-class scheduling:
    let mut ops = MockWin32Ops::default();
    for w in &all {
        let mut st = MockWindowState::new(w.hwnd, w.visible_rect, DwmBorderInsets::ZERO);
        st.style_probe = w.style_probe;
        ops.insert(st);
    }
    let mut tiler = StageTiler::new(ops, jpath.clone());
    let synced_classes = tiler.update_discovered_windows(&all, 9999);

    // 1. Transient menu & system overlay: completely untouched (0 Win32 moves!)
    assert!(tiler
        .clamp_media_lightbox_into_safe_zone(4002, WindowClass::TransientMenuOrPopover, &mon, false, 44.0)
        .is_none());
    assert!(tiler
        .clamp_media_lightbox_into_safe_zone(4005, WindowClass::SystemOverlayOrNotification, &mon, false, 44.0)
        .is_none());
    assert_eq!(tiler.ops.windows[&4002].move_count, 0);
    assert_eq!(tiler.ops.windows[&4005].move_count, 0);

    // 2. MediaLightbox out of bounds (720x540 at -60, 10) -> pure 2D translation preserving natural size!
    let lb1 = tiler
        .clamp_media_lightbox_into_safe_zone(4011, WindowClass::MediaLightbox, &mon, false, 44.0)
        .expect("lightbox clamp");
    assert!(lb1.moved && !lb1.resized);
    assert!(safe.contains_rect(lb1.after_visible));
    assert_eq!(lb1.after_visible.width.to_bits(), 720.0_f64.to_bits());
    assert_eq!(lb1.after_visible.height.to_bits(), 540.0_f64.to_bits());
    // Already inside safe -> 0 additional Win32 moves!
    let lb1_again = tiler
        .clamp_media_lightbox_into_safe_zone(4011, WindowClass::MediaLightbox, &mon, false, 44.0)
        .expect("idempotent");
    assert!(!lb1_again.moved && !lb1_again.resized);
    assert_eq!(tiler.ops.windows[&4011].move_count, 1);

    // 3. Oversized MediaLightbox (2600x1500) -> proportional downscale preserving aspect ratio (<= 1pt)!
    let lb2 = tiler
        .clamp_media_lightbox_into_safe_zone(4012, WindowClass::MediaLightbox, &mon, false, 44.0)
        .expect("oversized lightbox clamp");
    assert!(lb2.moved && lb2.resized);
    assert!(safe.contains_rect(lb2.after_visible));
    assert!(lb2.after_visible.width < 2600.0 && lb2.after_visible.height < 1500.0);
    let cross = (lb2.after_visible.width * 1500.0 - lb2.after_visible.height * 2600.0).abs();
    assert!(cross <= 2600.0 + 1e-6);

    // 4. Guardian 5-class rules: menus/overlays -> None, hosted lightbox -> ClampPopup only when OOB, never Adopt!
    let mut g = WinEventGuardian::new(9999);
    g.update_active_sets(true, [4001, 4010], []);
    g.update_adoption_context(
        HashMap::from([(4001, "chrome".to_string()), (4010, "wechat".to_string())]),
        vec!["chrome".to_string(), "wechat".to_string()],
        vec![400, 410],
    );
    g.update_window_classes(synced_classes);
    assert_eq!(
        g.process_event_with_class(
            WinEvent { kind: WinEventKind::Foreground, hwnd: 4002, pid: 400 },
            WindowClass::TransientMenuOrPopover,
            Some(chrome_menu.visible_rect),
            Some(mon.work_area),
            Some(safe),
            100.0,
        ),
        WinEventAction::None
    );
    assert_eq!(
        g.process_event_with_class(
            WinEvent { kind: WinEventKind::Foreground, hwnd: 4005, pid: 500 },
            WindowClass::SystemOverlayOrNotification,
            Some(toast_overlay.visible_rect),
            Some(mon.work_area),
            Some(safe),
            100.0,
        ),
        WinEventAction::None
    );
    // Lightbox already inside safe -> None (0 touch)
    assert_eq!(
        g.process_event_with_class(
            WinEvent { kind: WinEventKind::Foreground, hwnd: 4011, pid: 410 },
            WindowClass::MediaLightbox,
            Some(Rect::new(300.0, 120.0, 720.0, 540.0)),
            Some(mon.work_area),
            Some(safe),
            100.0,
        ),
        WinEventAction::None
    );
    // Lightbox OOB -> ClampPopup (NEVER AdoptExternalWindow!)
    assert_eq!(
        g.process_event_with_class(
            WinEvent { kind: WinEventKind::Foreground, hwnd: 4011, pid: 410 },
            WindowClass::MediaLightbox,
            Some(Rect::new(-40.0, 10.0, 720.0, 540.0)),
            Some(mon.work_area),
            Some(safe),
            100.0,
        ),
        WinEventAction::ClampPopup { hwnd: 4011 }
    );

    let _ = std::fs::remove_file(&jpath);
}

#[test]
fn prop_round5_bug116_to_118_windows_notification_center_topbar_and_app_flow() {
    // 1. TopBarLayout `[660, 5120]pt` includes ToggleNotificationCenter strictly inside right_group_rect
    //    with zero overlap across all 4 Quota/Marquee states!
    for &w in &[660.0, 740.0, 900.0, 1240.0, 1440.0, 1920.0, 5120.0] {
        for (q, m) in [(true, true), (true, false), (false, true), (false, false)] {
            let tb = TopBarLayout::compute(w, 44.0, q, m);
            let acts = tb.static_control_actions();
            assert!(
                acts.iter().any(|(_, a)| matches!(a, ChromeAction::ToggleNotificationCenter)),
                "missing notification bell control at w={}",
                w
            );
            assert!(tb.right_group_rect.contains_rect(tb.notification_button_rect));
            for i in 0..acts.len() {
                for j in (i + 1)..acts.len() {
                    assert!(
                        !acts[i].0.overlaps_strictly(acts[j].0),
                        "top bar controls overlapped at w={}: {:?} vs {:?}",
                        w,
                        acts[i].1,
                        acts[j].1
                    );
                }
            }
        }
    }

    // 2. StageApp NotificationInbox + ChromeAction end-to-end flow
    let jpath = temp_journal("r5-win-notifs");
    let mon = WinMonitor::simulated(r"\\.\DISPLAY1", Rect::new(0.0, 0.0, 1920.0, 1080.0), 40.0, 100, true);
    let mut ops = MockWin32Ops::default();
    let wechat_rect = Rect::new(80.0, 80.0, 900.0, 640.0);
    ops.insert(MockWindowState::new(5001, wechat_rect, DwmBorderInsets::ZERO));
    let dw_wechat = make_discovered(5001, 501, "WeChat", "WeChat", "WeChatMainWndForPC", wechat_rect, DwmBorderInsets::ZERO, mon.dpi);

    let mut app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 2,
            initial_mode: ViewMode::Stage,
            journal_path: jpath.clone(),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        },
        ops,
    );
    app.set_monitors(vec![mon.clone()]);
    app.refresh_windows(&[dw_wechat], None, 1000.0);
    let wechat_eid = app.entities[0].id.clone();

    // Self-loop notification rejected
    assert!(!app.ingest_system_notification(
        SystemNotificationItem {
            id: String::new(),
            ax_identifier: Some("SELF-1".to_string()),
            app_name: "Stage".to_string(),
            bundle_id: Some("com.macstage.app".to_string()),
            app_path: None,
            title: "Loop".to_string(),
            subtitle: String::new(),
            body: "Should drop".to_string(),
            received_at: 1001.0,
            is_read: false,
            repeat_count: 1,
        },
        1001.0,
    ));
    assert_eq!(app.notification_inbox.len(), 0);

    // Valid WeChat notification accepted, surfaces banner + marquee chip
    assert!(app.ingest_system_notification(
        SystemNotificationItem {
            id: String::new(),
            ax_identifier: Some("WC-1".to_string()),
            app_name: "WeChat".to_string(),
            bundle_id: Some("com.tencent.xinWeChat".to_string()),
            app_path: None,
            title: "Alice".to_string(),
            subtitle: String::new(),
            body: "Design review at 3pm".to_string(),
            received_at: 1002.0,
            is_read: false,
            repeat_count: 1,
        },
        1002.0,
    ));
    assert_eq!(app.notification_inbox.unread_count(), 1);
    assert!(app.active_notification_banner.is_some());
    let notif_id = app.notification_inbox.items()[0].id.clone();

    // Popover layout containment & hit testing
    let phys_layout = mon.compute_physical_stage_layout(false);
    let pop = NotificationPopoverLayout::compute_popover(
        mon.work_area,
        phys_layout.top_bar,
        app.notification_inbox.items(),
    );
    assert!(mon.work_area.contains_rect(pop.panel_rect));
    assert!(pop.panel_rect.min_y() >= phys_layout.top_bar.max_y());
    assert_eq!(
        pop.hit_test(Point::new(pop.dnd_button_rect.mid_x(), pop.dnd_button_rect.mid_y())),
        Some(ChromeAction::ToggleNotificationDnd)
    );
    assert_eq!(
        pop.hit_test(Point::new(pop.clear_button_rect.mid_x(), pop.clear_button_rect.mid_y())),
        Some(ChromeAction::ClearNotifications)
    );
    let first_row = &pop.item_rects[0];
    assert_eq!(
        pop.hit_test(Point::new(first_row.1.mid_x(), first_row.1.mid_y())),
        Some(ChromeAction::ActivateNotificationSource(notif_id.clone()))
    );

    // ToggleNotificationCenter opens popover & hides transient banner
    app.handle_action(ChromeAction::ToggleNotificationCenter, 1003.0);
    assert!(app.notifications_open);
    assert!(app.active_notification_banner.is_none());

    // ActivateNotificationSource marks read, closes the popover, and focuses after tiling.
    app.handle_action(ChromeAction::ActivateNotificationSource(notif_id), 1004.0);
    assert!(!app.notifications_open);
    assert_eq!(app.notification_inbox.unread_count(), 0);
    assert_eq!(app.active_entity_id.as_deref(), Some(wechat_eid.as_str()));
    assert_eq!(app.tiler.ops.foreground_hwnd, None);
    app.sync_stage_tiling(None).unwrap();
    assert_eq!(app.tiler.ops.foreground_hwnd, Some(5001));

    // ToggleNotificationDnd silences future banners while still ingesting silently
    app.handle_action(ChromeAction::ToggleNotificationDnd, 1005.0);
    assert!(app.notification_dnd);
    assert!(app.ingest_system_notification(
        SystemNotificationItem {
            id: String::new(),
            ax_identifier: Some("WC-2".to_string()),
            app_name: "WeChat".to_string(),
            bundle_id: Some("com.tencent.xinWeChat".to_string()),
            app_path: None,
            title: "Bob".to_string(),
            subtitle: String::new(),
            body: "Ping during DND".to_string(),
            received_at: 1010.0,
            is_read: false,
            repeat_count: 1,
        },
        1010.0,
    ));
    assert_eq!(app.notification_inbox.unread_count(), 1);
    assert!(app.active_notification_banner.is_none(), "DND must suppress banner!");

    // ClearNotifications wipes in-memory inbox cleanly
    app.handle_action(ChromeAction::ClearNotifications, 1011.0);
    assert!(app.notification_inbox.is_empty());
    assert_eq!(app.render_snapshot().unread_notification_count, 0);

    // Quit wipes any remaining notifications
    app.handle_action(ChromeAction::Quit, 1012.0);
    assert!(app.should_quit && app.notification_inbox.is_empty());

    let _ = std::fs::remove_file(&jpath);
}

// ============================================================================
// 20. Round 6: Single-Batch Atomic Z-Order DeferWindowPos (`INV-073`),
//     MonotonicBackdropPolicy (`INV-066`), UIPI Rollback (`INV-041b`),
//     PanelFrameDiffCache/PanelFadeGuard (`INV-067`), ActivationCoalescer (`INV-068`),
//     SlotReservation + Same-PID Ctrl+N Shield (`INV-069`) & SnapshotCache (`INV-072`)
// ============================================================================

#[test]
fn prop_round6_bug119_120_128_single_batch_atomic_z_order_commit_and_zero_separate_z_calls() {
    let jpath = temp_journal("r6-atomic-zorder");
    let mon = WinMonitor::simulated(
        r"\\.\DISPLAY1",
        Rect::new(0.0, 0.0, 1920.0, 1080.0),
        40.0,
        100,
        true,
    );
    let mut ops = MockWin32Ops::default();
    let vis_a = Rect::new(20.0, 60.0, 820.0, 620.0);
    let vis_b = Rect::new(120.0, 80.0, 840.0, 640.0);
    let vis_c = Rect::new(220.0, 100.0, 860.0, 660.0);
    let vis_d = Rect::new(320.0, 120.0, 880.0, 680.0);
    ops.insert(MockWindowState::new(7001, vis_a, DwmBorderInsets::ZERO));
    ops.insert(MockWindowState::new(7002, vis_b, DwmBorderInsets::ZERO));
    ops.insert(MockWindowState::new(7003, vis_c, DwmBorderInsets::ZERO));
    ops.insert(MockWindowState::new(7004, vis_d, DwmBorderInsets::ZERO));

    let wins = vec![
        make_discovered(7001, 701, "Alpha", "Alpha", "WinClass", vis_a, DwmBorderInsets::ZERO, mon.dpi),
        make_discovered(7002, 702, "Beta", "Beta", "WinClass", vis_b, DwmBorderInsets::ZERO, mon.dpi),
        make_discovered(7003, 703, "Gamma", "Gamma", "WinClass", vis_c, DwmBorderInsets::ZERO, mon.dpi),
        make_discovered(7004, 704, "Delta", "Delta", "WinClass", vis_d, DwmBorderInsets::ZERO, mon.dpi),
    ];

    let mut app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 2,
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

    let backdrop_hwnd = 8888u64;
    let first = app.sync_stage_tiling(Some(backdrop_hwnd)).unwrap();
    assert_eq!(first.plans.len(), 2);
    let t0 = first.plans[0].hwnd;
    let t1 = first.plans[1].hwnd;
    assert_eq!(
        app.tiler.ops.separate_z_calls, 0,
        "BUG-128: tiling must NOT call separate bring_backdrop_behind / sink_window_behind_backdrop!"
    );
    assert!(app.tiler.ops.is_above(t0, backdrop_hwnd));
    assert!(app.tiler.ops.is_above(t1, backdrop_hwnd));
    assert_eq!(
        app.tiler.last_backdrop_action,
        BackdropTransitionAction::AnchorBelowWindow(t1)
    );

    // Steady-state re-tile: MonotonicBackdropPolicy -> KeepCurrent => 0 extra DeferWindowPos batches!
    let batches_before = app.tiler.ops.batch_count;
    let _ = app.sync_stage_tiling(Some(backdrop_hwnd)).unwrap();
    assert_eq!(
        app.tiler.ops.batch_count, batches_before,
        "steady-state Stage tiling must emit 0 redundant DeferWindowPos batches!"
    );
    assert_eq!(
        app.tiler.last_backdrop_action,
        BackdropTransitionAction::KeepCurrent
    );

    // Scroll right by 2 columns -> BOTH old tiled windows (t0, t1) become displaced and MUST be
    // committed together with new tiled windows (t2, t3) + backdrop inside ONE single atomic batch!
    app.handle_action(ChromeAction::ScrollRibbon(2), 102.0);
    let batches_before_switch = app.tiler.ops.batch_count;
    let second = app.sync_stage_tiling(Some(backdrop_hwnd)).unwrap();
    assert_eq!(
        app.tiler.ops.batch_count,
        batches_before_switch + 1,
        "INV-073: tiled placement + backdrop anchor + displaced sinks must execute in ONE atomic DeferWindowPos batch!"
    );
    assert_eq!(
        app.tiler.ops.separate_z_calls, 0,
        "INV-073: ZERO legacy separate Z-order calls allowed!"
    );

    let t2 = second.plans[0].hwnd;
    let t3 = second.plans[1].hwnd;
    // Verify atomic batch command structure: Tiled(Top) -> Tiled(After) -> Backdrop(After) -> DisplacedSink(After)
    let batch = &app.tiler.ops.last_batch;
    assert_eq!(batch.len(), 5, "expected 2 tiled + 1 backdrop + 2 displaced in single batch");
    assert_eq!(batch[0].role, DeferPosRole::TiledWindow);
    assert_eq!(batch[0].z_order, DeferZOrder::Top);
    assert_eq!(batch[1].role, DeferPosRole::TiledWindow);
    assert_eq!(batch[1].z_order, DeferZOrder::After(t2));
    assert_eq!(batch[2].role, DeferPosRole::Backdrop);
    assert_eq!(batch[2].z_order, DeferZOrder::After(t3));
    assert_eq!(batch[3].role, DeferPosRole::DisplacedSink);
    assert_eq!(batch[3].z_order, DeferZOrder::After(backdrop_hwnd));
    assert_eq!(batch[4].role, DeferPosRole::DisplacedSink);

    // Post-condition INV-073: strict total order `z(tiled) > z(backdrop) > z(displaced)`!
    assert!(app.tiler.ops.is_above(t2, backdrop_hwnd));
    assert!(app.tiler.ops.is_above(t3, backdrop_hwnd));
    assert!(app.tiler.ops.is_above(backdrop_hwnd, t0));
    assert!(app.tiler.ops.is_above(backdrop_hwnd, t1));
    assert!(second.displaced_sunk_hwnds.contains(&t0));
    assert!(second.displaced_sunk_hwnds.contains(&t1));

    // Focus swap via `sync_z_order_atomic`: brings t3 above t2, keeps backdrop below t2, 0 move_count churn!
    let moves_t2 = app.tiler.ops.windows[&t2].move_count;
    let moves_t3 = app.tiler.ops.windows[&t3].move_count;
    assert!(app.tiler.sync_z_order_atomic(t3, backdrop_hwnd));
    assert_eq!(app.tiler.ops.separate_z_calls, 0);
    assert!(app.tiler.ops.is_above(t3, t2));
    assert!(app.tiler.ops.is_above(t2, backdrop_hwnd));
    assert_eq!(app.tiler.ops.windows[&t2].move_count, moves_t2);
    assert_eq!(app.tiler.ops.windows[&t3].move_count, moves_t3);

    // The cached anchor still looks clean, but the native backdrop jumped up.
    assert!(!app.tiler.uncover_tiles(backdrop_hwnd));
    app.tiler.ops.z_order = vec![backdrop_hwnd, t3, t2, t0, t1];
    assert!(app.tiler.uncover_tiles(backdrop_hwnd));
    assert_eq!(app.tiler.ops.z_order, [t3, t2, backdrop_hwnd, t0, t1]);
    assert!(!app.tiler.uncover_tiles(backdrop_hwnd));
    app.tiler.ops.z_order = vec![t3, backdrop_hwnd, t2, t0, t1];
    assert!(app.tiler.sync_z_order_atomic(t3, backdrop_hwnd));
    assert!(app.tiler.ops.is_above(t2, backdrop_hwnd));
    assert_eq!(app.tiler.ops.windows[&t2].move_count, moves_t2);
    assert_eq!(app.tiler.ops.windows[&t3].move_count, moves_t3);

    let _ = app.tiler.restore_all_borrowed();
    let _ = std::fs::remove_file(&jpath);
}

#[test]
fn prop_round6_inv041b_uipi_rollback_preserved_inside_atomic_z_order_batch() {
    let jpath = temp_journal("r6-uipi-atomic");
    let mon = WinMonitor::simulated(
        r"\\.\DISPLAY1",
        Rect::new(0.0, 0.0, 1920.0, 1080.0),
        40.0,
        100,
        true,
    );
    let mut ops = MockWin32Ops::default();
    let vis_prev = Rect::new(40.0, 60.0, 800.0, 600.0);
    let vis_ok = Rect::new(80.0, 80.0, 820.0, 620.0);
    let vis_admin = Rect::new(160.0, 100.0, 760.0, 560.0);

    ops.insert(MockWindowState::new(7100, vis_prev, DwmBorderInsets::ZERO));
    ops.insert(MockWindowState::new(7101, vis_ok, DwmBorderInsets::ZERO));
    let mut admin_state = MockWindowState::new(7102, vis_admin, DwmBorderInsets::ZERO);
    // Simulate surprise UIPI ERROR_ACCESS_DENIED discovered only when DeferWindowPos executes!
    admin_state.is_elevated = true;
    ops.insert(admin_state);

    let dw_prev = make_discovered(7100, 710, "PrevApp", "Prev", "WinClass", vis_prev, DwmBorderInsets::ZERO, mon.dpi);
    let dw_ok = make_discovered(7101, 711, "NormalApp", "Normal", "WinClass", vis_ok, DwmBorderInsets::ZERO, mon.dpi);
    // Deliberately `is_elevated = false` in discovery so the UIPI denial happens INSIDE the atomic batch!
    let dw_admin = make_discovered(7102, 712, "AdminApp", "Elevated", "WinClass", vis_admin, DwmBorderInsets::ZERO, mon.dpi);

    let mut app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 2,
            initial_mode: ViewMode::Stage,
            journal_path: jpath.clone(),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        },
        ops,
    );
    app.set_monitors(vec![mon]);
    app.refresh_windows(&[dw_prev.clone()], Some(7100), 100.0);
    let _ = app.sync_stage_tiling(Some(8888)).unwrap();

    // Now switch to [NormalApp (7101), AdminApp (7102)], displacing PrevApp (7100)
    app.refresh_windows(&[dw_ok, dw_admin, dw_prev], Some(7101), 102.0);
    app.base_order_ids = vec![
        app.entities.iter().find(|e| e.window_id == Some(7101)).unwrap().id.clone(),
        app.entities.iter().find(|e| e.window_id == Some(7102)).unwrap().id.clone(),
        app.entities.iter().find(|e| e.window_id == Some(7100)).unwrap().id.clone(),
    ];
    app.ribbon_offset = 0;

    let res = app.sync_stage_tiling(Some(8888)).unwrap();
    let admin_eid = app.entities.iter().find(|e| e.window_id == Some(7102)).unwrap().id.clone();
    let ok_eid = app.entities.iter().find(|e| e.window_id == Some(7101)).unwrap().id.clone();

    // INV-041b: Elevated window failed cleanly, NEVER moved, and rolled back from journal.json!
    assert!(res.skipped_elevated_hwnds.contains(&7102));
    assert!(app.tiler.uipi_blocked_hwnds.contains(&7102));
    assert_eq!(app.tiler.ops.windows[&7102].move_count, 0);
    assert!(
        !app.tiler.journal.contains(&admin_eid),
        "INV-041b violation: unmoved UIPI elevated window must be rolled back from journal!"
    );
    assert!(app.tiler.journal.contains(&ok_eid));

    // INV-066 / INV-073: Normal sibling is strictly above backdrop, backdrop re-anchored to 7101
    // (NOT failed elevated 7102!), and displaced 7100 is strictly below backdrop!
    assert_eq!(app.tiler.last_backdrop_anchor, Some((8888, 7101)));
    assert!(app.tiler.ops.is_above(7101, 8888));
    assert!(app.tiler.ops.is_above(8888, 7100));
    assert_eq!(app.tiler.ops.separate_z_calls, 0);

    let _ = app.tiler.restore_all_borrowed();
    let _ = std::fs::remove_file(&jpath);
}

#[test]
fn prop_round6_bug121_123_124_127_chrome_diff_coalescer_slot_reservation_cmd_n_and_snapshot() {
    let jpath = temp_journal("r6-zero-flicker-e2e");
    let mon = WinMonitor::simulated(
        r"\\.\DISPLAY1",
        Rect::new(0.0, 0.0, 1920.0, 1080.0),
        40.0,
        100,
        true,
    );
    let mut ops = MockWin32Ops::default();
    let vis1 = Rect::new(40.0, 80.0, 900.0, 640.0);
    let vis2 = Rect::new(140.0, 120.0, 860.0, 620.0);
    ops.insert(MockWindowState::new(9101, vis1, DwmBorderInsets::ZERO));
    ops.insert(MockWindowState::new(9102, vis2, DwmBorderInsets::ZERO));

    let dw_chrome1 = make_discovered(
        9101,
        500,
        "chrome",
        "Tab 1 - Google Chrome",
        "Chrome_WidgetWin_1",
        vis1,
        DwmBorderInsets::ZERO,
        mon.dpi,
    );
    let dw_chrome2 = make_discovered(
        9102,
        500,
        "chrome",
        "New Window - Google Chrome",
        "Chrome_WidgetWin_1",
        vis2,
        DwmBorderInsets::ZERO,
        mon.dpi,
    );

    let mut app = StageApp::new(
        9999,
        LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 2,
            initial_mode: ViewMode::Stage,
            journal_path: jpath.clone(),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        },
        ops,
    );
    app.set_monitors(vec![mon.clone()]);
    app.refresh_windows(&[dw_chrome1.clone()], Some(9101), 200.0);

    // 1. SnapshotCachePolicy (BUG-127, INV-072): valid within 24ms, invalidated by tiling write & clock rollback!
    assert!(app.discovery_snapshot_policy.is_valid_at(200.015));
    assert!(!app.discovery_snapshot_policy.is_valid_at(199.5)); // NTP clock rollback -> invalid!
    let _ = app.sync_stage_tiling(Some(8888)).unwrap();
    assert!(
        !app.discovery_snapshot_policy.is_valid_at(200.016),
        "INV-072: tiling window write MUST invalidate snapshot cache immediately!"
    );

    // 2. ChromePanelSyncPlanner (BUG-123, INV-067):
    // First sync initializes panels; steady-state sync emits 0 commands (0 redundant SetWindowPos)!
    let init_cmds = app.plan_chrome_sync();
    assert!(!init_cmds.is_empty());
    let bd_cmd = init_cmds
        .iter()
        .find(|c| c.kind == ChromePanelKind::Backdrop)
        .expect("backdrop command");
    assert!(
        bd_cmd.preserve_z_order,
        "backdrop chrome sync must preserve StageTiler's atomic Z-order anchor (`SWP_NOZORDER`)!"
    );
    let steady_cmds = app.plan_chrome_sync();
    assert!(
        steady_cmds.is_empty(),
        "INV-067: prev == next MUST emit 0 chrome panel mutations, got {:?}",
        steady_cmds
    );
    // PanelFadeGuard prevents stale fade-out from hiding a re-shown panel (and zero ABA across reset())!
    let fade_tok = app.panel_sync_planner.begin_fade_out(ChromePanelKind::RightShelf);
    let show_tok = app.panel_sync_planner.begin_show(ChromePanelKind::RightShelf);
    assert!(fade_tok < show_tok);
    assert!(!app
        .panel_sync_planner
        .commit_fade_out(ChromePanelKind::RightShelf, fade_tok));
    let aba_fade1 = app.panel_sync_planner.begin_fade_out(ChromePanelKind::RightShelf);
    app.panel_sync_planner.reset();
    let aba_fade2 = app.panel_sync_planner.begin_fade_out(ChromePanelKind::RightShelf);
    assert!(aba_fade2 > aba_fade1, "INV-067: reset() must never rewind fade next_seq");
    assert!(!app
        .panel_sync_planner
        .commit_fade_out(ChromePanelKind::RightShelf, aba_fade1));
    assert!(app
        .panel_sync_planner
        .commit_fade_out(ChromePanelKind::RightShelf, aba_fade2));
    // Re-sync after reset to keep steady state for subsequent assertions
    let _ = app.plan_chrome_sync();

    // 3. ActivationCoalescer inside WinEventGuardian (BUG-124, INV-068):
    // Burst of 15 rapid Foreground events within 25ms executes <= 1 immediately and delivers latest without starvation!
    let phys = mon.compute_physical_stage_layout(false);
    let mut immediate_actions = 0usize;
    for i in 0..15u64 {
        let ev = WinEvent {
            kind: WinEventKind::Foreground,
            hwnd: 9101,
            pid: 500,
        };
        let act = app.guardian.process_event_coalesced(
            ev,
            Some(vis1),
            Some(mon.work_area),
            Some(phys.stage_slot),
            Some(WindowStyleProbe::standard_resizable()),
            None,
            true,
            205.0 + (i as f64) * 0.0015,
        );
        if act != WinEventAction::None {
            immediate_actions += 1;
        }
    }
    assert!(
        immediate_actions <= 1,
        "INV-068: 15 bursts inside 40ms window must coalesce to <= 1 execution, got {}",
        immediate_actions
    );
    // Once coalescing window elapses, latest foreground event flushes cleanly!
    let polled = app.guardian.poll_coalesced_foreground(205.060);
    assert_eq!(
        polled,
        Some(WinEvent {
            kind: WinEventKind::Foreground,
            hwnd: 9101,
            pid: 500,
        })
    );

    // 4. Same-PID Ctrl+N new window shield + SlotReservationStore (BUG-121, INV-069):
    // New Chrome window 9102 (same PID=500 as tiled 9101!) fires Foreground BEFORE discovery sees 9102.
    let cmd_n_act = app.guardian.process_event_with_adoption(
        WinEvent {
            kind: WinEventKind::Foreground,
            hwnd: 9102,
            pid: 500,
        },
        Some(vis2),
        Some(mon.work_area),
        Some(phys.stage_slot),
        Some(WindowStyleProbe::standard_resizable()),
        None,
        true,
        210.0,
    );
    assert_eq!(
        cmd_n_act,
        WinEventAction::AdoptExternalWindow {
            hwnd: 9102,
            pid: 500,
            entity_id: None,
        },
        "BUG-121: same-PID new window 9102 must trigger adoption, NOT alias old sibling 9101!"
    );

    // Calling adopt_external_window BEFORE refresh_windows includes 9102 MUST reserve a slot
    // instead of silently aliasing old sibling 9101!
    assert!(app
        .adopt_external_window(9102, 500, None, None, Some(8888), 210.1)
        .is_none());
    assert!(app
        .tiler
        .slot_reservations
        .is_reserved("win-hwnd-9102", 210.2));

    // Once discovery includes both 9101 and 9102, adopt_external_window materializes & tiles 9102,
    // binds & releases the reservation, and places BOTH 9101 and 9102 strictly above backdrop!
    let adopted = app
        .adopt_external_window(
            9102,
            500,
            None,
            Some(&[dw_chrome1, dw_chrome2]),
            Some(8888),
            210.5,
        )
        .expect("new same-PID window 9102 must adopt cleanly once discovered");
    assert_eq!(app.entities_by_id[&adopted].window_id, Some(9102));
    assert!(app.tiler.ops.is_above(9101, 8888));
    assert!(app.tiler.ops.is_above(9102, 8888));
    assert!(!app.tiler.slot_reservations.is_reserved(&adopted, 210.6));

    // Bounded TTL eviction on unused cold-launch reservation
    assert!(app.tiler.reserve_slot(
        "cold-app",
        "win32.cold",
        600,
        1,
        SlotReservationReason::ColdLaunch,
        220.0,
        Some(1.0),
    ));
    assert!(app.tiler.slot_reservations.is_reserved("cold-app", 220.5));
    assert_eq!(app.tiler.slot_reservations.prune_expired(222.0), 1);
    assert!(!app.tiler.slot_reservations.is_reserved("cold-app", 222.0));

    let _ = app.tiler.restore_all_borrowed();
    let _ = std::fs::remove_file(&jpath);
}
