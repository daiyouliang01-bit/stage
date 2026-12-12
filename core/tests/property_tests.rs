//! Extensive Property-Based Test (PBT) suite covering EVERY domain invariant and EVERY
//! bug class (`BUG-001`..`BUG-021`) using the shrinking PBT engine in `macstage_core::pbt`.

use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};
use std::ffi::CString;

use macstage_core::capability::{
    clamp_role_rect, classify_foreground_activation, classify_foreground_activation_with_class,
    classify_window_class, classify_window_role, classify_window_role_with_state,
    compute_backdrop_z_order_action, fit_window_in_slot, is_untracked_same_pid_new_window,
    neighbor_prewarm_ids, observe_actual_frame, plan_adaptive_columns, pre_classify_window,
    ActivationCoalescer, AdoptionDecision, AdoptionGuard, BackdropZOrderAction, CapabilityCacheKey,
    CapabilityStore, ForegroundActivationInput, FrameObservationOutcome, PreClassifyInput,
    ResizableHint, SlotReservationReason, SlotReservationStore, SnapshotCachePolicy, TilingOp,
    TilingWavePlanner, WindowCapabilities, WindowClass, WindowClassInput, WindowPrepAction,
    WindowRole, WindowStateFlags, ZOrderWindowEntry, MAX_UNSETTLED_OBSERVATIONS,
};
use macstage_core::feed::{
    advance_marquee_phase, compare_feed_items, compute_marquee_frame, extract_title_activity,
    marquee_hit_test_x, AgentActivityFeed, AgentFeedKind, AgentSignal, NotificationInbox,
    SystemNotificationItem, UniversalActivityFeed, UniversalAppSignal, UniversalFeedKind,
    MAX_MARQUEE_REPEATS,
};
use macstage_core::ffi;
use macstage_core::journal::{JournalEntry, WindowJournal};
use macstage_core::layout::{
    BackdropTransitionAction, BackdropTransitionContext, BottomRailPartition, DwmBorderInsets,
    MinWidthLearner, MonotonicBackdropPolicy, PanelDiff, PanelFadeGuard, PanelFrameDiffCache,
    PanelVisualState, StageLayout, TopBarPartition,
};
use macstage_core::merger::{AgentsConfig, AppProfile, EntityMerger, MergeInput};
use macstage_core::model::{
    AppWindowInfo, BundleId, CropRoi, DiscoveredAgent, DisplayDescriptor, EntityId, Point, Rect,
    RunningApp, StoredMessage,
};
use macstage_core::pbt::{check_property, shrink_f64, shrink_vec, Rng};
use macstage_core::quota::{
    match_entity_to_quota, parse_universal_quota_json, LocalQuotaParser, QuotaAccountInfo,
    QuotaEntityQuery, QuotaFormat, QuotaMatcher, QuotaMerger, QuotaParser, QuotaWindowInfo,
};
use macstage_core::ribbon::{
    natural_compare, FocusRailCandidate, FocusRailOrder, FocusUsageStat, RibbonStrip,
};
use macstage_core::tail::{FileTailReader, TranscriptIncremental};

fn gen_finite_rect(rng: &mut Rng) -> Rect {
    Rect::new(
        rng.gen_f64_range(-4000.0, 4000.0),
        rng.gen_f64_range(-4000.0, 4000.0),
        rng.gen_f64_range(0.0, 4000.0),
        rng.gen_f64_range(0.0, 3000.0),
    )
}

fn gen_adversarial_rect(rng: &mut Rng) -> Rect {
    Rect::new(
        rng.gen_adversarial_f64(-4000.0, 4000.0),
        rng.gen_adversarial_f64(-4000.0, 4000.0),
        rng.gen_adversarial_f64(-500.0, 4000.0),
        rng.gen_adversarial_f64(-500.0, 3000.0),
    )
}

/// PROP-BUG-001: FocusRailOrder comparator satisfies strict weak ordering (irreflexivity,
/// antisymmetry, transitivity) and produces permutation-invariant deterministic results
/// even with adversarial score clusters (1.0000 / 1.0008 / 1.0016) and NaN/Inf.
#[test]
fn prop_bug_001_focus_rail_strict_weak_ordering_and_determinism() {
    check_property(
        "PROP-BUG-001 FocusRailOrder SWO & determinism",
        600,
        0xB001,
        |rng| {
            let n = rng.gen_range_usize(3, 18);
            let now = rng.gen_adversarial_f64(0.0, 10_000_000.0);
            let mut items = Vec::with_capacity(n);
            let mut usage = HashMap::new();
            for i in 0..n {
                let id = format!("ent-{}", i);
                // Intentionally dense 0.0004..0.002 score clusters that broke Swift's |sa-sb|>0.001!
                let score = match rng.gen_range_usize(0, 5) {
                    0 => 1.0 + (i as f64) * 0.0006,
                    1 => rng.gen_adversarial_f64(-5.0, 50.0),
                    _ => rng.gen_f64_range(0.0, 10.0),
                };
                let last = if rng.next_bool() {
                    now - rng.gen_f64_range(0.0, 10.0 * 86_400.0)
                } else {
                    rng.gen_adversarial_f64(0.0, 10_000_000.0)
                };
                usage.insert(id.clone(), FocusUsageStat { score, last });
                items.push(FocusRailCandidate {
                    id,
                    name: if rng.next_bool() {
                        "SameName".to_string()
                    } else {
                        format!("App {}", rng.gen_range_usize(0, 12))
                    },
                    is_active: rng.next_bool(),
                    is_streaming: rng.next_bool(),
                    unread_count: rng.gen_range_usize(0, 3),
                    is_running: rng.next_bool(),
                    has_window: rng.next_bool(),
                    last_active_at: rng.gen_adversarial_f64(0.0, 10_000_000.0),
                });
            }
            let shuffle_seed = rng.next_u64();
            (items, usage, now, shuffle_seed)
        },
        |(items, usage, now, sh)| {
            shrink_vec(items, |x| vec![x.clone()])
                .into_iter()
                .filter(|v| v.len() >= 2)
                .map(|v| (v, usage.clone(), *now, *sh))
                .collect()
        },
        |(items, usage, now, shuffle_seed)| {
            let order1 = FocusRailOrder::order(items, usage, *now);
            // Reverse + Fisher-Yates shuffle must yield the EXACT same deterministic order!
            let mut rev = items.clone();
            rev.reverse();
            let order_rev = FocusRailOrder::order(&rev, usage, *now);
            if order1 != order_rev {
                return Err(format!("non-deterministic under reverse: {:?} vs {:?}", order1, order_rev));
            }
            let mut shuf = items.clone();
            let mut srng = Rng::new(*shuffle_seed);
            for i in (1..shuf.len()).rev() {
                let j = srng.gen_range_usize(0, i + 1);
                shuf.swap(i, j);
            }
            let order_shuf = FocusRailOrder::order(&shuf, usage, *now);
            if order1 != order_shuf {
                return Err(format!("non-deterministic under shuffle: {:?} vs {:?}", order1, order_shuf));
            }
            // Verify natural_compare transitivity on all triples of names
            for a in items.iter().take(6) {
                if natural_compare(&a.name, &a.name) != Ordering::Equal {
                    return Err(format!("natural_compare not reflexive on {}", a.name));
                }
                for b in items.iter().take(6) {
                    if natural_compare(&a.name, &b.name) != natural_compare(&b.name, &a.name).reverse() {
                        return Err("natural_compare not antisymmetric".to_string());
                    }
                }
            }
            // Verify monotonic group ordering
            let by_id: HashMap<&str, &FocusRailCandidate> =
                items.iter().map(|c| (c.id.as_str(), c)).collect();
            for pair in order1.windows(2) {
                let ga = FocusRailOrder::group(by_id[pair[0].as_str()]);
                let gb = FocusRailOrder::group(by_id[pair[1].as_str()]);
                if ga > gb {
                    return Err(format!("group inversion: {} (g={}) before {} (g={})", pair[0], ga, pair[1], gb));
                }
            }
            Ok(())
        },
    );
}

/// PROP-BUG-002a: `StageLayout::compute` & `compute_top_down` are pairwise disjoint
/// (no overlap between stageSlot, topBar, ribbonScrollBar, rightDrawer) across ALL
/// screen sizes including the narrow `640..660` & `height < 424` counterexample zones!
#[test]
fn prop_bug_002_stage_layout_disjoint_and_symmetry() {
    check_property(
        "PROP-BUG-002 StageLayout disjointness & AppKit/TopDown symmetry",
        1000,
        0xB002,
        |rng| {
            let vis = match rng.gen_range_usize(0, 6) {
                0 => Rect::new(0.0, 0.0, rng.gen_f64_range(640.0, 660.0), rng.gen_f64_range(350.0, 440.0)),
                1 => Rect::new(0.0, 0.0, rng.gen_f64_range(1.0, 350.0), rng.gen_f64_range(1.0, 200.0)),
                2 => gen_adversarial_rect(rng),
                _ => gen_finite_rect(rng),
            };
            (vis, rng.next_bool())
        },
        |(vis, drawer)| {
            shrink_f64(vis.width)
                .into_iter()
                .map(|w| (Rect::new(vis.x, vis.y, w, vis.height), *drawer))
                .collect()
        },
        |(vis, has_drawer)| {
            for l in [
                StageLayout::compute(*vis, *has_drawer),
                StageLayout::compute_top_down(*vis, *has_drawer),
            ] {
                for r in [l.top_bar, l.ribbon_scroll_bar, l.stage_slot, l.right_drawer] {
                    if !r.is_finite() || r.width < 0.0 || r.height < 0.0 {
                        return Err(format!("invalid layout rect: {:?}", r));
                    }
                }
                if l.stage_slot.overlaps_strictly(l.top_bar) {
                    return Err(format!("stage_slot overlaps top_bar: {:?} vs {:?}", l.stage_slot, l.top_bar));
                }
                if l.stage_slot.overlaps_strictly(l.ribbon_scroll_bar) {
                    return Err(format!("stage_slot overlaps ribbon_scroll_bar: {:?} vs {:?}", l.stage_slot, l.ribbon_scroll_bar));
                }
                if l.top_bar.overlaps_strictly(l.ribbon_scroll_bar) {
                    return Err(format!("top_bar overlaps ribbon_scroll_bar: {:?} vs {:?}", l.top_bar, l.ribbon_scroll_bar));
                }
                if l.shows_right_drawer && l.stage_slot.overlaps_strictly(l.right_drawer) {
                    return Err(format!("stage_slot overlaps right_drawer: {:?} vs {:?}", l.stage_slot, l.right_drawer));
                }
            }
            // Exact AppKit <-> Quartz top-down symmetry for finite valid screens
            if vis.is_finite() && vis.width > 0.0 && vis.height > 0.0 && vis.x.abs() < 1e6 && vis.y.abs() < 1e6 {
                let main_h = 1440.0;
                let ak = StageLayout::compute(*vis, *has_drawer);
                let q_vis = StageLayout::appkit_to_quartz(*vis, main_h);
                let td = StageLayout::compute_top_down(q_vis, *has_drawer);
                let flipped_slot = StageLayout::appkit_to_quartz(ak.stage_slot, main_h);
                if ak.stage_slot.height == 0.0 && td.stage_slot.height == 0.0 {
                    // On ultra-short degenerate screens (< 184pt), both collapse slot height to 0.
                    if (flipped_slot.width - td.stage_slot.width).abs() > 1e-6 {
                        return Err(format!("AppKit/TopDown slot width mismatch: {:?} vs {:?}", flipped_slot, td.stage_slot));
                    }
                } else if (flipped_slot.x - td.stage_slot.x).abs() > 1e-6
                    || (flipped_slot.y - td.stage_slot.y).abs() > 1e-6
                    || (flipped_slot.width - td.stage_slot.width).abs() > 1e-6
                    || (flipped_slot.height - td.stage_slot.height).abs() > 1e-6
                {
                    return Err(format!("AppKit/TopDown symmetry mismatch: {:?} vs {:?}", flipped_slot, td.stage_slot));
                }
            }
            Ok(())
        },
    );
}

/// PROP-BUG-002b: Strict equal-width zero-overlap column tiling + NaN rejection.
#[test]
fn prop_bug_002_ribbon_columns_strict_equal_width_zero_overlap() {
    check_property(
        "PROP-BUG-002 ribbon columns strict equal-width & zero-overlap",
        1000,
        0xB002_1,
        |rng| {
            let slot = if rng.gen_range_usize(0, 6) == 0 {
                gen_adversarial_rect(rng)
            } else {
                Rect::new(
                    rng.gen_f64_range(-2000.0, 2000.0),
                    rng.gen_f64_range(-1000.0, 1000.0),
                    rng.gen_f64_range(0.0, 3840.0),
                    rng.gen_f64_range(0.0, 2160.0),
                )
            };
            let n = rng.gen_range_usize(0, 6);
            let mut mins = Vec::with_capacity(n);
            for _ in 0..n {
                mins.push(if rng.gen_range_usize(0, 10) == 0 {
                    rng.gen_adversarial_f64(0.0, 900.0)
                } else {
                    rng.gen_f64_range(0.0, 900.0)
                });
            }
            (slot, mins)
        },
        |(slot, mins)| {
            shrink_vec(mins, |&x| shrink_f64(x))
                .into_iter()
                .map(|m| (*slot, m))
                .collect()
        },
        |(slot, mins)| {
            let any_non_finite_min = mins.iter().any(|w| !w.is_finite());
            let res = StageLayout::fit_ribbon_columns_zero_overlap(
                *slot,
                mins,
                StageLayout::MIN_RIBBON_COLUMN_WIDTH,
            );
            if !mins.is_empty() && (any_non_finite_min || !slot.is_finite() || slot.width <= 0.0 || slot.height < 0.0) {
                if res.is_some() {
                    return Err(format!("expected None on invalid input, got {:?}", res));
                }
                return Ok(());
            }
            if let Some(cols) = res {
                if cols.len() != mins.len() {
                    return Err("column count mismatch".to_string());
                }
                for pair in cols.windows(2) {
                    if pair[0].width != pair[1].width {
                        return Err(format!("unequal column widths: {} vs {}", pair[0].width, pair[1].width));
                    }
                    if pair[1].min_x() - pair[0].max_x() < StageLayout::COLUMN_GAP {
                        return Err(format!(
                            "inter-column gutter < COLUMN_GAP (6pt): {:?} and {:?}",
                            pair[0], pair[1]
                        ));
                    }
                }
                if cols.len() >= 2 {
                    for (col, &mw) in cols.iter().zip(mins.iter()) {
                        let req = mw.max(0.0).ceil().max(StageLayout::MIN_RIBBON_COLUMN_WIDTH);
                        if col.width < req {
                            return Err(format!("col width {} < required {}", col.width, req));
                        }
                    }
                }
                if let (Some(first), Some(last)) = (cols.first(), cols.last()) {
                    if first.min_x() < slot.min_x() || last.max_x() > slot.max_x() + 1e-9 {
                        return Err(format!("columns escape slot {:?}: {:?}", slot, cols));
                    }
                }
            }
            Ok(())
        },
    );
}

/// PROP-BUG-002c: `clamp_popup_rect` containment, standardization, and idempotence.
#[test]
fn prop_bug_002_popup_clamp_idempotence_and_containment() {
    check_property(
        "PROP-BUG-002 clamp_popup_rect containment & idempotence",
        1000,
        0xB002_2,
        |rng| {
            let stage = Rect::new(
                rng.gen_f64_range(-2000.0, 2000.0),
                rng.gen_f64_range(-1000.0, 1000.0),
                rng.gen_f64_range(400.0, 3000.0),
                rng.gen_f64_range(300.0, 2000.0),
            );
            let safe = Rect::new(
                stage.x + 12.0,
                stage.y + 114.0,
                (stage.width - 24.0).max(1.0),
                (stage.height - 172.0).max(1.0),
            );
            let rect = gen_adversarial_rect(rng);
            (rect, safe, stage)
        },
        |&(r, s, st)| {
            shrink_f64(r.width)
                .into_iter()
                .map(|w| (Rect::new(r.x, r.y, w, r.height), s, st))
                .collect()
        },
        |&(rect, safe, stage)| {
            let c1 = StageLayout::clamp_popup_rect(rect, safe, stage);
            if !c1.is_finite() || c1.width < 0.0 || c1.height < 0.0 {
                return Err(format!("non-standardized output: {:?}", c1));
            }
            if rect.is_finite() {
                if c1.min_x() < safe.min_x() - 1e-9
                    || c1.max_x() > safe.max_x() + 1e-9
                    || c1.min_y() < safe.min_y() - 1e-9
                    || c1.max_y() > safe.max_y() + 1e-9
                {
                    return Err(format!("clamped rect {:?} escapes safe {:?}", c1, safe));
                }
            }
            let c2 = StageLayout::clamp_popup_rect(c1, safe, stage);
            if c1 != c2 {
                return Err(format!("clamp not idempotent: {:?} -> {:?}", c1, c2));
            }
            Ok(())
        },
    );
}

/// PROP-BUG-003 & PROP-BUG-004: RibbonStrip reorder zero-bounce, pinned-order alignment,
/// multiset preservation, viewport invariants, and `offset_for_fraction` NaN/monotonicity safety.
#[test]
fn prop_bug_003_004_ribbon_reorder_viewport_and_fraction() {
    check_property(
        "PROP-BUG-003 RibbonStrip reorder alignment & zero-bounce",
        1000,
        0xB003,
        |rng| {
            let n = rng.gen_range_usize(0, 12);
            let pool: Vec<String> = (0..n).map(|i| format!("w{}", i)).collect();
            let mut all_ids = pool.clone();
            // Shuffle all_ids and maybe duplicate an item
            for i in (1..all_ids.len()).rev() {
                let j = rng.gen_range_usize(0, i + 1);
                all_ids.swap(i, j);
            }
            let pin_cnt = rng.gen_range_usize(0, n + 3);
            let mut pinned = Vec::with_capacity(pin_cnt);
            for _ in 0..pin_cnt {
                if rng.gen_range_usize(0, 4) == 0 {
                    pinned.push(format!("offline-{}", rng.gen_range_usize(0, 3)));
                } else if !pool.is_empty() {
                    pinned.push(pool[rng.gen_range_usize(0, pool.len())].clone());
                }
            }
            let from_id = if !pool.is_empty() && rng.gen_range_usize(0, 8) != 0 {
                pool[rng.gen_range_usize(0, pool.len())].clone()
            } else {
                "missing".to_string()
            };
            let to_idx = rng.gen_range_i64(-5, (n as i64) + 5) as isize;
            (all_ids, pinned, from_id, to_idx)
        },
        |(all, pins, from, to)| {
            shrink_vec(all, |s| vec![s.clone()])
                .into_iter()
                .map(|a| (a, pins.clone(), from.clone(), *to))
                .collect()
        },
        |(all, pins, from, to)| {
            let vp_before = RibbonStrip::viewport(all, pins, 3, 0);
            let r_raw = RibbonStrip::reorder(all, pins, from, *to);
            let r_norm = RibbonStrip::reorder(&vp_before.ordered_ids, pins, from, *to);
            // BUG-003: reorder(all, pins) MUST align identically with reorder(vp.ordered_ids, pins)!
            if r_raw != r_norm {
                return Err(format!("BUG-003 reorder mismatch: raw={:?} vs norm={:?}", r_raw, r_norm));
            }
            // Multiset preservation
            let s_before: HashSet<&str> = all.iter().map(|s| s.as_str()).collect();
            let s_after: HashSet<&str> = r_raw.base_order_ids.iter().map(|s| s.as_str()).collect();
            if s_before != s_after || r_raw.base_order_ids.len() != s_before.len() {
                return Err("multiset/uniqueness violated after reorder".to_string());
            }
            // Zero snap-back for EVERY cap in 1..=4
            for cap in 1..=4 {
                let vp = RibbonStrip::viewport(&r_raw.base_order_ids, &r_raw.pinned_ids, cap, 0);
                if vp.ordered_ids != r_raw.base_order_ids {
                    return Err(format!("snap-back at cap={}: {:?} != {:?}", cap, vp.ordered_ids, r_raw.base_order_ids));
                }
                if vp.ordered_ids.len() > cap && vp.free_slots < 1 {
                    return Err("locked ribbon: free_slots < 1".to_string());
                }
                if vp.visible_ids.len() != vp.ordered_ids.len().min(cap) {
                    return Err("visible_ids length invariant violated".to_string());
                }
            }
            Ok(())
        },
    );

    // PROP-BUG-004: offset_for_fraction NaN/Inf safety & monotonicity
    check_property(
        "PROP-BUG-004 offset_for_fraction NaN safety & monotonicity",
        800,
        0xB004,
        |rng| {
            let total = rng.gen_range_usize(0, 100);
            let cap = rng.gen_range_usize(0, 10);
            let f1 = rng.gen_adversarial_f64(-2.0, 2.0);
            let f2 = rng.gen_f64_range(0.0, 1.0);
            (total, cap, f1, f2)
        },
        |_| vec![],
        |&(total, cap, f1, f2)| {
            let max_off = total.saturating_sub(cap.max(1));
            let o1 = RibbonStrip::offset_for_fraction(f1, total, cap);
            if !f1.is_finite() && o1 != 0 {
                return Err(format!("non-finite fraction {} returned {}", f1, o1));
            }
            if o1 > max_off {
                return Err(format!("offset {} > max_off {}", o1, max_off));
            }
            let a = f2.min(1.0 - f2);
            let b = f2.max(1.0 - f2);
            if RibbonStrip::offset_for_fraction(a, total, cap) > RibbonStrip::offset_for_fraction(b, total, cap) {
                return Err("offset_for_fraction not monotonic".to_string());
            }
            Ok(())
        },
    );
}

/// PROP-RIBBON-FIT: `fit_viewport` ALWAYS returns equal-width zero-overlap rects matching `visible_ids.len()`.
#[test]
fn prop_ribbon_fit_viewport_zero_overlap() {
    check_property(
        "PROP-RIBBON-FIT fit_viewport zero-overlap & anchor visibility",
        500,
        0xB004_1,
        |rng| {
            let n = rng.gen_range_usize(1, 15);
            let all: Vec<String> = (0..n).map(|i| format!("app{}", i)).collect();
            let pin_n = rng.gen_range_usize(0, n.min(4) + 1);
            let pins = all[..pin_n].to_vec();
            let desired = rng.gen_range_usize(1, 5);
            let offset = rng.gen_range_usize(0, n + 2);
            let slot = Rect::new(0.0, 0.0, rng.gen_f64_range(300.0, 2560.0), 800.0);
            let mins: Vec<f64> = (0..n).map(|_| rng.gen_f64_range(0.0, 860.0)).collect();
            let anchor = all[rng.gen_range_usize(0, n)].clone();
            (all, pins, desired, offset, slot, mins, anchor)
        },
        |_| vec![],
        |(all, pins, desired, offset, slot, mins, anchor)| {
            let fitted = RibbonStrip::fit_viewport(all, pins, *desired, None, *offset, Some(anchor), *slot, |id| {
                let idx = id.strip_prefix("app").and_then(|s| s.parse::<usize>().ok()).unwrap_or(0);
                mins.get(idx).copied().unwrap_or(0.0)
            });
            if fitted.rects.len() != fitted.viewport.visible_ids.len() {
                return Err("rects count != visible_ids count".to_string());
            }
            for pair in fitted.rects.windows(2) {
                if pair[0].width != pair[1].width {
                    return Err("fit_viewport produced unequal widths".to_string());
                }
                if pair[1].min_x() < pair[0].max_x() {
                    return Err("fit_viewport produced overlapping rects".to_string());
                }
            }
            Ok(())
        },
    );
}

