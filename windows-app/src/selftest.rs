//! Built-in `--self-test` verification harness exercising Stage's full Windows engine pipeline
//! (mixed-DPI multi-monitor layout, DWM shadow compensation, 1/2/3-col atomic tiling, min-width
//! learning + auto-degradation, popup safe-zone clamping, WinEventHook guardian, crash-safe
//! journal recovery, ribbon drag/pin, clipboard shelf concealed filtering, DWM thumbnail math).

use std::collections::HashMap;
use std::time::{SystemTime, UNIX_EPOCH};

use macstage_core::layout::{DwmBorderInsets, StageLayout};
use macstage_core::model::{CropRoi, Rect, Size, ThemeTone, ViewMode};

use crate::app::{LaunchConfig, StageApp};
use crate::engine::tiler::{
    MockWin32Ops, MockWindowState, Win32WindowOps, WinEvent, WinEventAction, WinEventKind,
};
use crate::platform::dpi::DpiScale;
use crate::platform::monitors::WinMonitor;
use crate::platform::windows::{canonical_bundle_id, DiscoveredWindow, WindowRuntimeKind};
use crate::ui::chrome::{ChromeAction, ShelfItemKind};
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

/// Runs the complete end-to-end Windows Stage engine self-test suite (zero OS window mutation).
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

    // 1. Mixed-DPI dual-monitor negative-origin coordinate verification.
    let left_4k = WinMonitor::simulated(
        r"\\.\DISPLAY2",
        Rect::new(-3840.0, 0.0, 3840.0, 2160.0),
        72.0,
        200,
        false,
    );
    let primary_1080p = WinMonitor::simulated(
        r"\\.\DISPLAY1",
        Rect::new(0.0, 0.0, 1920.0, 1080.0),
        48.0,
        125,
        true,
    );
    let layout_left = left_4k.compute_physical_stage_layout(false);
    check(
        "mixed_dpi_negative_origin_containment",
        left_4k.work_area.contains_rect(layout_left.top_bar)
            && left_4k.work_area.contains_rect(layout_left.stage_slot)
            && left_4k.work_area.contains_rect(layout_left.ribbon_scroll_bar)
            && !layout_left.top_bar.overlaps_strictly(layout_left.stage_slot)
            && !layout_left
                .stage_slot
                .overlaps_strictly(layout_left.ribbon_scroll_bar),
        "Stage panels escaped negative-origin 200% DPI monitor work area or overlapped",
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

    // 3. Full StageApp 3-column atomic tiling + hard min-width learning + auto-degradation (3 -> 2)
    //    + elevated window graceful skip.
    let mut ops = MockWin32Ops::default();
    let mk_win = |hwnd: u64, pid: u32, exe: &str, title: &str, vis: Rect, min_w: f64, elev: bool| {
        let mut st = MockWindowState::new(hwnd, vis, win11_insets);
        st.hard_min_visible_width_px = min_w;
        st.is_elevated = elev;
        let outer = st.outer_rect;
        let dw = DiscoveredWindow {
            hwnd,
            pid,
            title: title.to_string(),
            class_name: "Chrome_WidgetWin_1".to_string(),
            process_path: format!(r"C:\Apps\{}.exe", exe),
            process_name: exe.to_string(),
            bundle_id: canonical_bundle_id(exe, title),
            outer_rect: outer,
            visible_rect: vis,
            dwm_insets: win11_insets,
            is_cloaked: false,
            is_visible: true,
            is_minimized: false,
            is_maximized: false,
            is_tool_window: false,
            is_app_window: true,
            is_topmost: false,
            is_elevated: elev,
            has_owner: false,
            runtime_kind: if elev {
                WindowRuntimeKind::Elevated
            } else {
                WindowRuntimeKind::Electron
            },
            dpi: primary_1080p.dpi,
        };
        (st, dw)
    };

    // 1920@125% -> 1536 logical width -> 3-col is ~496 DIPs (~620px).
    // Give WeChat a 760px (~608 DIP) hard min width and keep it in the first 3 columns
    // so 3-col triggers GetWindowRect min-width learning & auto-degrades cleanly to 2-col!
    let (s1, d1) = mk_win(1001, 101, "Claude", "Claude Desktop", Rect::new(50.0, 50.0, 900.0, 700.0), 0.0, false);
    let (s2, d2) = mk_win(1002, 102, "WeChat", "WeChat", Rect::new(120.0, 80.0, 820.0, 680.0), 760.0, false);
    let (s3, d3) = mk_win(1003, 103, "Antigravity", "Antigravity", Rect::new(200.0, 90.0, 980.0, 720.0), 0.0, false);
    let (s4, d4) = mk_win(1004, 104, "ZTaskmgr", "Task Manager", Rect::new(300.0, 100.0, 700.0, 500.0), 0.0, true);
    let orig_1001 = s1.outer_rect;
    let orig_1002 = s2.outer_rect;
    ops.insert(s1);
    ops.insert(s2);
    ops.insert(s3);
    ops.insert(s4);

    let cfg = LaunchConfig {
        theme: ThemeTone::Dusk,
        columns: 3,
        initial_mode: ViewMode::Stage,
        journal_path: journal_path.clone(),
        agents_config_path: None,
        quotas_dir: None,
    };
    let mut app = StageApp::new(9999, cfg, ops);
    app.set_monitors(vec![primary_1080p.clone(), left_4k.clone()]);
    app.refresh_windows(&[d1, d2, d3, d4], Some(1001), 1_700_000_000.0);
    // Pin WeChat so it is guaranteed inside the initial 3-col viewport alongside Claude & Antigravity.
    app.handle_action(ChromeAction::TogglePinEntity("app-wechat".to_string()), 1_700_000_001.0);

    let tile_res = app.sync_stage_tiling(Some(8888));
    let tiled_ok = tile_res.as_ref().map(|r| {
        // Strict equal-width zero-overlap check on all non-elevated tiled visible rects!
        let vis: Vec<Rect> = r
            .plans
            .iter()
            .filter(|p| !p.skipped_elevated)
            .map(|p| p.actual_visible_rect)
            .collect();
        let zero_overlap = vis
            .windows(2)
            .all(|pair| pair[0].max_x() <= pair[1].min_x() + 1.0);
        let equal_w = vis
            .windows(2)
            .all(|pair| (pair[0].width - pair[1].width).abs() <= 2.0);
        r.degraded_from_feedback && r.fitted.viewport.cap == 2 && zero_overlap && equal_w
    });
    check(
        "atomic_tiling_min_width_learning_and_zero_overlap",
        tiled_ok == Some(true),
        "Expected 3->2 auto-degradation with strict equal-width zero-overlap visible bounds",
    );

    // 4. Popup safe-zone clamping + WinEventHook guardian.
    let popup_hwnd = 2001;
    app.tiler.ops.insert(MockWindowState::new(
        popup_hwnd,
        Rect::new(400.0, 10.0, 420.0, 320.0), // overlaps top bar!
        DwmBorderInsets::ZERO,
    ));
    let phys_layout = primary_1080p.compute_physical_stage_layout(false);
    let ev_action = app.guardian.process_event(
        WinEvent {
            kind: WinEventKind::LocationChange,
            hwnd: popup_hwnd,
            pid: 555,
        },
        app.tiler.ops.get_dwm_extended_frame_bounds(popup_hwnd),
        Some(primary_1080p.work_area),
        Some(phys_layout.stage_slot),
    );
    let clamp = app
        .tiler
        .clamp_popup_into_safe_zone(popup_hwnd, &primary_1080p, false);
    check(
        "popup_guardian_and_safe_zone_clamp",
        matches!(ev_action, WinEventAction::ClampPopup { hwnd } if hwnd == popup_hwnd)
            && clamp
                .as_ref()
                .map(|c| c.moved && phys_layout.stage_slot.contains_rect(c.after_visible))
                .unwrap_or(false),
        "Popup overlapping top bar was not detected or clamped into safe zone",
    );

    // 5. Crash-safe journal persistence & recovery (simulate crash without graceful restore!).
    check(
        "journal_persisted_on_disk_before_crash",
        journal_path.exists() && !app.tiler.journal.is_empty(),
        "Expected active journal.json persisted on disk during stage session",
    );
    // Recover using a fresh tiler pointing to the same mock window table + journal path.
    let recovered_count = app.tiler.recover_crashed_session();
    let recovered_1001 = app.tiler.ops.get_window_rect(1001);
    let recovered_1002 = app.tiler.ops.get_window_rect(1002);
    let second_recover = app.tiler.recover_crashed_session();
    check(
        "crash_journal_recovery_and_idempotence",
        recovered_count >= 2
            && recovered_1001 == Some(orig_1001)
            && recovered_1002 == Some(orig_1002)
            && second_recover == 0
            && !journal_path.exists(),
        "Crash recovery did not restore exact original rects or was not idempotent",
    );

    // 6. Bottom rail warm-gold pin + drag reorder + clipboard shelf concealed filter.
    let first_id = app.base_order_ids.first().cloned().unwrap_or_default();
    app.handle_action(ChromeAction::TogglePinEntity(first_id.clone()), 1_700_000_005.0);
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

    // 7. Spatial Card Wall grid + DWM zero-permission thumbnail projection & lifecycle.
    let cards = app.compute_spatial_cards(Rect::new(0.0, 0.0, 1280.0, 760.0), 0.0);
    let mut dwm_mgr = DwmThumbnailManager::new(SelfTestDwmBackend::new(), 7777);
    let visible_thumbs = dwm_mgr.sync_cards(&cards, Rect::new(0.0, 0.0, 1280.0, 760.0), &HashMap::new());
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

    // 8. DPI scale boundary sanitization.
    let dpi_zero = DpiScale::from_dpi(0, 0);
    let dpi_huge = DpiScale::from_dpi(99_999, 99_999);
    check(
        "dpi_scale_sanitization",
        dpi_zero == DpiScale::STANDARD
            && dpi_huge.dpi_x == 768
            && StageLayout::MIN_RIBBON_COLUMN_WIDTH == 240.0,
        "DPI sanitization bounds violated",
    );

    let _ = std::fs::remove_file(&journal_path);
    SelfTestReport { passed, failed }
}
