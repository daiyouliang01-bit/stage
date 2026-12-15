//! Ribbon strip (frozen-column scrolling, drag-to-reorder, pin-zone invariants,
//! auto-degrading zero-overlap viewport fitting) and Focus Rail deterministic frecency ordering.

use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};

use serde::{Deserialize, Serialize};

use crate::layout::StageLayout;
use crate::model::{FastBuildHasher, FastHashSet, Rect};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RibbonViewport {
    pub ordered_ids: Vec<String>,
    pub frozen_ids: Vec<String>,
    pub scrollable_ids: Vec<String>,
    pub visible_ids: Vec<String>,
    pub pinned_count: usize,
    pub frozen_count: usize,
    pub free_slots: usize,
    pub offset: usize,
    pub max_offset: usize,
    pub cap: usize,
}

impl RibbonViewport {
    #[inline]
    pub fn can_scroll_left(&self) -> bool {
        self.offset > 0
    }

    #[inline]
    pub fn can_scroll_right(&self) -> bool {
        self.offset < self.max_offset
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FittedViewport {
    pub viewport: RibbonViewport,
    pub rects: Vec<Rect>,
    pub desired_cap: usize,
}

impl FittedViewport {
    /// True only when screen/min-width forced fewer columns than `min(desired_cap, ordered_ids.len())`.
    #[inline]
    pub fn is_reduced(&self) -> bool {
        self.viewport.cap < self.desired_cap.min(self.viewport.ordered_ids.len())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReorderResult {
    pub base_order_ids: Vec<String>,
    pub pinned_ids: Vec<String>,
}

pub struct RibbonStrip;

impl RibbonStrip {
    /// Preserves stable base ordering: drops closed windows, keeps existing order, appends new windows.
    pub fn reconcile_base_order(existing: &[String], alive_ids: &[String]) -> Vec<String> {
        let mut unique_alive: Vec<&str> = Vec::with_capacity(alive_ids.len());
        let mut alive_set: HashSet<&str> = HashSet::with_capacity(alive_ids.len());
        for id in alive_ids {
            if alive_set.insert(id.as_str()) {
                unique_alive.push(id.as_str());
            }
        }
        let mut kept: Vec<String> = Vec::with_capacity(unique_alive.len());
        let mut kept_set: HashSet<&str> = HashSet::with_capacity(unique_alive.len());
        for id in existing {
            let s = id.as_str();
            if alive_set.contains(s) && kept_set.insert(s) {
                kept.push(id.clone());
            }
        }
        for s in unique_alive {
            if kept_set.insert(s) {
                kept.push(s.to_string());
            }
        }
        kept
    }

    /// Computes frozen-left + scrollable-right ribbon viewport with guaranteed scrollability.
    pub fn viewport(
        all_ids: &[String],
        pinned_ids: &[String],
        cap: usize,
        offset: usize,
    ) -> RibbonViewport {
        let clamped_cap = cap.max(1);
        let mut unique_all: Vec<&str> = Vec::with_capacity(all_ids.len());
        let mut all_set: HashSet<&str> = HashSet::with_capacity(all_ids.len());
        for id in all_ids {
            if all_set.insert(id.as_str()) {
                unique_all.push(id.as_str());
            }
        }

        let mut alive_pinned: Vec<String> = Vec::with_capacity(pinned_ids.len().min(unique_all.len()));
        let mut pinned_set: HashSet<&str> = HashSet::with_capacity(pinned_ids.len());
        for id in pinned_ids {
            let s = id.as_str();
            if all_set.contains(s) && pinned_set.insert(s) {
                alive_pinned.push(id.clone());
            }
        }

        let rest: Vec<String> = unique_all
            .iter()
            .filter(|&&s| !pinned_set.contains(s))
            .map(|&s| s.to_string())
            .collect();

        let mut ordered = Vec::with_capacity(alive_pinned.len() + rest.len());
        ordered.extend(alive_pinned.iter().cloned());
        ordered.extend(rest.iter().cloned());

        if ordered.len() <= clamped_cap {
            let pinned_count = alive_pinned.len();
            let frozen_count = pinned_count;
            return RibbonViewport {
                visible_ids: ordered.clone(),
                ordered_ids: ordered,
                frozen_ids: alive_pinned,
                scrollable_ids: rest,
                pinned_count,
                frozen_count,
                free_slots: clamped_cap.saturating_sub(frozen_count),
                offset: 0,
                max_offset: 0,
                cap: clamped_cap,
            };
        }

        let frozen_count = alive_pinned.len().min(clamped_cap - 1);
        let frozen = ordered[..frozen_count].to_vec();
        let scrollable = ordered[frozen_count..].to_vec();
        let free_slots = (clamped_cap - frozen_count).max(1);
        let max_offset = scrollable.len().saturating_sub(free_slots);
        let clamped_offset = offset.min(max_offset);
        let end = scrollable.len().min(clamped_offset.saturating_add(free_slots));

        let mut visible = Vec::with_capacity(frozen.len() + end.saturating_sub(clamped_offset));
        visible.extend(frozen.iter().cloned());
        if clamped_offset < end {
            visible.extend(scrollable[clamped_offset..end].iter().cloned());
        }

        RibbonViewport {
            ordered_ids: ordered,
            frozen_ids: frozen,
            scrollable_ids: scrollable,
            visible_ids: visible,
            pinned_count: alive_pinned.len(),
            frozen_count,
            free_slots,
            offset: clamped_offset,
            max_offset,
            cap: clamped_cap,
        }
    }

    #[inline]
    pub fn step(offset: usize, delta: isize, total: usize, cap: usize) -> usize {
        let max_offset = total.saturating_sub(cap.max(1));
        Self::clamp_step(offset, delta, max_offset)
    }

    #[inline]
    pub fn step_in_viewport(vp: &RibbonViewport, delta: isize) -> usize {
        Self::clamp_step(vp.offset, delta, vp.max_offset)
    }

    #[inline]
    fn clamp_step(offset: usize, delta: isize, max_offset: usize) -> usize {
        let next = if delta >= 0 {
            offset.saturating_add(delta as usize)
        } else {
            offset.saturating_sub(delta.unsigned_abs())
        };
        next.min(max_offset)
    }

    /// Minimal scroll offset to include `id` within `[offset, offset + cap)`.
    pub fn offset_to_include(
        id: &str,
        ordered: &[String],
        cap: usize,
        current_offset: usize,
    ) -> usize {
        let clamped_cap = cap.max(1);
        let max_offset = ordered.len().saturating_sub(clamped_cap);
        let cur = current_offset.min(max_offset);
        let Some(idx) = ordered.iter().position(|s| s == id) else {
            return cur;
        };
        if idx >= cur && idx < cur.saturating_add(clamped_cap) {
            return cur;
        }
        if idx < cur {
            return idx;
        }
        idx.saturating_add(1).saturating_sub(clamped_cap).min(max_offset)
    }

    pub fn offset_to_include_in_viewport(id: &str, vp: &RibbonViewport) -> usize {
        if vp.frozen_ids.iter().any(|s| s == id) {
            return vp.offset;
        }
        Self::offset_to_include(id, &vp.scrollable_ids, vp.free_slots.max(1), vp.offset)
    }

    #[inline]
    pub fn offset_for_fraction(fraction: f64, total: usize, cap: usize) -> usize {
        let max_offset = total.saturating_sub(cap.max(1));
        Self::offset_for_fraction_max(fraction, max_offset)
    }

    #[inline]
    pub fn offset_for_fraction_max(fraction: f64, max_offset: usize) -> usize {
        if max_offset == 0 || !fraction.is_finite() {
            return 0;
        }
        let clamped = fraction.clamp(0.0, 1.0);
        let scaled = (clamped * (max_offset as f64)).round();
        if !scaled.is_finite() || scaled <= 0.0 {
            0
        } else if scaled >= max_offset as f64 {
            max_offset
        } else {
            scaled as usize
        }
    }

    pub fn toggle_pin(id: &str, pinned_ids: &[String]) -> (Vec<String>, bool) {
        let mut next = dedup_strings(pinned_ids);
        if let Some(idx) = next.iter().position(|s| s == id) {
            next.remove(idx);
            return (next, false);
        }
        next.push(id.to_string());
        (next, true)
    }

    pub fn pin_to_first(id: &str, pinned_ids: &[String]) -> Vec<String> {
        let mut next = Vec::with_capacity(pinned_ids.len() + 1);
        let mut seen: HashSet<&str> = HashSet::with_capacity(pinned_ids.len() + 1);
        seen.insert(id);
        next.push(id.to_string());
        for item in pinned_ids {
            if seen.insert(item.as_str()) {
                next.push(item.clone());
            }
        }
        next
    }

    pub fn toggle_pin_to_first(id: &str, pinned_ids: &[String]) -> (Vec<String>, bool) {
        let mut deduped = dedup_strings(pinned_ids);
        if let Some(idx) = deduped.iter().position(|s| s == id) {
            deduped.remove(idx);
            return (deduped, false);
        }
        deduped.insert(0, id.to_string());
        (deduped, true)
    }

    /// Free drag-to-reorder across pin-zone boundaries.
    /// Guarantees the zero-bounce invariant: for any `cap >= 1`,
    /// `viewport(res.base_order_ids, res.pinned_ids, cap, 0).ordered_ids == res.base_order_ids`.
    pub fn reorder(
        ordered_ids: &[String],
        pinned_ids: &[String],
        from_id: &str,
        to_index: isize,
    ) -> ReorderResult {
        let unique_order = dedup_strings(ordered_ids);
        let seen_order: HashSet<&str> = unique_order.iter().map(|s| s.as_str()).collect();
        let unique_pinned = dedup_strings(pinned_ids);
        let seen_pinned: HashSet<&str> = unique_pinned.iter().map(|s| s.as_str()).collect();

        let offline_pinned: Vec<String> = unique_pinned
            .iter()
            .filter(|s| !seen_order.contains(s.as_str()))
            .cloned()
            .collect();

        // Align alive pinned order directly with `unique_pinned` (matching `viewport()`) so
        // even non-normalized input orders cannot bounce back after reordering.
        let alive_pinned: Vec<String> = unique_pinned
            .iter()
            .filter(|s| seen_order.contains(s.as_str()))
            .cloned()
            .collect();
        let rest: Vec<String> = unique_order
            .iter()
            .filter(|s| !seen_pinned.contains(s.as_str()))
            .cloned()
            .collect();

        let alive_pinned_count = alive_pinned.len();
        let mut normalized_order = Vec::with_capacity(alive_pinned_count + rest.len());
        normalized_order.extend(alive_pinned);
        normalized_order.extend(rest);

        if normalized_order.is_empty() {
            return ReorderResult {
                base_order_ids: normalized_order,
                pinned_ids: unique_pinned,
            };
        }

        let Some(from_index) = normalized_order.iter().position(|s| s == from_id) else {
            return ReorderResult {
                base_order_ids: normalized_order,
                pinned_ids: unique_pinned,
            };
        };

        let clamped_target = if to_index <= 0 {
            0
        } else {
            (to_index as usize).min(normalized_order.len() - 1)
        };
        if clamped_target == from_index {
            return ReorderResult {
                base_order_ids: normalized_order,
                pinned_ids: unique_pinned,
            };
        }

        let was_pinned = seen_pinned.contains(from_id);
        let mut next_order = normalized_order;
        let moved = next_order.remove(from_index);
        next_order.insert(clamped_target, moved);

        let next_pinned_count = if was_pinned && clamped_target >= alive_pinned_count {
            alive_pinned_count.saturating_sub(1)
        } else if !was_pinned && clamped_target < alive_pinned_count {
            (alive_pinned_count + 1).min(next_order.len())
        } else {
            alive_pinned_count
        };

        let mut next_pinned = Vec::with_capacity(next_pinned_count + offline_pinned.len());
        next_pinned.extend(next_order[..next_pinned_count].iter().cloned());
        next_pinned.extend(offline_pinned);

        ReorderResult {
            base_order_ids: next_order,
            pinned_ids: next_pinned,
        }
    }

    pub fn move_pin(id: &str, pinned_ids: &[String], delta: isize) -> Vec<String> {
        let mut next = dedup_strings(pinned_ids);
        if delta == 0 || next.is_empty() {
            return next;
        }
        let Some(idx) = next.iter().position(|s| s == id) else {
            return next;
        };
        let target = Self::clamp_step(idx, delta, next.len() - 1);
        if target == idx {
            return next;
        }
        let item = next.remove(idx);
        next.insert(target, item);
        next
    }

    /// Searches downward from `min(desired_cap, unique_all.len())` to find the widest
    /// strict equal-width, zero-overlap column configuration, preserving anchor visibility.
    /// Operates over borrowed `&str` slices internally and materializes `String`s only once for the winner.
    #[allow(clippy::too_many_arguments)]
    pub fn fit_viewport<F>(
        all_ids: &[String],
        pinned_ids: &[String],
        desired_cap: usize,
        current_cap: Option<usize>,
        offset: usize,
        anchor_id: Option<&str>,
        slot: Rect,
        min_width_for_id: F,
    ) -> FittedViewport
    where
        F: FnMut(&str) -> f64,
    {
        Self::fit_viewport_with_columns(all_ids, pinned_ids, desired_cap, current_cap, offset,
            anchor_id, slot, min_width_for_id, |slot, widths| {
                StageLayout::fit_ribbon_columns_zero_overlap(slot, widths, StageLayout::MIN_RIBBON_COLUMN_WIDTH)
            })
    }

    /// Fits the same ribbon viewport using the platform's column placement policy.
    #[allow(clippy::too_many_arguments)]
    pub fn fit_viewport_with_columns<F>(
        all_ids: &[String], pinned_ids: &[String], desired_cap: usize, current_cap: Option<usize>,
        offset: usize, anchor_id: Option<&str>, slot: Rect, mut min_width_for_id: F,
        fit_columns: impl Fn(Rect, &[f64]) -> Option<Vec<Rect>>,
    ) -> FittedViewport
    where
        F: FnMut(&str) -> f64,
    {
        let clamped_desired = desired_cap.max(1);
        let mut unique_all: Vec<&str> = Vec::with_capacity(all_ids.len());
        let mut all_set: FastHashSet<&str> =
            FastHashSet::with_capacity_and_hasher(all_ids.len(), FastBuildHasher);
        for id in all_ids {
            if all_set.insert(id.as_str()) {
                unique_all.push(id.as_str());
            }
        }

        if unique_all.is_empty() {
            let empty_vp = RibbonViewport {
                ordered_ids: Vec::new(),
                frozen_ids: Vec::new(),
                scrollable_ids: Vec::new(),
                visible_ids: Vec::new(),
                pinned_count: 0,
                frozen_count: 0,
                free_slots: 0,
                offset: 0,
                max_offset: 0,
                cap: clamped_desired,
            };
            return FittedViewport {
                viewport: empty_vp,
                rects: Vec::new(),
                desired_cap: clamped_desired,
            };
        }

        // Compute ordered = alive_pinned + rest once as borrowed `&str` slices.
        let mut alive_pinned: Vec<&str> = Vec::with_capacity(pinned_ids.len().min(unique_all.len()));
        let mut pinned_set: FastHashSet<&str> =
            FastHashSet::with_capacity_and_hasher(pinned_ids.len(), FastBuildHasher);
        for id in pinned_ids {
            let s = id.as_str();
            if all_set.contains(s) && pinned_set.insert(s) {
                alive_pinned.push(s);
            }
        }
        let pinned_count = alive_pinned.len();
        let mut ordered: Vec<&str> = Vec::with_capacity(unique_all.len());
        ordered.extend(alive_pinned.iter().copied());
        for &s in &unique_all {
            if !pinned_set.contains(s) {
                ordered.push(s);
            }
        }

        #[derive(Clone, Copy)]
        struct SliceVp {
            cap: usize,
            frozen_count: usize,
            free_slots: usize,
            offset: usize,
            max_offset: usize,
        }

        let make_slice_vp = |cap: usize, off: usize| -> SliceVp {
            let c = cap.max(1);
            if ordered.len() <= c {
                SliceVp {
                    cap: c,
                    frozen_count: pinned_count,
                    free_slots: c.saturating_sub(pinned_count),
                    offset: 0,
                    max_offset: 0,
                }
            } else {
                let frozen_count = pinned_count.min(c - 1);
                let scroll_len = ordered.len() - frozen_count;
                let free_slots = (c - frozen_count).max(1);
                let max_offset = scroll_len.saturating_sub(free_slots);
                SliceVp {
                    cap: c,
                    frozen_count,
                    free_slots,
                    offset: off.min(max_offset),
                    max_offset,
                }
            }
        };

        let offset_to_include_slice = |id: &str, vp: SliceVp| -> usize {
            if ordered[..vp.frozen_count].contains(&id) {
                return vp.offset;
            }
            let scroll = &ordered[vp.frozen_count..];
            let free = vp.free_slots.max(1);
            let max_off = scroll.len().saturating_sub(free);
            let cur = vp.offset.min(max_off);
            let Some(idx) = scroll.iter().position(|&s| s == id) else {
                return cur;
            };
            if idx >= cur && idx < cur.saturating_add(free) {
                cur
            } else if idx < cur {
                idx
            } else {
                idx.saturating_add(1).saturating_sub(free).min(max_off)
            }
        };

        let materialize = |vp: SliceVp| -> RibbonViewport {
            let frozen = &ordered[..vp.frozen_count];
            let scroll = &ordered[vp.frozen_count..];
            let visible_ids: Vec<String> = if ordered.len() <= vp.cap {
                ordered.iter().map(|&s| s.to_string()).collect()
            } else {
                let end = scroll.len().min(vp.offset.saturating_add(vp.free_slots));
                let mut vis = Vec::with_capacity(frozen.len() + end.saturating_sub(vp.offset));
                vis.extend(frozen.iter().map(|&s| s.to_string()));
                if vp.offset < end {
                    vis.extend(scroll[vp.offset..end].iter().map(|&s| s.to_string()));
                }
                vis
            };
            RibbonViewport {
                ordered_ids: ordered.iter().map(|&s| s.to_string()).collect(),
                frozen_ids: frozen.iter().map(|&s| s.to_string()).collect(),
                scrollable_ids: scroll.iter().map(|&s| s.to_string()).collect(),
                visible_ids,
                pinned_count,
                frozen_count: vp.frozen_count,
                free_slots: vp.free_slots,
                offset: vp.offset,
                max_offset: vp.max_offset,
                cap: vp.cap,
            }
        };

        if !slot.is_finite() || slot.width <= 0.0 || slot.height < 0.0 {
            let vp = materialize(make_slice_vp(clamped_desired, offset));
            return FittedViewport {
                viewport: vp,
                rects: Vec::new(),
                desired_cap: clamped_desired,
            };
        }

        let base_cap = current_cap
            .unwrap_or(clamped_desired)
            .min(clamped_desired)
            .max(1);
        let base_vp = make_slice_vp(base_cap, offset);
        let valid_anchor = anchor_id.filter(|a| all_set.contains(*a));
        let max_candidate = clamped_desired.min(ordered.len());

        let mut mins_buf: Vec<f64> = Vec::with_capacity(max_candidate);

        for c in (1..=max_candidate).rev() {
            let cand = if c == base_vp.cap {
                let cand_offset = valid_anchor
                    .map(|a| offset_to_include_slice(a, base_vp))
                    .unwrap_or(base_vp.offset);
                make_slice_vp(c, cand_offset)
            } else {
                let probe = make_slice_vp(c, 0);
                let probe_scroll = &ordered[probe.frozen_count..];
                let key = valid_anchor
                    .filter(|a| probe_scroll.contains(a))
                    .or_else(|| {
                        let base_frozen = &ordered[..base_vp.frozen_count];
                        let base_scroll = &ordered[base_vp.frozen_count..];
                        let base_end = if ordered.len() <= base_vp.cap {
                            base_scroll.len()
                        } else {
                            base_scroll
                                .len()
                                .min(base_vp.offset.saturating_add(base_vp.free_slots))
                        };
                        let base_scroll_vis = if ordered.len() <= base_vp.cap {
                            base_scroll
                        } else if base_vp.offset < base_end {
                            &base_scroll[base_vp.offset..base_end]
                        } else {
                            &[]
                        };
                        base_frozen
                            .iter()
                            .chain(base_scroll_vis.iter())
                            .copied()
                            .find(|id| probe_scroll.contains(id))
                    });
                let cand_offset = key
                    .map(|k| offset_to_include_slice(k, probe))
                    .unwrap_or(0);
                make_slice_vp(c, cand_offset)
            };

            if c == 1 {
                return FittedViewport {
                    viewport: materialize(cand),
                    rects: vec![slot],
                    desired_cap: clamped_desired,
                };
            }

            mins_buf.clear();
            let frozen = &ordered[..cand.frozen_count];
            let scroll = &ordered[cand.frozen_count..];
            if ordered.len() <= cand.cap {
                for &id in &ordered {
                    let w = min_width_for_id(id);
                    mins_buf.push(if w.is_finite() && w > 0.0 { w } else { 0.0 });
                }
            } else {
                for &id in frozen {
                    let w = min_width_for_id(id);
                    mins_buf.push(if w.is_finite() && w > 0.0 { w } else { 0.0 });
                }
                let end = scroll.len().min(cand.offset.saturating_add(cand.free_slots));
                if cand.offset < end {
                    for &id in &scroll[cand.offset..end] {
                        let w = min_width_for_id(id);
                        mins_buf.push(if w.is_finite() && w > 0.0 { w } else { 0.0 });
                    }
                }
            }

            if let Some(rects) = fit_columns(slot, &mins_buf) {
                return FittedViewport {
                    viewport: materialize(cand),
                    rects,
                    desired_cap: clamped_desired,
                };
            }
        }

        FittedViewport {
            viewport: materialize(make_slice_vp(1, 0)),
            rects: vec![slot],
            desired_cap: clamped_desired,
        }
    }
}

fn dedup_strings(items: &[String]) -> Vec<String> {
    let mut out = Vec::with_capacity(items.len());
    let mut seen: HashSet<&str> = HashSet::with_capacity(items.len());
    for item in items {
        if seen.insert(item.as_str()) {
            out.push(item.clone());
        }
    }
    out
}

/// Frecency usage state for Focus Rail sorting.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct FocusUsageStat {
    pub score: f64,
    pub last: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FocusRailCandidate {
    pub id: String,
    pub name: String,
    pub is_active: bool,
    pub is_streaming: bool,
    pub unread_count: usize,
    pub is_running: bool,
    pub has_window: bool,
    pub last_active_at: f64,
}

/// Deterministic frecency sorter for Focus Rail.
/// Fixes Swift's non-transitive `abs(sa - sb) > 0.001` comparator by using exact milli-score
/// quantization + total tie-breaking (`group -> score_milli -> last_active_at -> natural_name -> id`).
pub struct FocusRailOrder;

impl FocusRailOrder {
    /// 3-day half-life in seconds.
    pub const HALF_LIFE_SECONDS: f64 = 3.0 * 86_400.0;

    #[inline]
    pub fn decayed_score(stat: Option<&FocusUsageStat>, now: f64) -> f64 {
        let Some(stat) = stat else { return 0.0 };
        if !now.is_finite() || !stat.score.is_finite() || !stat.last.is_finite() {
            return 0.0;
        }
        let base = stat.score.max(0.0);
        if base == 0.0 {
            return 0.0;
        }
        let dt = (now - stat.last).max(0.0);
        let decayed = base * (-dt / Self::HALF_LIFE_SECONDS).exp2();
        if decayed.is_finite() { decayed } else { 0.0 }
    }

    #[inline]
    pub fn bump(stat: Option<&FocusUsageStat>, now: f64) -> FocusUsageStat {
        let safe_now = if now.is_finite() { now } else { 0.0 };
        FocusUsageStat {
            score: Self::decayed_score(stat, safe_now) + 1.0,
            last: safe_now,
        }
    }

    #[inline]
    pub fn group(c: &FocusRailCandidate) -> u8 {
        if c.is_streaming || c.unread_count > 0 || c.is_active {
            0
        } else if c.is_running && c.has_window {
            1
        } else if c.is_running {
            2
        } else {
            3
        }
    }

    /// Returns a 100% deterministic, strictly-weak-ordered permutation of candidate IDs.
    pub fn order(
        items: &[FocusRailCandidate],
        usage: &HashMap<String, FocusUsageStat>,
        now: f64,
    ) -> Vec<String> {
        let mut keyed: Vec<(u8, f64, f64, usize)> = items
            .iter()
            .enumerate()
            .map(|(idx, item)| {
                let g = Self::group(item);
                // Quantize to 1e-3 buckets: preserves Swift's ~0.001 tolerance while guaranteeing
                // strict transitivity and irreflexivity (mathematical total preorder).
                let s = (Self::decayed_score(usage.get(&item.id), now) * 1000.0).round();
                let last = if item.last_active_at.is_finite() {
                    item.last_active_at
                } else {
                    f64::NEG_INFINITY
                };
                (g, s, last, idx)
            })
            .collect();

        keyed.sort_by(|a, b| {
            a.0.cmp(&b.0)
                .then_with(|| b.1.total_cmp(&a.1))
                .then_with(|| b.2.total_cmp(&a.2))
                .then_with(|| natural_compare(&items[a.3].name, &items[b.3].name))
                .then_with(|| items[a.3].name.cmp(&items[b.3].name))
                .then_with(|| items[a.3].id.cmp(&items[b.3].id))
        });

        keyed.into_iter().map(|(_, _, _, idx)| items[idx].id.clone()).collect()
    }

    /// Keeps only the top `limit` highest-frecency usage records (deterministic tie-break on key).
    pub fn pruned(
        usage: &HashMap<String, FocusUsageStat>,
        now: f64,
        limit: usize,
    ) -> HashMap<String, FocusUsageStat> {
        if usage.len() <= limit {
            return usage.clone();
        }
        let mut entries: Vec<(&String, FocusUsageStat, f64)> = usage
            .iter()
            .map(|(k, &v)| (k, v, Self::decayed_score(Some(&v), now)))
            .collect();
        entries.sort_by(|a, b| b.2.total_cmp(&a.2).then_with(|| a.0.cmp(b.0)));
        entries
            .into_iter()
            .take(limit)
            .map(|(k, v, _)| (k.clone(), v))
            .collect()
    }
}

/// Zero-allocation natural numeric-aware case-insensitive string comparator (mirrors `localizedStandardCompare`).
pub fn natural_compare(a: &str, b: &str) -> Ordering {
    if a.is_ascii() && b.is_ascii() {
        return natural_compare_ascii(a.as_bytes(), b.as_bytes());
    }
    let mut ia = a.chars().peekable();
    let mut ib = b.chars().peekable();

    while let (Some(&ca), Some(&cb)) = (ia.peek(), ib.peek()) {
        if ca.is_ascii_digit() && cb.is_ascii_digit() {
            // Compare numeric runs without heap allocation by comparing digit slices directly.
            let (mut na_lead, mut nb_lead) = (0usize, 0usize);
            let mut da: [u8; 64] = [0; 64];
            let mut db: [u8; 64] = [0; 64];
            let (mut la, mut lb) = (0usize, 0usize);
            while let Some(&c) = ia.peek() {
                if c.is_ascii_digit() {
                    ia.next();
                    if la == 0 && c == '0' {
                        na_lead += 1;
                    } else if la < da.len() {
                        da[la] = c as u8;
                        la += 1;
                    }
                } else {
                    break;
                }
            }
            while let Some(&c) = ib.peek() {
                if c.is_ascii_digit() {
                    ib.next();
                    if lb == 0 && c == '0' {
                        nb_lead += 1;
                    } else if lb < db.len() {
                        db[lb] = c as u8;
                        lb += 1;
                    }
                } else {
                    break;
                }
            }
            let ord = la
                .cmp(&lb)
                .then_with(|| da[..la].cmp(&db[..lb]))
                .then_with(|| (na_lead + la).cmp(&(nb_lead + lb)));
            if ord != Ordering::Equal {
                return ord;
            }
        } else {
            ia.next();
            ib.next();
            let ord = ca.to_lowercase().cmp(cb.to_lowercase());
            if ord != Ordering::Equal {
                return ord;
            }
        }
    }

    match (ia.peek(), ib.peek()) {
        (None, None) => Ordering::Equal,
        (None, Some(_)) => Ordering::Less,
        (Some(_), None) => Ordering::Greater,
        _ => unreachable!(),
    }
}

#[inline]
fn natural_compare_ascii(a: &[u8], b: &[u8]) -> Ordering {
    let (mut i, mut j) = (0usize, 0usize);
    while i < a.len() && j < b.len() {
        let ca = a[i];
        let cb = b[j];
        if ca.is_ascii_digit() && cb.is_ascii_digit() {
            let start_a = i;
            while i < a.len() && a[i] == b'0' {
                i += 1;
            }
            let nz_a = i;
            while i < a.len() && a[i].is_ascii_digit() {
                i += 1;
            }
            let start_b = j;
            while j < b.len() && b[j] == b'0' {
                j += 1;
            }
            let nz_b = j;
            while j < b.len() && b[j].is_ascii_digit() {
                j += 1;
            }
            let sig_a = &a[nz_a..i];
            let sig_b = &b[nz_b..j];
            let ord = sig_a
                .len()
                .cmp(&sig_b.len())
                .then_with(|| sig_a.cmp(sig_b))
                .then_with(|| (i - start_a).cmp(&(j - start_b)));
            if ord != Ordering::Equal {
                return ord;
            }
        } else {
            let ord = ca.to_ascii_lowercase().cmp(&cb.to_ascii_lowercase());
            if ord != Ordering::Equal {
                return ord;
            }
            i += 1;
            j += 1;
        }
    }
    a.len().saturating_sub(i).cmp(&b.len().saturating_sub(j))
}