/// PROP-BUG-005 & PROP-BUG-006: EntityMerger always outputs strictly unique IDs,
/// never collides WeCom/DevTools with WeChat, and is deterministic.
#[test]
fn prop_bug_005_006_entity_merger_uniqueness_and_no_collision() {
    check_property(
        "PROP-BUG-005/006 EntityMerger unique IDs & WeCom isolation",
        500,
        0xB005,
        |rng| {
            let bundles = [
                BundleId::WECHAT,
                "com.tencent.WeWorkMac",
                "com.tencent.wechat.devtools",
                BundleId::CHROME,
                BundleId::CLAUDE,
                BundleId::MAC_STAGE,
                "com.apple.Terminal",
                "  ..weird..Bundle!! ",
            ];
            let names = ["微信", "企业微信", "微信开发者工具", "Chrome", "Claude", "MacStage", "终端", "App"];
            let app_cnt = rng.gen_range_usize(1, 10);
            let mut apps = Vec::with_capacity(app_cnt);
            for i in 0..app_cnt {
                let bi = rng.gen_range_usize(0, bundles.len());
                let wcnt = rng.gen_range_usize(0, 5);
                let mut wins = Vec::with_capacity(wcnt);
                for _ in 0..wcnt {
                    // Intentionally allow duplicate window_ids to stress BUG-006!
                    wins.push(AppWindowInfo {
                        window_id: rng.gen_range_usize(1, 4) as u64,
                        title: rng.gen_unicode_string(16),
                        bounds: Rect::new(0.0, 0.0, 800.0, 600.0),
                    });
                }
                apps.push(RunningApp {
                    pid: (i as u32) + 10,
                    name: names[bi].to_string(),
                    bundle_id: bundles[bi].to_string(),
                    app_path: format!("/Applications/{}.app", i),
                    is_active: rng.next_bool(),
                    window_count: wins.len(),
                    primary_window_id: wins.first().map(|w| w.window_id),
                    window_title: wins.first().map(|w| w.title.clone()).unwrap_or_default(),
                    bounds: None,
                    windows: Some(wins),
                });
            }
            let agents = vec![DiscoveredAgent {
                id: EntityId::CLAUDE.to_string(),
                name: "Claude".to_string(),
                bundle_id: BundleId::CLAUDE.to_string(),
                app_path: None,
                mode_label: "Desktop".to_string(),
                cwd: None,
                cli_command: None,
                source: "test".to_string(),
                running: rng.next_bool(),
            }];
            let msgs: Vec<StoredMessage> = (0..rng.gen_range_usize(0, 15))
                .map(|i| StoredMessage {
                    id: format!("m{}", i),
                    entity_id: if i % 2 == 0 { EntityId::CLAUDE.to_string() } else { EntityId::WECHAT.to_string() },
                    sub_id: String::new(),
                    role: "assistant".to_string(),
                    author: "bot".to_string(),
                    text: rng.gen_unicode_string(60),
                    time_label: String::new(),
                    status: if i % 3 == 0 { "streaming".to_string() } else { "final".to_string() },
                    progress: None,
                    attachments: None,
                    created_at: i as f64,
                })
                .collect();
            MergeInput {
                agents,
                running_apps: apps,
                messages: msgs,
                running_agent_ids: HashSet::new(),
                window_aliases: HashMap::new(),
                last_active_at_by_id: HashMap::new(),
                project_root: "/tmp".to_string(),
                now: rng.gen_adversarial_f64(0.0, 1e9),
            }
        },
        |_| vec![],
        |input| {
            let out1 = EntityMerger::merge(input);
            let out2 = EntityMerger::merge(input);
            if out1 != out2 {
                return Err("EntityMerger::merge is not deterministic".to_string());
            }
            let mut seen = HashSet::new();
            for e in &out1.entities {
                if e.bundle_id == BundleId::MAC_STAGE {
                    return Err("MacStage leaked into merged entities".to_string());
                }
                if !seen.insert(e.id.as_str()) {
                    return Err(format!("BUG-006 duplicate entity ID emitted: {}", e.id));
                }
                if e.bundle_id == "com.tencent.WeWorkMac" && e.base_id == EntityId::WECHAT {
                    return Err("BUG-005 WeCom collided with WeChat".to_string());
                }
                if e.bundle_id == "com.tencent.wechat.devtools" && e.base_id == EntityId::WECHAT {
                    return Err("BUG-005 WeChat DevTools collided with WeChat".to_string());
                }
            }
            Ok(())
        },
    );
}

/// PROP-BUG-007 & PROP-BUG-016: Chunk-boundary invariance for UTF-8 JSONL streams +
/// oversized-line discard never leaks broken tail fragments.
#[test]
fn prop_bug_007_016_incremental_jsonl_equivalence_and_oversized_guard() {
    check_property(
        "PROP-BUG-007/016 incremental JSONL chunk invariance & oversized line discard",
        500,
        0xB007,
        |rng| {
            let line_cnt = rng.gen_range_usize(1, 14);
            let max_partial = 64usize;
            let mut stream = Vec::new();
            let mut expected_valid = Vec::new();
            for i in 0..line_cnt {
                if rng.gen_range_usize(0, 6) == 0 {
                    // Oversized line (> max_partial) — must be cleanly discarded across chunks!
                    let huge = format!("{{\"huge\":\"{}\"}}", "🚀".repeat(25));
                    assert!(huge.len() > max_partial);
                    stream.extend_from_slice(huge.as_bytes());
                    stream.extend_from_slice(if rng.next_bool() { b"\r\n" } else { b"\n" });
                } else {
                    let row = format!("{{\"i\":{},\"t\":\"{}\"}}", i, rng.gen_unicode_string(8));
                    let clean = row.replace('\r', "").replace('\n', "");
                    if clean.len() <= max_partial {
                        expected_valid.push(clean.clone());
                        stream.extend_from_slice(clean.as_bytes());
                        stream.extend_from_slice(if rng.next_bool() { b"\r\n" } else { b"\n" });
                    }
                }
            }
            // Random chunk cut points (can slice right through 4-byte emoji UTF-8!)
            let mut cuts = Vec::new();
            let mut pos = 0;
            while pos < stream.len() {
                let step = rng.gen_range_usize(1, 23);
                pos = (pos + step).min(stream.len());
                cuts.push(pos);
            }
            (stream, cuts, expected_valid, max_partial)
        },
        |_| vec![],
        |(stream, cuts, expected_valid, max_partial)| {
            let mut partial: Vec<u8> = Vec::new();
            let mut discarding = false;
            let mut emitted: Vec<String> = Vec::new();
            let mut prev = 0;
            for &cut in cuts {
                let chunk = &stream[prev..cut];
                let (lines, next_partial) = TranscriptIncremental::split_complete_jsonl_lines_stateful(
                    &partial,
                    chunk,
                    false,
                    *max_partial,
                    &mut discarding,
                );
                if next_partial.len() > *max_partial {
                    return Err("partial buffer exceeded max_partial_bytes".to_string());
                }
                emitted.extend(lines);
                partial = next_partial;
                prev = cut;
            }
            // Every valid line <= max_partial MUST appear intact; ZERO corrupted tails of oversized lines!
            for line in &emitted {
                if !line.starts_with('{') || !line.ends_with('}') {
                    return Err(format!("BUG-007 corrupted fragment leaked: {:?}", line));
                }
            }
            for exp in expected_valid {
                if !emitted.contains(exp) {
                    return Err(format!("missing expected valid line {:?} in {:?}", exp, emitted));
                }
            }
            // Also fuzz FileTailReader::decode_tail_text on raw arbitrary bytes
            let _ = FileTailReader::decode_tail_text(stream, true);
            Ok(())
        },
    );
}

/// PROP-BUG-009..013: Quota bounds, NaN/Inf/extreme timestamp safety, shortReset exact-hour
/// invariant, case-colliding activeUsersByProvider, and QuotaMerger idempotence.
#[test]
fn prop_bug_009_to_013_quota_invariants() {
    check_property(
        "PROP-BUG-009/011/012/013 Quota bounds, shortReset & ISO8601 safety",
        800,
        0xB009,
        |rng| {
            let used = rng.gen_adversarial_f64(-200.0, 200.0);
            let now = rng.gen_adversarial_f64(0.0, 2e9);
            let secs = rng.gen_range_i64(-100, 10 * 86_400);
            let raw_ts = rng.gen_unicode_string(30);
            (used, now, secs, raw_ts)
        },
        |_| vec![],
        |(used, now, secs, raw_ts)| {
            let w = QuotaWindowInfo::new("id", "5 小时", None, *used, None, Some(*now + (*secs as f64)), None);
            if !w.used_percent.is_finite() || !(0.0..=100.0).contains(&w.used_percent) {
                return Err(format!("used_percent out of bounds: {}", w.used_percent));
            }
            let rem = w.remaining_percent();
            if !rem.is_finite() || !(0.0..=100.0).contains(&rem) || ((w.used_percent + rem) - 100.0).abs() > 1e-9 {
                return Err(format!("remaining_percent invariant broken: used={} rem={}", w.used_percent, rem));
            }
            // BUG-011: exact hour (e.g. 3600s, 7200s) MUST NOT emit "Xh1m"
            let base = 1_700_000_000.0;
            let sr = QuotaFormat::short_reset(Some(base + (*secs as f64)), base);
            if *secs <= 0 {
                if sr.is_some() {
                    return Err(format!("expected None for secs={}, got {:?}", secs, sr));
                }
            } else if *secs >= 3600 && *secs < 86_400 && (*secs % 3600) < 60 {
                let expected = format!("{}h", *secs / 3600);
                if sr.as_deref() != Some(&expected) {
                    return Err(format!("BUG-011 secs={} got {:?}, expected {}", secs, sr, expected));
                }
            }
            // Never panics on adversarial strings or extreme timestamps
            let _ = QuotaParser::parse_iso8601_timestamp(raw_ts);
            let _ = QuotaFormat::reset_text(Some(*now), 1_700_000_000.0);
            let _ = QuotaFormat::age_text(Some(*now), 1_700_000_000.0);
            let _ = QuotaFormat::age_short(Some(*now), 1_700_000_000.0);
            Ok(())
        },
    );

    // PROP-BUG-010 & PROP-BUG-013: QuotaMerger case-colliding keys, determinism, and idempotence
    check_property(
        "PROP-BUG-010/013 QuotaMerger case-collision safety & idempotence",
        300,
        0xB010,
        |rng| {
            let n = rng.gen_range_usize(0, 8);
            let providers = ["claude", "codex", "antigravity", "workbuddy"];
            let mut direct = Vec::new();
            let mut magpie = Vec::new();
            for i in 0..n {
                let p = providers[rng.gen_range_usize(0, providers.len())];
                let u = format!("u{}@example.com", rng.gen_range_usize(0, 3));
                let ts = Some(1_700_000_000.0 + (rng.gen_range_usize(0, 5) as f64) * 100.0);
                let acc = QuotaAccountInfo {
                    id: format!("acc-{}", i),
                    provider: p.to_string(),
                    name: p.to_string(),
                    user: u,
                    plan: if rng.next_bool() { Some("pro".to_string()) } else { Some("订阅".to_string()) },
                    updated_at: ts,
                    windows: vec![QuotaWindowInfo::new(format!("w{}", i), "5 小时", None, rng.gen_f64_range(0.0, 100.0), None, None, None)],
                    balance: None,
                    source: if i % 2 == 0 { "本地".to_string() } else { "Magpie".to_string() },
                    is_active_account: rng.next_bool(),
                    ..Default::default()
                };
                if i % 2 == 0 { direct.push(acc); } else { magpie.push(acc); }
            }
            let mut active = HashMap::new();
            active.insert("Claude".to_string(), "u0@example.com".to_string());
            active.insert("claude".to_string(), "u0@example.com".to_string());
            (direct, magpie, active)
        },
        |_| vec![],
        |(direct, magpie, active)| {
            let m1 = QuotaMerger::merge(direct, magpie, active);
            let m2 = QuotaMerger::merge(&m1, &[], active);
            if m1 != m2 {
                return Err(format!("QuotaMerger not idempotent: {:?} vs {:?}", m1, m2));
            }
            // Reversing inputs with same keys still produces deterministic sorted output
            let m1_again = QuotaMerger::merge(direct, magpie, active);
            if m1 != m1_again {
                return Err("QuotaMerger non-deterministic".to_string());
            }
            Ok(())
        },
    );

    // Unsorted Antigravity checkpoints always select max atMs (`BUG-012`)
    let sample_bytes = br#"[{"id":"u@e.com::gemini-5h","lastAt":1000,"checkpoints":[{"atMs":3000,"fraction":0.8},{"atMs":1000,"fraction":0.1},{"atMs":2000,"fraction":0.4}]}]"#;
    let parsed = LocalQuotaParser::parse_antigravity_samples(sample_bytes, &HashMap::new());
    assert_eq!(parsed[0].windows[0].remaining_percent().round() as i64, 80);
}

/// PROP-BUG-015: AgentActivityFeed emits strictly unique IDs even on rapid sub-second bursts,
/// never produces `.thinking` when `session_updated_at <= 0` or future clock skew, and enforces `MAX_EVENTS`.
#[test]
fn prop_bug_015_agent_feed_unique_ids_and_bounds() {
    check_property(
        "PROP-BUG-015 AgentActivityFeed unique IDs & thinking guard",
        400,
        0xB015,
        |rng| {
            let rounds = rng.gen_range_usize(2, 12);
            let mut seq = Vec::with_capacity(rounds);
            let mut t = 100.0;
            for _ in 0..rounds {
                // Sub-second steps intentionally trigger same-second timestamp bursts!
                t += rng.gen_f64_range(0.0, 0.4);
                let sigs = vec![
                    AgentSignal {
                        id: "claude".to_string(),
                        name: "Claude".to_string(),
                        is_streaming: rng.next_bool(),
                        unread_count: rng.gen_range_usize(0, 10),
                        last_turn_id: Some(format!("t{}", rng.gen_range_usize(0, 6))),
                        last_turn_role: Some(if rng.next_bool() { "assistant" } else { "user" }.to_string()),
                        last_assistant_preview: "ok".to_string(),
                        session_updated_at: if rng.next_bool() { 0.0 } else { t + rng.gen_f64_range(-200.0, 50.0) },
                    },
                ];
                seq.push((t, sigs));
            }
            seq
        },
        |_| vec![],
        |rounds| {
            let mut feed = AgentActivityFeed::new();
            for (now, sigs) in rounds {
                feed.ingest(sigs, *now);
                if feed.events().len() > AgentActivityFeed::MAX_EVENTS {
                    return Err("events exceeded MAX_EVENTS".to_string());
                }
                let mut seen = HashSet::new();
                for ev in feed.events() {
                    if !seen.insert(ev.id.as_str()) {
                        return Err(format!("BUG-015 duplicate event ID: {}", ev.id));
                    }
                }
                let ticker = feed.ticker_items(sigs, *now, 8);
                let mut seen_t = HashSet::new();
                for item in &ticker {
                    if !seen_t.insert(item.id.as_str()) {
                        return Err(format!("duplicate ticker ID: {}", item.id));
                    }
                    if item.kind == AgentFeedKind::Thinking {
                        let s = sigs.iter().find(|s| s.id == item.entity_id).unwrap();
                        if s.session_updated_at <= 0.0 || s.session_updated_at > *now {
                            return Err("BUG-015 false thinking on invalid session_updated_at".to_string());
                        }
                    }
                }
            }
            Ok(())
        },
    );
}

/// PROP-BUG-017 & PROP-BUG-021: State-machine model checking of WindowJournal across
/// arbitrary interleaved sequences of `{borrow, reborrow, stale_return, return, restore_all}`.
#[test]
fn prop_bug_017_021_window_journal_state_machine() {
    #[derive(Debug, Clone)]
    enum Op {
        Borrow { id: usize, x: f64 },
        BumpGen,
        StaleReturn { id: usize, gen_offset: u64 },
        Return { id: usize },
        RestoreAll,
    }

    check_property(
        "PROP-BUG-017 WindowJournal borrow-once & generation safety",
        600,
        0xB017,
        |rng| {
            let len = rng.gen_range_usize(1, 35);
            let mut ops = Vec::with_capacity(len);
            for _ in 0..len {
                let op = match rng.gen_range_usize(0, 6) {
                    0 | 1 => Op::Borrow {
                        id: rng.gen_range_usize(0, 5),
                        x: rng.gen_f64_range(10.0, 2000.0),
                    },
                    2 => Op::BumpGen,
                    3 => Op::StaleReturn {
                        id: rng.gen_range_usize(0, 5),
                        gen_offset: rng.gen_range_usize(1, 4) as u64,
                    },
                    4 => Op::Return {
                        id: rng.gen_range_usize(0, 5),
                    },
                    _ => Op::RestoreAll,
                };
                ops.push(op);
            }
            ops
        },
        |ops| shrink_vec(ops, |o| vec![o.clone()]),
        |ops| {
            let mut journal = WindowJournal::new();
            let mut model_orig_x: HashMap<String, f64> = HashMap::new();
            let mut model_gen: HashMap<String, u64> = HashMap::new();

            for op in ops {
                match op {
                    Op::Borrow { id, x } => {
                        let eid = format!("e{}", id);
                        let entry = JournalEntry {
                            entity_id: eid.clone(),
                            pid: 100 + (*id as u32),
                            process_started_at: None,
                            bundle_id: Some(format!("com.test.app{}", id)),
                            window_handle: Some(*id as u64),
                            window_title: "Win".to_string(),
                            x: *x,
                            y: 50.0,
                            width: 800.0,
                            height: 600.0,
                            dpi_scale: Some(1.0),
                            was_maximized: Some(false),
                            was_minimized: Some(false),
                        };
                        let inserted = journal.record_borrow(entry);
                        model_gen.insert(eid.clone(), journal.current_generation());
                        let expected_insert = !model_orig_x.contains_key(&eid);
                        if inserted != expected_insert {
                            return Err("borrow-once return mismatch".to_string());
                        }
                        model_orig_x.entry(eid.clone()).or_insert(*x);
                        if journal.get(&eid).map(|e| e.x) != model_orig_x.get(&eid).copied() {
                            return Err("original pre-stage geometry was overwritten!".to_string());
                        }
                    }
                    Op::BumpGen => {
                        journal.bump_generation();
                    }
                    Op::StaleReturn { id, gen_offset } => {
                        let eid = format!("e{}", id);
                        let stale_gen = journal.current_generation().saturating_sub(*gen_offset);
                        let res = journal.mark_returned_if_generation(&eid, stale_gen);
                        let rec_gen = model_gen.get(&eid).copied();
                        if let Some(rg) = rec_gen {
                            if rg > stale_gen {
                                if res.is_some() {
                                    return Err("stale generation erroneously cleared re-borrowed journal!".to_string());
                                }
                            } else {
                                if res.is_none() {
                                    return Err("valid generation failed to clear journal".to_string());
                                }
                                model_orig_x.remove(&eid);
                                model_gen.remove(&eid);
                            }
                        }
                    }
                    Op::Return { id } => {
                        let eid = format!("e{}", id);
                        let res = journal.mark_returned(&eid);
                        let exp = model_orig_x.remove(&eid);
                        model_gen.remove(&eid);
                        if res.map(|e| e.x) != exp {
                            return Err("return mismatch".to_string());
                        }
                    }
                    Op::RestoreAll => {
                        let all = journal.take_all_for_restore();
                        if all.len() != model_orig_x.len() {
                            return Err("restore_all count mismatch".to_string());
                        }
                        for e in all {
                            if model_orig_x.get(&e.entity_id) != Some(&e.x) {
                                return Err("restored bounds differ from original pre-stage bounds".to_string());
                            }
                        }
                        model_orig_x.clear();
                        model_gen.clear();
                        // Idempotence: second call must return empty
                        if !journal.take_all_for_restore().is_empty() {
                            return Err("take_all_for_restore not idempotent".to_string());
                        }
                    }
                }
            }
            Ok(())
        },
    );

    // PROP-BUG-021: PID-recycling restore guard
    assert!(!WindowJournal::should_allow_restore(Some("com.tencent.xinWeChat"), None));
    assert!(!WindowJournal::should_allow_restore(Some("com.tencent.xinWeChat"), Some("com.apple.Terminal")));
    assert!(WindowJournal::should_allow_restore(Some("com.tencent.xinWeChat"), Some("COM.TENCENT.XINWECHAT")));
    assert!(WindowJournal::should_allow_restore(None, None));
}

/// PROP-DWM-DPI & PROP-BUG-018/019 & PROP-CROP & PROP-LEARNER & PROP-FFI:
/// Verifies Windows DWM border bijection, DPI roundtrip, frame write order, backdrop anchor,
/// CropRoi idempotence, MinWidthLearner bounds, and panic-free FFI under adversarial inputs.
#[test]
fn prop_dwm_dpi_aux_helpers_and_ffi_safety() {
    check_property(
        "PROP-DWM-DPI bijection & CropRoi/Learner/FFI safety",
        600,
        0xD001,
        |rng| {
            let vis = Rect::new(
                rng.gen_f64_range(-3840.0, 3840.0),
                rng.gen_f64_range(-2160.0, 2160.0),
                rng.gen_f64_range(100.0, 2560.0),
                rng.gen_f64_range(100.0, 1440.0),
            );
            let insets = DwmBorderInsets {
                left: rng.gen_f64_range(0.0, 24.0).floor(),
                top: rng.gen_f64_range(0.0, 12.0).floor(),
                right: rng.gen_f64_range(0.0, 24.0).floor(),
                bottom: rng.gen_f64_range(0.0, 24.0).floor(),
            };
            let dpi = [1.0, 1.25, 1.5, 1.75, 2.0, 2.5][rng.gen_range_usize(0, 6)];
            let roi = CropRoi {
                x: rng.gen_adversarial_f64(-2.0, 2.0),
                y: rng.gen_adversarial_f64(-2.0, 2.0),
                width: rng.gen_adversarial_f64(-2.0, 2.0),
                height: rng.gen_adversarial_f64(-2.0, 2.0),
            };
            let adv_w = rng.gen_adversarial_f64(-100.0, 2500.0);
            (vis, insets, dpi, roi, adv_w)
        },
        |_| vec![],
        |&(vis, insets, dpi, roi, adv_w)| {
            // DWM exact bijection
            let outer = insets.compensate_target(vis);
            let roundtrip = insets.visible_from_outer(outer);
            if (roundtrip.x - vis.x).abs() > 1e-6
                || (roundtrip.y - vis.y).abs() > 1e-6
                || (roundtrip.width - vis.width).abs() > 1e-6
                || (roundtrip.height - vis.height).abs() > 1e-6
            {
                return Err(format!("DWM bijection failed: {:?} -> {:?} -> {:?}", vis, outer, roundtrip));
            }
            let recovered = DwmBorderInsets::from_outer_and_visible(outer, vis);
            if (recovered.left - insets.left).abs() > 1e-9
                || (recovered.top - insets.top).abs() > 1e-9
                || (recovered.right - insets.right).abs() > 1e-9
                || (recovered.bottom - insets.bottom).abs() > 1e-9
            {
                return Err(format!("DWM inset recovery mismatch: {:?} vs {:?}", recovered, insets));
            }
            // Exact equality on integer pixel rects (Win32 RECTs)
            let vis_px = Rect::new(vis.x.floor(), vis.y.floor(), vis.width.floor(), vis.height.floor());
            let outer_px = insets.compensate_target(vis_px);
            if DwmBorderInsets::from_outer_and_visible(outer_px, vis_px) != insets {
                return Err("DWM integer pixel inset recovery mismatch".to_string());
            }

            // DPI scaling roundtrip
            let phys = StageLayout::logical_to_physical(vis, dpi);
            let back = StageLayout::physical_to_logical(phys, dpi);
            if (back.x - vis.x).abs() > 1e-6 || (back.width - vis.width).abs() > 1e-6 {
                return Err("DPI scaling roundtrip drifted".to_string());
            }

            // CropRoi clamp bounds & idempotence
            let c1 = roi.clamped();
            let c2 = c1.clamped();
            if c1 != c2 || c1.width < 0.18 || c1.height < 0.18 || c1.x < 0.0 || c1.y < 0.0
                || c1.x + c1.width > 1.0 + 1e-12 || c1.y + c1.height > 1.0 + 1e-12
            {
                return Err(format!("CropRoi clamp violated: {:?}", c1));
            }

            // MinWidthLearner credibility bounds
            let mut learner = MinWidthLearner::new();
            let accepted = learner.record_verified("e", "b", adv_w, true);
            let expected = adv_w.is_finite()
                && adv_w >= StageLayout::MIN_RIBBON_COLUMN_WIDTH
                && adv_w <= StageLayout::MAX_CREDIBLE_MIN_WIDTH;
            if accepted != expected {
                return Err(format!("MinWidthLearner accepted={} expected={} for {}", accepted, expected, adv_w));
            }

            // FFI adversarial calls never panic
            let ms_vis: ffi::MsRect = vis.into();
            let ms_ins: ffi::MsDwmInsets = insets.into();
            let ffi_outer = ffi::ms_dwm_compensate_target(ms_vis, ms_ins);
            let ffi_back = ffi::ms_dwm_visible_from_outer(ffi_outer, ms_ins);
            if (ffi_back.width - ms_vis.width).abs() > 1e-6 {
                return Err("FFI DWM roundtrip mismatch".to_string());
            }
            Ok(())
        },
    );

    // BUG-018 & BUG-019 invariants
    assert!(StageLayout::should_write_size_first(true, true));
    assert!(StageLayout::should_write_size_first(true, false));
    assert!(!StageLayout::should_write_size_first(false, true));
    assert!(StageLayout::should_write_size_first(false, false));

    // Backdrop anchor MUST pick the lowest (largest z-index) window so main window is never behind backdrop
    assert_eq!(StageLayout::lowest_backdrop_anchor(Some((100, 5)), Some((200, 1))), Some(100));
    assert_eq!(StageLayout::lowest_backdrop_anchor(Some((100, 2)), Some((200, 7))), Some(200));

    // Display resolution invariant: always returns Some(id) present in `available` when non-empty
    let d1 = DisplayDescriptor::new(1, "A", "A", "hw1", 1440, 900, true);
    let d2 = DisplayDescriptor::new(2, "B", "B", "hw2", 2560, 1440, false);
    assert_eq!(StageLayout::resolve_stage_display_id(&[d1, d2], "hw:missing", "none", Some(999), Some(888), Some(777)), Some(1));

    // FFI null pointer & corrupt JSON safety
    unsafe {
        ffi::ms_string_free(std::ptr::null_mut());
        assert!(ffi::ms_stable_hash_hex(std::ptr::null()).is_null());
        assert!(ffi::ms_parse_iso8601(std::ptr::null()).is_nan());
        let bad = CString::new("{invalid json").unwrap();
        assert!(ffi::ms_entity_merge_json(bad.as_ptr()).is_null());
        assert!(ffi::ms_ribbon_reorder_json(bad.as_ptr()).is_null());
        assert!(ffi::ms_focus_rail_order_json(bad.as_ptr()).is_null());
        let p = ffi::ms_quota_parse_magpie_json(std::ptr::null(), 0);
        assert!(!p.is_null());
        ffi::ms_string_free(p);
    }
    let _ = Point::new(0.0, 0.0).sanitized();
}

