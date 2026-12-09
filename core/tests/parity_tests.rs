//! Full parity test suite matching every test across `macos-app/Tests/*.swift`,
//! plus cross-platform Windows DWM, atomic WindowJournal, IncrementalFileTailer,
//! `config/agents.json`, MinWidthLearner, and C-ABI FFI verification tests.

use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::PathBuf;

use macstage_core::capability::{
    clamp_role_rect, classify_window_role, fit_window_in_slot, observe_actual_frame,
    plan_adaptive_columns, CapabilityRegistry, FrameObservationOutcome, ResizableHint,
    WindowCapabilities, WindowRole,
};
use macstage_core::feed::{
    advance_marquee_phase, compute_marquee_frame, extract_title_activity, marquee_hit_test_x,
    ActivityPriority, AgentActivityFeed, AgentFeedKind, AgentSignal, UniversalActivityFeed,
    UniversalAppSignal, UniversalFeedKind,
};
use macstage_core::ffi;
use macstage_core::journal::{JournalEntry, WindowJournal};
use macstage_core::layout::{DwmBorderInsets, MinWidthLearner, StageLayout};
use macstage_core::merger::{AgentsConfig, AppProfile, CardSource, EntityMerger, MergeInput};
use macstage_core::model::{
    AgentTranscriptKind, AppWindowInfo, BundleId, CropRoi, DiscoveredAgent, DisplayDescriptor,
    EntityId, Point, Rect, RunningApp, StageEntity, StageEntityKind, ViewMode,
};
use macstage_core::quota::{
    match_entity_to_quota, parse_universal_quota_json, LocalQuotaParser, LocalTokenSpeedParser,
    QuotaAccountInfo, QuotaEntityQuery, QuotaFormat, QuotaHealthLevel, QuotaMatcher, QuotaMerger,
    QuotaParser, QuotaWindowInfo, TokenSpeedLevel,
};
use macstage_core::ribbon::{FocusRailCandidate, FocusRailOrder, FocusUsageStat, RibbonStrip};
use macstage_core::tail::{FileTailReader, IncrementalFileTailer, TranscriptIncremental};

fn s(v: &str) -> String {
    v.to_string()
}

fn sv(items: &[&str]) -> Vec<String> {
    items.iter().map(|x| x.to_string()).collect()
}

fn temp_file_path(tag: &str) -> PathBuf {
    let mut p = std::env::temp_dir();
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    p.push(format!("macstage-core-{}-{}-{}.tmp", tag, std::process::id(), nanos));
    p
}

// ---------------------------------------------------------------------------
// StageLayout parity tests (matches StageLayoutTests.swift)
// ---------------------------------------------------------------------------

#[test]
fn parity_stage_layout_compute_with_and_without_drawer() {
    let visible = Rect::new(1440.0, 0.0, 1920.0, 1050.0);
    // Flush edge-to-edge geometry (`#116`, `INV-001d`, `INV-044`): outerPad=0, gap=0, unified single topBar=44
    let l = StageLayout::compute(visible, true);
    assert_eq!(l.top_bar, Rect::new(1440.0, 1006.0, 1920.0, 44.0));
    assert!(!l.shows_left_rail && l.left_rail == Rect::ZERO);
    assert_eq!(l.right_drawer, Rect::new(3094.0, 40.0, 266.0, 966.0));
    assert!(l.shows_ribbon_scroll_bar);
    assert_eq!(l.ribbon_scroll_bar, Rect::new(1440.0, 0.0, 1920.0, 40.0));
    assert_eq!(l.stage_slot.min_x(), 1440.0);
    assert_eq!(l.stage_slot.min_y(), l.ribbon_scroll_bar.max_y());
    assert_eq!(l.right_drawer.min_x() - l.stage_slot.max_x(), 0.0);
    assert_eq!(l.top_bar.min_y() - l.stage_slot.max_y(), 0.0);

    let l2 = StageLayout::compute(visible, false);
    assert!(!l2.shows_left_rail && !l2.shows_right_drawer && l2.shows_ribbon_scroll_bar);
    assert_eq!(l2.ribbon_scroll_bar, Rect::new(1440.0, 0.0, 1920.0, 40.0));
    assert_eq!(l2.stage_slot.min_y(), l2.ribbon_scroll_bar.max_y());
    assert_eq!(l2.stage_slot.min_x(), 1440.0);
    assert_eq!(l2.stage_slot.width, 1920.0);
    assert_eq!(l2.top_bar.min_y() - l2.stage_slot.max_y(), 0.0);

    // Unified single 44pt top bar across ALL 4 `(show_quota, show_marquee)` toggle states (`#116`, `INV-044`)
    assert_eq!(StageLayout::effective_top_bar_height(true, true), 44.0);
    assert_eq!(StageLayout::effective_top_bar_height(true, false), 44.0);
    assert_eq!(StageLayout::effective_top_bar_height(false, true), 44.0);
    assert_eq!(StageLayout::effective_top_bar_height(false, false), 44.0);
    let l_single = StageLayout::compute_with_top_bar(
        visible,
        false,
        StageLayout::effective_top_bar_height(true, true),
    );
    assert_eq!(l_single.top_bar.height, 44.0);
    assert_eq!(l_single.stage_slot.height, 966.0);
    assert_eq!(l_single, l2);

    // Top-down Win32/Quartz layout symmetry check around primary height = 1050
    let td = StageLayout::compute_top_down(Rect::new(1440.0, 0.0, 1920.0, 1050.0), true);
    assert_eq!(StageLayout::appkit_to_quartz(l.stage_slot, 1050.0), td.stage_slot);
    assert_eq!(StageLayout::appkit_to_quartz(l.top_bar, 1050.0), td.top_bar);
    assert_eq!(
        StageLayout::appkit_to_quartz(l.ribbon_scroll_bar, 1050.0),
        td.ribbon_scroll_bar
    );
    let td_single = StageLayout::compute_top_down_with_top_bar(visible, false, 44.0);
    assert_eq!(
        StageLayout::appkit_to_quartz(l_single.stage_slot, 1050.0),
        td_single.stage_slot
    );
}

#[test]
fn parity_stage_layout_ribbon_columns_and_zero_overlap() {
    let slot = Rect::new(0.0, 0.0, 1416.0, 673.0);
    for n in [2usize, 3] {
        let cols = StageLayout::ribbon_columns(slot, n);
        assert_eq!(cols.len(), n);
        assert!(cols.windows(2).all(|w| w[0].width == w[1].width));
        assert!(cols.windows(2).all(|w| w[1].min_x() - w[0].max_x() == StageLayout::GAP));
        assert!(cols.last().unwrap().max_x() <= slot.max_x());
    }
    assert_eq!(
        StageLayout::ribbon_columns(slot, 2)
            .iter()
            .map(|r| r.width)
            .collect::<Vec<_>>(),
        vec![708.0, 708.0]
    );
    assert!(StageLayout::ribbon_columns(slot, 0).is_empty());

    let slot2 = Rect::new(100.0, 0.0, 1300.0, 700.0);
    let eq = StageLayout::ribbon_columns_with_min_widths(
        slot2,
        &[0.0, 0.0, 0.0],
        StageLayout::GAP,
        StageLayout::MIN_RIBBON_COLUMN_WIDTH,
    )
    .unwrap();
    assert_eq!(
        eq.iter().map(|r| r.width).collect::<Vec<_>>(),
        StageLayout::ribbon_columns(slot2, 3)
            .iter()
            .map(|r| r.width)
            .collect::<Vec<_>>()
    );
    let fit400 = StageLayout::ribbon_columns_with_min_widths(
        slot2,
        &[0.0, 400.0, 0.0],
        StageLayout::GAP,
        StageLayout::MIN_RIBBON_COLUMN_WIDTH,
    )
    .unwrap();
    assert_eq!(
        fit400.iter().map(|r| r.width).collect::<Vec<_>>(),
        vec![433.0, 433.0, 433.0]
    );
    assert!(
        StageLayout::ribbon_columns_with_min_widths(
            slot2,
            &[0.0, 700.0, 0.0],
            StageLayout::GAP,
            StageLayout::MIN_RIBBON_COLUMN_WIDTH
        )
        .is_none()
    );
    assert_eq!(
        StageLayout::ribbon_columns_with_min_widths(
            slot2,
            &[645.0, 645.0],
            StageLayout::GAP,
            StageLayout::MIN_RIBBON_COLUMN_WIDTH
        )
        .unwrap()
        .iter()
        .map(|r| r.width)
        .collect::<Vec<_>>(),
        vec![650.0, 650.0]
    );

    let wide = Rect::new(1452.0, 46.0, 1896.0, 870.0);
    let p_wide = StageLayout::fit_ribbon_columns_zero_overlap(
        wide,
        &[600.0, 500.0, 501.0],
        StageLayout::MIN_RIBBON_COLUMN_WIDTH,
    )
    .unwrap();
    assert_eq!(
        p_wide.iter().map(|r| r.width).collect::<Vec<_>>(),
        vec![632.0, 632.0, 632.0]
    );

    let small = Rect::new(12.0, 46.0, 1416.0, 670.0);
    let p_eq3 = StageLayout::fit_ribbon_columns_zero_overlap(
        small,
        &[424.0, 380.0, 0.0],
        StageLayout::MIN_RIBBON_COLUMN_WIDTH,
    )
    .unwrap();
    assert_eq!(
        p_eq3.iter().map(|r| r.width).collect::<Vec<_>>(),
        vec![472.0, 472.0, 472.0]
    );
    assert!(StageLayout::fit_ribbon_columns_zero_overlap(
        small,
        &[600.0, 500.0, 0.0],
        StageLayout::MIN_RIBBON_COLUMN_WIDTH
    )
    .is_none());

    let p_tight = StageLayout::fit_ribbon_columns_zero_overlap(
        small,
        &[468.0, 468.0, 468.0],
        StageLayout::MIN_RIBBON_COLUMN_WIDTH,
    )
    .unwrap();
    assert_eq!(
        p_tight.iter().map(|r| r.width).collect::<Vec<_>>(),
        vec![472.0, 472.0, 472.0]
    );
    assert_eq!(p_tight[0].min_x(), small.min_x());
    assert_eq!(p_tight[2].max_x(), small.max_x());

    let p_zero = StageLayout::fit_ribbon_columns_zero_overlap(
        small,
        &[470.0, 470.0, 470.0],
        StageLayout::MIN_RIBBON_COLUMN_WIDTH,
    )
    .unwrap();
    assert_eq!(
        p_zero.iter().map(|r| r.width).collect::<Vec<_>>(),
        vec![472.0, 472.0, 472.0]
    );
    assert!(StageLayout::fit_ribbon_columns_zero_overlap(
        small,
        &[473.0, 300.0, 300.0],
        StageLayout::MIN_RIBBON_COLUMN_WIDTH
    )
    .is_none());

    let p_two = StageLayout::fit_ribbon_columns_zero_overlap(
        small,
        &[600.0, 501.0],
        StageLayout::MIN_RIBBON_COLUMN_WIDTH,
    )
    .unwrap();
    assert_eq!(p_two.iter().map(|r| r.width).collect::<Vec<_>>(), vec![708.0, 708.0]);

    let drawer_slot = Rect::new(12.0, 46.0, 1140.0, 670.0);
    assert!(StageLayout::fit_ribbon_columns_zero_overlap(
        drawer_slot,
        &[600.0, 500.0],
        StageLayout::MIN_RIBBON_COLUMN_WIDTH
    )
    .is_none());
    let p_drawer2 = StageLayout::fit_ribbon_columns_zero_overlap(
        drawer_slot,
        &[500.0, 500.0],
        StageLayout::MIN_RIBBON_COLUMN_WIDTH,
    )
    .unwrap();
    assert_eq!(
        p_drawer2.iter().map(|r| r.width).collect::<Vec<_>>(),
        vec![570.0, 570.0]
    );
}

