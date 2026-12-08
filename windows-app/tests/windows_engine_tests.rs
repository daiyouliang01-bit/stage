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

use macstage_core::layout::{DwmBorderInsets, StageLayout};
use macstage_core::model::{CropRoi, Point, Rect, Size, ThemeTone, ViewMode};
use macstage_core::ribbon::RibbonStrip;

use stage_win::app::{LaunchConfig, StageApp};
use stage_win::engine::tiler::{
    MockWin32Ops, MockWindowState, StageTiler, Win32WindowOps, WinEvent, WinEventAction,
    WinEventGuardian, WinEventKind,
};
use stage_win::platform::dpi::DpiScale;
use stage_win::platform::monitors::{
    friendly_display_name, monitor_for_rect, next_stage_monitor, resolve_stage_monitor,
    stable_display_id, WinMonitor,
};
use stage_win::platform::windows::{
    canonical_bundle_id, classify_runtime_kind, process_stem_from_path, should_manage_window,
    windows_to_running_apps, DiscoveredWindow, WindowRuntimeKind,
};
use stage_win::selftest::run_self_test;
use stage_win::ui::chrome::{
    BottomRailState, ChromeAction, ChromePanelKind, ClipboardShelf, HotkeyId, MarqueeState,
    ShelfItemKind, MAX_SHELF_HISTORY, NON_ACTIVATING_PANEL_EX_STYLE,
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
    DiscoveredWindow {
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
fn prop_atomic_tiler_equal_width_zero_overlap_and_min_width_degradation() {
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

        // Strict equal-width & strict zero-overlap invariant on final visible rects!
        for pair in vis_rects.windows(2) {
            assert!(
                pair[0].max_x() <= pair[1].min_x() + 1.0,
                "trial {} visible columns overlapped: {:?} vs {:?}",
                trial,
                pair[0],
                pair[1]
            );
            assert!(
                (pair[0].width - pair[1].width).abs() <= 2.0,
                "trial {} columns not equal-width: {} vs {}",
                trial,
                pair[0].width,
                pair[1].width
            );
        }

        // Cleanup restore & verify idempotence.
        let restored = app.tiler.restore_all_borrowed();
        assert_eq!(restored, vis_rects.len());
        assert_eq!(app.tiler.restore_all_borrowed(), 0);
        assert!(!jpath.exists());
    }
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
    let recovered = fresh_tiler.recover_crashed_session();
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

    // 40pt bottom rail single-click, double-click warm-gold pin, and drag-to-reorder.
    let all = vec!["a".to_string(), "b".to_string(), "c".to_string(), "d".to_string()];
    let pinned = vec!["a".to_string()];
    let vp = RibbonStrip::viewport(&all, &pinned, 3, 0);
    let mut rail = BottomRailState::default();
    let labels: HashMap<String, String> = all.iter().map(|s| (s.clone(), s.to_uppercase())).collect();
    rail.layout_pills(Rect::new(0.0, 0.0, 900.0, 40.0), &vp, &labels, Some("a"), &HashSet::new());
    assert_eq!(rail.items.len(), 4);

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
        fn update_properties(&mut self, _handle: isize, _proj: ThumbnailProjection) -> bool {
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

    let mut mgr = DwmThumbnailManager::new(RecBackend { next: 1, sizes: HashMap::new(), unregistered: 0 }, 12345);
    assert_eq!(mgr.sync_cards(&cards, viewport, &HashMap::new()), 6);
    assert_eq!(mgr.active_count(), 6);
    // Shrink to 2 cards -> 4 stale DWM thumbnails unregistered cleanly!
    assert_eq!(mgr.sync_cards(&cards[..2], viewport, &HashMap::new()), 2);
    assert_eq!(mgr.active_count(), 2);
    assert_eq!(mgr.backend().unregistered, 4);
    mgr.clear();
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

#[test]
fn integration_cli_self_test_version_and_restore_windows() {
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
    let res = std::process::Command::new(bin)
        .arg("--restore-windows")
        .arg("--journal")
        .arg(&jpath)
        .output()
        .expect("failed to execute Stage --restore-windows");
    assert!(res.status.success());
    assert!(
        !jpath.exists(),
        "--restore-windows must clear recovered journal.json"
    );
}