/// Explicit machine-checked Z3 counterexample witnesses from `@prover` (`formal/verify_invariants.py`, #22).
#[test]
fn prop_prover_z3_counterexample_witnesses_all_fixed() {
    // INV-002d: [NaN, 400.0] must be rejected, and tiny slot ribbon_columns(count: 3) must not yield <=0 width
    let slot = Rect::new(0.0, 0.0, 1300.0, 700.0);
    assert!(StageLayout::ribbon_columns_with_min_widths(slot, &[f64::NAN, 400.0], 10.0, 240.0).is_none());
    assert!(StageLayout::ribbon_columns_with_min_widths(Rect::new(0.0, 0.0, 15.0, 500.0), &[0.0, 0.0, 0.0], 10.0, 1.0).is_none());
    assert!(StageLayout::ribbon_columns(Rect::new(0.0, 0.0, 2.0, 500.0), 3).is_empty());

    // INV-004b: NaN width in popup rect never leaks NaN into clamped output
    let clamped = StageLayout::clamp_popup_rect(
        Rect::new(10.0, 10.0, f64::NAN, 200.0),
        Rect::new(12.0, 156.0, 1416.0, 621.0),
        Rect::new(0.0, 30.0, 1440.0, 870.0),
    );
    assert!(clamped.is_finite());

    // INV-011b: unaligned ordered=["A","B","C"], pinned=["B","A"] reorder must not snap back
    let ordered = vec!["A".to_string(), "B".to_string(), "C".to_string()];
    let pinned = vec!["B".to_string(), "A".to_string()];
    let res = RibbonStrip::reorder(&ordered, &pinned, "A", 0);
    for cap in 1..=3 {
        let vp = RibbonStrip::viewport(&res.base_order_ids, &res.pinned_ids, cap, 0);
        assert_eq!(vp.ordered_ids, res.base_order_ids);
    }

    // INV-013b: offsetForFraction(NaN, 5) == 0 and offsetForFraction(1.0, usize::MAX) does not overflow
    assert_eq!(RibbonStrip::offset_for_fraction_max(f64::NAN, 5), 0);
    assert_eq!(RibbonStrip::offset_for_fraction_max(1.0, usize::MAX), usize::MAX);

    // INV-014: Z3 3-cycle A(1.0,100), B(1.0008,50), C(1.0016,10) is transitive & permutation-invariant
    let mk = |id: &str, last: f64| FocusRailCandidate {
        id: id.to_string(),
        name: "Same".to_string(),
        is_active: false,
        is_streaming: false,
        unread_count: 0,
        is_running: true,
        has_window: true,
        last_active_at: last,
    };
    let a = mk("A", 100.0);
    let b = mk("B", 50.0);
    let c = mk("C", 10.0);
    let mut usage = HashMap::new();
    usage.insert("A".to_string(), FocusUsageStat { score: 1.0000, last: 1000.0 });
    usage.insert("B".to_string(), FocusUsageStat { score: 1.0008, last: 1000.0 });
    usage.insert("C".to_string(), FocusUsageStat { score: 1.0016, last: 1000.0 });
    let o_abc = FocusRailOrder::order(&[a.clone(), b.clone(), c.clone()], &usage, 1000.0);
    let o_bca = FocusRailOrder::order(&[b.clone(), c.clone(), a.clone()], &usage, 1000.0);
    let o_cab = FocusRailOrder::order(&[c, a, b], &usage, 1000.0);
    assert_eq!(o_abc, o_bca);
    assert_eq!(o_bca, o_cab);

    // INV-017/018: multi-window agent with higher-ID window active must NOT stamp lastActiveAt on inactive base window
    let agent = DiscoveredAgent {
        id: EntityId::CLAUDE.to_string(),
        name: "Claude".to_string(),
        bundle_id: BundleId::CLAUDE.to_string(),
        app_path: None,
        mode_label: "Desktop".to_string(),
        cwd: None,
        cli_command: None,
        source: "test".to_string(),
        running: true,
    };
    let app = RunningApp {
        pid: 42,
        name: "Claude".to_string(),
        bundle_id: BundleId::CLAUDE.to_string(),
        app_path: "/Applications/Claude.app".to_string(),
        is_active: true,
        window_count: 2,
        primary_window_id: Some(20),
        window_title: "Popup".to_string(),
        bounds: None,
        windows: Some(vec![
            AppWindowInfo { window_id: 20, title: "Popup".to_string(), bounds: Rect::new(0.0, 0.0, 500.0, 500.0) },
            AppWindowInfo { window_id: 10, title: "Main".to_string(), bounds: Rect::new(0.0, 0.0, 900.0, 700.0) },
        ]),
    };
    let merged = EntityMerger::merge(&MergeInput {
        agents: vec![agent],
        running_apps: vec![app],
        now: 5000.0,
        ..Default::default()
    });
    let base_win = merged.entities.iter().find(|e| e.id == EntityId::CLAUDE).unwrap();
    let front_win = merged.entities.iter().find(|e| e.id == format!("{}#win-20", EntityId::CLAUDE)).unwrap();
    assert!(!base_win.is_active && base_win.last_active_at == 0.0, "inactive lowest-ID agent window must not get stamped");
    assert!(front_win.is_active && front_win.last_active_at == 5000.0);

    // INV-021b: exact boundary "line1\nline2\n" with max_bytes=6 preserves "line2"
    let tmp = std::env::temp_dir().join(format!("macstage-inv021b-{}.txt", std::process::id()));
    std::fs::write(&tmp, b"line1\nline2\n").unwrap();
    let lines = FileTailReader::read_tail_lines(&tmp, 6).unwrap();
    let _ = std::fs::remove_file(&tmp);
    assert_eq!(lines, vec!["line2"]);

    // INV-024/025: normalizedToken idempotence, soleCodexUser preserves balance, and live direct not replaced by expired Magpie
    let tok1 = QuotaMatcher::normalized_token("acme-pass-app");
    let tok2 = QuotaMatcher::normalized_token(&tok1);
    assert_eq!(tok1, tok2);
    assert_eq!(tok1, "acme");

    let codex_direct = QuotaAccountInfo {
        id: "codex-local/active".to_string(),
        provider: "codex".to_string(),
        name: "Codex".to_string(),
        user: String::new(),
        plan: None,
        updated_at: Some(2000.0),
        windows: vec![QuotaWindowInfo::new("w", "5 小时", None, 20.0, None, Some(5000.0), None)],
        balance: Some("$42.00".to_string()),
        source: "Codex 本地".to_string(),
        is_active_account: true,
        ..Default::default()
    };
    let codex_magpie = QuotaAccountInfo {
        id: "codex/me".to_string(),
        provider: "codex".to_string(),
        name: "Codex".to_string(),
        user: "me@example.com".to_string(),
        plan: Some("plus".to_string()),
        updated_at: Some(1000.0),
        windows: vec![QuotaWindowInfo::new("w2", "5 小时", None, 50.0, None, Some(5000.0), None)],
        balance: None,
        source: "Magpie".to_string(),
        is_active_account: false,
        ..Default::default()
    };
    let merged_q = QuotaMerger::merge(&[codex_direct.clone()], &[codex_magpie], &HashMap::new());
    assert_eq!(merged_q.len(), 1);
    assert_eq!(merged_q[0].balance.as_deref(), Some("$42.00"));

    // Live direct (updated at 1000, resets at 5000) vs newer-timestamp EXPIRED Magpie (updated at 1500, resets at 1800, now=2000)
    let expired_magpie = QuotaAccountInfo {
        id: "codex/expired".to_string(),
        provider: "codex".to_string(),
        name: "Codex".to_string(),
        user: "me@example.com".to_string(),
        plan: Some("plus".to_string()),
        updated_at: Some(2500.0),
        windows: vec![QuotaWindowInfo::new("wm", "5 小时", None, 100.0, None, Some(1800.0), None)],
        balance: None,
        source: "Magpie".to_string(),
        is_active_account: true,
        ..Default::default()
    };
    let chosen = QuotaMatcher::select_running_app_account(
        Some("com.openai.codex"),
        "Codex",
        None,
        &[codex_direct],
        &[expired_magpie],
        true,
        2000.0,
    )
    .unwrap();
    assert_eq!(chosen.source, "Codex 本地");

    // #34 & #31 IEEE-754 finite-bounds overflow & ULP-collapse witnesses
    let overflow_slot = Rect::new(-3047.0, -1e308, 3044.0, -1e308);
    assert!(!overflow_slot.is_finite());
    assert!(StageLayout::ribbon_columns(overflow_slot, 3).is_empty());
    assert!(StageLayout::fit_ribbon_columns_zero_overlap(overflow_slot, &[300.0, 300.0], 240.0).is_none());
    let l_ovf = StageLayout::compute(overflow_slot, true);
    assert!(l_ovf.stage_slot.is_finite() && l_ovf.top_bar.is_finite() && l_ovf.ribbon_scroll_bar.is_finite());
    let c_ovf = StageLayout::clamp_popup_rect(
        overflow_slot,
        Rect::new(12.0, 156.0, 1416.0, 621.0),
        Rect::new(0.0, 30.0, 1440.0, 870.0),
    );
    assert!(c_ovf.is_finite() && c_ovf == StageLayout::clamp_popup_rect(c_ovf, Rect::new(12.0, 156.0, 1416.0, 621.0), Rect::new(0.0, 30.0, 1440.0, 870.0)));

    let ulp_collapsed = Rect::new(0.0, 1.25e19, 1197.0, 774.0);
    assert!(!ulp_collapsed.is_valid_finite());
    let l_ulp = StageLayout::compute(ulp_collapsed, true);
    assert!(l_ulp.stage_slot.is_finite() && l_ulp.stage_slot.height == 0.0);
    assert!(!l_ulp.stage_slot.overlaps_strictly(l_ulp.top_bar));
    assert!(!l_ulp.stage_slot.overlaps_strictly(l_ulp.right_drawer));

    let x_ulp = Rect::new(1e308, 0.0, 1416.0, 670.0);
    assert!(StageLayout::ribbon_columns(x_ulp, 3).is_empty());
    assert!(StageLayout::fit_ribbon_columns_zero_overlap(x_ulp, &[300.0, 300.0], 240.0).is_none());

    // INV-026b: unread-only agent does NOT hide its `.started` event
    let mut feed = AgentActivityFeed::new();
    let s0 = AgentSignal {
        id: "a".to_string(),
        name: "A".to_string(),
        is_streaming: false,
        unread_count: 0,
        last_turn_id: None,
        last_turn_role: None,
        last_assistant_preview: String::new(),
        session_updated_at: 0.0,
    };
    let mut s1 = s0.clone();
    s1.is_streaming = true;
    feed.ingest(&[s0.clone()], 10.0);
    feed.ingest(&[s1], 20.0); // emits `.started`
    let mut s_unread_only = s0;
    s_unread_only.unread_count = 1;
    let items = feed.ticker_items(&[s_unread_only], 25.0, 8);
    assert!(items.iter().any(|i| i.kind == AgentFeedKind::Unread));
    assert!(items.iter().any(|i| i.kind == AgentFeedKind::Started));
}

// ===========================================================================
// Round 2 Universal Stranger-App Shrinking PBT Suites (`INV-036..041`, `BUG-051..074`)
// ===========================================================================

fn gen_random_caps(rng: &mut Rng) -> WindowCapabilities {
    let mut c = WindowCapabilities::new();
    c.resizable_w = rng.next_bool();
    c.resizable_h = rng.next_bool();
    if rng.gen_range_usize(0, 3) == 0 {
        c.min_w = Some(rng.gen_adversarial_f64(100.0, 1400.0));
    }
    if rng.gen_range_usize(0, 3) == 0 {
        c.max_w = Some(rng.gen_adversarial_f64(100.0, 2000.0));
    }
    if rng.gen_range_usize(0, 3) == 0 {
        c.min_h = Some(rng.gen_adversarial_f64(100.0, 1200.0));
    }
    if rng.gen_range_usize(0, 3) == 0 {
        c.max_h = Some(rng.gen_adversarial_f64(100.0, 1600.0));
    }
    if rng.gen_range_usize(0, 4) == 0 {
        c.fixed_w = Some(rng.gen_adversarial_f64(150.0, 1200.0));
    }
    if rng.gen_range_usize(0, 4) == 0 {
        c.fixed_h = Some(rng.gen_adversarial_f64(120.0, 1000.0));
    }
    if rng.gen_range_usize(0, 4) == 0 {
        c.aspect_ratio = Some(rng.gen_adversarial_f64(0.25, 4.0));
    }
    if rng.gen_range_usize(0, 4) == 0 {
        c.grid_step_w = Some(rng.gen_f64_range(4.0, 24.0));
        c.grid_base_w = Some(rng.gen_f64_range(0.0, 24.0));
    }
    if rng.gen_range_usize(0, 4) == 0 {
        c.grid_step_h = Some(rng.gen_f64_range(8.0, 32.0));
        c.grid_base_h = Some(rng.gen_f64_range(0.0, 32.0));
    }
    c.settle_tolerance = rng.gen_adversarial_f64(1.0, 32.0);
    c
}

/// INV-036 / PROP-BUG-053: Adaptive slot containment, centering, bitwise idempotence,
/// and zero-overlap automatic column degradation across arbitrary learned capabilities.
#[test]
fn prop_inv_036_universal_adaptive_slot_containment_idempotence_and_degradation() {
    check_property(
        "INV-036 adaptive slot fit containment, idempotence & column degradation",
        1000,
        0x3600,
        |rng| {
            let slot = match rng.gen_range_usize(0, 5) {
                0 => gen_adversarial_rect(rng),
                1 => Rect::new(
                    rng.gen_f64_range(-2000.0, 2000.0),
                    rng.gen_f64_range(-2000.0, 2000.0),
                    rng.gen_f64_range(320.0, 3840.0),
                    rng.gen_f64_range(240.0, 2160.0),
                ),
                _ => gen_finite_rect(rng),
            };
            let n = rng.gen_range_usize(1, 5);
            let caps: Vec<WindowCapabilities> = (0..n).map(|_| gen_random_caps(rng)).collect();
            let desired = rng.gen_range_usize(1, 4);
            (slot, caps, desired)
        },
        |(slot, caps, desired)| {
            shrink_f64(slot.width)
                .into_iter()
                .map(|w| (Rect::new(slot.x, slot.y, w, slot.height), caps.clone(), *desired))
                .collect()
        },
        |(slot, caps, desired)| {
            let s = slot.sanitized();
            for c in caps {
                let f1 = fit_window_in_slot(*slot, c);
                if !f1.is_finite() || f1.width < 0.0 || f1.height < 0.0 {
                    return Err(format!("non-finite/negative fit: {:?}", f1));
                }
                if s.is_valid_finite() && !s.is_empty() {
                    if f1.min_x() < s.min_x() || f1.max_x() > s.max_x()
                        || f1.min_y() < s.min_y() || f1.max_y() > s.max_y()
                    {
                        return Err(format!("fit {:?} escaped slot {:?}", f1, s));
                    }
                    // Centering check when strictly smaller than slot (`.floor()` integer-point centering
                    // shifts mid by at most `< 1.0pt` plus ULP tolerance at huge coordinates, `BUG-088`)
                    let scale = s.x.abs().max(s.y.abs()).max(s.width).max(s.height).max(1.0);
                    let tol = 1.0 + 1e-6 * scale;
                    if !f1.is_empty() && ((f1.mid_x() - s.mid_x()).abs() > tol || (f1.mid_y() - s.mid_y()).abs() > tol) {
                        return Err(format!("fit {:?} not centered in {:?}", f1, s));
                    }
                }
                // Exact idempotence: fit(fit(slot, c), c) == fit(slot, c)
                let f2 = fit_window_in_slot(f1, c);
                if f1 != f2 {
                    return Err(format!("fit not idempotent: f1={:?} vs f2={:?} for caps={:?}", f1, f2, c));
                }
            }

            // Adaptive column degradation + zero neighbor overlap
            let plan = plan_adaptive_columns(*slot, caps, *desired, StageLayout::MIN_RIBBON_COLUMN_WIDTH);
            if plan.effective_cols != plan.column_slots.len()
                || plan.effective_cols != plan.fitted_rects.len()
            {
                return Err("plan lengths inconsistent".to_string());
            }
            for i in 0..plan.fitted_rects.len() {
                let fr = plan.fitted_rects[i];
                let cs = plan.column_slots[i];
                if !fr.is_finite() || fr.width < 0.0 || fr.height < 0.0 {
                    return Err(format!("invalid fitted rect in plan: {:?}", fr));
                }
                if !cs.is_empty()
                    && (fr.min_x() < cs.min_x()
                        || fr.max_x() > cs.max_x()
                        || fr.min_y() < cs.min_y()
                        || fr.max_y() > cs.max_y())
                {
                    return Err(format!("fitted rect {:?} escaped its column slot {:?}", fr, cs));
                }
                for j in (i + 1)..plan.fitted_rects.len() {
                    if fr.overlaps_strictly(plan.fitted_rects[j]) {
                        return Err(format!(
                            "neighbor overlap in adaptive plan: {:?} vs {:?}",
                            fr, plan.fitted_rects[j]
                        ));
                    }
                }
            }
            Ok(())
        },
    );
}

#[derive(Debug, Clone)]
enum StubbornWindowModel {
    Fixed(f64, f64),
    MinClamped(f64, f64),
    MaxClamped(f64, f64),
    AspectLocked(f64),
    GridStepped(f64, f64, f64, f64),
    HostileJitter(Vec<(f64, f64)>),
    AccessDenied(f64, f64),
}

impl StubbornWindowModel {
    fn respond(&self, req: Rect, step: usize) -> (Rect, ResizableHint) {
        match self {
            Self::Fixed(fw, fh) => (Rect::new(req.x, req.y, *fw, *fh), ResizableHint::unknown()),
            Self::MinClamped(mw, mh) => (
                Rect::new(req.x, req.y, req.width.max(*mw), req.height.max(*mh)),
                ResizableHint::unknown(),
            ),
            Self::MaxClamped(xw, xh) => (
                Rect::new(req.x, req.y, req.width.min(*xw), req.height.min(*xh)),
                ResizableHint::unknown(),
            ),
            Self::AspectLocked(ar) => {
                let (w, h) = if req.width > req.height * ar {
                    (req.height * ar, req.height)
                } else {
                    (req.width, req.width / ar)
                };
                (Rect::new(req.x, req.y, w.max(60.0), h.max(60.0)), ResizableHint::unknown())
            }
            Self::GridStepped(bw, sw, bh, sh) => {
                let w = bw + ((req.width - bw).max(0.0) / sw).floor() * sw;
                let h = bh + ((req.height - bh).max(0.0) / sh).floor() * sh;
                (Rect::new(req.x, req.y, w.max(*sw), h.max(*sh)), ResizableHint::unknown())
            }
            Self::HostileJitter(pairs) => {
                let (w, h) = pairs[step % pairs.len()];
                (Rect::new(req.x, req.y, w, h), ResizableHint::unknown())
            }
            Self::AccessDenied(w, h) => {
                (Rect::new(50.0, 50.0, *w, *h), ResizableHint::access_denied())
            }
        }
    }
}