#[test]
fn parity_backdrop_popup_and_multi_display() {
    let visible = Rect::new(1440.0, 0.0, 1920.0, 1050.0);
    let r = StageLayout::backdrop_local_rects(&[Rect::new(1452.0, 12.0, 100.0, 200.0)], visible);
    assert_eq!(r, vec![Rect::new(12.0, 838.0, 100.0, 200.0)]);
    let bd_ext = Rect::new(visible.min_x(), 0.0, visible.width, visible.max_y());
    assert_eq!(
        StageLayout::backdrop_local_rects(&[Rect::new(1452.0, 12.0, 100.0, 200.0)], bd_ext),
        r
    );

    let stage = Rect::new(0.0, 30.0, 1440.0, 870.0);
    let safe = Rect::new(12.0, 156.0, 1416.0, 621.0);
    let inside = Rect::new(320.0, 210.0, 700.0, 480.0);
    assert_eq!(StageLayout::clamp_popup_rect(inside, safe, stage), inside);
    assert_eq!(
        StageLayout::clamp_popup_rect(Rect::new(300.0, 38.0, 700.0, 500.0), safe, stage),
        Rect::new(300.0, 156.0, 700.0, 500.0)
    );
    assert_eq!(
        StageLayout::clamp_popup_rect(Rect::new(300.0, 360.0, 700.0, 500.0), safe, stage),
        Rect::new(300.0, 277.0, 700.0, 500.0)
    );
    let r_tall = StageLayout::clamp_popup_rect(Rect::new(200.0, 30.0, 900.0, 840.0), safe, stage);
    assert!(r_tall.min_y() >= safe.min_y() && r_tall.max_y() <= safe.max_y() && r_tall.height == safe.height);
    let r_off = StageLayout::clamp_popup_rect(Rect::new(1600.0, 100.0, 800.0, 500.0), safe, stage);
    assert!(safe.contains_rect(r_off));

    let primary = DisplayDescriptor::new(1, "Built-in Retina Display", "Built-in Retina Display", "1552:41000:101", 1440, 900, true);
    let external = DisplayDescriptor::new(2, "Studio Display", "Studio Display", "1552:44000:202", 2560, 1440, false);
    let avail = vec![primary.clone(), external.clone()];

    assert_eq!(StageLayout::resolve_stage_display_id(&avail, "", "", None, Some(2), Some(1)), Some(2));
    assert_eq!(StageLayout::resolve_stage_display_id(&avail, "", "", Some(2), Some(1), Some(1)), Some(2));

    let renumbered = DisplayDescriptor::new(99, "Studio Display", "Studio Display", "1552:44000:202", 2560, 1440, false);
    assert_eq!(
        StageLayout::resolve_stage_display_id(
            &[primary.clone(), renumbered],
            &external.persistence_key(),
            &external.raw_name,
            Some(1),
            Some(1),
            Some(1),
        ),
        Some(99)
    );

    let no_serial = DisplayDescriptor::new(55, "DELL U2723QE", "DELL U2723QE", "", 2560, 1440, false);
    assert_eq!(
        StageLayout::resolve_stage_display_id(
            &[primary.clone(), no_serial],
            "id:2",
            "DELL U2723QE",
            None,
            Some(1),
            Some(1),
        ),
        Some(55)
    );

    let dup_a = DisplayDescriptor::new(60, "DELL U2723QE #1", "DELL U2723QE", "", 2560, 1440, false);
    let dup_b = DisplayDescriptor::new(61, "DELL U2723QE #2", "DELL U2723QE", "", 2560, 1440, false);
    assert!(StageLayout::match_preferred_display(&[primary.clone(), dup_a, dup_b], "id:2", "DELL U2723QE").is_none());
    assert!(StageLayout::match_preferred_display(&[primary.clone()], &external.persistence_key(), &external.raw_name).is_none());
    assert_eq!(
        StageLayout::resolve_stage_display_id(&[primary.clone()], &external.persistence_key(), &external.raw_name, None, Some(1), Some(1)),
        Some(1)
    );
    assert_eq!(
        StageLayout::resolve_stage_display_id(&avail, &external.persistence_key(), &external.raw_name, Some(1), None, None),
        Some(2)
    );

    let s1 = DisplayDescriptor::new(10, "主屏", "主屏", "", 1440, 900, true);
    let s2 = DisplayDescriptor::new(20, "副屏", "副屏", "", 2560, 1440, false);
    let s3 = DisplayDescriptor::new(30, "竖屏", "竖屏", "", 1080, 1920, false);
    assert_eq!(StageLayout::next_stage_display_id(&[s1.clone()], Some(10)), None);
    assert_eq!(StageLayout::next_stage_display_id(&[s1.clone(), s2.clone(), s3.clone()], Some(10)), Some(20));
    assert_eq!(StageLayout::next_stage_display_id(&[s1, s2, s3], Some(30)), Some(10));

    let ext_stage = Rect::new(1440.0, 0.0, 2560.0, 1440.0);
    assert!(!StageLayout::is_foreign_window_in_stage(Some(Rect::new(100.0, 80.0, 900.0, 700.0)), Some(ext_stage)));
    assert!(!StageLayout::is_foreign_window_in_stage(Some(Rect::new(440.0, 80.0, 1002.0, 700.0)), Some(ext_stage)));
    assert!(StageLayout::is_foreign_window_in_stage(Some(Rect::new(1600.0, 120.0, 800.0, 600.0)), Some(ext_stage)));
    assert!(StageLayout::is_foreign_window_in_stage(None, Some(ext_stage)));

    assert!(StageLayout::is_cross_display_move(Some(1), Some(2), Point::new(1435.0, 400.0), Point::new(1445.0, 400.0)));
    assert!(!StageLayout::is_cross_display_move(Some(1), Some(1), Point::new(100.0, 400.0), Point::new(1300.0, 400.0)));
    assert!(StageLayout::is_cross_display_move(None, None, Point::new(500.0, -300.0), Point::new(500.0, 400.0)));
}

// ---------------------------------------------------------------------------
// RibbonStrip & ViewMode parity tests (matches RibbonStripTests.swift)
// ---------------------------------------------------------------------------

