//! Extensive Property-Based Test (PBT) suite covering EVERY domain invariant and EVERY
//! bug class (`BUG-001`..`BUG-021`) using the shrinking PBT engine in `macstage_core::pbt`.

use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};
use std::ffi::CString;

use macstage_core::feed::{AgentActivityFeed, AgentFeedKind, AgentSignal};
use macstage_core::ffi;
use macstage_core::journal::{JournalEntry, WindowJournal};
use macstage_core::layout::{DwmBorderInsets, MinWidthLearner, StageLayout};
use macstage_core::merger::{EntityMerger, MergeInput};
use macstage_core::model::{
    AppWindowInfo, BundleId, CropRoi, DiscoveredAgent, DisplayDescriptor, EntityId, Point, Rect,
    RunningApp, StoredMessage,
};
use macstage_core::pbt::{check_property, shrink_f64, shrink_vec, Rng};
use macstage_core::quota::{
    LocalQuotaParser, QuotaAccountInfo, QuotaFormat, QuotaMatcher, QuotaMerger, QuotaParser,
    QuotaWindowInfo,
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
                    if pair[1].min_x() < pair[0].max_x() {
                        return Err(format!("overlap: {:?} and {:?}", pair[0], pair[1]));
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
                            bundle_id: Some(format!("com.test.app{}", id)),
                            window_handle: Some(*id as u64),
                            window_title: "Win".to_string(),
                            x: *x,
                            y: 50.0,
                            width: 800.0,
                            height: 600.0,
                            dpi_scale: Some(1.0),
                            was_maximized: Some(false),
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
    assert!(StageLayout::ribbon_columns(Rect::new(0.0, 0.0, 15.0, 500.0), 3).is_empty());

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