/// INV-037 / PROP-BUG-053: Lyapunov termination bound — EVERY stubborn/hostile stranger window
/// converges in `<= MAX_UNSETTLED_OBSERVATIONS` (3) steps with zero infinite ping-pong loops!
#[test]
fn prop_inv_037_lyapunov_zero_oscillation_convergence_and_min_width_stability() {
    check_property(
        "INV-037 Lyapunov <=3-step convergence across all stubborn window models",
        800,
        0x3700,
        |rng| {
            let slot = Rect::new(
                0.0,
                0.0,
                rng.gen_f64_range(400.0, 2400.0),
                rng.gen_f64_range(300.0, 1400.0),
            );
            let model = match rng.gen_range_usize(0, 7) {
                0 => StubbornWindowModel::Fixed(
                    rng.gen_f64_range(200.0, 900.0),
                    rng.gen_f64_range(160.0, 800.0),
                ),
                1 => StubbornWindowModel::MinClamped(
                    rng.gen_f64_range(500.0, 1100.0),
                    rng.gen_f64_range(350.0, 800.0),
                ),
                2 => StubbornWindowModel::MaxClamped(
                    rng.gen_f64_range(220.0, 900.0),
                    rng.gen_f64_range(200.0, 700.0),
                ),
                3 => StubbornWindowModel::AspectLocked(rng.gen_f64_range(0.5, 2.5)),
                4 => StubbornWindowModel::GridStepped(
                    rng.gen_f64_range(0.0, 20.0),
                    rng.gen_f64_range(6.0, 16.0),
                    rng.gen_f64_range(0.0, 24.0),
                    rng.gen_f64_range(12.0, 26.0),
                ),
                5 => {
                    let pts = (0..5)
                        .map(|_| (rng.gen_f64_range(200.0, 1200.0), rng.gen_f64_range(200.0, 900.0)))
                        .collect();
                    StubbornWindowModel::HostileJitter(pts)
                }
                _ => StubbornWindowModel::AccessDenied(
                    rng.gen_f64_range(300.0, 900.0),
                    rng.gen_f64_range(200.0, 700.0),
                ),
            };
            (slot, model)
        },
        |_| vec![],
        |(slot, model)| {
            let mut caps = WindowCapabilities::new();
            let mut steps_until_converged = None;
            for step in 0..8usize {
                let req = fit_window_in_slot(*slot, &caps);
                let (actual, hint) = model.respond(req, step);
                let outcome = observe_actual_frame(&mut caps, req, actual, hint);
                if caps.converged {
                    steps_until_converged = Some(step + 1);
                    if outcome == FrameObservationOutcome::Updated {
                        return Err("converged=true paired with Updated outcome".to_string());
                    }
                    break;
                }
            }
            let Some(k) = steps_until_converged else {
                return Err(format!("failed to converge within 8 steps for {:?}", model));
            };
            if k as u32 > MAX_UNSETTLED_OBSERVATIONS {
                return Err(format!(
                    "converged in {} > {} steps for {:?}",
                    k, MAX_UNSETTLED_OBSERVATIONS, model
                ));
            }
            // Once converged, repeated observations (including degenerate/NaN rects from `#86`)
            // MUST stay converged with `consecutive_mismatches <= MAX_UNSETTLED_OBSERVATIONS`!
            for extra in 0..3 {
                let req = if extra == 2 {
                    Rect::new(f64::NAN, 0.0, 900.0, 600.0)
                } else {
                    fit_window_in_slot(*slot, &caps)
                };
                let (actual, hint) = model.respond(fit_window_in_slot(*slot, &caps), 10 + extra);
                let out = observe_actual_frame(&mut caps, req, actual, hint);
                if !caps.converged
                    || out == FrameObservationOutcome::Updated
                    || caps.consecutive_mismatches > MAX_UNSETTLED_OBSERVATIONS
                {
                    return Err(format!(
                        "re-oscillated or exceeded mismatch bound ({}) after convergence on {:?}",
                        caps.consecutive_mismatches, model
                    ));
                }
            }
            Ok(())
        },
    );

    // INV-037a `#72` counterexamples on MinWidthLearner:
    // (a) 500 <-> 505 jitter stops flipping changed=true;
    // (b) same-bundle w1/w2 ping-pong eliminated!
    let mut learner = MinWidthLearner::new();
    assert!(learner.record_verified("w1", "com.app.dual", 500.0, true));
    assert!(learner.record_verified("w1", "com.app.dual", 505.0, true));
    assert!(!learner.record_verified("w1", "com.app.dual", 500.0, true)); // monotonic: no flip!
    assert!(!learner.record_verified("w1", "com.app.dual", 505.0, true)); // settled!

    let mut dual = MinWidthLearner::new();
    assert!(dual.record_verified("w1", "com.app.dual", 540.0, true));
    // w2 shrinks to 480 -> must NOT wipe w1's verified bundle entry!
    let _ = dual.heal_if_narrower("w2", "com.app.dual", 480.0);
    assert_eq!(dual.known_min_width("w1", "com.app.dual"), 540.0);
    assert!(!dual.record_verified("w1", "com.app.dual", 540.0, true)); // zero ping-pong!

    // `#86` (`PROP-BUG-053b`) exact absorbing-state regression witness:
    // invalid/NaN/non-positive rects arriving AFTER convergence at `consecutive_mismatches == 3`
    // MUST NEVER increment `consecutive_mismatches` past `MAX_UNSETTLED_OBSERVATIONS` (3)!
    let mut caps = WindowCapabilities::new();
    let o1 = observe_actual_frame(
        &mut caps,
        Rect::new(0.0, 0.0, 649.5, 901.8),
        Rect::new(0.0, 0.0, 195.6, 734.5),
        ResizableHint::unknown(),
    );
    assert_eq!(o1, FrameObservationOutcome::Updated);
    assert_eq!(caps.consecutive_mismatches, 1);

    let o2 = observe_actual_frame(
        &mut caps,
        Rect::new(0.0, 0.0, 1537.2, 150.6),
        Rect::new(0.0, 0.0, 282.9, 555.8),
        ResizableHint::unknown(),
    );
    assert_eq!(o2, FrameObservationOutcome::Updated);
    assert_eq!(caps.consecutive_mismatches, 2);

    let o3 = observe_actual_frame(
        &mut caps,
        Rect::new(0.0, 0.0, 1077.0, 625.8),
        Rect::new(0.0, 0.0, -50.0, 499.7),
        ResizableHint::unknown(),
    );
    assert_eq!(o3, FrameObservationOutcome::ConvergedByBound);
    assert!(caps.converged);
    assert_eq!(caps.consecutive_mismatches, MAX_UNSETTLED_OBSERVATIONS);

    // Post-convergence adversarial NaN / zero / negative / mismatched rects must stay absorbed at 3!
    for (req, act) in [
        (Rect::new(0.0, 0.0, f64::NAN, 987.4), Rect::new(0.0, 0.0, 269.8, 711.4)),
        (Rect::new(0.0, 0.0, 800.0, 600.0), Rect::new(0.0, 0.0, 0.0, 0.0)),
        (Rect::new(0.0, 0.0, -10.0, 600.0), Rect::new(0.0, 0.0, f64::INFINITY, 600.0)),
        (Rect::new(0.0, 0.0, 1200.0, 900.0), Rect::new(0.0, 0.0, 300.0, 200.0)),
    ] {
        let o = observe_actual_frame(&mut caps, req, act, ResizableHint::unknown());
        assert_eq!(o, FrameObservationOutcome::ConvergedByBound);
        assert!(caps.converged);
        assert_eq!(
            caps.consecutive_mismatches, MAX_UNSETTLED_OBSERVATIONS,
            "consecutive_mismatches must never exceed MAX_UNSETTLED_OBSERVATIONS (3)"
        );
    }

    // Even a manually corrupted struct with consecutive_mismatches=99 is clamped by sanitized().
    let mut poisoned = WindowCapabilities::new();
    poisoned.consecutive_mismatches = 99;
    let _ = observe_actual_frame(
        &mut poisoned,
        Rect::new(0.0, 0.0, f64::NAN, 400.0),
        Rect::new(0.0, 0.0, 300.0, 400.0),
        ResizableHint::unknown(),
    );
    assert!(poisoned.converged);
    assert!(poisoned.consecutive_mismatches <= MAX_UNSETTLED_OBSERVATIONS);
}

/// INV-038 / PROP-BUG-054/074: Universal stranger popup vs main classification & safe-zone clamping.
#[test]
fn prop_inv_038_universal_window_role_classification_and_safe_zone_clamp() {
    check_property(
        "INV-038 universal window role classification & safe-zone clamp",
        800,
        0x3800,
        |rng| {
            let is_main = rng.next_bool();
            let has_owner = rng.next_bool();
            let is_dialog = rng.next_bool();
            let is_sheet = rng.next_bool();
            let rect = match rng.gen_range_usize(0, 5) {
                0 => gen_adversarial_rect(rng),
                1 => Rect::new(0.0, 0.0, rng.gen_f64_range(160.0, 1400.0), rng.gen_f64_range(110.0, 900.0)),
                2 => Rect::new(0.0, 0.0, rng.gen_f64_range(10.0, 119.0), rng.gen_f64_range(10.0, 79.0)),
                _ => gen_finite_rect(rng),
            };
            let parent = if rng.next_bool() {
                Some(if rng.next_bool() { Rect::ZERO } else { Rect::new(0.0, 0.0, 1200.0, 800.0) })
            } else {
                None
            };
            (is_main, has_owner, is_dialog, is_sheet, rect, parent)
        },
        |_| vec![],
        |(is_main, has_owner, is_dialog, is_sheet, rect, parent)| {
            let role = classify_window_role(*is_main, *has_owner, *is_dialog, *is_sheet, *rect, *parent);

            if !rect.is_finite() || rect.width <= 0.0 || rect.height <= 0.0 {
                if role != WindowRole::Utility {
                    return Err(format!("invalid rect classified as {:?}", role));
                }
                return Ok(());
            }
            if *is_sheet && role != WindowRole::Sheet {
                return Err(format!("sheet misclassified as {:?}", role));
            }
            if !*is_sheet && (rect.width < 120.0 || rect.height < 80.0) && role != WindowRole::Utility {
                return Err(format!("tiny rect {:?} misclassified as {:?}", rect, role));
            }
            // Primary workspace window must NEVER be misclassified as Popup!
            if *is_main
                && !*has_owner
                && !*is_dialog
                && !*is_sheet
                && rect.width >= 160.0
                && rect.height >= 110.0
                && role != WindowRole::Main
            {
                return Err(format!("main candidate {:?} misclassified as {:?}", rect, role));
            }

            let safe = Rect::new(12.0, 120.0, 1416.0, 620.0);
            let stage = Rect::new(0.0, 0.0, 1440.0, 900.0);
            if let Some(clamped) = clamp_role_rect(role, *rect, safe, stage) {
                if !clamped.is_finite() || clamped.width < 0.0 || clamped.height < 0.0 {
                    return Err(format!("non-finite clamped popup: {:?}", clamped));
                }
                let clamped2 = clamp_role_rect(role, clamped, safe, stage).unwrap();
                if clamped != clamped2 {
                    return Err(format!("popup clamp not idempotent: {:?} vs {:?}", clamped, clamped2));
                }
            }
            Ok(())
        },
    );
}

/// INV-039 / PROP-BUG-059/061: Universal fuzzy quota normalization `[0,100]` complementarity,
/// overflow/zero-div immunity, idempotence, `normalized_token` fixed-point, and zero cross-app collision.
#[test]
fn prop_inv_039_universal_quota_fuzzy_normalization_idempotence_and_no_collision() {
    check_property(
        "INV-039 universal quota schema normalization, complementarity & idempotence",
        800,
        0x3900,
        |rng| {
            let schema_kind = rng.gen_range_usize(0, 7);
            let a = rng.gen_adversarial_f64(-100.0, 5000.0);
            let b = rng.gen_adversarial_f64(-10.0, 5000.0);
            let tps = rng.gen_adversarial_f64(-10.0, 60_000.0);
            let fb_ts = rng.gen_adversarial_f64(1_600_000_000.0, 1_900_000_000.0);
            let json = match schema_kind {
                0 => serde_json::json!({ "provider": "acme", "used": a, "limit": b, "tok_s": tps }),
                1 => serde_json::json!({ "provider": "acme", "remaining": a, "total": b, "tps": tps }),
                2 => serde_json::json!({ "provider": "acme", "usedPercent": a, "tokensPerSecond": tps }),
                3 => serde_json::json!({ "provider": "acme", "remainingPercent": a, "output_tps": tps }),
                4 => serde_json::json!({ "provider": "acme", "credits_used": a, "credits_limit": b }),
                5 => serde_json::json!({ "provider": "acme", "rate_limits": { "primary": { "used": a, "limit": b }, "secondary": { "remainingPercent": a } } }),
                _ => serde_json::json!({ "acme": { "used": a, "limit": b, "balance": a, "currency": "USD" } }),
            };
            (serde_json::to_vec(&json).unwrap(), fb_ts)
        },
        |_| vec![],
        |(bytes, fb_ts)| {
            let fb = fb_ts.is_finite().then_some(*fb_ts);
            let bundle1 = parse_universal_quota_json(bytes, fb, "test.json");
            for acc in &bundle1.accounts {
                for w in &acc.windows {
                    if !w.used_percent.is_finite() || w.used_percent < 0.0 || w.used_percent > 100.0 {
                        return Err(format!("used_percent out of [0,100]: {}", w.used_percent));
                    }
                    let rem = w.remaining_percent();
                    if !rem.is_finite() || rem < 0.0 || rem > 100.0 || ((w.used_percent + rem) - 100.0).abs() > 1e-9 {
                        return Err(format!("complementarity violated: used={} rem={}", w.used_percent, rem));
                    }
                }
            }
            for sp in &bundle1.speeds {
                if !sp.tokens_per_second.is_finite() || sp.tokens_per_second <= 0.0 || sp.tokens_per_second > 50_000.0 {
                    return Err(format!("invalid speed sample: {:?}", sp));
                }
            }
            // Exact serialization round-trip idempotence!
            let serialized = serde_json::to_vec(&bundle1).unwrap();
            let bundle2 = parse_universal_quota_json(&serialized, fb, "test.json");
            if bundle1 != bundle2 {
                return Err(format!("parse_universal_quota_json not idempotent:\n  b1={:?}\n  b2={:?}", bundle1, bundle2));
            }
            Ok(())
        },
    );

    // Fixed-point idempotence of `QuotaMatcher::normalized_token` across adversarial strings (`INV-039b`)
    check_property(
        "INV-039b normalized_token strict fixed-point f(f(x)) == f(x)",
        800,
        0x3901,
        |rng| {
            let mut s = rng.gen_unicode_string(18);
            if rng.next_bool() {
                s.push_str(match rng.gen_range_usize(0, 6) {
                    0 => "-pass!",
                    1 => "pass!!",
                    2 => "-bridge-app!",
                    3 => "-cn-desktop.",
                    4 => "-ai-go?",
                    _ => "-mac!",
                });
            }
            s
        },
        |_| vec![],
        |raw| {
            let t1 = QuotaMatcher::normalized_token(raw);
            let t2 = QuotaMatcher::normalized_token(&t1);
            if t1 != t2 {
                return Err(format!("non-idempotent normalized_token({:?}): {:?} vs {:?}", raw, t1, t2));
            }
            Ok(())
        },
    );

    // Extreme finite overflow witness `(1e308, 1e-308)` from `@univ-prover` `#72`!
    let ovf = parse_universal_quota_json(
        br#"{"provider":"ovf","used":1e308,"limit":1e-308}"#,
        None,
        "ovf.json",
    );
    assert_eq!(ovf.accounts.len(), 1);
    assert_eq!(ovf.accounts[0].windows[0].used_percent, 100.0);
    assert_eq!(ovf.accounts[0].windows[0].remaining_percent(), 0.0);

    // Randomized collision-immunity PBT across VS Code, Cursor, Windsurf, Codex, OpenCode, WeChat, WeCom (`BUG-061`)
    let catalog = vec![
        QuotaAccountInfo {
            id: "a-opencode".into(), provider: "opencode".into(), name: "OpenCode".into(),
            windows: vec![QuotaWindowInfo::new("w1", "5h", None, 10.0, None, None, None)],
            ..Default::default()
        },
        QuotaAccountInfo {
            id: "a-codex".into(), provider: "codex".into(), name: "Codex".into(),
            windows: vec![QuotaWindowInfo::new("w2", "5h", None, 20.0, None, None, None)],
            ..Default::default()
        },
        QuotaAccountInfo {
            id: "a-cursor".into(), provider: "cursor".into(), name: "Cursor".into(),
            process_names: vec!["Cursor.exe".into()], title_keywords: vec!["cursor".into()],
            windows: vec![QuotaWindowInfo::new("w3", "5h", None, 30.0, None, None, None)],
            ..Default::default()
        },
        QuotaAccountInfo {
            id: "a-windsurf".into(), provider: "windsurf".into(), name: "Windsurf".into(),
            windows: vec![QuotaWindowInfo::new("w4", "5h", None, 40.0, None, None, None)],
            ..Default::default()
        },
        QuotaAccountInfo {
            id: "a-wechat".into(), provider: "wechat".into(), name: "WeChat".into(),
            bundle_ids: vec!["com.tencent.xinWeChat".into()], match_aliases: vec!["微信".into()],
            windows: vec![QuotaWindowInfo::new("w5", "5h", None, 15.0, None, None, None)],
            ..Default::default()
        },
    ];
    check_property(
        "INV-039b collision-free stranger-app auto-matcher",
        400,
        0x3902,
        |rng| {
            let titles = [
                "cursor.rs - Visual Studio Code",
                "opencode_test.ts - Code",
                "codex.json - Windsurf",
                "微信群 - 企业微信",
                "readme.md",
            ];
            (rng.gen_range_usize(0, 4), titles[rng.gen_range_usize(0, titles.len())])
        },
        |_| vec![],
        |(kind, title)| {
            let (q, expected_provider): (QuotaEntityQuery<'_>, Option<&str>) = match kind {
                0 => (QuotaEntityQuery { bundle_id: Some("com.microsoft.VSCode"), process_name: Some("Code.exe"), app_name: "Code", window_title: Some(title), bound_provider: None }, None),
                1 => (QuotaEntityQuery { bundle_id: Some("com.tencent.WeWorkMac"), process_name: Some("WeCom.exe"), app_name: "企业微信", window_title: Some(title), bound_provider: None }, None),
                2 => (QuotaEntityQuery { bundle_id: Some("com.todesktop.cursor"), process_name: Some("Cursor.exe"), app_name: "Cursor", window_title: Some(title), bound_provider: None }, Some("cursor")),
                _ => (QuotaEntityQuery { bundle_id: Some("com.exafunction.windsurf"), process_name: Some("Windsurf.exe"), app_name: "Windsurf", window_title: Some(title), bound_provider: None }, Some("windsurf")),
            };
            let hits = match_entity_to_quota(&q, &catalog);
            match expected_provider {
                None => if !hits.is_empty() { return Err(format!("false collision on {:?}: {:?}", q, hits)); },
                Some(p) => if hits.len() != 1 || hits[0].provider != p { return Err(format!("expected {} got {:?}", p, hits)); },
            }
            Ok(())
        },
    );
}

/// INV-040 / PROP-BUG-063..066: Universal marquee strict weak ordering, boundedness, unique IDs,
/// anti-starvation fairness under noisy burst storms, and seamless track math across `[640, 10000]`.
#[test]
fn prop_inv_040_universal_marquee_fairness_swo_boundedness_and_track_math() {
    check_property(
        "INV-040 UniversalActivityFeed SWO, unique IDs, boundedness & anti-starvation",
        400,
        0x4000,
        |rng| {
            let n_apps = rng.gen_range_usize(3, 12);
            let burst_rounds = rng.gen_range_usize(4, 15);
            let limit = rng.gen_range_usize(1, 10);
            let titles = [
                "Idle",
                "(3) Inbox",
                "Compiling 45%",
                "Downloading 82%",
                "Build Failed",
                "Build Succeeded",
                "Rendering [4/10]",
                "Document (2026)",
            ];
            let mut rounds = Vec::with_capacity(burst_rounds);
            for r in 0..burst_rounds {
                let mut sigs = Vec::with_capacity(n_apps);
                for a in 0..n_apps {
                    // App 0 is a noisy spammer changing progress every round!
                    let title = if a == 0 && r > 0 {
                        format!("Building {}%", (r * 7) % 99 + 1)
                    } else {
                        titles[rng.gen_range_usize(0, titles.len())].to_string()
                    };
                    sigs.push(UniversalAppSignal {
                        entity_id: format!("app-{}", a),
                        app_name: format!("App {}", a),
                        window_title: title,
                        badge_label: if rng.gen_range_usize(0, 5) == 0 {
                            Some(format!("{}", rng.gen_range_usize(1, 20)))
                        } else {
                            None
                        },
                        progress_pct: None,
                        is_busy: a == 0 && r > 0,
                        is_streaming: a == 1 && rng.next_bool(),
                        unread_count: if a == 2 && r > 0 { r } else { 0 },
                        last_turn_id: None,
                        last_turn_role: None,
                        last_assistant_preview: String::new(),
                        session_updated_at: 1000.0 + r as f64,
                    });
                }
                rounds.push(sigs);
            }
            (rounds, limit)
        },
        |_| vec![],
        |(rounds, limit)| {
            let mut feed = UniversalActivityFeed::with_limits(16, 3, 20.0);
            for (idx, r) in rounds.iter().enumerate() {
                feed.ingest(r, 1000.0 + idx as f64);
                if feed.events().len() > feed.max_events() {
                    return Err(format!("events exceeded max_events: {}", feed.events().len()));
                }
                let mut seen = HashSet::new();
                for ev in feed.events() {
                    if !seen.insert(ev.id.as_str()) {
                        return Err(format!("duplicate event ID: {}", ev.id));
                    }
                }
            }
            let last_sigs = rounds.last().unwrap();
            let ticker = feed.ticker_items(last_sigs, 1000.0 + rounds.len() as f64, *limit);
            if ticker.len() > *limit {
                return Err(format!("ticker len {} > limit {}", ticker.len(), limit));
            }
            let mut seen_t = HashSet::new();
            for item in &ticker {
                if !seen_t.insert(item.id.as_str()) {
                    return Err(format!("duplicate ticker ID: {}", item.id));
                }
            }
            // Strict weak ordering check on `compare_feed_items` (irreflexivity, antisymmetry, transitivity)
            let sample_len = ticker.len().min(6);
            for i in 0..sample_len {
                if compare_feed_items(&ticker[i], &ticker[i]) != Ordering::Equal {
                    return Err("compare_feed_items not reflexive".to_string());
                }
                for j in 0..sample_len {
                    if compare_feed_items(&ticker[i], &ticker[j])
                        != compare_feed_items(&ticker[j], &ticker[i]).reverse()
                    {
                        return Err("compare_feed_items not antisymmetric".to_string());
                    }
                    for k in 0..sample_len {
                        if compare_feed_items(&ticker[i], &ticker[j]) == Ordering::Less
                            && compare_feed_items(&ticker[j], &ticker[k]) == Ordering::Less
                            && compare_feed_items(&ticker[i], &ticker[k]) != Ordering::Less
                        {
                            return Err("compare_feed_items not transitive".to_string());
                        }
                    }
                }
            }
            // Anti-starvation check: when limit >= 2 and >= 2 distinct entities have activity,
            // app-0 alone MUST NOT monopolize all slots!
            if *limit >= 2 && ticker.len() >= 2 {
                let distinct_entities: HashSet<&str> =
                    ticker.iter().map(|i| i.entity_id.as_str()).collect();
                if distinct_entities.len() < 2 {
                    // Only possible if only 1 entity had any activity at all; verify app-2 had unread!
                    return Err(format!(
                        "noisy app starved quiet apps! ticker={:?}",
                        ticker.iter().map(|i| &i.entity_id).collect::<Vec<_>>()
                    ));
                }
            }
            Ok(())
        },
    );

    // Seamless marquee track math across `[640, 10000]` screen widths & adversarial inputs (`BUG-065/066`)
    check_property(
        "INV-040c extract_title_activity panic-free & bounded percentages across arbitrary Unicode",
        500,
        0x4002,
        |rng| {
            let prev = if rng.next_bool() { Some(rng.gen_unicode_string(30)) } else { None };
            let curr = rng.gen_unicode_string(40);
            let badge = if rng.next_bool() { Some(rng.gen_unicode_string(8)) } else { None };
            let pct = if rng.next_bool() { Some(rng.gen_adversarial_f64(-50.0, 200.0)) } else { None };
            (prev, curr, badge, pct, rng.next_bool())
        },
        |_| vec![],
        |(prev, curr, badge, pct, busy)| {
            if let Some(ex) = extract_title_activity(prev.as_deref(), curr, badge.as_deref(), *pct, *busy) {
                if let Some(p) = ex.progress_pct {
                    if !p.is_finite() || p < 0.0 || p > 100.0 {
                        return Err(format!("invalid extracted progress_pct: {}", p));
                    }
                }
                if ex.kind == UniversalFeedKind::Unread && ex.unread_count.unwrap_or(0) == 0 {
                    return Err("Unread kind emitted with 0 unread_count".to_string());
                }
            }
            Ok(())
        },
    );

    check_property(
        "INV-040b seamless marquee track math across [640, 10000] & adversarial floats",
        800,
        0x4001,
        |rng| {
            let vw = if rng.gen_range_usize(0, 5) == 0 {
                rng.gen_adversarial_f64(0.0, 10_000.0)
            } else {
                rng.gen_f64_range(640.0, 10_000.0)
            };
            let cw = if rng.gen_range_usize(0, 5) == 0 {
                rng.gen_adversarial_f64(0.0, 4000.0)
            } else {
                rng.gen_f64_range(160.0, 3000.0)
            };
            let gap = rng.gen_adversarial_f64(0.0, 120.0);
            let elapsed = rng.gen_adversarial_f64(-1000.0, 1e12);
            let speed = rng.gen_adversarial_f64(1.0, 200.0);
            (vw, cw, gap, elapsed, speed)
        },
        |_| vec![],
        |(vw, cw, gap, elapsed, speed)| {
            let f = compute_marquee_frame(*vw, *cw, *gap, *elapsed, *speed);
            if !f.cycle_width.is_finite()
                || !f.primary_offset.is_finite()
                || !f.primary_x.is_finite()
                || !f.secondary_x.is_finite()
            {
                return Err(format!("non-finite MarqueeFrame: {:?}", f));
            }
            if f.repeat_count > MAX_MARQUEE_REPEATS {
                return Err(format!("repeat_count exceeded cap: {}", f.repeat_count));
            }
            if f.should_scroll {
                if f.primary_offset < 0.0 || f.primary_offset >= f.cycle_width {
                    return Err(format!("offset out of [0, cycle): {:?}", f));
                }
                if ((f.secondary_x - f.primary_x) - f.cycle_width).abs() > 1e-6 * f.cycle_width.max(1.0) {
                    return Err(format!("seam break: {:?}", f));
                }
                // Full coverage across `[640, 10000]` whenever 64 copies can physically cover it
                if f.repeat_count < MAX_MARQUEE_REPEATS
                    && (f.repeat_count as f64) * f.cycle_width + 1e-6 < *vw + f.cycle_width
                {
                    return Err(format!(
                        "ultrawide gap: vw={} cycle={} reps={}",
                        vw, f.cycle_width, f.repeat_count
                    ));
                }
                let hit = marquee_hit_test_x(25.0, &f).unwrap();
                if !hit.is_finite() || hit < 0.0 || hit >= f.cycle_width {
                    return Err(format!("invalid hit test coord: {}", hit));
                }
                let p_next = advance_marquee_phase(f.primary_offset, 0.016, *speed, f.cycle_width);
                if !p_next.is_finite() || p_next < 0.0 || p_next >= f.cycle_width {
                    return Err(format!("invalid advanced phase: {}", p_next));
                }
            }
            Ok(())
        },
    );
}