#[test]
fn parity_ribbon_strip_frozen_scroll_pin_reorder_and_fit() {
    let s0 = RibbonStrip::viewport(&sv(&["a", "b", "c", "d", "e"]), &sv(&["d", "offline"]), 3, 0);
    assert_eq!(s0.frozen_ids, sv(&["d"]));
    assert_eq!(s0.scrollable_ids, sv(&["a", "b", "c", "e"]));
    assert_eq!(s0.visible_ids, sv(&["d", "a", "b"]));
    assert_eq!(s0.max_offset, 2);

    let s2 = RibbonStrip::viewport(&sv(&["a", "b", "c", "d", "e"]), &sv(&["d", "offline"]), 3, 2);
    assert_eq!(s2.visible_ids, sv(&["d", "c", "e"]));
    assert!(!s2.can_scroll_right());
    assert_eq!(RibbonStrip::offset_to_include_in_viewport("d", &s2), 2);
    assert_eq!(RibbonStrip::offset_to_include_in_viewport("a", &s2), 0);

    let two_pinned = RibbonStrip::viewport(&sv(&["a", "b", "c", "d", "e"]), &sv(&["d", "b"]), 3, 99);
    assert_eq!(two_pinned.frozen_ids, sv(&["d", "b"]));
    assert_eq!(two_pinned.free_slots, 1);
    assert_eq!(two_pinned.offset, 2);
    assert_eq!(two_pinned.visible_ids, sv(&["d", "b", "e"]));

    let cap2 = RibbonStrip::viewport(&sv(&["a", "b", "c", "d", "e"]), &sv(&["d", "b"]), 2, 0);
    assert_eq!(cap2.frozen_ids, sv(&["d"]));
    assert_eq!(cap2.visible_ids, sv(&["d", "b"]));
    assert_eq!(cap2.max_offset, 3);
    let cap2_next = RibbonStrip::viewport(&sv(&["a", "b", "c", "d", "e"]), &sv(&["d", "b"]), 2, 2);
    assert_eq!(cap2_next.visible_ids, sv(&["d", "c"]));

    let ord = sv(&["d", "b", "a", "c", "e"]);
    assert_eq!(RibbonStrip::step(0, 1, 5, 2), 1);
    assert_eq!(RibbonStrip::step(0, -1, 5, 2), 0);
    assert_eq!(RibbonStrip::offset_to_include("b", &ord, 2, 0), 0);
    assert_eq!(RibbonStrip::offset_to_include("c", &ord, 2, 0), 2);
    assert_eq!(RibbonStrip::offset_to_include("d", &ord, 2, 3), 0);
    assert_eq!(RibbonStrip::offset_for_fraction(0.0, 5, 2), 0);
    assert_eq!(RibbonStrip::offset_for_fraction(0.5, 5, 2), 2);
    assert_eq!(RibbonStrip::offset_for_fraction(1.0, 5, 2), 3);

    let (t1_next, t1_pin) = RibbonStrip::toggle_pin("c", &sv(&["a", "b"]));
    assert!(t1_pin && t1_next == sv(&["a", "b", "c"]));
    let (t2_next, t2_pin) = RibbonStrip::toggle_pin("a", &t1_next);
    assert!(!t2_pin && t2_next == sv(&["b", "c"]));
    assert_eq!(RibbonStrip::pin_to_first("c", &sv(&["a", "b", "c"])), sv(&["c", "a", "b"]));
    let (tf1_next, tf1_pin) = RibbonStrip::toggle_pin_to_first("c", &sv(&["a", "b"]));
    assert!(tf1_pin && tf1_next == sv(&["c", "a", "b"]));
    let (tf2_next, tf2_pin) = RibbonStrip::toggle_pin_to_first("c", &tf1_next);
    assert!(!tf2_pin && tf2_next == sv(&["a", "b"]));
    let (tf3_next, tf3_pin) = RibbonStrip::toggle_pin_to_first("b", &sv(&["a", "b", "a", "c"]));
    assert!(!tf3_pin && tf3_next == sv(&["a", "c"]));
    assert_eq!(RibbonStrip::move_pin("b", &sv(&["a", "b", "c"]), -1), sv(&["b", "a", "c"]));
    assert_eq!(RibbonStrip::move_pin("b", &sv(&["a", "b", "c"]), 1), sv(&["a", "c", "b"]));
    assert_eq!(
        RibbonStrip::reconcile_base_order(&sv(&["a", "b", "c", "d"]), &sv(&["c", "a", "e", "d"])),
        sv(&["a", "c", "d", "e"])
    );

    // fitViewport parity
    let mins: HashMap<&str, f64> = [
        ("claude", 600.0),
        ("ag", 500.0),
        ("flclash", 380.0),
        ("notes", 501.0),
        ("wechat", 424.0),
        ("term", 0.0),
    ]
    .into_iter()
    .collect();
    let small_slot = Rect::new(12.0, 46.0, 1416.0, 639.0);
    let wide_slot = Rect::new(1452.0, 46.0, 1896.0, 870.0);
    let all = sv(&["claude", "ag", "flclash", "notes", "wechat", "term"]);
    let pinned = sv(&["claude", "ag"]);

    let f_wide = RibbonStrip::fit_viewport(&all, &pinned, 3, Some(3), 0, None, wide_slot, |id| *mins.get(id).unwrap_or(&0.0));
    assert!(!f_wide.is_reduced() && f_wide.viewport.cap == 3);
    assert_eq!(f_wide.rects.iter().map(|r| r.width).collect::<Vec<_>>(), vec![632.0, 632.0, 632.0]);

    let f0 = RibbonStrip::fit_viewport(&all, &pinned, 3, Some(3), 0, None, small_slot, |id| *mins.get(id).unwrap_or(&0.0));
    assert!(f0.is_reduced() && f0.viewport.cap == 2);
    assert_eq!(f0.rects.iter().map(|r| r.width).collect::<Vec<_>>(), vec![708.0, 708.0]);
    assert_eq!(f0.viewport.frozen_ids, sv(&["claude"]));
    assert_eq!(f0.viewport.visible_ids, sv(&["claude", "ag"]));
    assert_eq!(f0.viewport.max_offset, 4);

    let f_fl = RibbonStrip::fit_viewport(&all, &pinned, 3, Some(f0.viewport.cap), 1, Some("flclash"), small_slot, |id| *mins.get(id).unwrap_or(&0.0));
    assert_eq!(f_fl.viewport.visible_ids, sv(&["claude", "flclash"]));

    let fit_list = sv(&["wechat", "flclash", "term", "claude"]);
    let f3 = RibbonStrip::fit_viewport(&fit_list, &sv(&["wechat"]), 3, Some(3), 0, None, small_slot, |id| *mins.get(id).unwrap_or(&0.0));
    assert!(!f3.is_reduced() && f3.viewport.cap == 3 && f3.viewport.visible_ids == sv(&["wechat", "flclash", "term"]));
    let f_drop2 = RibbonStrip::fit_viewport(&fit_list, &sv(&["wechat"]), 3, Some(3), 1, Some("claude"), small_slot, |id| *mins.get(id).unwrap_or(&0.0));
    assert!(f_drop2.is_reduced() && f_drop2.viewport.cap == 2 && f_drop2.viewport.visible_ids == sv(&["wechat", "claude"]));
    let f_rec3 = RibbonStrip::fit_viewport(&fit_list, &sv(&["wechat"]), 3, Some(2), 0, Some("flclash"), small_slot, |id| *mins.get(id).unwrap_or(&0.0));
    assert!(!f_rec3.is_reduced() && f_rec3.viewport.cap == 3);

    // Exhaustive reorder zero-bounce check
    let base = sv(&["p1", "p2", "u1", "u2", "u3"]);
    let pins = sv(&["p1", "p2", "offline"]);
    for from_id in &base {
        for to_idx in 0..base.len() as isize {
            let res = RibbonStrip::reorder(&base, &pins, from_id, to_idx);
            for cap in [1usize, 2, 3] {
                let vp = RibbonStrip::viewport(&res.base_order_ids, &res.pinned_ids, cap, 0);
                assert_eq!(vp.ordered_ids, res.base_order_ids);
            }
        }
    }

    // ViewMode legacy persisted values
    assert_eq!(ViewMode::from_persisted("spatial"), Some((ViewMode::Spatial, None)));
    assert_eq!(ViewMode::from_persisted("focus"), Some((ViewMode::Stage, Some(1))));
    assert_eq!(ViewMode::from_persisted("ribbon"), Some((ViewMode::Stage, None)));
    assert_eq!(ViewMode::from_persisted("stage"), Some((ViewMode::Stage, None)));
    assert_eq!(ViewMode::from_persisted("unknown"), None);
    assert_eq!(serde_json::from_str::<ViewMode>("\"focus\"").ok(), Some(ViewMode::Stage));
    assert_eq!(serde_json::from_str::<ViewMode>("\"ribbon\"").ok(), Some(ViewMode::Stage));
    assert!(serde_json::from_str::<ViewMode>("\"bad\"").is_err());
}

// ---------------------------------------------------------------------------
// FocusRailOrder parity tests (matches FocusRailOrderTests.swift)
// ---------------------------------------------------------------------------

#[test]
fn parity_focus_rail_order() {
    let mk = |id: &str, active: bool, streaming: bool, unread: usize, running: bool, window: bool, last: f64| {
        FocusRailCandidate {
            id: s(id),
            name: s(id),
            is_active: active,
            is_streaming: streaming,
            unread_count: unread,
            is_running: running,
            has_window: window,
            last_active_at: last,
        }
    };
    let now = 1_000_000.0;
    let items = vec![
        mk("off", false, false, 0, false, false, 0.0),
        mk("bg", false, false, 0, true, false, 0.0),
        mk("win", false, false, 0, true, true, 0.0),
        mk("busy", false, true, 0, true, true, 0.0),
        mk("msg", false, false, 2, true, true, 0.0),
    ];
    let ids = FocusRailOrder::order(&items, &HashMap::new(), now);
    let top2: HashSet<&str> = ids[..2].iter().map(|s| s.as_str()).collect();
    assert_eq!(top2, ["busy", "msg"].into_iter().collect());
    assert_eq!(&ids[2..], &sv(&["win", "bg", "off"])[..]);

    let mut usage = HashMap::new();
    for _ in 0..5 {
        let next = FocusRailOrder::bump(usage.get("often"), now);
        usage.insert(s("often"), next);
    }
    usage.insert(s("once"), FocusRailOrder::bump(None, now));
    let ids2 = FocusRailOrder::order(
        &[
            mk("never", false, false, 0, true, true, now),
            mk("once", false, false, 0, true, true, 0.0),
            mk("often", false, false, 0, true, true, 0.0),
        ],
        &usage,
        now,
    );
    assert_eq!(ids2, sv(&["often", "once", "never"]));

    let stat = FocusUsageStat { score: 4.0, last: now };
    assert!((FocusRailOrder::decayed_score(Some(&stat), now + FocusRailOrder::HALF_LIFE_SECONDS) - 2.0).abs() < 1e-4);
    assert!((FocusRailOrder::bump(Some(&stat), now + FocusRailOrder::HALF_LIFE_SECONDS).score - 3.0).abs() < 1e-4);

    let mut usage_decay = HashMap::new();
    usage_decay.insert(s("old"), FocusUsageStat { score: 10.0, last: now - 20.0 * 86_400.0 });
    usage_decay.insert(s("new"), FocusUsageStat { score: 2.0, last: now });
    let ids3 = FocusRailOrder::order(&[mk("old", false, false, 0, true, true, 0.0), mk("new", false, false, 0, true, true, 0.0)], &usage_decay, now);
    assert_eq!(ids3, sv(&["new", "old"]));

    let mut big = HashMap::new();
    for i in 0..100 {
        big.insert(format!("a{}", i), FocusUsageStat { score: i as f64, last: now });
    }
    let pruned = FocusRailOrder::pruned(&big, now, 80);
    assert_eq!(pruned.len(), 80);
    assert!(pruned.contains_key("a99") && !pruned.contains_key("a0"));
}

// ---------------------------------------------------------------------------
// EntityMerger & AppProfile & AgentsConfig parity tests
// ---------------------------------------------------------------------------

#[test]
fn parity_entity_merger_profile_and_agents_json() {
    let mk_app = |name: &str, bid: &str, pid: u32, active: bool, wins: &[(u64, &str)]| RunningApp {
        pid,
        name: s(name),
        bundle_id: s(bid),
        app_path: format!("/Applications/{}.app", name),
        is_active: active,
        window_count: wins.len(),
        primary_window_id: wins.first().map(|w| w.0),
        window_title: wins.first().map(|w| s(w.1)).unwrap_or_default(),
        bounds: wins.first().map(|_| Rect::new(0.0, 0.0, 800.0, 600.0)),
        windows: Some(
            wins.iter()
                .map(|&(id, title)| AppWindowInfo {
                    window_id: id,
                    title: s(title),
                    bounds: Rect::new(0.0, 0.0, 800.0, 600.0),
                })
                .collect(),
        ),
    };

    let mut inp = MergeInput {
        running_apps: vec![mk_app("终端", "com.apple.Terminal", 100, false, &[(1, "Main")])],
        project_root: s("/tmp/root"),
        now: 1000.0,
        ..Default::default()
    };
    let out = EntityMerger::merge(&inp);
    assert_eq!(out.entities.iter().map(|e| e.id.as_str()).collect::<Vec<_>>(), vec!["app-com-apple-terminal"]);

    // WeChat, Chrome, WeCom (BUG-005: WeCom must NOT collide with WeChat!)
    inp.running_apps = vec![
        mk_app("微信", BundleId::WECHAT, 100, false, &[(1, "微信")]),
        mk_app("企业微信", "com.tencent.WeWorkMac", 102, false, &[(2, "企业微信")]),
        mk_app("Google Chrome", BundleId::CHROME, 101, false, &[(3, "Chrome")]),
    ];
    let out2 = EntityMerger::merge(&inp);
    assert_eq!(
        out2.entities.iter().map(|e| e.id.as_str()).collect::<Vec<_>>(),
        vec![EntityId::WECHAT, "app-com-tencent-weworkmac", EntityId::CHROME]
    );

    // MacStage excluded
    inp.running_apps = vec![mk_app("MacStage", BundleId::MAC_STAGE, 1, false, &[(1, "Main")])];
    assert!(EntityMerger::merge(&inp).entities.is_empty());

    // Agent priority + multi-window baseId stability
    inp.agents = vec![DiscoveredAgent {
        id: s(EntityId::CLAUDE),
        name: s("Claude"),
        bundle_id: s(BundleId::CLAUDE),
        app_path: None,
        mode_label: s("Agent"),
        cwd: None,
        cli_command: None,
        source: s("test"),
        running: false,
    }];
    inp.running_apps = vec![
        mk_app("Claude", BundleId::CLAUDE, 4438, false, &[(1, "Main")]),
        mk_app("终端", "com.apple.Terminal", 200, true, &[(20, "看图"), (10, "主窗口")]),
    ];
    let out3 = EntityMerger::merge(&inp);
    assert_eq!(out3.entities.len(), 3);
    assert_eq!(out3.entities[0].id, EntityId::CLAUDE);
    assert_eq!(out3.entities[0].pid, 4438);
    assert_eq!(out3.entities[0].kind, StageEntityKind::Agent);
    assert_eq!(out3.entities[0].cwd.as_deref(), Some("/tmp/root"));
    let base = out3.entities.iter().find(|e| e.id == "app-com-apple-terminal").unwrap();
    let pop = out3.entities.iter().find(|e| e.id == "app-com-apple-terminal#win-20").unwrap();
    assert_eq!(base.window_id, Some(10));
    assert!(pop.is_active && !base.is_active);
    assert_eq!(out3.last_active_at_by_id.get("app-com-apple-terminal#win-20"), Some(&1000.0));

    // Window badges
    assert_eq!(EntityMerger::window_badge("x", 0, Some("工作号"), 2).as_deref(), Some("工作号"));
    assert_eq!(EntityMerger::window_badge("README.md - mac-stage", 0, None, 2).as_deref(), Some("mac-stage"));
    assert_eq!(EntityMerger::window_badge("Inbox - Google Chrome", 0, None, 2).as_deref(), Some("Inbox"));
    assert_eq!(EntityMerger::window_badge("  ", 1, None, 2).as_deref(), Some("窗 2"));
    assert_eq!(EntityMerger::window_badge("", 0, None, 1), None);

    // AppProfile parity
    assert_eq!(
        AppProfile::card_source(BundleId::ANTIGRAVITY, EntityId::ANTIGRAVITY, "Antigravity"),
        CardSource::AgentTranscript(AgentTranscriptKind::Antigravity)
    );
    assert_eq!(
        AppProfile::card_source("x", "agent-claude#win-9", "Claude"),
        CardSource::AgentTranscript(AgentTranscriptKind::Claude)
    );
    assert_eq!(
        AppProfile::card_source(BundleId::OMP_CLI, EntityId::OMP, "OMP"),
        CardSource::AgentTranscript(AgentTranscriptKind::Omp)
    );
    assert_eq!(AppProfile::card_source(BundleId::WECHAT, EntityId::WECHAT, "微信"), CardSource::ChatOcr);
    assert!(AppProfile::is_self_drawn_chat_app("ru.keepcoder.Telegram", "Telegram"));
    assert_eq!(
        AppProfile::card_source("com.apple.finder", "app-com-apple-finder", "访达"),
        CardSource::StructuredAppCard
    );

    // Real config/agents.json load & Windows exe matching test
    let agents_path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../config/agents.json");
    let cfg = AgentsConfig::from_file(&agents_path).expect("load config/agents.json");
    assert!(cfg.patterns.len() >= 10);
    let win_claude = RunningApp {
        pid: 9001,
        name: s("Claude"),
        bundle_id: s("claude.exe"),
        app_path: s("C:\\Users\\dev\\AppData\\Local\\Programs\\Claude\\Claude.exe"),
        is_active: true,
        window_count: 1,
        primary_window_id: Some(0x1234),
        window_title: s("Claude"),
        bounds: None,
        windows: None,
    };
    let discovered = cfg.discover_running_agents(&[win_claude]);
    assert_eq!(discovered.len(), 1);
    assert_eq!(discovered[0].id, "agent-claude");
}

// ---------------------------------------------------------------------------
// FileTailReader & TranscriptIncremental & IncrementalFileTailer parity tests
// ---------------------------------------------------------------------------

#[test]
fn parity_file_tail_and_incremental_jsonl() {
    let tmp = temp_file_path("tail-utf8");
    let line1 = "{\"msg\":\"第一行中文内容与表情🚀🎉结束\"}\n";
    let line2 = "{\"msg\":\"第二行完整数据\"}\n";
    let line3 = "{\"msg\":\"第三行完整数据\"}\n";
    let full = format!("{}{}{}", line1, line2, line3);
    fs::write(&tmp, full.as_bytes()).unwrap();
    let max_bytes = (line2.len() + line3.len() + 8) as u64;
    let lines = FileTailReader::read_tail_lines(&tmp, max_bytes).unwrap();
    assert_eq!(lines, vec!["{\"msg\":\"第二行完整数据\"}", "{\"msg\":\"第三行完整数据\"}"]);

    let (tail_data, truncated) = FileTailReader::read_tail_data(&tmp, 16).unwrap();
    assert_eq!(tail_data.len(), 16);
    assert!(truncated);
    let _ = fs::remove_file(&tmp);

    // Cross-chunk UTF-8 emoji split
    let row = "{\"msg\":\"你好世界🚀🎉完成\"}\n".as_bytes();
    let split_at = row.len() - 7;
    let (l1, rem1) = TranscriptIncremental::split_complete_jsonl_lines(&[], &row[..split_at], false, 2_000_000);
    assert!(l1.is_empty() && rem1.len() == split_at);
    let (l2, rem2) = TranscriptIncremental::split_complete_jsonl_lines(&rem1, &row[split_at..], false, 2_000_000);
    assert_eq!(l2, vec!["{\"msg\":\"你好世界🚀🎉完成\"}"]);
    assert!(rem2.is_empty());

    // CRLF + dropFirstPartialLine + stableHashHex + shouldDecodeLine
    let (crlf_lines, crlf_rem) = TranscriptIncremental::split_complete_jsonl_lines(&[], b"{\"k\":1}\r\n\r\n{\"k\":2}\r\n", false, 2_000_000);
    assert_eq!(crlf_lines, vec!["{\"k\":1}", "{\"k\":2}"]);
    assert!(crlf_rem.is_empty());

    let mut broken = vec![0xE4, 0xB8];
    broken.extend_from_slice(b"{\"x\":1}\n{\"x\":2}\n{\"x\":");
    let (drop_lines, drop_rem) = TranscriptIncremental::split_complete_jsonl_lines(&[], &broken, true, 2_000_000);
    assert_eq!(drop_lines, vec!["{\"x\":2}"]);
    assert_eq!(drop_rem, b"{\"x\":");

    let h1 = TranscriptIncremental::stable_hash_hex("2026-12-08T01:00:00Z|你好");
    let h2 = TranscriptIncremental::stable_hash_hex("2026-12-08T01:00:00Z|你好");
    let h3 = TranscriptIncremental::stable_hash_hex("2026-12-08T01:00:01Z|你好");
    assert_eq!(h1, h2);
    assert_ne!(h1, h3);

    assert!(TranscriptIncremental::should_decode_line("{\"source\":\"USER_EXPLICIT\"}", AgentTranscriptKind::Antigravity, true));
    assert!(!TranscriptIncremental::should_decode_line("{\"type\":\"GENERIC\"}", AgentTranscriptKind::Antigravity, false));
    assert!(TranscriptIncremental::should_decode_line("{\"type\":\"PLANNER_RESPONSE\"}", AgentTranscriptKind::Antigravity, false));
    assert!(TranscriptIncremental::should_decode_line("{\"type\": \"user\"}", AgentTranscriptKind::Claude, false));
    assert!(!TranscriptIncremental::should_decode_line("{\"type\":\"progress\"}", AgentTranscriptKind::Claude, false));
    assert!(TranscriptIncremental::should_decode_line("{\"type\":\"title\"}", AgentTranscriptKind::Omp, true));
    assert!(TranscriptIncremental::should_decode_line("{\"type\":\"message\"}", AgentTranscriptKind::Omp, false));

    // Stateful IncrementalFileTailer: append + truncation + inode rotation
    let log_path = temp_file_path("inc-tailer");
    fs::write(&log_path, b"{\"n\":1}\n{\"n\":").unwrap();
    let mut tailer = IncrementalFileTailer::new(65_536);
    let r1 = tailer.poll(&log_path).unwrap();
    assert!(r1.reset && r1.lines == vec!["{\"n\":1}"]);

    // No-op poll reads 0 bytes
    let r_noop = tailer.poll(&log_path).unwrap();
    assert!(!r_noop.reset && r_noop.bytes_read == 0 && r_noop.lines.is_empty());

    // Append rest of line 2
    {
        let mut f = OpenOptions::new().append(true).open(&log_path).unwrap();
        f.write_all(b"2}\n{\"n\":3}\n").unwrap();
    }
    let r2 = tailer.poll(&log_path).unwrap();
    assert!(!r2.reset && r2.lines == vec!["{\"n\":2}", "{\"n\":3}"]);

    // Truncation reset
    fs::write(&log_path, b"{\"n\":99}\n").unwrap();
    let r3 = tailer.poll(&log_path).unwrap();
    assert!(r3.reset && r3.lines == vec!["{\"n\":99}"]);
    let _ = fs::remove_file(&log_path);
}

// ---------------------------------------------------------------------------
// AppQuota parity tests (matches AppQuotaTests.swift)
// ---------------------------------------------------------------------------