/// Regression witnesses for Round 2 `BUG-051`, `BUG-055`, `BUG-059`, `BUG-061`, `BUG-065`, `BUG-066`
/// and every `@univ-prover` `#72` counterexample.
#[test]
fn prop_bug_051_055_059_061_065_066_round2_witnesses() {
    // BUG-051: empty bundleId & multi-PID uniqueness under random mixes
    check_property(
        "PROP-BUG-051 empty bundleId & multi-PID never dropped or collided",
        300,
        0xB051,
        |rng| {
            let n = rng.gen_range_usize(2, 10);
            let apps: Vec<RunningApp> = (0..n)
                .map(|i| RunningApp {
                    pid: 100 + i as u32,
                    name: if i % 2 == 0 { String::new() } else { format!("App{}", i % 3) },
                    bundle_id: if i % 2 == 0 { String::new() } else { "com.apple.Terminal".to_string() },
                    app_path: format!("/bin/app{}", i),
                    is_active: i == 0,
                    window_count: 1,
                    primary_window_id: Some(1000 + i as u64),
                    window_title: format!("W{}", i),
                    bounds: Some(Rect::new(0.0, 0.0, 600.0, 400.0)),
                    windows: Some(vec![AppWindowInfo {
                        window_id: 1000 + i as u64,
                        title: format!("W{}", i),
                        bounds: Rect::new(0.0, 0.0, 600.0, 400.0),
                    }]),
                })
                .collect();
            apps
        },
        |_| vec![],
        |apps| {
            let out = EntityMerger::merge(&MergeInput {
                running_apps: apps.clone(),
                project_root: "/tmp".to_string(),
                now: 1000.0,
                ..Default::default()
            });
            if out.entities.len() != apps.len() {
                return Err(format!("dropped stranger PID/empty-bundle app: got {} expected {}", out.entities.len(), apps.len()));
            }
            let unique: HashSet<&str> = out.entities.iter().map(|e| e.id.as_str()).collect();
            if unique.len() != apps.len() {
                return Err("duplicate entity ID emitted".to_string());
            }
            Ok(())
        },
    );

    // BUG-055 witness: MongoDB Compass / Apple Compressor never match `omp`
    assert!(AppProfile::transcript_kind("com.mongodb.compass", "app-compass", "MongoDB Compass").is_none());
    assert!(AppProfile::transcript_kind("com.apple.Compressor", "app-comp", "Compressor").is_none());
    let cfg = AgentsConfig::from_json_bytes(
        br#"{"patterns":[{"id":"omp","name":"OMP","bundleMatch":["omp"]}],"customAgents":[]}"#,
    ).unwrap();
    assert!(cfg.match_running_app(&RunningApp {
        pid: 1, name: "MongoDB Compass".to_string(), bundle_id: "com.mongodb.compass".to_string(),
        app_path: "/Applications/MongoDB Compass.app".to_string(), is_active: false,
        window_count: 1, primary_window_id: Some(1), window_title: String::new(), bounds: None, windows: None
    }).is_none());
}

/// INV-001d & INV-044 (`#116`): Zero-edge-gap flush geometry (`OUTER_PAD=0, GAP=0`),
/// exact 2D area conservation `sum(areas) == W * H`, AppKit<->TopDown symmetry,
/// and unified single `44pt` top bar across all 4 `(show_quota, show_marquee)` toggle states.
#[test]
fn prop_inv_001d_044_zero_edge_gap_flush_and_4state_top_bar() {
    check_property(
        "INV-001d/044 flush zero-edge-gap 2D area conservation & unified 44pt top bar",
        800,
        0x4400,
        |rng| {
            let w = rng.gen_f64_range(300.0, 6000.0).round();
            let h = rng.gen_f64_range(160.0, 3200.0).round();
            let x = rng.gen_f64_range(-2000.0, 2000.0).round();
            let y = rng.gen_f64_range(-2000.0, 2000.0).round();
            let has_drawer = rng.next_bool();
            let show_quota = rng.next_bool();
            let show_marquee = rng.next_bool();
            (Rect::new(x, y, w, h), has_drawer, show_quota, show_marquee)
        },
        |(vis, d, q, m)| {
            shrink_f64(vis.width)
                .into_iter()
                .filter(|&w| w >= 100.0)
                .map(|w| (Rect::new(vis.x, vis.y, w, vis.height), *d, *q, *m))
                .collect()
        },
        |(vis, has_drawer, show_quota, show_marquee)| {
            let top_h = StageLayout::effective_top_bar_height(*show_quota, *show_marquee);
            if top_h != 44.0 {
                return Err(format!("wrong unified top_bar_height {} expected 44.0", top_h));
            }
            for (is_top_down, l) in [
                (false, StageLayout::compute_with_top_bar(*vis, *has_drawer, top_h)),
                (true, StageLayout::compute_top_down_with_top_bar(*vis, *has_drawer, top_h)),
            ] {
                // Flush zero-edge-gap outer edges
                if l.top_bar.min_x() != vis.min_x() || l.top_bar.max_x() != vis.max_x() {
                    return Err(format!("top_bar not flush horizontally: {:?} in {:?}", l.top_bar, vis));
                }
                if l.ribbon_scroll_bar.min_x() != vis.min_x() || l.ribbon_scroll_bar.max_x() != vis.max_x() {
                    return Err("ribbon_scroll_bar not flush horizontally".to_string());
                }
                if !is_top_down {
                    if l.top_bar.max_y() != vis.max_y() || l.ribbon_scroll_bar.min_y() != vis.min_y() {
                        return Err("AppKit top/bottom bars not flush with screen edges".to_string());
                    }
                    if l.stage_slot.min_y() != l.ribbon_scroll_bar.max_y() || l.stage_slot.max_y() != l.top_bar.min_y() {
                        return Err("AppKit stage_slot has vertical seam".to_string());
                    }
                } else {
                    if l.top_bar.min_y() != vis.min_y() || l.ribbon_scroll_bar.max_y() != vis.max_y() {
                        return Err("TopDown top/bottom bars not flush with screen edges".to_string());
                    }
                    if l.stage_slot.min_y() != l.top_bar.max_y() || l.stage_slot.max_y() != l.ribbon_scroll_bar.min_y() {
                        return Err("TopDown stage_slot has vertical seam".to_string());
                    }
                }
                // Exact 2D area conservation including crisp `DRAWER_GAP = 4.0` when drawer is open (`INV-045`)
                let (drawer_area, drawer_gap_area) = if l.shows_right_drawer {
                    if l.right_drawer.max_x() != vis.max_x() {
                        return Err(format!("right_drawer not flush with right edge: {:?} in {:?}", l.right_drawer, vis));
                    }
                    if l.stage_slot.width > 0.0
                        && (l.right_drawer.min_x() - l.stage_slot.max_x() - StageLayout::DRAWER_GAP).abs() > 1e-6
                    {
                        return Err(format!(
                            "drawer gap mismatch: got {} expected {}",
                            l.right_drawer.min_x() - l.stage_slot.max_x(),
                            StageLayout::DRAWER_GAP
                        ));
                    }
                    (
                        l.right_drawer.width * l.right_drawer.height,
                        StageLayout::DRAWER_GAP * l.stage_slot.height,
                    )
                } else {
                    if l.stage_slot.max_x() != vis.max_x() {
                        return Err("stage_slot without drawer not flush with right edge".to_string());
                    }
                    (0.0, 0.0)
                };
                let sum_area = l.top_bar.width * l.top_bar.height
                    + l.ribbon_scroll_bar.width * l.ribbon_scroll_bar.height
                    + l.stage_slot.width * l.stage_slot.height
                    + drawer_area
                    + drawer_gap_area;
                let total_area = vis.width * vis.height;
                if (sum_area - total_area).abs() > 1e-6 * total_area.max(1.0) {
                    return Err(format!("area not conserved: sum={} vs total={}", sum_area, total_area));
                }
                // Symmetric 44pt top + 44pt bottom = 88pt total chrome -> Stage ALWAYS gets full vis.height - 88pt!
                if vis.height >= 88.0 && (l.stage_slot.height - (vis.height - 88.0)).abs() > 1e-6 {
                    return Err(format!(
                        "expected stage_slot.height={} for symmetric 44pt top/bottom bars, got {}",
                        vis.height - 88.0,
                        l.stage_slot.height
                    ));
                }
                if vis.height >= 88.0 && (l.top_bar.height != 44.0 || l.ribbon_scroll_bar.height != 44.0) {
                    return Err(format!(
                        "expected 44pt top/bottom symmetry, got top={} bot={}",
                        l.top_bar.height, l.ribbon_scroll_bar.height
                    ));
                }
            }
            Ok(())
        },
    );
}

// ===========================================================================
// Round 3 Shrinking Property-Based Tests (`INV-045`..`INV-051`, `BUG-081`..`BUG-089`)
// ===========================================================================

/// INV-045 / PROP-BUG-084: Flush outer edges (`OUTER_PAD=0, BAR_GAP=0`), `DRAWER_GAP=4`,
/// strict `>= COLUMN_GAP (6pt)` inter-column visual gutter (ZERO `[4, 0]` collapse), equal column
/// widths, exact area bound `k * colW + (k-1) * 6 <= slot.width`, and AppKit<->TopDown symmetry.
#[test]
fn prop_inv_045_flush_outer_edges_6pt_column_gutter_and_4pt_drawer_gap() {
    assert_eq!(StageLayout::OUTER_PAD, 0.0);
    assert_eq!(StageLayout::MARGIN, 0.0);
    assert_eq!(StageLayout::BAR_GAP, 0.0);
    assert_eq!(StageLayout::COLUMN_GAP, 6.0);
    assert_eq!(StageLayout::DRAWER_GAP, 4.0);

    // Prover `#143` witness: `slotW=1204, minWidths=[600, 600]` MUST return None (no 4pt/0pt collapse!)
    assert!(StageLayout::fit_ribbon_columns_zero_overlap(
        Rect::new(0.0, 0.0, 1204.0, 800.0),
        &[600.0, 600.0],
        StageLayout::MIN_RIBBON_COLUMN_WIDTH,
    )
    .is_none());

    check_property(
        "INV-045 flush outer edges + strict >= 6pt column gutter + 4pt drawer gap",
        1000,
        0x4500,
        |rng| {
            let x = rng.gen_f64_range(-3840.0, 3840.0).round();
            let y = rng.gen_f64_range(-2160.0, 2160.0).round();
            let w = rng.gen_f64_range(660.0, 5120.0).round();
            let h = rng.gen_f64_range(400.0, 2880.0).round();
            let cols = rng.gen_range_usize(1, 5);
            let mut mins = Vec::with_capacity(cols);
            for _ in 0..cols {
                mins.push(rng.gen_f64_range(0.0, 900.0).round());
            }
            (Rect::new(x, y, w, h), cols, mins, rng.next_bool())
        },
        |(vis, cols, mins, drawer)| {
            shrink_f64(vis.width)
                .into_iter()
                .filter(|&w| w >= 660.0)
                .map(|w| (Rect::new(vis.x, vis.y, w.round(), vis.height), *cols, mins.clone(), *drawer))
                .collect()
        },
        |(vis, cols, mins, has_drawer)| {
            for l in [StageLayout::compute(*vis, *has_drawer), StageLayout::compute_top_down(*vis, *has_drawer)] {
                if l.stage_slot.min_x() != vis.min_x() {
                    return Err("stage_slot left edge not flush".to_string());
                }
                if l.shows_right_drawer {
                    if l.right_drawer.max_x() != vis.max_x() {
                        return Err("right_drawer right edge not flush".to_string());
                    }
                    let dgap = l.right_drawer.min_x() - l.stage_slot.max_x();
                    if (dgap - StageLayout::DRAWER_GAP).abs() > 1e-6 {
                        return Err(format!("drawer gap {} != 4.0", dgap));
                    }
                } else if l.stage_slot.max_x() != vis.max_x() {
                    return Err("stage_slot right edge not flush without drawer".to_string());
                }

                // `ribbon_columns`
                let rcols = StageLayout::ribbon_columns(l.stage_slot, *cols);
                if !rcols.is_empty() {
                    if rcols[0].min_x() != l.stage_slot.min_x() {
                        return Err("ribbon_columns left edge not flush".to_string());
                    }
                    if rcols.last().unwrap().max_x() != l.stage_slot.max_x() {
                        return Err("ribbon_columns right edge not flush".to_string());
                    }
                    let cw = rcols[0].width;
                    let used = (rcols.len() as f64) * cw + ((rcols.len() - 1) as f64) * StageLayout::COLUMN_GAP;
                    if used > l.stage_slot.width + 1e-6 {
                        return Err(format!("area partition exceeded slot: {} > {}", used, l.stage_slot.width));
                    }
                    for p in rcols.windows(2) {
                        if p[0].width != p[1].width {
                            return Err("ribbon_columns unequal widths".to_string());
                        }
                        if p[1].min_x() - p[0].max_x() < StageLayout::COLUMN_GAP {
                            return Err(format!("ribbon_columns gutter < 6pt: {} vs {}", p[0].max_x(), p[1].min_x()));
                        }
                    }
                }

                // `fit_ribbon_columns_zero_overlap` & `plan_adaptive_columns`
                if let Some(fcols) = StageLayout::fit_ribbon_columns_zero_overlap(
                    l.stage_slot,
                    mins,
                    StageLayout::MIN_RIBBON_COLUMN_WIDTH,
                ) {
                    if fcols.len() >= 2 {
                        if fcols[0].min_x() != l.stage_slot.min_x()
                            || fcols.last().unwrap().max_x() != l.stage_slot.max_x()
                        {
                            return Err("fit_ribbon_columns outer edges not flush".to_string());
                        }
                        for p in fcols.windows(2) {
                            if p[0].width != p[1].width {
                                return Err("fit_ribbon_columns unequal widths".to_string());
                            }
                            if p[1].min_x() - p[0].max_x() < StageLayout::COLUMN_GAP {
                                return Err(format!("fit_ribbon_columns gutter < 6pt: {}", p[1].min_x() - p[0].max_x()));
                            }
                        }
                    }
                }
                let caps: Vec<WindowCapabilities> = mins
                    .iter()
                    .map(|&mw| {
                        let mut c = WindowCapabilities::new();
                        if mw > 0.0 {
                            c.min_w = Some(mw);
                        }
                        c
                    })
                    .collect();
                let plan = plan_adaptive_columns(
                    l.stage_slot,
                    &caps,
                    *cols,
                    StageLayout::MIN_RIBBON_COLUMN_WIDTH,
                );
                for p in plan.column_slots.windows(2) {
                    if p[1].min_x() - p[0].max_x() < StageLayout::COLUMN_GAP {
                        return Err("plan_adaptive_columns gutter < 6pt".to_string());
                    }
                }
                for p in plan.fitted_rects.windows(2) {
                    if p[1].min_x() - p[0].max_x() < StageLayout::COLUMN_GAP {
                        return Err("plan_adaptive_columns fitted_rects gutter < 6pt".to_string());
                    }
                }
            }
            Ok(())
        },
    );
}

/// INV-046 / PROP-BUG-082: Right-grouped unified `44pt` top bar strictly disjoint, zero left/right
/// overflow across `[660, 5120]pt` (plus adversarial sub-660/NaN/Inf widths), all 4 toggle states,
/// both Stage & Spatial modes, and `[Spatial|Stage]` mode switch strictly inside the right group!
#[test]
fn prop_inv_046_bug_082_right_grouped_44pt_top_bar_non_overflow() {
    check_property(
        "INV-046/BUG-082 right-grouped 44pt top bar zero overflow & ordering",
        1000,
        0x4600,
        |rng| {
            let w = match rng.gen_range_usize(0, 8) {
                0 => rng.gen_adversarial_f64(-100.0, 5120.0),
                1 => rng.gen_f64_range(660.0, 1080.0),
                2 => rng.gen_f64_range(0.0, 659.0),
                _ => rng.gen_f64_range(660.0, 5120.0),
            };
            (
                w,
                rng.next_bool(),
                rng.next_bool(),
                rng.next_bool(),
                rng.next_bool(),
                rng.next_bool(),
            )
        },
        |(w, sq, sm, st, md, qe)| {
            shrink_f64(*w)
                .into_iter()
                .map(|sw| (sw, *sq, *sm, *st, *md, *qe))
                .collect()
        },
        |(w, sq, sm, is_stage, has_multi, quota_empty)| {
            let p = TopBarPartition::compute(*w, *sq, *sm, *is_stage, *has_multi, *quota_empty);
            if !p.utility_in_right_group {
                return Err("utility_in_right_group must always be true".to_string());
            }
            if p.bounds.height != 44.0 {
                return Err(format!("expected 44pt height, got {}", p.bounds.height));
            }
            for r in [
                p.bounds,
                p.left_info_rect,
                p.center_rect,
                p.right_group_rect,
                p.contextual_actions_rect,
                p.utility_rect,
                p.workspace_dock_rect,
            ] {
                if !r.is_finite() || r.width < 0.0 || r.height < 0.0 {
                    return Err(format!("invalid rect in TopBarPartition: {:?}", r));
                }
            }
            // Strict left-to-right non-overlapping containment inside `bounds`
            if p.left_info_rect.min_x() < p.bounds.min_x()
                || p.left_info_rect.max_x() > p.center_rect.min_x() + 1e-9
                || p.center_rect.max_x() > p.right_group_rect.min_x() + 1e-9
                || p.right_group_rect.max_x() > p.bounds.max_x() + 1e-9
            {
                return Err(format!("top bar horizontal ordering/containment violated: {:?}", p));
            }
            // Sub-clusters strictly contained & disjoint inside `right_group_rect`
            if p.contextual_actions_rect.min_x() < p.right_group_rect.min_x() - 1e-9
                || p.contextual_actions_rect.max_x() > p.utility_rect.min_x() + 1e-9
                || p.utility_rect.max_x() > p.workspace_dock_rect.min_x() + 1e-9
                || p.workspace_dock_rect.max_x() > p.right_group_rect.max_x() + 1e-9
            {
                return Err(format!("right group sub-cluster overflow: {:?}", p));
            }
            if !*sq && p.quota_rect.is_some() {
                return Err("quota_rect must be None when show_quota=false".to_string());
            }
            if !*sm && p.marquee_rect.is_some() {
                return Err("marquee_rect must be None when show_marquee=false".to_string());
            }
            if let (Some(q), Some(m)) = (p.quota_rect, p.marquee_rect) {
                if q.min_x() < p.center_rect.min_x() - 1e-9
                    || q.max_x() > m.min_x() + 1e-9
                    || m.max_x() > p.center_rect.max_x() + 1e-9
                {
                    return Err(format!("quota/marquee overlap or escape center: {:?} vs {:?}", q, m));
                }
            }
            // Across the operational range `[660, 5120]pt`, guarantee zero clipping of key controls & center!
            if w.is_finite() && (660.0..=5120.0).contains(w) {
                if p.left_info_rect.width < 80.0 {
                    return Err(format!("left info clipped at w={}: {}", w, p.left_info_rect.width));
                }
                if !(60.0..=68.0).contains(&p.utility_width) {
                    return Err(format!("utility_width out of 60..=68 at w={}: {}", w, p.utility_width));
                }
                if p.center_rect.width < 250.0 {
                    return Err(format!("center starved at w={}: {}", w, p.center_rect.width));
                }
                if *sq && p.quota_rect.is_none() {
                    return Err(format!("quota_rect missing at w={}", w));
                }
                if *sm && p.marquee_rect.is_none() {
                    return Err(format!("marquee_rect missing at w={}", w));
                }
            }
            Ok(())
        },
    );
}

/// INV-047 / PROP-BUG-085: Persistent `CapabilityStore` corruption sanitizer, Lyapunov `converged || cm >= 3`
/// invariant, scale-bucket isolation across all 8 DPIs, TTL expiry, LRU cap, 1-shot warm convergence,
/// and 1-click `reset_key`.
#[test]
fn prop_inv_047_bug_085_persistent_capability_store_sanitization_scale_lru_and_warm_hit() {
    let scales = [1000u32, 1250, 1500, 1750, 2000, 2250, 2500, 3000];

    check_property(
        "INV-047/BUG-085 CapabilityStore sanitization, scale isolation, LRU & 1-shot warm hit",
        600,
        0x4700,
        |rng| {
            let max_entries = rng.gen_range_usize(1, 10);
            let ttl = rng.gen_f64_range(60.0, 86_400.0);
            let now = 1_750_000_000.0;
            let s_idx = rng.gen_range_usize(0, scales.len());
            let other_idx = (s_idx + 1 + rng.gen_range_usize(0, scales.len() - 1)) % scales.len();
            let fw = rng.gen_f64_range(200.0, 900.0).round();
            let fh = rng.gen_f64_range(200.0, 700.0).round();
            let corrupt_val = rng.gen_adversarial_f64(-1000.0, 100_000.0);
            let cm = rng.gen_range_usize(0, 20) as u32;
            (max_entries, ttl, now, scales[s_idx], scales[other_idx], fw, fh, corrupt_val, cm)
        },
        |_| vec![],
        |(max_entries, ttl, now, s1, s2, fw, fh, corrupt_val, cm)| {
            // 1. Corrupt/adversarial JSON load never panics and enforces Lyapunov invariant!
            let raw = serde_json::json!({
                "version": 1,
                "records": [
                    {
                        "appKey": "valid-app",
                        "displayScaleMilli": *s1,
                        "capabilities": {
                            "resizableW": false,
                            "resizableH": false,
                            "fixedW": *fw,
                            "fixedH": *fh,
                            "settleTolerance": 6.0,
                            "consecutiveMismatches": *cm,
                            "converged": false
                        },
                        "updatedAt": *now,
                        "confidence": 1.0
                    },
                    {
                        "appKey": "poison-app",
                        "displayScaleMilli": *s1,
                        "capabilities": {
                            "resizableW": true,
                            "resizableH": true,
                            "minW": if corrupt_val.is_finite() { serde_json::json!(-corrupt_val.abs() - 1.0) } else { serde_json::json!("NaN") },
                            "settleTolerance": 6.0,
                            "consecutiveMismatches": 0,
                            "converged": false
                        },
                        "updatedAt": *now,
                        "confidence": 1.0
                    },
                    {
                        "appKey": "stale-app",
                        "displayScaleMilli": *s1,
                        "capabilities": {
                            "resizableW": true,
                            "resizableH": true,
                            "minW": 400.0,
                            "settleTolerance": 6.0,
                            "consecutiveMismatches": 0,
                            "converged": true
                        },
                        "updatedAt": (*now - *ttl - 10.0).max(0.0),
                        "confidence": 1.0
                    }
                ]
            });
            let bytes = serde_json::to_vec(&raw).unwrap();
            let mut store = CapabilityStore::from_json_bytes_with_config(&bytes, *now, *ttl, *max_entries);
            if store.len() > *max_entries {
                return Err("LRU cap violated on load".to_string());
            }
            if store.get_warm("poison-app", *s1, *now).is_some() {
                return Err("poisoned negative/corrupt record survived load".to_string());
            }
            if store.get_warm("stale-app", *s1, *now).is_some() {
                return Err("expired TTL record survived load".to_string());
            }
            let warm = store
                .get_warm("valid-app", *s1, *now)
                .ok_or_else(|| "valid record missing".to_string())?;
            if *cm >= MAX_UNSETTLED_OBSERVATIONS && !warm.converged {
                return Err("Lyapunov invariant violated: cm >= 3 with converged == false".to_string());
            }
            // 2. Scale-bucket isolation (`s2 != s1`)
            if store.get_warm("valid-app", *s2, *now).is_some() {
                return Err(format!("scale-bucket leak: {} hit {}", s1, s2));
            }
            // 3. 1-shot warm convergence (`<= 1` frame, 0 bounce!)
            let slot = Rect::new(0.0, 40.0, 1440.0, 800.0);
            let (fitted, hit) = store.warm_fit("valid-app", *s1, slot, *now);
            if !hit || !slot.contains_rect(fitted) {
                return Err("warm_fit failed or escaped slot".to_string());
            }
            let mut c = warm;
            let out = observe_actual_frame(&mut c, fitted, fitted, ResizableHint::fixed());
            if out != FrameObservationOutcome::Settled || !c.converged {
                return Err(format!("warm hit did not settle in 1 frame: {:?}", out));
            }
            // 4. LRU cap strictly enforced across inserts + 1-click `reset_key`
            for i in 0..(*max_entries + 4) {
                let mut wc = WindowCapabilities::new();
                wc.min_w = Some(300.0 + i as f64);
                store.put(&format!("k-{}", i), *s1, wc, *now + i as f64, 0.9);
                if store.len() > *max_entries {
                    return Err(format!("LRU cap {} exceeded: {}", max_entries, store.len()));
                }
            }
            store.put("reset-me", *s1, WindowCapabilities::new(), *now + 100.0, 1.0);
            store.put("reset-me", *s2, WindowCapabilities::new(), *now + 101.0, 1.0);
            let removed = store.reset_key("reset-me");
            if removed == 0 || store.get_warm("reset-me", *s1, *now + 102.0).is_some()
                || store.get_warm("reset-me", *s2, *now + 102.0).is_some()
            {
                return Err("reset_key failed to clear all scale buckets".to_string());
            }
            if !CapabilityCacheKey::is_valid_scale_milli(CapabilityCacheKey::scale_to_milli(*corrupt_val)) {
                return Err("scale_to_milli returned out-of-range bucket".to_string());
            }
            Ok(())
        },
    );
}