#[test]
fn parity_quota_parser_matcher_merger_speed_and_format() {
    let json = r#"{
      "codex/a@b.com": {"at": "2026-12-06T06:31:10.123456+08:00",
        "quota": {"provider": "codex", "name": "Codex", "user": "alice1234@example.com", "plan": "plus",
          "windows": [{"name": "5 hours", "used": 12.5, "resetsAt": "2026-12-06T02:00:00Z"},
                      {"name": "7 days", "used": 7, "resetsAt": "2026-12-10T00:00:00Z"}]}},
      "antigravity/x": {"at": "2026-11-15T21:39:19.399032+08:00",
        "quota": {"provider": "antigravity", "name": "Antigravity", "user": "x@y.com",
          "windows": [{"name": "Gemini 3 Flash", "used": 0, "family": "Gemini", "pool": "Gemini"},
                      {"name": "7 days", "used": 5.7, "pool": "Gemini"},
                      {"name": "5 hours", "used": 0, "pool": "Claude & GPT"}]}},
      "bridge/k": {"at": "2026-11-14T23:16:28+08:00",
        "quota": {"provider": "antigravity-bridge", "windows": [{"name": "Claude & GPT · 7 days", "used": 44.6}]}},
      "empty/z": {"at": "2026-11-01T00:00:00Z", "quota": {"provider": "deepseek", "windows": []}}
    }"#;
    let accounts = QuotaParser::parse_magpie_quotas(json.as_bytes());
    assert_eq!(accounts.len(), 4);
    assert_eq!(accounts[0].provider, "codex");
    assert_eq!(accounts[0].windows[0].remaining_percent(), 87.5);
    let ag = accounts.iter().find(|a| a.provider == "antigravity").unwrap();
    assert_eq!(ag.windows.len(), 2);
    assert_eq!(ag.windows[0].pool.as_deref(), Some("Gemini"));
    assert_eq!(ag.windows[0].label, "7 天");
    let br = accounts.iter().find(|a| a.provider == "antigravity-bridge").unwrap();
    assert_eq!(br.windows[0].pool.as_deref(), Some("Claude & GPT"));
    assert_eq!(br.windows[0].label, "7 天");

    assert_eq!(QuotaMatcher::providers(Some("com.openai.codex"), "Codex"), vec!["codex"]);
    assert_eq!(QuotaMatcher::providers(Some("com.google.antigravity"), "Antigravity")[0], "antigravity");
    assert!(QuotaMatcher::providers(Some("com.tencent.xinWeChat"), "微信").is_empty());
    assert_eq!(QuotaMatcher::accounts(None, "Antigravity", &accounts, None).len(), 2);
    assert!(QuotaMatcher::accounts(None, "DeepSeek", &accounts, None).is_empty());

    // Format parity + BUG-011 fix check
    let now = 1_000_000.0;
    assert_eq!(QuotaFormat::reset_text(Some(now + 2.0 * 3600.0 + 13.0 * 60.0 + 5.0), now).as_deref(), Some("2 小时 13 分后重置"));
    assert_eq!(QuotaFormat::reset_text(Some(now + 3.0 * 86_400.0 + 4.0 * 3600.0), now).as_deref(), Some("3 天 4 小时后重置"));
    assert_eq!(QuotaFormat::reset_text(Some(now - 5.0), now).as_deref(), Some("已重置"));
    assert_eq!(QuotaFormat::short_reset(Some(now + 2.0 * 3600.0 + 13.0 * 60.0), now).as_deref(), Some("2h13m"));
    assert_eq!(QuotaFormat::short_reset(Some(now + 3600.0), now).as_deref(), Some("1h")); // BUG-011 fixed!
    assert_eq!(QuotaFormat::short_reset(Some(now + 30.0), now).as_deref(), Some("1m"));
    assert_eq!(QuotaFormat::age_text(Some(now - 400.0), now), "6 分钟前");
    assert!(QuotaFormat::is_stale(Some(now - 7.0 * 3600.0), now));
    assert!(!QuotaFormat::is_stale(Some(now - 600.0), now));
    assert_eq!(QuotaFormat::masked_user("alice1234@example.com"), "ali***@example.com");
    assert_eq!(QuotaFormat::short_model("claude-opus-5-5-medium"), "opus-5-5-medium");
    assert_eq!(QuotaFormat::short_model("openai/gpt-5.5"), "gpt-5.5");
    assert_eq!(
        QuotaFormat::short_label(&QuotaWindowInfo::new("w", "7 天", Some(s("Gemini 4 Argon")), 0.0, None, None, None)),
        "G4A·7d"
    );

    // Local quota + merger + drop file + token speeds
    let timeline = br#"[{"email":"old@example.com","sinceMs":1000},{"email":"active@example.com","sinceMs":2000}]"#;
    assert_eq!(
        LocalQuotaParser::parse_antigravity_active_email(Some(timeline), None, None).as_deref(),
        Some("active@example.com")
    );

    let samples = br#"[
        {"id":"active@example.com::gemini-5h","resetTimeMs":1796587711000,"lastAt":1796573229000,
         "checkpoints":[{"atMs":1796573229000,"fraction":0.96},{"atMs":1796573000000,"fraction":0.50}]},
        {"id":"active@example.com::3p-weekly","resetTimeMs":1797072780000,"lastAt":1796573229000,
         "checkpoints":[{"atMs":1796573229000,"fraction":0.0}]}
    ]"#;
    let mut tiers = HashMap::new();
    tiers.insert(s("active@example.com"), s("Google AI Pro"));
    let agy = LocalQuotaParser::parse_antigravity_samples(samples, &tiers);
    assert_eq!(agy.len(), 1);
    assert_eq!(agy[0].windows[0].remaining_percent().round() as i64, 96); // BUG-012 unsorted checkpoints picks max atMs!

    let codex_broken_prefix = [
        &[0xE4u8, 0xB8][..],
        b"\n{\"payload\":{\"rate_limits\":{\"plan_type\":\"plus\",\"primary\":{\"used_percent\":25,\"window_minutes\":300,\"resets_at\":1800000000}}}}\n",
    ]
    .concat();
    let cx = LocalQuotaParser::parse_codex_session_rate_limits(&codex_broken_prefix, Some(1_700_000_000.0), "").unwrap();
    assert_eq!(cx.windows[0].remaining_percent(), 75.0);

    let drop_json = br#"{"provider":"WorkBuddy","name":"WorkBuddy","windows":[{"label":"5h","remainingPercent":82},{"label":"7d","usedPercent":36}],"tokensPerSecond":58.0}"#;
    let (drop_accs, drop_spds) = LocalQuotaParser::parse_custom_quota_drop_file(drop_json, None, "wb.json");
    assert_eq!(drop_accs.len(), 1);
    assert_eq!(drop_accs[0].windows[0].remaining_percent() as i64, 82);
    assert_eq!(drop_accs[0].windows[1].remaining_percent() as i64, 64);
    assert_eq!(drop_spds.len(), 1);
    assert_eq!(drop_spds[0].detail_text(), "58.0 tok/s");

    // Token speeds
    let agy_log = concat!(
        "{\"type\":\"PLANNER_RESPONSE\",\"created_at\":\"2026-12-07T12:40:00Z\",\"output_tokens\":1000,\"model\":\"gemini-4-neon-xhigh\"}\n",
        "{\"type\":\"GENERIC\",\"created_at\":\"2026-12-07T12:40:20Z\"}\n",
        "{\"type\":\"PLANNER_RESPONSE\",\"created_at\":\"2026-12-07T12:41:00.000Z\",\"output_tokens\":300}\n",
        "{\"type\":\"GENERIC\",\"created_at\":\"2026-12-07T12:41:00.200Z\"}\n"
    );
    let agy_spd = LocalTokenSpeedParser::parse_antigravity_transcript(agy_log.as_bytes(), None).unwrap();
    assert!((agy_spd.tokens_per_second - 50.0).abs() < 0.01);

    let codex_log = concat!(
        "{\"timestamp\":\"2026-12-07T11:20:00.000Z\",\"payload\":{\"type\":\"turn_context\",\"model\":\"gpt-5.3-codex\"}}\n",
        "{\"timestamp\":\"2026-12-07T11:20:10.000Z\",\"payload\":{\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"output_tokens\":500}}}}\n"
    );
    let codex_spd = LocalTokenSpeedParser::parse_codex_session(codex_log.as_bytes()).unwrap();
    assert!((codex_spd.tokens_per_second - 50.0).abs() < 0.01);
    assert_eq!(codex_spd.model.as_deref(), Some("gpt-5.3-codex"));

    let claude_log = concat!(
        "{\"timestamp\":\"2026-12-07T10:00:00.000Z\",\"type\":\"user\",\"message\":{\"id\":\"u1\"}}\n",
        "{\"timestamp\":\"2026-12-07T10:00:08.000Z\",\"type\":\"assistant\",\"message\":{\"id\":\"m1\",\"model\":\"claude-opus-4-6\",\"usage\":{\"output_tokens\":200}}}\n",
        "{\"timestamp\":\"2026-12-07T10:00:15.000Z\",\"type\":\"assistant\",\"message\":{\"id\":\"m1\",\"model\":\"claude-opus-4-6\",\"usage\":{\"output_tokens\":600}}}\n"
    );
    let claude_spd = LocalTokenSpeedParser::parse_claude_session(claude_log.as_bytes()).unwrap();
    assert!((claude_spd.tokens_per_second - 40.0).abs() < 0.01 && claude_spd.last_output_tokens == 600);

    assert_eq!(QuotaHealthLevel::from_remaining(80.0, false), QuotaHealthLevel::High);
    assert_eq!(QuotaHealthLevel::from_remaining(45.0, false), QuotaHealthLevel::Medium);
    assert_eq!(QuotaHealthLevel::from_remaining(20.0, false), QuotaHealthLevel::Low);
    assert_eq!(QuotaHealthLevel::from_remaining(5.0, false), QuotaHealthLevel::Critical);
    assert_eq!(QuotaHealthLevel::from_remaining(90.0, true), QuotaHealthLevel::Expired);
    assert_eq!(TokenSpeedLevel::from_tps(75.0), TokenSpeedLevel::Fast);
    assert_eq!(TokenSpeedLevel::from_tps(40.0), TokenSpeedLevel::Normal);
    assert_eq!(TokenSpeedLevel::from_tps(20.0), TokenSpeedLevel::Slow);
    assert_eq!(TokenSpeedLevel::from_tps(8.0), TokenSpeedLevel::Sluggish);

    // Select running app account fallback test
    let t_now = 1_796_600_000.0;
    let stale_claude = QuotaAccountInfo {
        id: s("claude-local/me"),
        provider: s("claude"),
        name: s("Claude"),
        user: s("me@example.com"),
        plan: Some(s("pro")),
        updated_at: Some(t_now - 3600.0),
        windows: vec![QuotaWindowInfo::new("c1", "5 小时", None, 25.0, None, None, Some(18000.0))],
        balance: None,
        source: s("Claude 本地"),
        is_active_account: true,
        ..Default::default()
    };
    let magpie_fresh = QuotaAccountInfo {
        id: s("claude/me"),
        provider: s("claude"),
        name: s("Claude"),
        user: s("me@example.com"),
        plan: Some(s("pro")),
        updated_at: Some(t_now - 40.0),
        windows: vec![QuotaWindowInfo::new("mc1", "5 小时", None, 40.0, None, None, None)],
        balance: None,
        source: s("Magpie"),
        is_active_account: false,
        ..Default::default()
    };
    let direct_only = QuotaMerger::merge(&[stale_claude.clone()], &[], &HashMap::new());
    let merged_all = QuotaMerger::merge(&[stale_claude], &[magpie_fresh], &HashMap::new());
    let off = QuotaMatcher::select_running_app_account(Some(BundleId::CLAUDE), "Claude", None, &direct_only, &merged_all, false, t_now).unwrap();
    assert_eq!(off.source, "Claude 本地");
    let on = QuotaMatcher::select_running_app_account(Some(BundleId::CLAUDE), "Claude", None, &direct_only, &merged_all, true, t_now).unwrap();
    assert_eq!(on.source, "Magpie");

    // Visual equivalence check
    let base_ent = StageEntity {
        id: s("app-test"),
        base_id: s("app-test"),
        pid: 100,
        name: s("TestApp"),
        kind: StageEntityKind::DesktopApp,
        bundle_id: s("com.example.test"),
        app_path: None,
        cli_command: None,
        cwd: None,
        mode_label: s("App"),
        window_id: Some(1),
        window_title: s("Main"),
        window_bounds: None,
        window_badge: None,
        window_count: 1,
        is_active: true,
        last_active_at: 1000.0,
        is_running: true,
        is_streaming: false,
        unread_count: 0,
        summary: s("ready"),
        active_sub_id: String::new(),
    };
    let mut same_ts = base_ent.clone();
    same_ts.last_active_at = 2000.0;
    assert!(base_ent.is_visually_equivalent(&same_ts));
    let mut diff_title = base_ent.clone();
    diff_title.window_title = s("Other");
    assert!(!base_ent.is_visually_equivalent(&diff_title));
}

// ---------------------------------------------------------------------------
// AgentActivityFeed parity tests (matches AgentActivityFeedTests.swift)
// ---------------------------------------------------------------------------

#[test]
fn parity_agent_activity_feed() {
    let sig = |id: &str, streaming: bool, unread: usize, turn: Option<&str>, role: Option<&str>, preview: &str, updated: f64| {
        AgentSignal {
            id: s(id),
            name: s(id),
            is_streaming: streaming,
            unread_count: unread,
            last_turn_id: turn.map(s),
            last_turn_role: role.map(s),
            last_assistant_preview: s(preview),
            session_updated_at: updated,
        }
    };

    let mut feed = AgentActivityFeed::new();
    assert!(!feed.ingest(&[sig("claude", false, 0, Some("t1"), Some("assistant"), "旧回复", 0.0)], 100.0));
    assert!(feed.events().is_empty());

    let mut f2 = AgentActivityFeed::new();
    f2.ingest(&[sig("claude", false, 0, Some("t1"), Some("user"), "", 0.0), sig("omp", true, 0, None, None, "", 0.0), sig("wechat", false, 0, None, None, "", 0.0)], 100.0);
    assert!(f2.ingest(&[sig("claude", false, 0, Some("t2"), Some("assistant"), "改好了", 0.0), sig("omp", false, 0, None, None, "", 0.0), sig("wechat", false, 2, None, None, "", 0.0)], 110.0));
    let kinds: HashSet<AgentFeedKind> = f2.events().iter().map(|e| e.kind).collect();
    assert_eq!(kinds, [AgentFeedKind::Replied, AgentFeedKind::Finished, AgentFeedKind::Message].into_iter().collect());

    let mut f3 = AgentActivityFeed::new();
    f3.ingest(&[sig("codex", false, 0, Some("a"), Some("assistant"), "", 0.0)], 0.0);
    f3.ingest(&[sig("codex", false, 0, Some("b"), Some("assistant"), "done", 0.0)], 10.0);
    let ticker = f3.ticker_items(
        &[
            sig("omp", true, 0, None, None, "", 0.0),
            sig("claude", false, 0, Some("x"), Some("user"), "", 60.0),
            sig("wechat", false, 3, None, None, "", 0.0),
            sig("codex", false, 0, Some("b"), Some("assistant"), "", 0.0),
        ],
        100.0,
        8,
    );
    assert_eq!(
        ticker.iter().map(|i| i.kind).collect::<Vec<_>>(),
        vec![AgentFeedKind::Working, AgentFeedKind::Thinking, AgentFeedKind::Unread, AgentFeedKind::Replied]
    );
    let stale = f3.ticker_items(&[sig("claude", false, 0, Some("x"), Some("user"), "", 0.0)], 500.0, 8);
    assert!(!stale.iter().any(|i| i.kind == AgentFeedKind::Thinking));

    let mut f4 = AgentActivityFeed::new();
    f4.ingest(&[sig("a", true, 0, None, None, "", 0.0)], 0.0);
    f4.ingest(&[sig("a", false, 0, None, None, "", 0.0)], 10.0);
    assert_eq!(f4.events().len(), 1);
    f4.ingest(&[sig("a", false, 0, None, None, "", 0.0)], 10.0 + AgentActivityFeed::EVENT_TTL + 1.0);
    assert!(f4.events().is_empty());
}

// ---------------------------------------------------------------------------
// Cross-platform Windows DWM, MinWidthLearner, WindowJournal, C-ABI FFI tests
// ---------------------------------------------------------------------------

#[test]
fn cross_platform_dwm_journal_learner_and_ffi() {
    // DWM border compensation bijection
    let outer = Rect::new(93.0, 100.0, 814.0, 607.0);
    let visible = Rect::new(100.0, 100.0, 800.0, 600.0);
    let insets = DwmBorderInsets::from_outer_and_visible(outer, visible);
    assert_eq!(insets, DwmBorderInsets { left: 7.0, top: 0.0, right: 7.0, bottom: 7.0 });
    let compensated = insets.compensate_target(visible);
    assert_eq!(compensated, outer);
    assert_eq!(insets.visible_from_outer(compensated), visible);

    // MinWidthLearner
    let mut learner = MinWidthLearner::new();
    assert!(!learner.record_verified("e1", "b1", 1440.0, true)); // exceeds 860 credibility cap
    assert!(learner.record_verified("e1", "b1", 600.0, true));
    assert_eq!(learner.known_min_width("e1", "b1"), 600.0);
    assert!(learner.heal_if_narrower("e1", "b1", 480.0));
    assert_eq!(learner.known_min_width("e1", "b1"), 0.0);

    // WindowJournal atomic persistence, borrow-once, generation guard, crash recovery
    let jpath = temp_file_path("journal");
    let mut j = WindowJournal::new();
    let g1 = j.bump_generation();
    let orig = JournalEntry {
        entity_id: s("app-wechat"),
        pid: 1234,
        bundle_id: Some(s(BundleId::WECHAT)),
        window_handle: Some(42),
        window_title: s("微信"),
        x: 50.0,
        y: 60.0,
        width: 900.0,
        height: 700.0,
        dpi_scale: Some(1.5),
        was_maximized: Some(false),
    };
    assert!(j.record_borrow(orig.clone()));
    // Re-borrowing at a stage slot MUST NOT overwrite original bounds!
    let mut stage_pos = orig.clone();
    stage_pos.x = 700.0;
    let g2 = j.bump_generation();
    assert!(!j.record_borrow(stage_pos));
    assert_eq!(j.get("app-wechat").unwrap().x, 50.0);
    // Stale generation g1 cannot clear entry re-borrowed at g2
    assert!(j.mark_returned_if_generation("app-wechat", g1).is_none());
    assert!(j.contains("app-wechat"));

    j.save_atomic(&jpath).unwrap();
    let recovered = WindowJournal::recover_and_clear_file(&jpath).unwrap();
    assert_eq!(recovered.len(), 1);
    assert_eq!(recovered[0].x, 50.0);
    assert!(!jpath.exists());
    // Second recovery is idempotent empty
    assert!(WindowJournal::recover_and_clear_file(&jpath).unwrap().is_empty());
    assert!(j.mark_returned_if_generation("app-wechat", g2).is_some());
    assert!(j.mark_returned("app-wechat").is_none());

    // C-ABI FFI smoke test
    unsafe {
        let vis = ffi::MsRect { x: 1440.0, y: 0.0, width: 1920.0, height: 1050.0 };
        let layout = ffi::ms_layout_compute(vis, 1);
        assert_eq!(layout.stage_slot.width, 1654.0);
        assert_eq!(ffi::ms_layout_effective_top_bar_height(0, 0), 44.0);
        assert_eq!(ffi::ms_layout_effective_top_bar_height(1, 0), 44.0);
        assert_eq!(ffi::ms_layout_effective_top_bar_height(0, 1), 44.0);
        assert_eq!(ffi::ms_layout_effective_top_bar_height(1, 1), 44.0);
        assert_eq!(layout.top_bar.height, 44.0);
        assert_eq!(layout.stage_slot.height, 966.0);
        let l_single = ffi::ms_layout_compute_with_top_bar(vis, 0, 44.0);
        assert_eq!(l_single.top_bar.height, 44.0);
        assert_eq!(l_single.stage_slot.height, 966.0);
        let mut out_cols = [ffi::MsRect::default(); 3];
        let mins = [424.0, 380.0, 0.0];
        let cnt = ffi::ms_layout_fit_ribbon_columns(
            ffi::MsRect { x: 12.0, y: 46.0, width: 1416.0, height: 670.0 },
            mins.as_ptr(),
            mins.len(),
            240.0,
            out_cols.as_mut_ptr(),
            out_cols.len(),
        );
        assert_eq!(cnt, 3);
        assert_eq!(out_cols[0].width, 472.0);

        let c_in = CString::new("2026-12-08T01:00:00Z|你好").unwrap();
        let h_ptr = ffi::ms_stable_hash_hex(c_in.as_ptr());
        assert!(!h_ptr.is_null());
        let h_str = CStr::from_ptr(h_ptr).to_str().unwrap();
        assert_eq!(h_str, TranscriptIncremental::stable_hash_hex("2026-12-08T01:00:00Z|你好"));
        ffi::ms_string_free(h_ptr);

        let ts_in = CString::new("2026-12-06T06:31:10.123456+08:00").unwrap();
        let ts = ffi::ms_parse_iso8601(ts_in.as_ptr());
        assert!(ts.is_finite() && ts > 1_700_000_000.0);
    }

    // CropRoi clamp
    let c = CropRoi { x: -5.0, y: 2.0, width: 0.01, height: f64::NAN }.clamped();
    assert!(c.x >= 0.0 && c.y >= 0.0 && c.width >= 0.18 && c.height >= 0.18 && c.x + c.width <= 1.0 + 1e-12 && c.y + c.height <= 1.0 + 1e-12);
}

// ---------------------------------------------------------------------------
// Round 2 Universal Stranger-App Capability, Quota, Marquee & C-ABI Tests
// ---------------------------------------------------------------------------