/// INV-048 / PROP-BUG-086/087: Concurrent per-PID `TilingWavePlanner` race-freedom, FIFO order
/// preservation, bijection completeness, `WindowStateFlags` prep safety, and `neighbor_prewarm_ids`.
#[test]
fn prop_inv_048_bug_086_087_per_pid_tiling_waves_state_flags_and_neighbor_prewarm() {
    check_property(
        "INV-048/BUG-086/087 per-PID tiling waves, state flags & neighbor prewarm",
        800,
        0x4800,
        |rng| {
            let n_ops = rng.gen_range_usize(0, 16);
            let mut ops = Vec::with_capacity(n_ops);
            for i in 0..n_ops {
                let pid = match rng.gen_range_usize(0, 6) {
                    0 => 0, // test unknown PID serialization too!
                    k => (k as u32) * 100,
                };
                let flags = WindowStateFlags {
                    is_minimized: rng.gen_range_usize(0, 5) == 0,
                    is_hidden: rng.gen_range_usize(0, 5) == 0,
                    is_native_fullscreen: rng.gen_range_usize(0, 7) == 0,
                    is_utility_palette: rng.gen_range_usize(0, 7) == 0,
                    is_maximized: rng.gen_range_usize(0, 5) == 0,
                };
                ops.push(TilingOp {
                    entity_id: format!("op-{}", i),
                    pid,
                    window_handle: Some((i + 1) as u64),
                    target_rect: Rect::new((i as f64) * 10.0, 0.0, 500.0, 600.0),
                    state_flags: flags,
                    is_sink: rng.gen_range_usize(0, 6) == 0,
                });
            }
            let n_ord = rng.gen_range_usize(0, 20);
            let ordered: Vec<String> = (0..n_ord).map(|i| format!("ent-{}", i)).collect();
            let offset = rng.gen_range_usize(0, 25);
            let vcols = rng.gen_range_usize(0, 5);
            (ops, ordered, offset, vcols)
        },
        |(ops, ordered, offset, vcols)| {
            shrink_vec(ops, |o| vec![o.clone()])
                .into_iter()
                .map(|so| (so, ordered.clone(), *offset, *vcols))
                .collect()
        },
        |(ops, ordered, offset, vcols)| {
            let plan = TilingWavePlanner::plan_waves(99, ops);
            let mut scheduled_count = 0usize;
            let mut seen_entities: HashSet<&str> = HashSet::new();
            let mut per_pid_seq: HashMap<u32, Vec<String>> = HashMap::new();

            for (w_idx, wave) in plan.waves.iter().enumerate() {
                if wave.wave_index != w_idx {
                    return Err("wave_index mismatch".to_string());
                }
                let mut pids_in_wave: HashSet<u32> = HashSet::new();
                let mut zero_pid_in_wave = false;
                for op in &wave.ops {
                    if !op.is_sink && !op.state_flags.is_tileable() {
                        return Err("non-tileable fullscreen/palette op scheduled!".to_string());
                    }
                    if op.pid == 0 {
                        if zero_pid_in_wave {
                            return Err("two pid==0 ops in same concurrent wave!".to_string());
                        }
                        zero_pid_in_wave = true;
                    } else if !pids_in_wave.insert(op.pid) {
                        return Err(format!("same-PID race in wave {}: pid={}", w_idx, op.pid));
                    }
                    if !seen_entities.insert(op.entity_id.as_str()) {
                        return Err(format!("duplicate scheduled entity: {}", op.entity_id));
                    }
                    per_pid_seq.entry(op.pid).or_default().push(op.entity_id.clone());
                    scheduled_count += 1;
                }
            }
            for skipped in &plan.skipped_entity_ids {
                if !seen_entities.insert(skipped.as_str()) {
                    return Err(format!("entity both scheduled and skipped: {}", skipped));
                }
            }
            // Bijection completeness: every input op accounted for exactly once!
            if scheduled_count + plan.skipped_entity_ids.len() != ops.len() {
                return Err("bijection violation: dropped or duplicated op".to_string());
            }
            // Per-PID FIFO order preservation across waves!
            for (&pid, actual_order) in &per_pid_seq {
                let expected_order: Vec<String> = ops
                    .iter()
                    .filter(|o| o.pid == pid && (o.is_sink || o.state_flags.is_tileable()))
                    .map(|o| o.entity_id.clone())
                    .collect();
                if actual_order != &expected_order {
                    return Err(format!("per-PID FIFO broken for pid {}", pid));
                }
            }
            // State-flag prep safety: fullscreen & utility palettes NEVER return Tile* actions
            for op in ops {
                let act = op.state_flags.prep_action();
                if op.state_flags.is_native_fullscreen && act != WindowPrepAction::SkipNativeFullscreen {
                    return Err("native fullscreen not skipped".to_string());
                }
                if !op.state_flags.is_native_fullscreen
                    && op.state_flags.is_utility_palette
                    && act != WindowPrepAction::SkipUtilityPalette
                {
                    return Err("utility palette not skipped".to_string());
                }
                if op.state_flags.is_utility_palette || op.state_flags.is_native_fullscreen {
                    let role = classify_window_role_with_state(
                        true,
                        false,
                        false,
                        false,
                        Rect::new(0.0, 0.0, 500.0, 400.0),
                        None,
                        op.state_flags,
                    );
                    if role != WindowRole::Utility {
                        return Err("palette/fullscreen promoted out of Utility role".to_string());
                    }
                }
            }

            // Predictive `neighbor_prewarm_ids` soundness: subset of ordered, disjoint from visible, <= 2 unique
            let _ = neighbor_prewarm_ids(ordered, usize::MAX, usize::MAX);
            let prewarm = neighbor_prewarm_ids(ordered, *offset, *vcols);
            if prewarm.len() > 2 {
                return Err(format!("neighbor_prewarm_ids exceeded 2: {:?}", prewarm));
            }
            let cols = (*vcols).max(1);
            let max_off = ordered.len().saturating_sub(cols);
            let start = (*offset).min(max_off);
            let end = ordered.len().min(start.saturating_add(cols));
            let visible_set: HashSet<&str> = ordered[start..end].iter().map(String::as_str).collect();
            let mut pw_seen: HashSet<&str> = HashSet::new();
            for id in &prewarm {
                if visible_set.contains(id.as_str()) {
                    return Err(format!("prewarm leaked visible ID: {}", id));
                }
                if !ordered.contains(id) {
                    return Err(format!("prewarm invented unknown ID: {}", id));
                }
                if !pw_seen.insert(id.as_str()) {
                    return Err(format!("duplicate prewarm ID: {}", id));
                }
            }
            Ok(())
        },
    );
}

/// INV-049 / PROP-BUG-088: Optimal terminal character-grid snapping (`grid_base + k * grid_step <= slot_dim`),
/// optimal aspect-ratio locked enclosed fitting honoring single-axis `fixed_w/h` & `min/max`,
/// exact bitwise idempotence `fit(fit(slot, c), c) == fit(slot, c)`, and terminal never false-locking `fixed_h`.
#[test]
fn prop_inv_049_bug_088_optimal_grid_and_aspect_fit_bitwise_idempotence_and_terminal_no_lock() {
    check_property(
        "INV-049/BUG-088 optimal grid & aspect fitting + bitwise idempotence",
        1000,
        0x4900,
        |rng| {
            let slot = Rect::new(
                rng.gen_f64_range(-1000.0, 1000.0).round(),
                rng.gen_f64_range(-1000.0, 1000.0).round(),
                rng.gen_f64_range(120.0, 2560.0),
                rng.gen_f64_range(120.0, 1440.0),
            );
            let mode = rng.gen_range_usize(0, 4);
            let mut caps = WindowCapabilities::new();
            match mode {
                0 => {
                    // Terminal character-grid (fractional and integer steps + chrome base)
                    caps.grid_step_w = Some(rng.gen_f64_range(2.0, 32.0));
                    caps.grid_step_h = Some(rng.gen_f64_range(2.0, 32.0));
                    caps.grid_base_w = Some(rng.gen_f64_range(0.0, 48.0));
                    caps.grid_base_h = Some(rng.gen_f64_range(0.0, 64.0));
                }
                1 => {
                    // Pure aspect-ratio locked with optional min/max
                    caps.aspect_ratio = Some(rng.gen_f64_range(0.4, 3.0));
                    if rng.next_bool() {
                        caps.min_w = Some(rng.gen_f64_range(100.0, 500.0));
                    }
                    if rng.next_bool() {
                        caps.min_h = Some(rng.gen_f64_range(100.0, 400.0));
                    }
                }
                2 => {
                    // Single-axis fixed + aspect ratio (`#143` counterexample family!)
                    caps.aspect_ratio = Some(rng.gen_f64_range(0.5, 2.5));
                    if rng.next_bool() {
                        caps.fixed_w = Some(rng.gen_f64_range(150.0, 900.0));
                    } else {
                        caps.fixed_h = Some(rng.gen_f64_range(150.0, 900.0));
                    }
                }
                _ => {
                    // Both fixed or mixed bounds
                    caps.fixed_w = Some(rng.gen_f64_range(150.0, 800.0));
                    caps.fixed_h = Some(rng.gen_f64_range(150.0, 800.0));
                    caps.aspect_ratio = if rng.next_bool() { Some(1.5) } else { None };
                }
            }
            (slot, caps)
        },
        |(slot, caps)| {
            shrink_f64(slot.width)
                .into_iter()
                .filter(|&w| w >= 120.0)
                .map(|w| (Rect::new(slot.x, slot.y, w, slot.height), caps.clone()))
                .collect()
        },
        |(slot, caps)| {
            let f1 = fit_window_in_slot(*slot, caps);
            if !slot.contains_rect(f1) {
                return Err(format!("fitted {:?} escaped slot {:?}", f1, slot));
            }
            // Exact bitwise idempotence!
            let f2 = fit_window_in_slot(f1, caps);
            if f1 != f2 {
                return Err(format!("not bitwise idempotent: f1={:?} f2={:?} caps={:?}", f1, f2, caps));
            }
            // Single-axis fixed preservation (`#143`)
            if let Some(fw) = caps.fixed_w {
                let expected_w = fw.min(slot.width);
                if (f1.width - expected_w).abs() > 1e-6 {
                    return Err(format!("fixed_w violated: got {} expected {}", f1.width, expected_w));
                }
            }
            if let Some(fh) = caps.fixed_h {
                let expected_h = fh.min(slot.height);
                if (f1.height - expected_h).abs() > 1e-6 {
                    return Err(format!("fixed_h violated: got {} expected {}", f1.height, expected_h));
                }
            }
            // Terminal grid maximality: adding one more step MUST exceed slot dimension!
            if caps.aspect_ratio.is_none() && caps.fixed_w.is_none() {
                if let Some(step) = caps.grid_step_w {
                    let base = caps.grid_base_w.unwrap_or(0.0);
                    if slot.width >= base && f1.width >= base {
                        if f1.width + step <= slot.width - 1e-9 {
                            return Err(format!(
                                "grid snap not maximal: f1.w={} + step={} <= slot.w={}",
                                f1.width, step, slot.width
                            ));
                        }
                    }
                }
            }
            Ok(())
        },
    );
}

/// INV-050: Windows `columnGap = 6pt` mixed-DPI physical gutter preservation across ALL 8 DPI
/// scales (`100%, 125%, 150%, 175%, 200%, 225%, 250%, 300%`) and negative virtual desktop origins!
#[test]
fn prop_inv_050_windows_6pt_mixed_dpi_physical_gutter_preservation() {
    let dpis = [1.0_f64, 1.25, 1.5, 1.75, 2.0, 2.25, 2.5, 3.0];
    check_property(
        "INV-050 Windows 6pt mixed-DPI endpoint-rounded physical gutter",
        1000,
        0x5000,
        |rng| {
            let scale = dpis[rng.gen_range_usize(0, dpis.len())];
            let ox = rng.gen_f64_range(-7680.0, 7680.0).round();
            let oy = rng.gen_f64_range(-4320.0, 4320.0).round();
            let w = rng.gen_f64_range(660.0, 3840.0).round();
            let h = rng.gen_f64_range(480.0, 2160.0).round();
            let cols = rng.gen_range_usize(2, 4); // 2 or 3 cols
            (scale, ox, oy, Rect::new(0.0, 0.0, w, h), cols)
        },
        |_| vec![],
        |(scale, ox, oy, vis, cols)| {
            let layout = StageLayout::compute_top_down(*vis, false);
            let mins = vec![0.0_f64; *cols];
            if let Some(logical_cols) = StageLayout::fit_ribbon_columns_zero_overlap(
                layout.stage_slot,
                &mins,
                StageLayout::MIN_RIBBON_COLUMN_WIDTH,
            ) {
                let phys_cols: Vec<Rect> = logical_cols
                    .iter()
                    .map(|&r| StageLayout::logical_to_physical_endpoint_rounded(r, *ox, *oy, *scale, *scale))
                    .collect();
                let min_phys_gutter = (StageLayout::COLUMN_GAP * *scale).floor();
                for pair in phys_cols.windows(2) {
                    let gap_px = pair[1].min_x() - pair[0].max_x();
                    if gap_px < min_phys_gutter {
                        return Err(format!(
                            "physical gutter violated at scale={} ox={}: gap_px={} < floor(6*scale)={}",
                            scale, ox, gap_px, min_phys_gutter
                        ));
                    }
                    if pair[0].overlaps_strictly(pair[1]) {
                        return Err("physical overlap detected!".to_string());
                    }
                }
            }
            Ok(())
        },
    );
}

/// INV-051 / PROP-BUG-081 & PROP-BUG-083: External-launch auto-adoption FSM truth-table &
/// anti-recursion temporal guard + Z-order displaced-window sink across arbitrary stack permutations.
#[test]
fn prop_inv_051_bug_081_083_external_adoption_fsm_anti_recursion_and_z_order_sink() {
    check_property(
        "INV-051/BUG-081/083 external-launch adoption FSM, anti-recursion & Z-order sink",
        800,
        0x5100,
        |rng| {
            let role = match rng.gen_range_usize(0, 4) {
                0 => WindowRole::Main,
                1 => WindowRole::Sheet,
                2 => WindowRole::Popup,
                _ => WindowRole::Utility,
            };
            let visible_ids = vec!["tiled-0".to_string(), "tiled-1".to_string()];
            let visible_pids = vec![100u32, 200u32];
            let entity_id = match rng.gen_range_usize(0, 4) {
                0 => Some("tiled-0".to_string()),
                1 => Some("stranger-new".to_string()),
                2 => Some("stranger-2".to_string()),
                _ => None,
            };
            let fg_pid = match rng.gen_range_usize(0, 3) {
                0 => 100,
                1 => 300,
                _ => 400,
            };
            let inp = ForegroundActivationInput {
                stage_active: rng.next_bool(),
                is_own_stage_app: rng.gen_range_usize(0, 5) == 0,
                is_accessory_or_overlay: rng.gen_range_usize(0, 5) == 0,
                is_on_stage_display: rng.gen_range_usize(0, 5) != 0,
                within_programmatic_grace: rng.gen_range_usize(0, 4) == 0,
                is_manageable_regular_window: rng.gen_range_usize(0, 5) != 0,
                window_role: role,
                state_flags: WindowStateFlags {
                    is_minimized: false,
                    is_hidden: false,
                    is_native_fullscreen: rng.gen_range_usize(0, 6) == 0,
                    is_utility_palette: rng.gen_range_usize(0, 6) == 0,
                    is_maximized: false,
                },
                entity_id,
                window_id: (rng.gen_range_usize(0, 50) as u64),
                visible_tiled_entity_ids: visible_ids,
                visible_tiled_pids: visible_pids,
                foreground_pid: fg_pid,
            };
            // Random Z-order stack of 6 windows including targets 10, 20, backdrop 99, and displaced 30, 40, 50
            let mut stack = vec![10u64, 20, 30, 40, 50, 99];
            for i in (1..stack.len()).rev() {
                let j = rng.gen_range_usize(0, i + 1);
                stack.swap(i, j);
            }
            (inp, stack)
        },
        |_| vec![],
        |(inp, stack)| {
            let dec = classify_foreground_activation(inp);
            // Safety invariants: non-manageable/inactive/own/overlay/other-display/fullscreen/palette -> ALWAYS Ignore!
            let must_ignore = !inp.stage_active
                || inp.is_own_stage_app
                || inp.is_accessory_or_overlay
                || !inp.is_on_stage_display
                || inp.state_flags.is_native_fullscreen
                || inp.state_flags.is_utility_palette
                || inp.window_role == WindowRole::Utility;
            if must_ignore && dec != AdoptionDecision::IgnoreNonManageable {
                return Err(format!("must ignore non-manageable activation, got {:?}", dec));
            }
            // Anti-recursion: programmatic grace MUST NEVER adopt a new external app!
            if inp.within_programmatic_grace {
                if matches!(dec, AdoptionDecision::AdoptNewOrExternalApp { .. }) {
                    return Err("adopted external app during programmatic grace window!".to_string());
                }
            }
            // Already tiled visible main window -> NEVER re-adopts!
            if let AdoptionDecision::AdoptNewOrExternalApp { ref entity_id } = dec {
                if inp.visible_tiled_entity_ids.contains(entity_id) {
                    return Err("re-adopted already visible tiled entity!".to_string());
                }
            }

            // Temporal anti-recursion check on `AdoptionGuard`: immediate burst CANNOT double-adopt!
            let mut guard = AdoptionGuard::new();
            let first = guard.evaluate(inp.clone(), 1000.0);
            if matches!(first, AdoptionDecision::AdoptNewOrExternalApp { .. }) {
                let echo = guard.evaluate(inp.clone(), 1000.05);
                if matches!(echo, AdoptionDecision::AdoptNewOrExternalApp { .. }) {
                    return Err("AdoptionGuard allowed recursive echo adoption at +50ms!".to_string());
                }
            }

            // Z-order displaced-window sink (`BUG-083`): EVERY non-target above backdrop is caught!
            let targets = [10u64, 20u64];
            let backdrop = 99u64;
            let to_sink = StageLayout::displaced_windows_above_backdrop(stack, &targets, backdrop);
            let bd_pos = stack.iter().position(|&w| w == backdrop).unwrap();
            for &wid in &stack[..bd_pos] {
                let is_target = targets.contains(&wid);
                let in_sink = to_sink.contains(&wid);
                if !is_target && !in_sink {
                    return Err(format!("displaced wid {} above backdrop missed in stack {:?}", wid, stack));
                }
                if is_target && in_sink {
                    return Err(format!("active target wid {} erroneously sunk!", wid));
                }
            }
            for &wid in &stack[bd_pos..] {
                if to_sink.contains(&wid) {
                    return Err(format!("window {} already below backdrop was redundantly sunk!", wid));
                }
            }
            Ok(())
        },
    );
}

// ===========================================================================
// Round 4 Shrinking Property-Based Tests:
// - 44pt Top/Bottom Symmetry (including degenerate H < 88 & all 8 DPIs)
// - Widened Strictly-Monotonic BottomRailPartition
// - BUG-101 WindowCapabilities::reconciled_with_live_window_size Self-Heal
// ===========================================================================

#[test]
fn prop_round4_44pt_symmetry_degenerate_heights_and_all_8_dpis() {
    let dpis = [100u32, 125, 150, 175, 200, 225, 250, 300];
    check_property(
        "Round4 44pt top/bottom symmetry, degenerate H<88 & exact integer px across 8 DPIs",
        1000,
        0x4444,
        |rng| {
            let h = match rng.gen_range_usize(0, 4) {
                0 => rng.gen_f64_range(0.0, 88.0),
                1 => rng.gen_f64_range(88.0, 400.0).round(),
                _ => rng.gen_f64_range(400.0, 2400.0).round(),
            };
            let w = rng.gen_f64_range(320.0, 5120.0).round();
            let y = rng.gen_f64_range(-2000.0, 2000.0).round();
            let dpi_pct = dpis[rng.gen_range_usize(0, dpis.len())];
            (Rect::new(0.0, y, w, h), rng.next_bool(), dpi_pct)
        },
        |(vis, drawer, dpi)| {
            shrink_f64(vis.height)
                .into_iter()
                .filter(|&h| h >= 0.0)
                .map(|h| (Rect::new(vis.x, vis.y, vis.width, h), *drawer, *dpi))
                .collect()
        },
        |(vis, has_drawer, dpi_pct)| {
            let ak = StageLayout::compute(*vis, *has_drawer);
            let td = StageLayout::compute_top_down(*vis, *has_drawer);
            for l in [ak, td] {
                if l.top_bar.height < 0.0 || l.ribbon_scroll_bar.height < 0.0 || l.stage_slot.height < 0.0 {
                    return Err(format!("negative height in {:?}", l));
                }
                if l.top_bar.overlaps_strictly(l.ribbon_scroll_bar)
                    || l.stage_slot.overlaps_strictly(l.top_bar)
                    || l.stage_slot.overlaps_strictly(l.ribbon_scroll_bar)
                {
                    return Err(format!("overlap in {:?}", l));
                }
                if vis.height >= 88.0 {
                    if (l.top_bar.height - 44.0).abs() > 1e-9 || (l.ribbon_scroll_bar.height - 44.0).abs() > 1e-9 {
                        return Err(format!("non-44pt symmetry for H={}: {:?}", vis.height, l));
                    }
                } else if l.stage_slot.height > 1e-9 {
                    return Err(format!("expected zero stage_slot height for H={} < 88, got {}", vis.height, l.stage_slot.height));
                }
            }
            if (ak.top_bar.height - td.top_bar.height).abs() > 1e-9
                || (ak.ribbon_scroll_bar.height - td.ribbon_scroll_bar.height).abs() > 1e-9
            {
                return Err(format!("AppKit vs TopDown height asymmetry for H={}", vis.height));
            }
            // Exact integer pixel heights across ALL 8 Windows DPIs (100%..300%) for 44pt bars!
            let scale = *dpi_pct as f64 / 100.0;
            let expected_px = 44.0 * scale;
            if (expected_px - expected_px.round()).abs() > 1e-12 {
                return Err(format!("44pt * {}% is not an exact integer px: {}", dpi_pct, expected_px));
            }
            if vis.height >= 88.0 {
                let local_vis = Rect::new(0.0, 0.0, vis.width, vis.height);
                let l_td = StageLayout::compute_top_down(local_vis, *has_drawer);
                let p_top = StageLayout::logical_to_physical_endpoint_rounded(l_td.top_bar, 0.0, 0.0, scale, scale);
                let p_bot = StageLayout::logical_to_physical_endpoint_rounded(l_td.ribbon_scroll_bar, 0.0, 0.0, scale, scale);
                if (p_top.height - expected_px).abs() > 1e-9 || (p_bot.height - expected_px).abs() > 1e-9 {
                    return Err(format!(
                        "physical 44pt symmetry violated at {}% DPI: top={} bot={} expected={}",
                        dpi_pct, p_top.height, p_bot.height, expected_px
                    ));
                }
            }
            Ok(())
        },
    );
}