#[test]
fn parity_universal_capability_learner_adaptive_tiler_and_roles() {
    let slot = Rect::new(12.0, 60.0, 1400.0, 800.0);

    // 1. Fixed-size Calculator (`232x322`) — centers cleanly inside slot, converges <= 2 obs, zero ping-pong (`BUG-053`).
    let mut calc = WindowCapabilities::new();
    let req1 = fit_window_in_slot(slot, &calc);
    assert_eq!(req1, slot);
    let act1 = Rect::new(req1.x, req1.y, 232.0, 322.0);
    assert_eq!(
        observe_actual_frame(&mut calc, req1, act1, ResizableHint::fixed()),
        FrameObservationOutcome::Updated
    );
    assert!(!calc.resizable_w && !calc.resizable_h);
    assert_eq!(calc.fixed_w, Some(232.0));
    assert_eq!(calc.fixed_h, Some(322.0));
    let req2 = fit_window_in_slot(slot, &calc);
    assert_eq!(req2.width, 232.0);
    assert_eq!(req2.height, 322.0);
    assert!((req2.mid_x() - slot.mid_x()).abs() <= 1.0);
    assert!((req2.mid_y() - slot.mid_y()).abs() <= 1.0);
    assert_eq!(
        observe_actual_frame(&mut calc, req2, req2, ResizableHint::fixed()),
        FrameObservationOutcome::Settled
    );
    assert!(calc.converged && calc.is_settled_for(req2, req2));

    // 2. Wide pro app (`Blender` min_w = 960pt > old 860pt cap!) automatically degrades 2-col -> 1-col (`INV-036a`).
    let mut blender = WindowCapabilities::new();
    let narrow_col = Rect::new(12.0, 60.0, 700.0, 800.0);
    observe_actual_frame(
        &mut blender,
        narrow_col,
        Rect::new(12.0, 60.0, 960.0, 800.0),
        ResizableHint::unknown(),
    );
    assert_eq!(blender.effective_min_width(), 960.0);
    let plan = plan_adaptive_columns(
        slot,
        &[blender.clone(), WindowCapabilities::new()],
        2,
        StageLayout::MIN_RIBBON_COLUMN_WIDTH,
    );
    assert_eq!(plan.effective_cols, 1);
    assert!(plan.degraded);
    assert!(slot.contains_rect(plan.fitted_rects[0]));

    // 3. Aspect-ratio locked video player (`16:9`) learned across 2 resizes without ping-pong.
    let mut player = WindowCapabilities::new();
    let r1 = Rect::new(0.0, 0.0, 800.0, 800.0);
    observe_actual_frame(&mut player, r1, Rect::new(0.0, 0.0, 800.0, 450.0), ResizableHint::unknown());
    let r2 = Rect::new(0.0, 0.0, 640.0, 450.0);
    observe_actual_frame(&mut player, r2, Rect::new(0.0, 0.0, 640.0, 360.0), ResizableHint::unknown());
    assert!(player.aspect_ratio.map(|ar| (ar - 16.0 / 9.0).abs() < 0.02).unwrap_or(false));
    let fitted_vid = fit_window_in_slot(Rect::new(0.0, 0.0, 1280.0, 900.0), &player);
    assert!((fitted_vid.width - 1280.0).abs() < 1e-6);
    assert!((fitted_vid.height - 720.0).abs() < 1e-6);
    assert_eq!(fit_window_in_slot(fitted_vid, &player), fitted_vid); // exact idempotence

    // 4. Character-grid terminal (`9x18` cell step) learns grid step without capping `max_w`!
    let mut term = WindowCapabilities::new();
    let t_req = Rect::new(0.0, 0.0, 703.0, 866.0);
    let t_act = Rect::new(0.0, 0.0, 695.0, 854.0);
    observe_actual_frame(&mut term, t_req, t_act, ResizableHint::unknown());
    assert!(term.grid_step_w.is_some() && term.max_w.is_none());
    let wide_term = fit_window_in_slot(Rect::new(0.0, 0.0, 1400.0, 900.0), &term);
    assert!(wide_term.width > 1360.0); // still expands freely when slot widens!

    // 5. Windows UIPI elevated window (`ERROR_ACCESS_DENIED`) settles immediately on 1st observation.
    let mut reg = CapabilityRegistry::new();
    let out = reg.observe(
        "elevated-admin",
        slot,
        Rect::new(50.0, 50.0, 600.0, 400.0),
        ResizableHint::access_denied(),
    );
    assert_eq!(out, FrameObservationOutcome::Settled);
    assert!(reg.get("elevated-admin").unwrap().access_denied);
    assert!(reg.get("elevated-admin").unwrap().converged);

    // 6. Universal window role classifier (`INV-038`, `BUG-054`, `BUG-074`)
    let main_rect = Rect::new(100.0, 100.0, 900.0, 700.0);
    assert_eq!(classify_window_role(true, false, false, false, main_rect, None), WindowRole::Main);
    assert_eq!(classify_window_role(false, false, false, false, main_rect, None), WindowRole::Main);
    // Compact stranger app Stickies `300x140` (`BUG-074`) -> Main
    assert_eq!(
        classify_window_role(true, false, false, false, Rect::new(0.0, 0.0, 300.0, 140.0), None),
        WindowRole::Main
    );
    // Hidden `0x0` Win32/Java/WinForms owner window does NOT demote a main window to Popup!
    assert_eq!(
        classify_window_role(true, true, false, false, main_rect, Some(Rect::ZERO)),
        WindowRole::Main
    );
    // Visible parent owner -> Popup
    assert_eq!(
        classify_window_role(false, true, false, false, Rect::new(200.0, 200.0, 420.0, 300.0), Some(main_rect)),
        WindowRole::Popup
    );
    // Attached sheet -> Sheet, clamped to safe zone
    let sheet_role = classify_window_role(false, true, true, true, Rect::new(200.0, 10.0, 400.0, 260.0), Some(main_rect));
    assert_eq!(sheet_role, WindowRole::Sheet);
    let safe = Rect::new(12.0, 120.0, 1416.0, 620.0);
    let stage = Rect::new(0.0, 0.0, 1440.0, 900.0);
    let clamped = clamp_role_rect(sheet_role, Rect::new(200.0, 10.0, 400.0, 260.0), safe, stage).unwrap();
    assert!(clamped.min_y() >= safe.min_y());
    // Tiny tooltip `80x30` -> Utility
    assert_eq!(
        classify_window_role(false, false, false, false, Rect::new(0.0, 0.0, 80.0, 30.0), None),
        WindowRole::Utility
    );
}

#[test]
fn parity_universal_quota_fuzzy_json_and_collision_free_matcher() {
    // BUG-059: `{used: 350, limit: 1000}` -> 35% used / 65% remaining (NOT 100% used!)
    let b1 = parse_universal_quota_json(
        br#"{"provider":"openrouter","used":350,"limit":1000,"tok_s":82.5,"balance":14.5,"currency":"USD","matchAliases":["OpenRouter"],"titleKeywords":["OpenRouter"]}"#,
        Some(1_750_000_000.0),
        "openrouter.json",
    );
    assert_eq!(b1.accounts.len(), 1);
    assert!((b1.accounts[0].windows[0].used_percent - 35.0).abs() < 1e-6);
    assert!((b1.accounts[0].windows[0].remaining_percent() - 65.0).abs() < 1e-6);
    assert_eq!(b1.accounts[0].windows[0].display.as_deref(), Some("350 / 1000"));
    assert_eq!(b1.accounts[0].balance.as_deref(), Some("$14.50"));
    assert_eq!(b1.speeds.len(), 1);
    assert!((b1.speeds[0].tokens_per_second - 82.5).abs() < 1e-6);

    // Round-trip idempotence (`INV-039`)
    let re_json = serde_json::to_vec(&b1).unwrap();
    let b1_again = parse_universal_quota_json(&re_json, Some(1_750_000_000.0), "openrouter.json");
    assert_eq!(b1_again, b1);

    // `remaining/total`, `credits_used/credits_limit`, `rate_limits` map, `tps`, zero-div safety
    let multi = br#"{
      "accounts": [
        {"provider":"my-llm","remaining":750,"total":1000,"tps":44.0,"bundleIds":["com.acme.MyLLM"],"processNames":["MyLLM.exe"]},
        {"provider":"credit-tool","credits_used":40,"credits_limit":200,"tok_s":95.0},
        {"provider":"codex-like","rate_limits":{"primary":{"used_percent":20,"window_minutes":300},"secondary":{"remaining_percent":60,"window_hours":168}}},
        {"provider":"bad-zero","used":50,"limit":0}
      ]
    }"#;
    let b2 = parse_universal_quota_json(multi, Some(1_750_000_000.0), "multi.json");
    assert_eq!(b2.accounts.len(), 3);
    assert!((b2.accounts[0].windows[0].used_percent - 25.0).abs() < 1e-6);
    assert!((b2.accounts[1].windows[0].used_percent - 20.0).abs() < 1e-6);
    assert_eq!(b2.accounts[2].windows.len(), 2);

    // Collision-free matching (`BUG-061`, `INV-039b`):
    // VS Code (`Code.exe`) must NOT match `opencode`, `zcode`, `codex`, `cursor`, or `windsurf`!
    // WeCom must NOT match WeChat!
    let catalog = vec![
        QuotaAccountInfo {
            id: s("q-opencode"), provider: s("opencode"), name: s("OpenCode"),
            windows: vec![QuotaWindowInfo::new("w1", "5h", None, 10.0, None, None, None)],
            ..Default::default()
        },
        QuotaAccountInfo {
            id: s("q-zcode"), provider: s("zcode"), name: s("ZCode"),
            windows: vec![QuotaWindowInfo::new("w2", "5h", None, 20.0, None, None, None)],
            ..Default::default()
        },
        QuotaAccountInfo {
            id: s("q-codex"), provider: s("codex"), name: s("Codex"),
            windows: vec![QuotaWindowInfo::new("w3", "5h", None, 30.0, None, None, None)],
            ..Default::default()
        },
        QuotaAccountInfo {
            id: s("q-cursor"), provider: s("cursor"), name: s("Cursor"),
            process_names: vec![s("Cursor.exe")],
            title_keywords: vec![s("cursor")],
            windows: vec![QuotaWindowInfo::new("w4", "5h", None, 40.0, None, None, None)],
            ..Default::default()
        },
        QuotaAccountInfo {
            id: s("q-windsurf"), provider: s("windsurf"), name: s("Windsurf"),
            windows: vec![QuotaWindowInfo::new("w5", "5h", None, 50.0, None, None, None)],
            ..Default::default()
        },
        QuotaAccountInfo {
            id: s("q-wechat"), provider: s("wechat"), name: s("WeChat"),
            bundle_ids: vec![s("com.tencent.xinWeChat")],
            match_aliases: vec![s("微信"), s("WeChat")],
            windows: vec![QuotaWindowInfo::new("w6", "5h", None, 15.0, None, None, None)],
            ..Default::default()
        },
        b1.accounts[0].clone(),
        b2.accounts[0].clone(),
    ];

    let vscode_q = QuotaEntityQuery {
        bundle_id: Some("com.microsoft.VSCode"),
        process_name: Some("C:\\Program Files\\Microsoft VS Code\\Code.exe"),
        app_name: "Code",
        window_title: Some("cursor.rs - Visual Studio Code"),
        bound_provider: None,
    };
    assert!(match_entity_to_quota(&vscode_q, &catalog).is_empty());

    let wecom_q = QuotaEntityQuery {
        bundle_id: Some("com.tencent.WeWorkMac"),
        process_name: Some("WeCom.exe"),
        app_name: "企业微信",
        window_title: Some("企业微信"),
        bound_provider: None,
    };
    assert!(match_entity_to_quota(&wecom_q, &catalog).is_empty());

    let cursor_q = QuotaEntityQuery {
        bundle_id: Some("com.todesktop.230313mzl4w4u92"),
        process_name: Some("Cursor.exe"),
        app_name: "Cursor",
        window_title: None,
        bound_provider: None,
    };
    let cursor_hits = match_entity_to_quota(&cursor_q, &catalog);
    assert_eq!(cursor_hits.len(), 1);
    assert_eq!(cursor_hits[0].provider, "cursor");

    let my_llm_q = QuotaEntityQuery {
        bundle_id: None,
        process_name: Some("C:\\Tools\\MyLLM.exe"),
        app_name: "Stranger Tool",
        window_title: None,
        bound_provider: None,
    };
    assert_eq!(match_entity_to_quota(&my_llm_q, &catalog)[0].provider, "my-llm");

    let browser_q = QuotaEntityQuery {
        bundle_id: Some("com.google.Chrome"),
        process_name: Some("chrome.exe"),
        app_name: "Google Chrome",
        window_title: Some("OpenRouter Dashboard - Google Chrome"),
        bound_provider: None,
    };
    assert_eq!(match_entity_to_quota(&browser_q, &catalog)[0].provider, "openrouter");

    // `INV-039b`: `normalized_token("acme-pass!")` fixed point + `parse_claude_usage_history` max timestamp
    let t1 = QuotaMatcher::normalized_token("acme-pass!");
    assert_eq!(t1, "acme");
    assert_eq!(QuotaMatcher::normalized_token(&t1), t1);

    let unsorted_claude = br#"{"samples":[
        {"t":2000000,"u":{"fh":12.0,"sd":30.0}},
        {"t":1000000,"u":{"fh":99.0,"sd":99.0}}
    ]}"#;
    let cl = LocalQuotaParser::parse_claude_usage_history(unsorted_claude, Some("a@b.com"), Some("pro")).unwrap();
    assert!((cl.windows[0].used_percent - 12.0).abs() < 1e-6);
}

#[test]
fn parity_universal_marquee_extractor_fairness_and_track_math() {
    let unread = extract_title_activity(None, "(3) Slack - #general", None, None, false).unwrap();
    assert_eq!(unread.kind, UniversalFeedKind::Unread);
    assert_eq!(unread.unread_count, Some(3));
    assert_eq!(unread.priority, ActivityPriority::High);

    assert!(extract_title_activity(None, "Quarterly Report (2026)", None, None, false).is_none());

    let prog = extract_title_activity(None, "Blender - Rendering 68%", None, None, false).unwrap();
    assert_eq!(prog.kind, UniversalFeedKind::Progress);
    assert_eq!(prog.progress_pct, Some(68.0));

    let err = extract_title_activity(None, "Xcode — Build Failed", None, None, false).unwrap();
    assert_eq!(err.kind, UniversalFeedKind::Error);
    assert_eq!(err.priority, ActivityPriority::Urgent);

    let done = extract_title_activity(Some("Downloading 80%"), "Downloads", None, None, false).unwrap();
    assert_eq!(done.kind, UniversalFeedKind::Finished);

    // Anti-spam coalescing + anti-starvation fairness (`BUG-064`, `INV-040`)
    let mut feed = UniversalActivityFeed::new();
    let base_sigs = vec![
        UniversalAppSignal { entity_id: s("noisy"), app_name: s("Noisy"), window_title: s("Idle"), ..Default::default() },
        UniversalAppSignal { entity_id: s("mail"), app_name: s("Mail"), window_title: s("Inbox"), ..Default::default() },
        UniversalAppSignal { entity_id: s("xcode"), app_name: s("Xcode"), window_title: s("Editor"), ..Default::default() },
    ];
    assert!(!feed.ingest(&base_sigs, 100.0));

    for step in 1..=20 {
        let mut s_noisy = base_sigs[0].clone();
        s_noisy.window_title = format!("Compiling {}%", step * 4);
        let mut s_mail = base_sigs[1].clone();
        if step == 1 {
            s_mail.badge_label = Some("5".to_string());
        }
        let mut s_xcode = base_sigs[2].clone();
        if step == 2 {
            s_xcode.window_title = "Build Failed".to_string();
        }
        feed.ingest(&[s_noisy, s_mail, s_xcode], 100.0 + step as f64);
    }
    let noisy_events: Vec<_> = feed.events().iter().filter(|e| e.entity_id == "noisy").collect();
    assert_eq!(noisy_events.len(), 1);
    assert_eq!(noisy_events[0].repeat_count, 20);
    let ticker = feed.ticker_items(&base_sigs, 130.0, 3);
    let ents: HashSet<&str> = ticker.iter().map(|i| i.entity_id.as_str()).collect();
    assert!(ents.contains("xcode") && ents.contains("mail") && ents.contains("noisy"));
    assert_eq!(ticker[0].kind, UniversalFeedKind::Error);

    // Ultrawide marquee repeat_count (`BUG-065`) + continuous phase + click hit-test (`BUG-066`)
    let f_5k = compute_marquee_frame(2400.0, 140.0, 40.0, 3.5, 40.0);
    assert!(f_5k.should_scroll);
    assert_eq!(f_5k.cycle_width, 180.0);
    assert!(f_5k.repeat_count > 4 && (f_5k.repeat_count as f64) * f_5k.cycle_width >= 2400.0 + 180.0);
    assert!((f_5k.primary_offset - 140.0).abs() < 1e-9);
    assert_eq!(marquee_hit_test_x(40.0, &f_5k), Some(0.0));
    let next_p = advance_marquee_phase(140.0, 0.5, 40.0, 200.0);
    assert!((next_p - 160.0).abs() < 1e-9);

    // Legacy AgentActivityFeed duplicate signal ID dedup (`INV-040a`)
    let legacy = AgentActivityFeed::new();
    let dup = AgentSignal {
        id: s("claude"), name: s("Claude"), is_streaming: true, unread_count: 0,
        last_turn_id: None, last_turn_role: None, last_assistant_preview: String::new(),
        session_updated_at: 0.0,
    };
    let legacy_items = legacy.ticker_items(&[dup.clone(), dup], 100.0, 8);
    assert_eq!(legacy_items.len(), 1);
}

#[test]
fn parity_round2_entity_merger_empty_bundle_multi_pid_and_omp_boundary() {
    let mk = |pid: u32, bid: &str, name: &str, wid: u64| RunningApp {
        pid,
        name: s(name),
        bundle_id: s(bid),
        app_path: format!("/usr/local/bin/{}", name),
        is_active: false,
        window_count: 1,
        primary_window_id: Some(wid),
        window_title: format!("Win {}", pid),
        bounds: Some(Rect::new(0.0, 0.0, 600.0, 400.0)),
        windows: Some(vec![AppWindowInfo {
            window_id: wid,
            title: format!("Win {}", pid),
            bounds: Rect::new(0.0, 0.0, 600.0, 400.0),
        }]),
    };
    let inp = MergeInput {
        running_apps: vec![
            mk(101, "", "StrangerA", 1),
            mk(202, "", "StrangerB", 2),
            mk(303, "com.apple.Terminal", "Terminal", 3),
            mk(404, "com.apple.Terminal", "Terminal", 4),
        ],
        project_root: s("/tmp"),
        now: 1000.0,
        ..Default::default()
    };
    let out = EntityMerger::merge(&inp);
    assert_eq!(out.entities.len(), 4);
    let ids: HashSet<&str> = out.entities.iter().map(|e| e.id.as_str()).collect();
    assert_eq!(ids.len(), 4);

    assert_eq!(AppProfile::transcript_kind("com.mongodb.compass", "app-compass", "MongoDB Compass"), None);
    assert_eq!(AppProfile::transcript_kind("com.apple.Compressor", "app-compressor", "Compressor"), None);
    assert_eq!(
        AppProfile::transcript_kind(BundleId::OMP_CLI, EntityId::OMP, "OMP"),
        Some(AgentTranscriptKind::Omp)
    );
    let cfg = AgentsConfig::from_json_bytes(
        br#"{"patterns":[{"id":"omp","name":"OMP","bundleMatch":["omp"]}],"customAgents":[]}"#,
    )
    .unwrap();
    assert!(cfg.match_running_app(&mk(500, "com.mongodb.compass", "MongoDB Compass", 5)).is_none());
    assert!(cfg.match_running_app(&mk(501, "com.apple.Compressor", "Compressor", 6)).is_none());
    assert!(cfg.match_running_app(&mk(502, "local.omp.cli", "omp", 7)).is_some());
}

#[test]
fn parity_round2_c_abi_ffi_roundtrip() {
    unsafe {
        let mut caps = ffi::ms_capability_default();
        let slot = ffi::MsRect { x: 0.0, y: 0.0, width: 1200.0, height: 800.0 };
        let hint = ffi::MsResizableHint {
            resizable_w: 0,
            resizable_h: 0,
            access_denied: 0,
            min_w: 0.0,
            min_h: 0.0,
            max_w: 0.0,
            max_h: 0.0,
        };
        let o1 = ffi::ms_capability_observe_frame(
            &mut caps,
            slot,
            ffi::MsRect { x: 0.0, y: 0.0, width: 320.0, height: 420.0 },
            hint,
        );
        assert_eq!(o1, 1);
        let fitted = ffi::ms_capability_fit_in_slot(slot, &caps);
        assert_eq!(fitted.width, 320.0);
        assert_eq!(fitted.height, 420.0);
        assert_eq!(ffi::ms_capability_observe_frame(&mut caps, fitted, fitted, hint), 0);
        assert_eq!(caps.converged, 1);
        assert_eq!(ffi::ms_capability_observe_frame(std::ptr::null_mut(), slot, fitted, hint), -1);

        let role = ffi::ms_capability_classify_role(
            1, 0, 0, 0,
            ffi::MsRect { x: 0.0, y: 0.0, width: 300.0, height: 140.0 },
            0,
            ffi::MsRect::default(),
        );
        assert_eq!(role, 0);

        let raw_q = br#"{"provider":"demo","used":250,"limit":1000,"tok_s":64}"#;
        let fname = CString::new("demo.json").unwrap();
        let q_ptr = ffi::ms_quota_parse_universal_json(raw_q.as_ptr(), raw_q.len(), 1_750_000_000.0, fname.as_ptr());
        assert!(!q_ptr.is_null());
        let q_str = CStr::from_ptr(q_ptr).to_str().unwrap();
        assert!(q_str.contains("\"usedPercent\":25.0"));
        ffi::ms_string_free(q_ptr);

        let mf = ffi::ms_marquee_compute_frame(2400.0, 140.0, 40.0, 1.0, 40.0);
        assert_eq!(mf.should_scroll, 1);
        assert!(mf.repeat_count >= 14);
        assert!((ffi::ms_marquee_hit_test_x(0.0, mf) - 40.0).abs() < 1e-9);

        let curr = CString::new("(4) Mail - Inbox").unwrap();
        let ext_ptr = ffi::ms_feed_extract_title_json(std::ptr::null(), curr.as_ptr(), std::ptr::null(), f64::NAN, 0);
        assert!(!ext_ptr.is_null());
        let ext_str = CStr::from_ptr(ext_ptr).to_str().unwrap();
        assert!(ext_str.contains("\"unreadCount\":4"));
        ffi::ms_string_free(ext_ptr);
    }
}