#[test]
fn prop_round4_bottom_rail_partition_widened_monotonic_and_zero_overflow() {
    check_property(
        "Round4 BottomRailPartition widened monotonic track, no dead slider & zero overflow",
        1000,
        0x44B0,
        |rng| {
            let w1 = match rng.gen_range_usize(0, 6) {
                0 => rng.gen_adversarial_f64(-200.0, 5120.0),
                1 => rng.gen_f64_range(0.0, 660.0),
                _ => rng.gen_f64_range(660.0, 5120.0),
            };
            let w2 = if w1.is_finite() && (660.0..=5120.0).contains(&w1) {
                rng.gen_f64_range(w1, 5120.0)
            } else {
                rng.gen_f64_range(660.0, 5120.0)
            };
            let dock_enabled = rng.next_bool();
            let max_inline = rng.gen_range_usize(0, 11);
            let has_scroll = rng.next_bool();
            let has_ret = rng.next_bool();
            (w1, w2, dock_enabled, max_inline, has_scroll, has_ret)
        },
        |(w1, w2, de, mi, hs, hr)| {
            shrink_f64(*w1)
                .into_iter()
                .map(|sw| (sw, *w2, *de, *mi, *hs, *hr))
                .collect()
        },
        |(w1, w2, dock_enabled, max_inline, has_scroll, has_ret)| {
            let p1 = BottomRailPartition::compute(*w1, *dock_enabled, *max_inline, *has_scroll, *has_ret);
            if p1.height != 44.0 {
                return Err(format!("expected 44pt height, got {}", p1.height));
            }
            for r in [p1.bounds, p1.switcher_rect, p1.app_track_rect] {
                if !r.is_finite() || r.width < 0.0 || r.height < 0.0 {
                    return Err(format!("invalid rect in BottomRailPartition: {:?}", r));
                }
            }
            // Zero overflow for ALL W >= 0
            if p1.fixed_chrome_width < 0.0
                || p1.app_track_width < 0.0
                || p1.fixed_chrome_width + p1.app_track_width > p1.total_width + 1e-9
                || p1.switcher_rect.min_x() < p1.bounds.min_x() - 1e-9
                || p1.switcher_rect.max_x() > p1.app_track_rect.min_x() + 1e-9
                || p1.app_track_rect.max_x() > p1.bounds.max_x() + 1e-9
                || p1.switcher_rect.min_y() < p1.bounds.min_y()
                || p1.switcher_rect.max_y() > p1.bounds.max_y()
                || p1.app_track_rect.min_y() < p1.bounds.min_y()
                || p1.app_track_rect.max_y() > p1.bounds.max_y()
                || (!p1.switcher_rect.is_empty() && !p1.bounds.contains_rect(p1.switcher_rect))
                || (!p1.app_track_rect.is_empty() && !p1.bounds.contains_rect(p1.app_track_rect))
                || p1.switcher_rect.overlaps_strictly(p1.app_track_rect)
            {
                return Err(format!("bottom rail overflow/overlap at w={}: {:?}", w1, p1));
            }
            // Never show dead slider when !has_scroll_range
            if !*has_scroll && (p1.show_slider_track || p1.slider_width > 0.0) {
                return Err(format!("dead slider shown when !has_scroll_range: {:?}", p1));
            }
            if w1.is_finite() && *w1 >= 660.0 && *w1 <= 5120.0 {
                if p1.app_track_width < 240.0 {
                    return Err(format!("app_track_width < 240 at w={}: {}", w1, p1.app_track_width));
                }
                if *w1 >= 1000.0 && p1.app_track_width + 1e-9 < (240.0_f64).max(0.55 * *w1) {
                    return Err(format!(
                        "app_track_width {} < 0.55*{}={} (dock={}, inline={}, scroll={}, ret={})",
                        p1.app_track_width, w1, 0.55 * *w1, dock_enabled, max_inline, has_scroll, has_ret
                    ));
                }
                // Monotonic growth across [660, 5120]!
                let p2 = BottomRailPartition::compute(*w2, *dock_enabled, *max_inline, *has_scroll, *has_ret);
                if p2.app_track_width + 1e-9 < p1.app_track_width {
                    return Err(format!(
                        "app_track_width NOT monotonic: w1={} -> {} > w2={} -> {}",
                        w1, p1.app_track_width, w2, p2.app_track_width
                    ));
                }
            }
            Ok(())
        },
    );
}

#[test]
fn prop_round4_bug101_reconciled_with_live_window_size_self_heal() {
    check_property(
        "Round4 BUG-101 reconciled_with_live_window_size heals stale bounds & preserves genuine caps",
        800,
        0xB101,
        |rng| {
            let live_w = rng.gen_f64_range(160.0, 2400.0).round();
            let live_h = rng.gen_f64_range(110.0, 1600.0).round();
            let stale_w = rng.gen_f64_range(160.0, 1200.0).round();
            let stale_h = rng.gen_f64_range(110.0, 900.0).round();
            let mode = rng.gen_range_usize(0, 5);
            (live_w, live_h, stale_w, stale_h, mode)
        },
        |(lw, lh, sw, sh, m)| {
            shrink_f64(*lw)
                .into_iter()
                .filter(|&w| w >= 160.0)
                .map(|w| (w, *lh, *sw, *sh, *m))
                .collect()
        },
        |(live_w, live_h, stale_w, stale_h, mode)| {
            let mut caps = WindowCapabilities::new();
            match mode {
                0 => {
                    caps.fixed_w = Some(*stale_w);
                    caps.fixed_h = Some(*stale_h);
                    caps.resizable_w = false;
                    caps.resizable_h = false;
                    let rec = caps.reconciled_with_live_window_size(*live_w, *live_h);
                    let contradicts = (*live_w - *stale_w).abs() > 24.0 || (*live_h - *stale_h).abs() > 24.0;
                    if contradicts && rec != WindowCapabilities::new() {
                        return Err(format!("stale fixed {:?} not healed for live ({}, {})", caps, live_w, live_h));
                    }
                    if !contradicts && rec != caps {
                        return Err(format!("genuine fixed {:?} falsely reset for live ({}, {})", caps, live_w, live_h));
                    }
                }
                1 => {
                    caps.min_w = Some(*stale_w);
                    let rec = caps.reconciled_with_live_window_size(*live_w, *live_h);
                    let contradicts = *live_w < *stale_w - 24.0;
                    if contradicts && rec != WindowCapabilities::new() {
                        return Err(format!("stale min_w={} not healed for live_w={}", stale_w, live_w));
                    }
                    if !contradicts && rec != caps {
                        return Err(format!("genuine min_w={} falsely reset for live_w={}", stale_w, live_w));
                    }
                }
                2 => {
                    caps.max_w = Some(*stale_w);
                    let rec = caps.reconciled_with_live_window_size(*live_w, *live_h);
                    let contradicts = *live_w > *stale_w + 24.0;
                    if contradicts && rec != WindowCapabilities::new() {
                        return Err(format!("stale max_w={} not healed for live_w={}", stale_w, live_w));
                    }
                    if !contradicts && rec != caps {
                        return Err(format!("genuine max_w={} falsely reset for live_w={}", stale_w, live_w));
                    }
                }
                3 => {
                    let ar = (*stale_w / *stale_h).clamp(0.25, 4.0);
                    caps.aspect_ratio = Some(ar);
                    let rec = caps.reconciled_with_live_window_size(*live_w, *live_h);
                    let live_ar = *live_w / *live_h;
                    let contradicts = (live_ar - ar).abs() / ar > 0.15;
                    if contradicts && rec != WindowCapabilities::new() {
                        return Err(format!("stale aspect {} not healed for live_ar={}", ar, live_ar));
                    }
                    if !contradicts && rec != caps {
                        return Err(format!("valid aspect {} falsely reset for live_ar={}", ar, live_ar));
                    }
                }
                _ => {
                    caps.access_denied = true;
                    caps.fixed_w = Some(*stale_w);
                    caps.fixed_h = Some(*stale_h);
                    let rec = caps.reconciled_with_live_window_size(*live_w, *live_h);
                    let contradicts = (*live_w - *stale_w).abs() > 24.0 || (*live_h - *stale_h).abs() > 24.0;
                    if contradicts && (rec.access_denied || rec != WindowCapabilities::new()) {
                        return Err("stale access_denied not healed on replacement window".to_string());
                    }
                    if !contradicts && !rec.access_denied {
                        return Err("matching elevated access_denied falsely reset".to_string());
                    }
                }
            }
            Ok(())
        },
    );
}

// ===========================================================================
// Round 5 PBTs (`BUG-111..118`, `INV-060..065`)
// ===========================================================================

/// PROP-BUG-111: Transient menus, extension popups, omnibox dropdowns & system overlays
/// ALWAYS classify as `TransientMenuOrPopover` or `SystemOverlayOrNotification`, NEVER
/// materialize Stage entities, and `classify_foreground_activation` ALWAYS returns `IgnoreNonManageable`.
#[test]
fn prop_round5_bug111_transient_menus_and_system_overlays_never_adopt_or_materialize() {
    check_property(
        "BUG-111 transient menus & system overlays never materialize or adopt",
        600,
        0xB111,
        |rng| {
            let kind = rng.gen_range_usize(0, 7);
            let x = rng.gen_f64_range(-200.0, 2000.0).round();
            let y = rng.gen_f64_range(-100.0, 1200.0).round();
            let w = rng.gen_f64_range(120.0, 1400.0).round();
            let h = rng.gen_f64_range(80.0, 700.0).round();
            (kind, x, y, w, h)
        },
        |&(kind, x, y, w, h)| {
            shrink_f64(w)
                .into_iter()
                .filter(|&sw| sw >= 120.0)
                .map(|sw| (kind, x, y, sw, h))
                .collect()
        },
        |&(kind, x, y, w, h)| {
            let input = match kind {
                0 => WindowClassInput {
                    // System Notification Center
                    pre: PreClassifyInput {
                        is_regular_app: false,
                        layer: 21,
                        rect: Rect::new(x, y, w, h),
                        title: "Notification Center".to_string(),
                        bundle_id: "com.apple.notificationcenterui".to_string(),
                        ..PreClassifyInput::default()
                    },
                    ..WindowClassInput::default()
                },
                1 => WindowClassInput {
                    // Chrome omnibox dropdown: untitled flat strip (`h < 220 && w/h > 5.0`)
                    pre: PreClassifyInput {
                        rect: Rect::new(x, y, w.max(600.0), (h.min(180.0)).min((w.max(600.0) / 5.5).floor()).max(80.0)),
                        title: String::new(),
                        bundle_id: "com.google.Chrome".to_string(),
                        has_main_sibling: true,
                        ..PreClassifyInput::default()
                    },
                    ..WindowClassInput::default()
                },
                2 => WindowClassInput {
                    // Chrome extension popup: non-modal buttonless AXDialog
                    pre: PreClassifyInput {
                        rect: Rect::new(x, y, w, h),
                        title: "1Password".to_string(),
                        bundle_id: "com.google.Chrome".to_string(),
                        has_main_sibling: true,
                        ..PreClassifyInput::default()
                    },
                    role: "AXWindow".to_string(),
                    subrole: "AXDialog".to_string(),
                    ..WindowClassInput::default()
                },
                3 => WindowClassInput {
                    // AXMenu / AXPopover
                    pre: PreClassifyInput {
                        rect: Rect::new(x, y, w, h),
                        title: "Menu".to_string(),
                        bundle_id: "com.google.Chrome".to_string(),
                        ..PreClassifyInput::default()
                    },
                    role: "AXMenu".to_string(),
                    ..WindowClassInput::default()
                },
                4 => WindowClassInput {
                    // Win32 `#32768` / `Chrome_WidgetWin_2` menu class
                    pre: PreClassifyInput {
                        rect: Rect::new(x, y, w, h),
                        title: "Context Menu".to_string(),
                        window_class_name: if (x as i64) % 2 == 0 {
                            "#32768".to_string()
                        } else {
                            "Chrome_WidgetWin_2".to_string()
                        },
                        ..PreClassifyInput::default()
                    },
                    ..WindowClassInput::default()
                },
                5 => WindowClassInput {
                    // Offscreen untitled ghost window
                    pre: PreClassifyInput {
                        is_on_screen: false,
                        rect: Rect::new(x, y, w, h),
                        title: String::new(),
                        bundle_id: "com.anthropic.claudefordesktop".to_string(),
                        ..PreClassifyInput::default()
                    },
                    ..WindowClassInput::default()
                },
                _ => WindowClassInput {
                    // Spotlight / IME / ScreenCapture overlay
                    pre: PreClassifyInput {
                        rect: Rect::new(x, y, w, h),
                        title: "Spotlight".to_string(),
                        bundle_id: "com.apple.Spotlight".to_string(),
                        ..PreClassifyInput::default()
                    },
                    ..WindowClassInput::default()
                },
            };

            let cls = classify_window_class(&input);
            if !cls.is_ignored() || cls.creates_stage_entity() || cls.legacy_role() != WindowRole::Utility {
                return Err(format!("kind={} misclassified as {:?}", kind, cls));
            }
            let fg = ForegroundActivationInput {
                stage_active: true,
                is_own_stage_app: false,
                is_accessory_or_overlay: false,
                is_on_stage_display: true,
                within_programmatic_grace: false,
                is_manageable_regular_window: true,
                window_role: cls.legacy_role(),
                state_flags: WindowStateFlags::default(),
                entity_id: Some("ghost-entity".to_string()),
                window_id: 9001,
                visible_tiled_entity_ids: vec!["main-1".to_string()],
                visible_tiled_pids: vec![101],
                foreground_pid: 202,
            };
            let d1 = classify_foreground_activation(&fg);
            let d2 = classify_foreground_activation_with_class(&fg, cls);
            if d1 != AdoptionDecision::IgnoreNonManageable || d2 != AdoptionDecision::IgnoreNonManageable {
                return Err(format!("transient/overlay adopted: {:?} / {:?}", d1, d2));
            }
            Ok(())
        },
    );
}

/// PROP-BUG-112 / INV-061: `StageLayout::clamp_media_lightbox_rect` preserves exact identity inside
/// `safe`, pure 2D translation preserving width/height bit-for-bit when fitting, proportional
/// downscale (`scale < 1`, aspect cross error `<= max(r.w, r.h)`) when oversized, NaN/Inf safety,
/// and strict idempotence `f(f(r)) == f(r)`.
#[test]
fn prop_round5_bug112_media_lightbox_clamp_identity_translate_downscale_idempotence() {
    check_property(
        "BUG-112 clamp_media_lightbox_rect containment, aspect preservation & idempotence",
        1000,
        0xB112,
        |rng| {
            let safe = Rect::new(
                rng.gen_f64_range(-1000.0, 1000.0).round(),
                rng.gen_f64_range(0.0, 200.0).round(),
                rng.gen_f64_range(360.0, 2560.0).round(),
                rng.gen_f64_range(240.0, 1600.0).round(),
            );
            let mode = rng.gen_range_usize(0, 4);
            let rect = match mode {
                0 => {
                    // Strictly inside safe
                    let rw = rng.gen_f64_range(80.0, safe.width);
                    let rh = rng.gen_f64_range(60.0, safe.height);
                    let rx = rng.gen_f64_range(safe.min_x(), (safe.max_x() - rw).max(safe.min_x()));
                    let ry = rng.gen_f64_range(safe.min_y(), (safe.max_y() - rh).max(safe.min_y()));
                    Rect::new(rx, ry, rw, rh)
                }
                1 => {
                    // Fits inside safe, out of bounds on X and/or Y
                    let rw = rng.gen_f64_range(120.0, safe.width);
                    let rh = rng.gen_f64_range(80.0, safe.height);
                    let rx = rng.gen_f64_range(safe.min_x() - 600.0, safe.max_x() + 400.0);
                    let ry = rng.gen_f64_range(safe.min_y() - 300.0, safe.max_y() + 300.0);
                    Rect::new(rx, ry, rw, rh)
                }
                2 => {
                    // Strictly oversized on width and/or height
                    let rw = rng.gen_f64_range(safe.width + 10.0, safe.width * 3.0);
                    let rh = rng.gen_f64_range(200.0, safe.height * 3.0);
                    let rx = rng.gen_f64_range(safe.min_x() - 500.0, safe.max_x());
                    let ry = rng.gen_f64_range(safe.min_y() - 500.0, safe.max_y());
                    Rect::new(rx, ry, rw, rh)
                }
                _ => gen_adversarial_rect(rng),
            };
            (rect, safe)
        },
        |&(rect, safe)| {
            if !rect.is_finite() {
                return Vec::new();
            }
            shrink_f64(rect.width)
                .into_iter()
                .filter(|&w| w >= 1.0)
                .map(|w| (Rect::new(rect.x, rect.y, w, rect.height), safe))
                .collect()
        },
        |&(rect, safe)| {
            let out = StageLayout::clamp_media_lightbox_rect(rect, safe);
            if !out.is_valid_finite() {
                return Err(format!("non-finite lightbox clamp output: {:?}", out));
            }
            if out.min_x() < safe.min_x()
                || out.max_x() > safe.max_x()
                || out.min_y() < safe.min_y()
                || out.max_y() > safe.max_y()
                || (!out.is_empty() && !safe.contains_rect(out))
            {
                return Err(format!("lightbox {:?} escaped safe {:?}", out, safe));
            }
            // Bitwise idempotence
            let out2 = StageLayout::clamp_media_lightbox_rect(out, safe);
            if out2 != out {
                return Err(format!("lightbox clamp not idempotent: {:?} vs {:?}", out, out2));
            }
            if rect.is_finite() {
                let r = rect.sanitized();
                if r.is_valid_finite() {
                    let already_in = r.min_x() >= safe.min_x()
                        && r.max_x() <= safe.max_x()
                        && r.min_y() >= safe.min_y()
                        && r.max_y() <= safe.max_y();
                    if already_in && out != r {
                        return Err(format!("already-inside rect modified: {:?} -> {:?}", r, out));
                    }
                    if r.width <= safe.width && r.height <= safe.height {
                        if out.width.to_bits() != r.width.to_bits()
                            || out.height.to_bits() != r.height.to_bits()
                        {
                            return Err(format!(
                                "fitting rect resized instead of pure 2D translation: {:?} -> {:?}",
                                r, out
                            ));
                        }
                    } else if r.width > 0.0 && r.height > 0.0 {
                        // Never upscale
                        if out.width > r.width || out.height > r.height {
                            return Err(format!("oversized lightbox upscaled: {:?} -> {:?}", r, out));
                        }
                        // Aspect-ratio cross-product error <= max(r.w, r.h) (`INV-061`)
                        let cross = (out.width * r.height - out.height * r.width).abs();
                        let bound = r.width.max(r.height) + 1e-6;
                        if cross > bound {
                            return Err(format!(
                                "aspect distortion: in=({}x{}) out=({}x{}) cross={} > {}",
                                r.width, r.height, out.width, out.height, cross, bound
                            ));
                        }
                    }
                }
            }
            Ok(())
        },
    );
}

/// PROP-BUG-113 / INV-062: O(1) `pre_classify_window` soundness — 100% prunes system/non-L0/tiny/
/// transparent/unsharable/offscreen-untitled noise while NEVER false-killing on-screen standard
/// regular main windows (including `160x110` compact tools and single-window untitled stranger apps).
#[test]
fn prop_round5_bug113_pre_classify_o1_pruning_and_zero_false_kill() {
    check_property(
        "BUG-113 pre_classify_window complete pruning & zero false kills",
        600,
        0xB113,
        |rng| {
            let mode = rng.gen_range_usize(0, 10);
            let w = rng.gen_f64_range(160.0, 2560.0).round();
            let h = rng.gen_f64_range(110.0, 1440.0).round();
            let layer = (rng.gen_range_usize(0, 130) as i32) - 10;
            (mode, w, h, layer)
        },
        |_| Vec::new(),
        |&(mode, w, h, layer)| {
            match mode {
                0..=5 => {
                    // Noise that MUST be O(1) pruned
                    let inp = match mode {
                        0 => PreClassifyInput {
                            layer: if layer == 0 { 21 } else { layer },
                            rect: Rect::new(0.0, 0.0, w, h),
                            title: "Overlay".to_string(),
                            ..PreClassifyInput::default()
                        },
                        1 => PreClassifyInput {
                            alpha: 0.005,
                            rect: Rect::new(0.0, 0.0, w, h),
                            title: "Ghost".to_string(),
                            ..PreClassifyInput::default()
                        },
                        2 => PreClassifyInput {
                            sharing_state: 0,
                            rect: Rect::new(0.0, 0.0, w, h),
                            title: "Private".to_string(),
                            ..PreClassifyInput::default()
                        },
                        3 => PreClassifyInput {
                            is_regular_app: false,
                            rect: Rect::new(0.0, 0.0, w, h),
                            title: "AgentHelper".to_string(),
                            ..PreClassifyInput::default()
                        },
                        4 => PreClassifyInput {
                            rect: Rect::new(0.0, 0.0, 119.0, 79.0),
                            title: "Tiny".to_string(),
                            ..PreClassifyInput::default()
                        },
                        _ => PreClassifyInput {
                            is_on_screen: false,
                            rect: Rect::new(0.0, 0.0, w, h),
                            title: String::new(),
                            ..PreClassifyInput::default()
                        },
                    };
                    let res = pre_classify_window(&inp);
                    if !matches!(
                        res,
                        Some(WindowClass::SystemOverlayOrNotification | WindowClass::TransientMenuOrPopover)
                    ) {
                        return Err(format!("noise mode={} not pruned: {:?}", mode, res));
                    }
                }
                _ => {
                    // Genuine on-screen L=0 regular main windows (including 160x110 compact tools &
                    // single-window untitled non-strip apps) MUST return `None` (zero false kill!).
                    let (rw, rh, title) = match mode {
                        6 => (160.0, 110.0, "Stickies".to_string()),
                        7 => (800.0, 600.0, String::new()), // single-window untitled stranger app
                        _ => (w, h, "Document - Editor".to_string()),
                    };
                    let inp = PreClassifyInput {
                        is_own_app: false,
                        is_regular_app: true,
                        is_on_screen: true,
                        layer: 0,
                        alpha: 1.0,
                        sharing_state: 1,
                        rect: Rect::new(40.0, 44.0, rw, rh),
                        title,
                        bundle_id: "com.stranger.app".to_string(),
                        has_main_sibling: false,
                        ..PreClassifyInput::default()
                    };
                    if let Some(killed) = pre_classify_window(&inp) {
                        return Err(format!("main window mode={} falsely pruned as {:?}", mode, killed));
                    }
                }
            }
            Ok(())
        },
    );
}

/// PROP-BUG-114 / INV-063: Hosted media lightboxes and transient menus above tiled targets NEVER
/// trigger backdrop hoisting, `AnchorBelow` protects `targets ∪ hosted_lightboxes`, and genuine
/// unrelated foreign windows on Stage ALWAYS get sunk behind the backdrop.
#[test]
fn prop_round5_bug114_backdrop_z_order_hosted_lightbox_and_transient_exemption() {
    check_property(
        "BUG-114 compute_backdrop_z_order_action hosted lightbox exemption & foreign sink",
        500,
        0xB114,
        |rng| {
            let n_targets = rng.gen_range_usize(1, 4);
            let n_lightboxes = rng.gen_range_usize(0, 3);
            let n_transients = rng.gen_range_usize(0, 3);
            let has_foreign_above = rng.gen_range_usize(0, 2) == 0;
            let bd_missing = rng.gen_range_usize(0, 4) == 0;
            (n_targets, n_lightboxes, n_transients, has_foreign_above, bd_missing)
        },
        |_| Vec::new(),
        |&(n_targets, n_lightboxes, n_transients, has_foreign_above, bd_missing)| {
            let stage = Rect::new(0.0, 0.0, 1920.0, 1080.0);
            let mut stack = Vec::new();
            let mut targets = Vec::new();

            if has_foreign_above {
                stack.push(ZOrderWindowEntry::new(
                    9001,
                    Some(Rect::new(100.0, 100.0, 900.0, 600.0)),
                    false,
                ));
            }
            for i in 0..n_transients {
                stack.push(ZOrderWindowEntry::transient_ignored(
                    7000 + i as u64,
                    Some(Rect::new(200.0, 80.0, 280.0, 320.0)),
                ));
            }
            for i in 0..n_lightboxes {
                stack.push(ZOrderWindowEntry::hosted_lightbox(
                    5000 + i as u64,
                    Some(Rect::new(300.0, 120.0, 640.0, 480.0)),
                ));
            }
            for i in 0..n_targets {
                let wid = 1000 + i as u64;
                targets.push(wid);
                stack.push(ZOrderWindowEntry::new(
                    wid,
                    Some(Rect::new(0.0, 44.0, 600.0, 900.0)),
                    false,
                ));
            }
            if !bd_missing {
                stack.push(ZOrderWindowEntry::new(9999, Some(stage), true));
            }

            let action = compute_backdrop_z_order_action(&stack, 9999, &targets, Some(stage));
            if has_foreign_above {
                if !matches!(action, BackdropZOrderAction::HoistBackdropThenRaiseTargets { .. }) {
                    return Err(format!("foreign window above targets was NOT hoisted/sunk: {:?}", action));
                }
            } else if bd_missing {
                let last_target = *targets.last().unwrap();
                if action != (BackdropZOrderAction::AnchorBelow { window_id: last_target }) {
                    return Err(format!("expected AnchorBelow({}), got {:?}", last_target, action));
                }
            } else if action != BackdropZOrderAction::NoOp {
                return Err(format!(
                    "hosted lightboxes/transients falsely triggered backdrop hoist: {:?}",
                    action
                ));
            }
            Ok(())
        },
    );
}

/// PROP-BUG-116..118 / INV-064..065: `NotificationInbox` enforces `<= 64` cap, UUID + `>= 3.0s`
/// content fingerprint dedup, self-loop rejection, field truncation (`<= 160` / `<= 400`), exact
/// `unread_count` conservation, NaN/Inf/out-of-order timestamp immunity, DND/modal banner gate,
/// and `TopBarPartition` `[660, 5120]` non-overlap with notification dock reservation.
#[test]
fn prop_round5_bug116_118_notification_inbox_bounds_dedup_privacy_and_topbar_reservation() {
    check_property(
        "BUG-116..118 NotificationInbox bounds/dedup/self-loop/truncation/NaN-safe",
        300,
        0xB116,
        |rng| {
            let count = rng.gen_range_usize(1, 110);
            let mut batch = Vec::with_capacity(count);
            let apps = [
                ("Slack", "com.tinyspeck.slackmacgap"),
                ("WeChat", "com.tencent.xinWeChat"),
                ("Mail", "com.apple.mail"),
                ("MacStage", "com.macstage.app"),
            ];
            for i in 0..count {
                let (app, bid) = apps[rng.gen_range_usize(0, apps.len())];
                let ts = match rng.gen_range_usize(0, 8) {
                    0 => f64::NAN,
                    1 => f64::INFINITY,
                    2 => -50.0,
                    _ => rng.gen_f64_range(1000.0, 1080.0),
                };
                let title_len = rng.gen_range_usize(1, 220);
                let body_len = rng.gen_range_usize(1, 520);
                let dup_bucket = rng.gen_range_usize(0, 16);
                let uuid = if rng.gen_range_usize(0, 10) < 3 {
                    Some(format!("UUID-{}", dup_bucket))
                } else {
                    Some(format!("UUID-UNIQ-{}", i))
                };
                batch.push((
                    app.to_string(),
                    bid.to_string(),
                    uuid,
                    format!("msg-{}-{}", dup_bucket, "x".repeat(title_len)),
                    format!("sub-{}", "y".repeat(title_len)),
                    format!("body-{}-{}", dup_bucket, "z".repeat(body_len)),
                    ts,
                ));
            }
            batch
        },
        |batch| shrink_vec(batch, |_| Vec::new()),
        |batch| {
            let mut inbox = NotificationInbox::with_dedup_window(1.0); // must clamp >= 3.0s
            if inbox.dedup_window_secs() < NotificationInbox::MIN_DEDUP_WINDOW_SECS {
                return Err("dedup window dropped below 3.0s minimum".to_string());
            }
            for (app, bid, uuid, title, sub, body, ts) in batch {
                let _ = inbox.ingest(
                    SystemNotificationItem {
                        id: String::new(),
                        ax_identifier: uuid.clone(),
                        app_name: app.clone(),
                        bundle_id: Some(bid.clone()),
                        app_path: None,
                        title: title.clone(),
                        subtitle: sub.clone(),
                        body: body.clone(),
                        received_at: *ts,
                        is_read: false,
                        repeat_count: 1,
                    },
                    1050.0,
                );
                if inbox.len() > NotificationInbox::MAX_ITEMS {
                    return Err(format!("inbox exceeded MAX_ITEMS: {}", inbox.len()));
                }
                if inbox.seen_uuid_count() > NotificationInbox::MAX_SEEN_UUIDS {
                    return Err(format!("seen_uuids exceeded cap: {}", inbox.seen_uuid_count()));
                }
            }
            let mut ids = HashSet::new();
            let mut manual_unread = 0usize;
            for it in inbox.items() {
                if !ids.insert(it.id.clone()) {
                    return Err(format!("duplicate notification id {}", it.id));
                }
                if it.bundle_id.as_deref() == Some("com.macstage.app") || it.app_name == "MacStage" {
                    return Err("self-loop notification entered inbox".to_string());
                }
                if it.title.chars().count() > NotificationInbox::MAX_TITLE_CHARS
                    || it.subtitle.chars().count() > NotificationInbox::MAX_SUBTITLE_CHARS
                    || it.body.chars().count() > NotificationInbox::MAX_BODY_CHARS
                {
                    return Err("notification field truncation violated".to_string());
                }
                if !it.received_at.is_finite() || it.received_at < 0.0 {
                    return Err(format!("non-finite/negative received_at: {}", it.received_at));
                }
                if !it.is_read {
                    manual_unread += 1;
                }
            }
            if inbox.unread_count() != manual_unread {
                return Err(format!(
                    "unread_count mismatch: {} vs {}",
                    inbox.unread_count(),
                    manual_unread
                ));
            }
            // Timestamps sorted non-increasing (newest first)
            for pair in inbox.items().windows(2) {
                if pair[0].received_at < pair[1].received_at {
                    return Err(format!(
                        "inbox not sorted newest-first: {} < {}",
                        pair[0].received_at, pair[1].received_at
                    ));
                }
            }
            // mark_all_read & clear_all conservation
            inbox.mark_all_read();
            if inbox.unread_count() != 0 {
                return Err("mark_all_read left unread items".to_string());
            }
            inbox.clear_all();
            if !inbox.is_empty() || inbox.unread_count() != 0 {
                return Err("clear_all failed to empty inbox".to_string());
            }
            Ok(())
        },
    );
}

// ===========================================================================
// Round 6 Shrinking PBTs (`BUG-119..128`, `INV-066..072`)
// ===========================================================================

/// PROP-BUG-119/120 (`INV-066`): `MonotonicBackdropPolicy` NEVER hoists backdrop ahead of surviving
/// or newly adopting Stage windows, recovers immediately from buried-target states, and anchors
/// strictly below the lowest visible target/lightbox once targets are raised.
#[test]
fn prop_round6_bug119_120_monotonic_backdrop_policy_never_hoists_before_raise() {
    check_property(
        "BUG-119/120 MonotonicBackdropPolicy never hoists ahead of targets",
        1000,
        0xB119,
        |rng| {
            let stage_active = rng.next_bool();
            let has_surviving_targets = rng.next_bool();
            let has_pending_adopted_targets = rng.next_bool();
            let targets_raised = rng.next_bool();
            let lowest_visible_anchor_wid = if rng.next_bool() {
                Some(rng.gen_range_usize(0, 500) as u64)
            } else {
                None
            };
            let current_anchor_wid = if rng.next_bool() {
                Some(rng.gen_range_usize(0, 500) as u64)
            } else {
                None
            };
            let backdrop_currently_visible = rng.next_bool();
            let backdrop_above_any_target = rng.next_bool();
            let has_foreign_above_backdrop = rng.next_bool();
            BackdropTransitionContext {
                stage_active,
                has_surviving_targets,
                has_pending_adopted_targets,
                targets_raised,
                lowest_visible_anchor_wid,
                current_anchor_wid,
                backdrop_currently_visible,
                backdrop_above_any_target,
                has_foreign_above_backdrop,
            }
        },
        |_| Vec::new(),
        |ctx| {
            let action = MonotonicBackdropPolicy::decide(ctx);
            if action.hoists_above_targets() {
                return Err(format!("policy allowed pre-raise hoist on {:?}", ctx));
            }
            let valid_anchor = ctx.lowest_visible_anchor_wid.filter(|&w| w != 0);
            if ctx.stage_active && ctx.backdrop_above_any_target {
                match valid_anchor {
                    Some(w) if action != BackdropTransitionAction::AnchorBelowWindow(w) => {
                        return Err(format!(
                            "buried target must immediately anchor below {}, got {:?}",
                            w, action
                        ));
                    }
                    None if action != BackdropTransitionAction::OrderBackSafely => {
                        return Err(format!(
                            "buried un-anchored target must OrderBackSafely, got {:?}",
                            action
                        ));
                    }
                    _ => {}
                }
            }
            if ctx.stage_active
                && !ctx.backdrop_above_any_target
                && (ctx.has_surviving_targets || ctx.has_pending_adopted_targets)
                && !ctx.targets_raised
                && action != BackdropTransitionAction::DeferUntilTargetsRaised
            {
                return Err(format!(
                    "must defer backdrop while targets not raised: ctx={:?} action={:?}",
                    ctx, action
                ));
            }
            if let BackdropTransitionAction::AnchorBelowWindow(w) = action {
                if w == 0 || Some(w) != valid_anchor {
                    return Err(format!("invalid anchor window {} for {:?}", w, ctx));
                }
            }
            Ok(())
        },
    );
}

/// PROP-BUG-123 (`INV-067`): `PanelFrameDiffCache` emits ZERO OS mutations whenever `prev == next`
/// (even under NaN/Inf adversarial floats) and `PanelFadeGuard` strictly forbids hiding any panel
/// whose `show_gen > fade_gen` across arbitrary interleaved show/fade/completion schedules.
#[test]
fn prop_round6_bug123_panel_frame_diff_cache_zero_churn_and_fade_guard_monotonicity() {
    check_property(
        "BUG-123 PanelFrameDiffCache prev==next => 0 mutations & NaN immunity",
        600,
        0xB123,
        |rng| {
            let frame = if rng.gen_range_usize(0, 4) == 0 {
                gen_adversarial_rect(rng)
            } else {
                gen_finite_rect(rng)
            };
            PanelVisualState {
                frame,
                level: (rng.gen_range_usize(0, 10) as i32) - 2,
                alpha: rng.gen_adversarial_f64(-0.5, 1.5),
                ignores_mouse_events: rng.next_bool(),
                is_visible: rng.next_bool(),
                background_tag: rng.gen_range_usize(0, 8) as u64,
            }
        },
        |_| Vec::new(),
        |state| {
            let mut cache = PanelFrameDiffCache::new();
            let first = cache.diff_and_commit("panel", *state);
            if first != PanelDiff::ALL {
                return Err(format!("initial insert should return PanelDiff::ALL, got {:?}", first));
            }
            // Repeated identical state MUST emit 0 OS mutations!
            let second = cache.diff_and_commit("panel", *state);
            if second != PanelDiff::NONE || second.needs_update() || second.mutation_count() != 0 {
                return Err(format!(
                    "prev == next emitted non-empty diff {:?} for {:?}",
                    second, state
                ));
            }
            Ok(())
        },
    );

    // Interleaved show / fade / out-of-order completion schedule with shrinking
    check_property(
        "BUG-123 PanelFadeGuard never hides panel when fade_gen < show_gen",
        600,
        0xB123_FADE,
        |rng| {
            let len = rng.gen_range_usize(1, 32);
            (0..len)
                .map(|_| (rng.gen_range_usize(0, 4), rng.gen_range_usize(0, 16)))
                .collect::<Vec<_>>()
        },
        |ops| shrink_vec(ops, |_| Vec::new()),
        |ops| {
            let mut guard = PanelFadeGuard::new();
            let mut issued_fades: Vec<u64> = Vec::new();
            let mut last_seq = 0u64;
            for &(kind, pick) in ops {
                match kind {
                    0 => {
                        let sg = guard.begin_show();
                        if sg <= last_seq {
                            return Err(format!("ABA regression in begin_show: {} <= {}", sg, last_seq));
                        }
                        last_seq = sg;
                        if !guard.is_visible_intent() || guard.show_gen() != sg {
                            return Err("begin_show failed to advance show_gen".to_string());
                        }
                    }
                    1 => {
                        let fg = guard.begin_fade_out();
                        if fg <= last_seq {
                            return Err(format!("ABA regression in begin_fade_out: {} <= {}", fg, last_seq));
                        }
                        last_seq = fg;
                        issued_fades.push(fg);
                    }
                    2 => {
                        guard.reset();
                        if guard.show_gen() <= last_seq {
                            return Err("reset() rewound or failed to advance show_gen".to_string());
                        }
                        last_seq = guard.show_gen();
                    }
                    _ => {
                        if !issued_fades.is_empty() {
                            let fg = issued_fades[pick % issued_fades.len()];
                            let sg_before = guard.show_gen();
                            let visible_before = guard.is_visible_intent();
                            let committed = guard.commit_fade_out(fg);
                            if fg < sg_before && committed {
                                return Err(format!(
                                    "stale fade_gen={} hid panel with show_gen={}!",
                                    fg, sg_before
                                ));
                            }
                            if visible_before && committed {
                                return Err("fade completion hid a panel with visible_intent=true".to_string());
                            }
                        }
                    }
                }
            }
            Ok(())
        },
    );
}

/// PROP-BUG-124 (`INV-068`): `ActivationCoalescer` bounds executions to `<= 1` inside ANY window `W`,
/// guarantees the latest event never starves once `W` elapses, and survives NaN & NTP rollbacks.
#[test]
fn prop_round6_bug124_activation_coalescer_bounded_amplification_and_no_starvation() {
    check_property(
        "BUG-124 ActivationCoalescer <= 1 exec/window, latest never starves, NaN/rollback safe",
        500,
        0xB124,
        |rng| {
            let window = rng.gen_f64_range(0.01, 0.25);
            let n = rng.gen_range_usize(2, 40);
            let mut events = Vec::with_capacity(n);
            let mut t = 100.0;
            for i in 0..n {
                let dt = match rng.gen_range_usize(0, 10) {
                    0 => f64::NAN,
                    1 => -0.05, // small clock rollback
                    _ => rng.gen_f64_range(0.0, window * 0.45),
                };
                if dt.is_finite() {
                    t = (t + dt).max(0.0);
                    events.push((i as u64 + 1, t));
                } else {
                    events.push((i as u64 + 1, dt));
                }
            }
            (window, events)
        },
        |(w, evs)| {
            shrink_vec(evs, |_| Vec::new())
                .into_iter()
                .filter(|v| !v.is_empty())
                .map(|v| (*w, v))
                .collect()
        },
        |(window, events)| {
            // Part A: Strict monotonic burst window check (`<= 1` exec in any `[t0, t0 + W)`).
            let mut coal = ActivationCoalescer::with_window_secs(*window);
            let mut exec_times: Vec<(u64, f64)> = Vec::new();
            let mut last_valid_t = 100.0;
            let mut mono_seq = Vec::new();
            for &(id, ts) in events {
                if ts.is_finite() && ts >= last_valid_t {
                    last_valid_t = ts;
                    mono_seq.push((id, ts));
                }
            }
            for &(id, ts) in &mono_seq {
                if let Some(emitted) = coal.submit(id, ts) {
                    exec_times.push((emitted, ts));
                }
            }
            for pair in exec_times.windows(2) {
                if pair[1].1 - pair[0].1 + 1e-12 < *window {
                    return Err(format!(
                        "two executions within window {}: {:?} and {:?}",
                        window, pair[0], pair[1]
                    ));
                }
            }
            // Latest event must never starve at the exact returned deadline (`last + W`, 0.5-ULP safe)!
            if let Some(&(last_id, last_ts)) = mono_seq.last() {
                if exec_times.last().map(|&(id, _)| id) != Some(last_id) {
                    let dl = coal.next_deadline().unwrap_or(last_ts + *window);
                    let flushed = coal.poll_ready(dl);
                    if flushed != Some(last_id) {
                        return Err(format!(
                            "latest event {} starved at exact deadline {}: poll_ready returned {:?}",
                            last_id, dl, flushed
                        ));
                    }
                }
            }

            // Part B: Adversarial NaN + NTP rollback stream never panics and stays finite.
            let mut adv = ActivationCoalescer::with_window_secs(*window);
            let mut max_finite_t = 0.0_f64;
            for &(id, ts) in events {
                let _ = adv.submit(id, ts);
                if ts.is_finite() && ts >= 0.0 {
                    max_finite_t = max_finite_t.max(ts);
                }
                if let Some(last) = adv.last_executed_at() {
                    if !last.is_finite() || last < 0.0 {
                        return Err(format!("corrupted last_executed_at: {}", last));
                    }
                }
            }
            let _ = adv.poll_ready(max_finite_t + *window + 1.0);
            if adv.has_pending() {
                return Err("pending event remained stuck after advancing past window".to_string());
            }
            Ok(())
        },
    );
}

/// PROP-BUG-121 (`INV-069`): `SlotReservationStore` maintains bounded capacity, TTL expiry,
/// atomic window binding, clock-rollback recovery, and `is_untracked_same_pid_new_window` never
/// confuses a new same-PID main window with an older sibling or non-main popup/menu.
#[test]
fn prop_round6_bug121_slot_reservation_bounded_and_same_pid_cmd_n_shield() {
    check_property(
        "BUG-121 SlotReservationStore bounds, binding & Cmd+N shield",
        500,
        0xB121,
        |rng| {
            let cap = rng.gen_range_usize(1, 12);
            let ttl = rng.gen_f64_range(0.2, 5.0);
            let ops_len = rng.gen_range_usize(4, 36);
            let mut ops = Vec::with_capacity(ops_len);
            let mut t = 100.0;
            for i in 0..ops_len {
                let dt = match rng.gen_range_usize(0, 12) {
                    0 => f64::NAN,
                    1 => -10.0,
                    _ => rng.gen_f64_range(0.0, ttl * 0.6),
                };
                let ts = if dt.is_finite() {
                    t = (t + dt).max(0.0);
                    t
                } else {
                    dt
                };
                let kind = rng.gen_range_usize(0, 4);
                let key = format!("app-{}", i % (cap + 4));
                let pid = (i % 6) as u32 + 100;
                let wid = (i as u64) + 5000;
                ops.push((kind, key, pid, wid, ts));
            }
            (cap, ttl, ops)
        },
        |(cap, ttl, ops)| {
            shrink_vec(ops, |_| Vec::new())
                .into_iter()
                .map(|v| (*cap, *ttl, v))
                .collect()
        },
        |(cap, ttl, ops)| {
            let mut store = SlotReservationStore::with_config(*ttl, *cap);
            let mut max_t = 100.0_f64;
            for (kind, key, pid, wid, ts) in ops {
                if ts.is_finite() && *ts >= 0.0 {
                    max_t = max_t.max(*ts);
                }
                match kind {
                    0 | 1 => {
                        let _ = store.reserve(
                            key,
                            &format!("bundle.{}", pid),
                            *pid,
                            (*pid as usize) % 3,
                            SlotReservationReason::ColdLaunch,
                            *ts,
                            None,
                        );
                    }
                    2 => {
                        let _ = store.bind_matching_window(
                            Some(key.as_str()),
                            &format!("bundle.{}", pid),
                            *pid,
                            *wid,
                            *ts,
                        );
                    }
                    _ => {
                        let _ = store.complete_and_release(key);
                    }
                }
                if store.len() > store.max_entries() {
                    return Err(format!(
                        "reservation store exceeded cap {} > {}",
                        store.len(),
                        store.max_entries()
                    ));
                }
            }
            // Advancing past TTL + 1s MUST drain every reservation cleanly (bounded eviction!)
            let _ = store.prune_expired(max_t + *ttl + 1.0);
            if !store.is_empty() {
                return Err(format!(
                    "reservations failed bounded TTL eviction: {} remaining",
                    store.len()
                ));
            }
            // IEEE-754 0.5-ULP exact boundary check at `now == reserved_at + ttl` (#242/#243):
            let edge_t0 = 1000.0_f64;
            let _ = store.reserve(
                "edge-ulp",
                "bundle.edge",
                999,
                0,
                SlotReservationReason::ColdLaunch,
                edge_t0,
                Some(*ttl),
            );
            if store.is_reserved("edge-ulp", edge_t0 + *ttl) {
                return Err(format!(
                    "reservation failed exact IEEE-754 expiry at t0+ttl ({}+{})",
                    edge_t0, ttl
                ));
            }
            let _ = store.prune_expired(edge_t0 + *ttl);
            if !store.is_empty() {
                return Err("edge-ulp reservation not pruned at exact t0+ttl".to_string());
            }

            // Same-PID Cmd+N shield check across all 5 WindowClass variants
            for wc in [
                WindowClass::AdaptiveMain,
                WindowClass::FixedConstraintMain,
                WindowClass::MediaLightbox,
                WindowClass::TransientMenuOrPopover,
                WindowClass::SystemOverlayOrNotification,
            ] {
                let untracked = is_untracked_same_pid_new_window(9002, 500, &[9001], &[500], wc);
                if untracked != wc.is_tileable_main() {
                    return Err(format!("Cmd+N shield mismatch for {:?}", wc));
                }
                if is_untracked_same_pid_new_window(9001, 500, &[9001], &[500], wc) {
                    return Err("already-visible wid falsely flagged as new window".to_string());
                }
            }
            Ok(())
        },
    );
}

/// PROP-BUG-127/128 (`INV-072`): `SnapshotCachePolicy` reuses `<= 1` capture per TTL window,
/// immediately invalidates after ANY window write, and invalidates immediately on NTP clock rollback
/// or non-finite timestamps.
#[test]
fn prop_round6_bug127_128_snapshot_cache_policy_ttl_write_invalidation_and_rollback() {
    check_property(
        "BUG-127/128 SnapshotCachePolicy TTL reuse, write invalidation & clock rollback",
        600,
        0xB127,
        |rng| {
            let ttl = rng.gen_f64_range(0.008, 0.100);
            let n = rng.gen_range_usize(4, 30);
            let mut steps = Vec::with_capacity(n);
            let mut t = 1000.0;
            for _ in 0..n {
                let is_write = rng.gen_range_usize(0, 5) == 0;
                let dt = match rng.gen_range_usize(0, 10) {
                    0 => f64::NAN,
                    1 => -0.05, // NTP clock rollback!
                    _ => rng.gen_f64_range(0.0, ttl * 0.8),
                };
                let ts = if dt.is_finite() {
                    t = (t + dt).max(0.0);
                    t
                } else {
                    dt
                };
                steps.push((is_write, ts));
            }
            (ttl, steps)
        },
        |(ttl, steps)| {
            shrink_vec(steps, |_| Vec::new())
                .into_iter()
                .map(|v| (*ttl, v))
                .collect()
        },
        |(ttl, steps)| {
            let mut policy = SnapshotCachePolicy::with_ttl_secs(*ttl);
            let mut last_write_since_capture = true;
            let mut last_capture_ts: Option<f64> = None;

            for &(is_write, ts) in steps {
                if is_write {
                    policy.invalidate();
                    last_write_since_capture = true;
                    last_capture_ts = None;
                    continue;
                }
                let hit = policy.check_or_miss(ts);
                if hit {
                    // MUST never hit after write invalidation, on NaN, on rollback, or past TTL!
                    if last_write_since_capture {
                        return Err("stale cache hit after write invalidation!".to_string());
                    }
                    let Some(cts) = last_capture_ts else {
                        return Err("cache hit without prior capture".to_string());
                    };
                    if !ts.is_finite() || ts < cts || (ts - cts) > *ttl + 1e-12 {
                        return Err(format!(
                            "invalid cache hit: cached_at={} now={} ttl={}",
                            cts, ts, ttl
                        ));
                    }
                } else {
                    // If we missed when strictly within TTL without write or rollback, that's a bug!
                    if !last_write_since_capture {
                        if let Some(cts) = last_capture_ts {
                            if ts.is_finite() && ts >= cts && (ts - cts) <= *ttl {
                                return Err(format!(
                                    "unexpected cache miss within TTL: cached_at={} now={} ttl={}",
                                    cts, ts, ttl
                                ));
                            }
                        }
                    }
                    policy.record_capture(ts);
                    if ts.is_finite() && ts >= 0.0 {
                        last_capture_ts = Some(ts);
                        last_write_since_capture = false;
                    } else {
                        last_capture_ts = None;
                        last_write_since_capture = true;
                    }
                }
            }
            Ok(())
        },
    );
}
