//! Stage geometry, strict equal-width zero-overlap tiling, popup safe-zone clamping,
//! multi-display coordinate/DPI normalization, Windows DWM border compensation,
//! and cross-platform window minimum-width learning.

use std::collections::HashMap;

use serde::{Deserialize, Serialize};

use crate::model::{DisplayDescriptor, Point, Rect};

/// Windows DWM invisible shadow-border insets (`GetWindowRect` minus `DWMWA_EXTENDED_FRAME_BOUNDS`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
pub struct DwmBorderInsets {
    pub left: f64,
    pub top: f64,
    pub right: f64,
    pub bottom: f64,
}

impl DwmBorderInsets {
    pub const ZERO: Self = Self {
        left: 0.0,
        top: 0.0,
        right: 0.0,
        bottom: 0.0,
    };

    /// Computes non-negative invisible border insets from `GetWindowRect` (`outer`)
    /// and `DwmGetWindowAttribute(DWMWA_EXTENDED_FRAME_BOUNDS)` (`visible`).
    pub fn from_outer_and_visible(outer: Rect, visible: Rect) -> Self {
        if !outer.is_finite() || !visible.is_finite() {
            return Self::ZERO;
        }
        let left = (visible.min_x() - outer.min_x()).max(0.0);
        let top = (visible.min_y() - outer.min_y()).max(0.0);
        let right = (outer.max_x() - visible.max_x()).max(0.0);
        let bottom = (outer.max_y() - visible.max_y()).max(0.0);
        Self {
            left: if left.is_finite() { left } else { 0.0 },
            top: if top.is_finite() { top } else { 0.0 },
            right: if right.is_finite() { right } else { 0.0 },
            bottom: if bottom.is_finite() { bottom } else { 0.0 },
        }
    }

    #[inline]
    pub fn sanitized(self) -> Self {
        Self {
            left: if self.left.is_finite() && self.left > 0.0 { self.left } else { 0.0 },
            top: if self.top.is_finite() && self.top > 0.0 { self.top } else { 0.0 },
            right: if self.right.is_finite() && self.right > 0.0 { self.right } else { 0.0 },
            bottom: if self.bottom.is_finite() && self.bottom > 0.0 { self.bottom } else { 0.0 },
        }
    }

    /// Expands a desired visible slot outward by invisible DWM borders so `SetWindowPos` /
    /// `DeferWindowPos` aligns the *visible* frame flush with `desired_visible`.
    pub fn compensate_target(self, desired_visible: Rect) -> Rect {
        let vis = desired_visible.sanitized();
        let b = self.sanitized();
        let x = vis.x - b.left;
        let y = vis.y - b.top;
        let width = vis.width + b.left + b.right;
        let height = vis.height + b.top + b.bottom;
        let out = Rect::new(x, y, width, height);
        if out.is_finite() { out } else { vis }
    }

    /// Exact inverse of [`Self::compensate_target`]: strips invisible borders from an outer `GetWindowRect`.
    pub fn visible_from_outer(self, outer: Rect) -> Rect {
        let o = outer.sanitized();
        let b = self.sanitized();
        let x = o.x + b.left;
        let y = o.y + b.top;
        let width = (o.width - b.left - b.right).max(0.0);
        let height = (o.height - b.top - b.bottom).max(0.0);
        let out = Rect::new(x, y, width, height);
        if out.is_finite() { out } else { Rect::ZERO }
    }
}

/// Core layout grid and pure geometry routines for Stage.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StageLayout {
    pub top_bar: Rect,
    pub left_rail: Rect,
    pub right_drawer: Rect,
    /// Unified 40pt bottom control & drag-to-reorder ribbon bar.
    pub ribbon_scroll_bar: Rect,
    /// Main stage slot split into 1/2/3 equal-width real-window columns.
    pub stage_slot: Rect,
    pub shows_left_rail: bool,
    pub shows_right_drawer: bool,
    pub shows_ribbon_scroll_bar: bool,
}

impl StageLayout {
    /// Zero outer padding for flush edge-to-edge Stage geometry (`#76`, `INV-001d`, `INV-044`).
    pub const OUTER_PAD: f64 = 0.0;
    /// Alias of [`Self::OUTER_PAD`] kept for backward compatibility (`0.0` flush edges).
    pub const MARGIN: f64 = 0.0;
    /// Zero inter-region seam gap for flush edge-to-edge Stage geometry (`#76`, `INV-001d`).
    pub const GAP: f64 = 0.0;
    /// Unified single-row top bar height (`44pt`, ALWAYS `44pt` across all 4 Quota/Marquee toggle
    /// states — Quota strip & Activity Marquee live inside the spacious center of the single `44pt`
    /// bar with NO Row 2, granting Stage +40pt vertical height uniformly, `#116`/`INV-044`).
    pub const SINGLE_ROW_TOP_BAR_HEIGHT: f64 = 44.0;
    /// Default & unified top bar height (`44pt` single row, NO Row 2).
    pub const TOP_BAR_HEIGHT: f64 = 44.0;
    pub const LEFT_RAIL_WIDTH: f64 = 74.0;
    pub const RIGHT_DRAWER_WIDTH: f64 = 266.0;
    pub const RIBBON_SCROLL_BAR_HEIGHT: f64 = 40.0;
    pub const RIBBON_SCROLL_BAR_GAP: f64 = 0.0;
    pub const MIN_SLOT_WIDTH: f64 = 360.0;
    pub const MIN_SLOT_HEIGHT: f64 = 240.0;
    pub const MIN_RIBBON_COLUMN_WIDTH: f64 = 240.0;
    pub const MIN_MANAGEABLE_WINDOW_WIDTH: f64 = 160.0;
    pub const MIN_MANAGEABLE_WINDOW_HEIGHT: f64 = 110.0;
    pub const MAX_CREDIBLE_MIN_WIDTH: f64 = 860.0;

    /// Returns the unified single top-bar height (`44.0`) across ALL 4 `(show_quota, show_marquee)`
    /// toggle states (`#116`, `INV-044`). Quota strip & Activity Marquee share the center of the
    /// single `44pt` bar rather than adding a Row 2.
    #[inline]
    pub const fn effective_top_bar_height(_show_quota: bool, _show_marquee: bool) -> f64 {
        Self::TOP_BAR_HEIGHT
    }

    /// Computes stage geometry in AppKit screen coordinates (origin bottom-left, Y upward)
    /// using unified [`Self::TOP_BAR_HEIGHT`] (`44pt`) and flush zero-edge-gap geometry (`INV-001d`).
    #[inline]
    pub fn compute(visible: Rect, has_right_drawer: bool) -> Self {
        Self::compute_with_top_bar(visible, has_right_drawer, Self::TOP_BAR_HEIGHT)
    }

    /// Computes flush zero-edge-gap (`OUTER_PAD = 0`, `GAP = 0`) stage geometry in AppKit screen
    /// coordinates (Y-up) for an explicit `top_bar_height` (unified default `44.0` from
    /// [`Self::effective_top_bar_height`]), guaranteeing exact 2D area conservation and strict
    /// pairwise disjointness across all screen sizes (`BUG-002`, `INV-001d`, `INV-044`).
    pub fn compute_with_top_bar(visible: Rect, has_right_drawer: bool, top_bar_height: f64) -> Self {
        let vis = visible.sanitized();
        let eff_w = (vis.max_x() - vis.min_x()).max(0.0);
        let eff_h = (vis.max_y() - vis.min_y()).max(0.0);
        let bar_w = (eff_w - Self::OUTER_PAD * 2.0).max(0.0);
        let inner_h = (eff_h - Self::OUTER_PAD * 2.0).max(0.0);
        let req_top_h = if top_bar_height.is_finite() && top_bar_height >= 0.0 {
            top_bar_height
        } else {
            Self::TOP_BAR_HEIGHT
        };
        let top_h = req_top_h.min(inner_h);
        let bot_h = Self::RIBBON_SCROLL_BAR_HEIGHT.min((inner_h - top_h).max(0.0));

        let top_bar = Rect::new(
            vis.min_x() + Self::OUTER_PAD,
            vis.max_y() - Self::OUTER_PAD - top_h,
            bar_w,
            top_h,
        );
        let ribbon_scroll_bar = Rect::new(
            vis.min_x() + Self::OUTER_PAD,
            vis.min_y() + Self::OUTER_PAD,
            bar_w,
            bot_h,
        );
        let slot_y = ribbon_scroll_bar.max_y() + Self::RIBBON_SCROLL_BAR_GAP;
        let slot_h = (top_bar.min_y() - Self::GAP - slot_y).max(0.0);

        let can_show_drawer = has_right_drawer
            && eff_w >= Self::OUTER_PAD * 2.0 + Self::RIGHT_DRAWER_WIDTH + Self::GAP;
        let drawer_w = if can_show_drawer {
            Self::RIGHT_DRAWER_WIDTH
        } else {
            Self::RIGHT_DRAWER_WIDTH.min(bar_w)
        };
        let right_drawer = Rect::new(
            vis.max_x() - Self::OUTER_PAD - drawer_w,
            slot_y,
            drawer_w,
            slot_h,
        );

        let slot_x = vis.min_x() + Self::OUTER_PAD;
        let slot_max_x = vis.max_x()
            - Self::OUTER_PAD
            - if can_show_drawer {
                Self::RIGHT_DRAWER_WIDTH + Self::GAP
            } else {
                0.0
            };
        let stage_slot = Rect::new(slot_x, slot_y, (slot_max_x - slot_x).max(0.0), slot_h);

        Self {
            top_bar,
            left_rail: Rect::ZERO,
            right_drawer,
            ribbon_scroll_bar,
            stage_slot,
            shows_left_rail: false,
            shows_right_drawer: can_show_drawer,
            shows_ribbon_scroll_bar: true,
        }
    }

    /// Computes identical flush stage geometry in top-left Y-down coordinates (Windows Win32 / Quartz)
    /// using unified [`Self::TOP_BAR_HEIGHT`] (`44pt`).
    #[inline]
    pub fn compute_top_down(visible: Rect, has_right_drawer: bool) -> Self {
        Self::compute_top_down_with_top_bar(visible, has_right_drawer, Self::TOP_BAR_HEIGHT)
    }

    /// Computes flush zero-edge-gap (`OUTER_PAD = 0`, `GAP = 0`) stage geometry in top-left Y-down
    /// coordinates (Windows Win32 / Quartz) for an explicit `top_bar_height` (unified default `44.0`),
    /// guaranteeing exact 2D area conservation and AppKit<->TopDown symmetry (`INV-001d`, `INV-044`).
    pub fn compute_top_down_with_top_bar(
        visible: Rect,
        has_right_drawer: bool,
        top_bar_height: f64,
    ) -> Self {
        let vis = visible.sanitized();
        let eff_w = (vis.max_x() - vis.min_x()).max(0.0);
        let eff_h = (vis.max_y() - vis.min_y()).max(0.0);
        let bar_w = (eff_w - Self::OUTER_PAD * 2.0).max(0.0);
        let inner_h = (eff_h - Self::OUTER_PAD * 2.0).max(0.0);
        let req_top_h = if top_bar_height.is_finite() && top_bar_height >= 0.0 {
            top_bar_height
        } else {
            Self::TOP_BAR_HEIGHT
        };
        let top_h = req_top_h.min(inner_h);
        let bot_h = Self::RIBBON_SCROLL_BAR_HEIGHT.min((inner_h - top_h).max(0.0));

        let top_bar = Rect::new(
            vis.min_x() + Self::OUTER_PAD,
            vis.min_y() + Self::OUTER_PAD,
            bar_w,
            top_h,
        );
        let ribbon_scroll_bar = Rect::new(
            vis.min_x() + Self::OUTER_PAD,
            vis.max_y() - Self::OUTER_PAD - bot_h,
            bar_w,
            bot_h,
        );
        let slot_y = top_bar.max_y() + Self::GAP;
        let slot_bottom = ribbon_scroll_bar.min_y() - Self::RIBBON_SCROLL_BAR_GAP;
        let slot_h = (slot_bottom - slot_y).max(0.0);

        let can_show_drawer = has_right_drawer
            && eff_w >= Self::OUTER_PAD * 2.0 + Self::RIGHT_DRAWER_WIDTH + Self::GAP;
        let drawer_w = if can_show_drawer {
            Self::RIGHT_DRAWER_WIDTH
        } else {
            Self::RIGHT_DRAWER_WIDTH.min(bar_w)
        };
        let right_drawer = Rect::new(
            vis.max_x() - Self::OUTER_PAD - drawer_w,
            slot_y,
            drawer_w,
            slot_h,
        );

        let slot_x = vis.min_x() + Self::OUTER_PAD;
        let slot_max_x = vis.max_x()
            - Self::OUTER_PAD
            - if can_show_drawer {
                Self::RIGHT_DRAWER_WIDTH + Self::GAP
            } else {
                0.0
            };
        let stage_slot = Rect::new(slot_x, slot_y, (slot_max_x - slot_x).max(0.0), slot_h);

        Self {
            top_bar,
            left_rail: Rect::ZERO,
            right_drawer,
            ribbon_scroll_bar,
            stage_slot,
            shows_left_rail: false,
            shows_right_drawer: can_show_drawer,
            shows_ribbon_scroll_bar: true,
        }
    }

    /// Splits `slot` into `count` equal-width zero-overlap columns with standard `GAP`.
    /// Returns empty if `count == 0`, `slot` is invalid/overflowing, or `slot.width` cannot fit positive-width columns.
    pub fn ribbon_columns(slot: Rect, count: usize) -> Vec<Rect> {
        if count == 0 || !slot.is_valid_finite() || slot.width <= 0.0 {
            return Vec::new();
        }
        let n = count as f64;
        let total_gaps = Self::GAP * (n - 1.0);
        if !total_gaps.is_finite() || slot.width <= total_gaps {
            return Vec::new();
        }
        let col_w = ((slot.width - total_gaps) / n).floor();
        if !col_w.is_finite() || col_w <= 0.0 {
            return Vec::new();
        }
        let mut out = Vec::with_capacity(count);
        for idx in 0..count {
            let x = slot.min_x() + (idx as f64) * (col_w + Self::GAP);
            let r = Rect::new(x, slot.min_y(), col_w, slot.height);
            if !r.is_valid_finite() {
                return Vec::new();
            }
            out.push(r);
        }
        if out.windows(2).any(|p| p[1].min_x() < p[0].max_x() || p[1].min_x() <= p[0].min_x())
            || out.last().map(|r| r.max_x() > slot.max_x()).unwrap_or(false)
        {
            return Vec::new();
        }
        out
    }

    /// Zero-allocation check computing the valid equal column width for a given gap.
    #[inline]
    fn compute_equal_col_width(
        slot: Rect,
        min_widths: &[f64],
        gap: f64,
        min_column_width: f64,
    ) -> Option<f64> {
        let n = min_widths.len();
        if n == 0
            || !slot.is_valid_finite()
            || slot.width <= 0.0
            || !gap.is_finite()
            || gap < 0.0
            || !min_column_width.is_finite()
        {
            return None;
        }
        let mut required_w = min_column_width.max(1.0);
        for &mw in min_widths {
            if !mw.is_finite() {
                return None;
            }
            let c = mw.max(0.0).ceil();
            if c > required_w {
                required_w = c;
            }
        }
        let nf = n as f64;
        let total_gaps = gap * (nf - 1.0);
        if !total_gaps.is_finite() || slot.width < total_gaps {
            return None;
        }
        let col_w = ((slot.width - total_gaps) / nf).floor();
        if !col_w.is_finite() || col_w < required_w || col_w <= 0.0 {
            return None;
        }
        let last_max_x = slot.min_x() + ((n - 1) as f64) * (col_w + gap) + col_w;
        if !last_max_x.is_finite() || last_max_x > slot.max_x() {
            return None;
        }
        if n >= 2 && !(slot.min_x() + col_w > slot.min_x()) {
            return None;
        }
        Some(col_w)
    }

    /// Strict equal-width zero-overlap column split honoring `min_widths` and `min_column_width`.
    /// Returns `None` if any window's min width exceeds the equal column width or columns cannot fit.
    pub fn ribbon_columns_with_min_widths(
        slot: Rect,
        min_widths: &[f64],
        gap: f64,
        min_column_width: f64,
    ) -> Option<Vec<Rect>> {
        let n = min_widths.len();
        if n == 0 {
            return Some(Vec::new());
        }
        let col_w = Self::compute_equal_col_width(slot, min_widths, gap, min_column_width)?;
        let mut out = Vec::with_capacity(n);
        for idx in 0..n {
            let x = slot.min_x() + (idx as f64) * (col_w + gap);
            out.push(Rect::new(x, slot.min_y(), col_w, slot.height));
        }
        Some(out)
    }

    /// Zero-allocation adaptive strict equal-width fitter writing columns into caller-provided `out`.
    pub fn fit_ribbon_columns_into(
        slot: Rect,
        min_widths: &[f64],
        min_column_width: f64,
        out: &mut Vec<Rect>,
    ) -> bool {
        out.clear();
        let n = min_widths.len();
        if n == 0 {
            return true;
        }
        if !slot.is_valid_finite() || slot.width <= 0.0 || !min_column_width.is_finite() {
            return false;
        }
        let mut required_w = min_column_width.max(1.0);
        for &mw in min_widths {
            if !mw.is_finite() {
                return false;
            }
            let c = mw.max(0.0).ceil();
            if c > required_w {
                required_w = c;
            }
        }
        let nf = n as f64;
        // Tier 1: standard GAP (10pt)
        let std_gaps = Self::GAP * (nf - 1.0);
        if std_gaps.is_finite() && slot.width >= std_gaps {
            let col_w = ((slot.width - std_gaps) / nf).floor();
            let last_max_x = slot.min_x() + ((n - 1) as f64) * (col_w + Self::GAP) + col_w;
            if col_w.is_finite()
                && col_w >= required_w
                && col_w > 0.0
                && last_max_x.is_finite()
                && last_max_x <= slot.max_x()
                && (n == 1 || slot.min_x() + col_w > slot.min_x())
            {
                out.reserve(n);
                for idx in 0..n {
                    let x = slot.min_x() + (idx as f64) * (col_w + Self::GAP);
                    out.push(Rect::new(x, slot.min_y(), col_w, slot.height));
                }
                if out.windows(2).all(|p| p[1].min_x() >= p[0].max_x() && p[1].min_x() > p[0].min_x()) {
                    return true;
                }
                out.clear();
            }
        }
        if n == 1 {
            out.push(slot);
            return true;
        }
        // Tier 2 & 3: tight gaps (4pt, 0pt) pinned flush to slot edges
        for tight_gap in [4.0_f64, 0.0_f64] {
            let tg = tight_gap * (nf - 1.0);
            if !tg.is_finite() || slot.width < tg {
                continue;
            }
            let col_w = ((slot.width - tg) / nf).floor();
            if !col_w.is_finite() || col_w < required_w || col_w <= 0.0 {
                continue;
            }
            let used = col_w * nf;
            if !used.is_finite() || used > slot.width {
                continue;
            }
            let actual_gap = ((slot.width - used) / ((n - 1) as f64))
                .floor()
                .max(0.0);
            out.reserve(n);
            for idx in 0..n {
                let x = if idx == n - 1 {
                    (slot.max_x() - col_w).max(slot.min_x())
                } else {
                    slot.min_x() + (idx as f64) * (col_w + actual_gap)
                };
                out.push(Rect::new(x, slot.min_y(), col_w, slot.height));
            }
            let valid = out
                .windows(2)
                .all(|p| p[1].min_x() >= p[0].max_x() && p[1].min_x() > p[0].min_x())
                && out.last().map(|r| r.max_x() <= slot.max_x()).unwrap_or(true);
            if valid {
                return true;
            }
            out.clear();
        }
        false
    }

    /// Adaptive strict equal-width, zero-overlap column fitter:
    /// 1) tries standard `GAP` (10pt),
    /// 2) falls back to tight gaps (4pt, 0pt) pinned flush to slot edges,
    /// 3) returns `None` if any window exceeds `slot.width / n` so caller degrades column count.
    pub fn fit_ribbon_columns_zero_overlap(
        slot: Rect,
        min_widths: &[f64],
        min_column_width: f64,
    ) -> Option<Vec<Rect>> {
        let mut out = Vec::with_capacity(min_widths.len());
        if Self::fit_ribbon_columns_into(slot, min_widths, min_column_width, &mut out) {
            Some(out)
        } else {
            None
        }
    }

    /// Converts AppKit screen-coordinate rects (bottom-left Y-up) into backdrop-local top-left Y-down coords.
    pub fn backdrop_local_rects(rects: &[Rect], visible: Rect) -> Vec<Rect> {
        let vis = visible.sanitized();
        rects
            .iter()
            .map(|r| {
                let rs = r.sanitized();
                Rect::new(
                    rs.min_x() - vis.min_x(),
                    vis.max_y() - rs.max_y(),
                    rs.width,
                    rs.height,
                )
            })
            .collect()
    }

    /// Clamps a popup/viewer window rect (top-left Y-down coordinates) into `safe_rect` between top & bottom bars.
    /// Idempotent and guarantees standardized containment inside `safe_rect` whenever `safe_rect` has positive area (`BUG-002`, `#34`).
    pub fn clamp_popup_rect(rect: Rect, safe_rect: Rect, stage_bounds: Rect) -> Rect {
        let r = rect.sanitized();
        if !safe_rect.is_valid_finite() || safe_rect.width <= 0.0 || safe_rect.height <= 0.0 {
            return r;
        }
        let target_w = r.width.min(safe_rect.width);
        let target_h = r.height.min(safe_rect.height);
        let center = Point::new(r.x + r.width * 0.5, r.y + r.height * 0.5);
        if !stage_bounds.is_valid_finite() || !stage_bounds.contains_point(center) {
            let x = safe_rect.min_x() + ((safe_rect.width - target_w) * 0.5).max(0.0).floor();
            let y = safe_rect.min_y() + ((safe_rect.height - target_h) * 0.5).max(0.0).floor();
            return Rect::new(x, y, target_w, target_h);
        }
        let min_x = safe_rect.min_x();
        let max_x = (safe_rect.max_x() - target_w).max(min_x);
        let min_y = safe_rect.min_y();
        let max_y = (safe_rect.max_y() - target_h).max(min_y);
        let x = r.min_x().clamp(min_x, max_x);
        let y = if r.height > safe_rect.height {
            safe_rect.min_y()
        } else {
            r.min_y().clamp(min_y, max_y)
        };
        Rect::new(x, y, target_w, target_h)
    }

    /// Optimal OS window frame write order (`BUG-018`):
    /// Always shrink size first (even across displays: big screen -> small screen),
    /// otherwise move position first when crossing displays so destination display constraints apply.
    #[inline]
    pub fn should_write_size_first(shrinking: bool, cross_display: bool) -> bool {
        shrinking || !cross_display
    }

    /// Pure Z-order backdrop anchor selector (`BUG-019`):
    /// Given front-to-back window Z-index positions `(window_id, z_index)` (higher z_index = further back),
    /// always returns the lowest/furthest-back window so the backdrop NEVER sandwiches a main tiled window behind it.
    #[inline]
    pub fn lowest_backdrop_anchor(
        lowest_main: Option<(u64, usize)>,
        front_popup: Option<(u64, usize)>,
    ) -> Option<u64> {
        match (lowest_main, front_popup) {
            (Some((m_id, m_z)), Some((p_id, p_z))) => {
                if p_z >= m_z { Some(p_id) } else { Some(m_id) }
            }
            (Some((m_id, _)), None) => Some(m_id),
            (None, Some((p_id, _))) => Some(p_id),
            (None, None) => None,
        }
    }

    /// Matches an explicitly preferred display if currently connected; returns `None` otherwise.
    pub fn match_preferred_display<'a>(
        available: &'a [DisplayDescriptor],
        preferred_key: &str,
        preferred_name_fallback: &str,
    ) -> Option<&'a DisplayDescriptor> {
        if preferred_key.is_empty() || available.is_empty() {
            return None;
        }
        if let Some(exact) = available
            .iter()
            .find(|d| d.persistence_key() == preferred_key)
        {
            return Some(exact);
        }
        if let Some(raw_id_str) = preferred_key.strip_prefix("id:") {
            if let Ok(raw_id) = raw_id_str.parse::<u32>() {
                if let Some(by_id) = available.iter().find(|d| d.id == raw_id) {
                    return Some(by_id);
                }
            }
        }
        if !preferred_name_fallback.is_empty() {
            let mut match_iter = available
                .iter()
                .filter(|d| d.raw_name == preferred_name_fallback);
            if let Some(first) = match_iter.next() {
                if match_iter.next().is_none() {
                    return Some(first);
                }
            }
        }
        None
    }

    /// Resolves which display should host the stage according to priority:
    /// 1) explicit preferred display, 2) pinned active stage display,
    /// 3) main window display, 4) active main display, 5) first available display.
    pub fn resolve_stage_display_id(
        available: &[DisplayDescriptor],
        preferred_key: &str,
        preferred_name_fallback: &str,
        pinned_display_id: Option<u32>,
        main_window_display_id: Option<u32>,
        active_main_display_id: Option<u32>,
    ) -> Option<u32> {
        if available.is_empty() {
            return None;
        }
        if let Some(matched) =
            Self::match_preferred_display(available, preferred_key, preferred_name_fallback)
        {
            return Some(matched.id);
        }
        if let Some(pinned) = pinned_display_id {
            if available.iter().any(|d| d.id == pinned) {
                return Some(pinned);
            }
        }
        if let Some(main_win) = main_window_display_id {
            if available.iter().any(|d| d.id == main_win) {
                return Some(main_win);
            }
        }
        if let Some(active) = active_main_display_id {
            if available.iter().any(|d| d.id == active) {
                return Some(active);
            }
        }
        available.first().map(|d| d.id)
    }

    /// Cycles to the next connected display; returns `None` if fewer than 2 displays.
    pub fn next_stage_display_id(
        available: &[DisplayDescriptor],
        current_display_id: Option<u32>,
    ) -> Option<u32> {
        if available.len() < 2 {
            return None;
        }
        if let Some(cur) = current_display_id {
            if let Some(idx) = available.iter().position(|d| d.id == cur) {
                return Some(available[(idx + 1) % available.len()].id);
            }
        }
        available.first().map(|d| d.id)
    }

    /// Returns `true` if a foreign window meaningfully overlaps the stage bounds (> 12pt in both axes),
    /// filtering out windows on other displays and thin 1-2pt drop shadows.
    pub fn is_foreign_window_in_stage(
        window_rect: Option<Rect>,
        stage_bounds: Option<Rect>,
    ) -> bool {
        let (Some(win), Some(stage)) = (window_rect, stage_bounds) else {
            return true;
        };
        match stage.intersection(win) {
            Some(inter) => inter.width > 12.0 && inter.height > 12.0,
            None => false,
        }
    }

    /// Determines whether a window movement crosses displays (by display ID first, then coordinate distance).
    pub fn is_cross_display_move(
        from_display_id: Option<u32>,
        to_display_id: Option<u32>,
        from_center: Point,
        to_center: Point,
    ) -> bool {
        if let (Some(a), Some(b)) = (from_display_id, to_display_id) {
            return a != b;
        }
        if !from_center.is_finite() || !to_center.is_finite() {
            return false;
        }
        (from_center.x - to_center.x).abs() > 700.0 || (from_center.y - to_center.y).abs() > 450.0
    }

    /// Converts AppKit bottom-left Y-up rect to Quartz top-left Y-down rect around primary screen height (ADR-0005).
    #[inline]
    pub fn appkit_to_quartz(rect: Rect, main_screen_height: f64) -> Rect {
        if !rect.is_finite() || !main_screen_height.is_finite() {
            return Rect::ZERO;
        }
        let y = main_screen_height - rect.max_y();
        let out = Rect::new(rect.x, y, rect.width, rect.height);
        if out.is_finite() { out } else { Rect::ZERO }
    }

    /// Exact involution inverse of [`Self::appkit_to_quartz`].
    #[inline]
    pub fn quartz_to_appkit(rect: Rect, main_screen_height: f64) -> Rect {
        Self::appkit_to_quartz(rect, main_screen_height)
    }

    /// Scales logical DIP coordinates into physical pixels (Windows Per-Monitor V2 DPI / macOS Retina).
    #[inline]
    pub fn logical_to_physical(rect: Rect, dpi_scale: f64) -> Rect {
        let r = rect.sanitized();
        let scale = if dpi_scale.is_finite() && dpi_scale > 0.0 {
            dpi_scale
        } else {
            1.0
        };
        let out = Rect::new(r.x * scale, r.y * scale, r.width * scale, r.height * scale);
        if out.is_finite() { out } else { Rect::ZERO }
    }

    /// Converts physical pixels back to logical DIP coordinates.
    #[inline]
    pub fn physical_to_logical(rect: Rect, dpi_scale: f64) -> Rect {
        let r = rect.sanitized();
        let scale = if dpi_scale.is_finite() && dpi_scale > 0.0 {
            dpi_scale
        } else {
            1.0
        };
        let out = Rect::new(r.x / scale, r.y / scale, r.width / scale, r.height / scale);
        if out.is_finite() { out } else { Rect::ZERO }
    }
}

/// Cross-platform window minimum-width learner with credibility bounds, monotonic
/// anti-oscillation hysteresis (`INV-037a`), per-entity isolation, and auto-healing.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct MinWidthLearner {
    #[serde(skip)]
    pub session_by_entity_id: HashMap<String, f64>,
    #[serde(skip)]
    entity_bundle_by_id: HashMap<String, String>,
    pub verified_by_bundle_id: HashMap<String, f64>,
}

impl MinWidthLearner {
    pub fn new() -> Self {
        Self::default()
    }

    /// Loads persisted bundle min-widths, stripping out-of-range or non-finite polluted values.
    pub fn from_verified_map(saved: HashMap<String, f64>) -> Self {
        let verified_by_bundle_id = saved
            .into_iter()
            .filter(|(k, v)| {
                !k.is_empty()
                    && v.is_finite()
                    && *v >= StageLayout::MIN_RIBBON_COLUMN_WIDTH
                    && *v <= StageLayout::MAX_CREDIBLE_MIN_WIDTH
            })
            .collect();
        Self {
            session_by_entity_id: HashMap::new(),
            entity_bundle_by_id: HashMap::new(),
            verified_by_bundle_id,
        }
    }

    pub fn clear_session(&mut self) {
        self.session_by_entity_id.clear();
        self.entity_bundle_by_id.clear();
    }

    pub fn known_min_width(&self, entity_id: &str, bundle_id: &str) -> f64 {
        if let Some(&w) = self.session_by_entity_id.get(entity_id) {
            if w.is_finite() && w > 0.0 {
                return w;
            }
        }
        if !bundle_id.is_empty() {
            if let Some(&w) = self.verified_by_bundle_id.get(bundle_id) {
                if w.is_finite() && w > 0.0 {
                    return w;
                }
            }
        }
        0.0
    }

    /// Records a verified clamped minimum width if within `[MIN_RIBBON_COLUMN_WIDTH, MAX_CREDIBLE_MIN_WIDTH]`.
    /// Uses strictly upward monotonic hysteresis (`width > prev + 4.0`) so `500 <-> 505` jitter
    /// never oscillates forever (`INV-037a`).
    pub fn record_verified(
        &mut self,
        entity_id: &str,
        bundle_id: &str,
        width: f64,
        persist: bool,
    ) -> bool {
        self.record_verified_with_cap(
            entity_id,
            bundle_id,
            width,
            StageLayout::MAX_CREDIBLE_MIN_WIDTH,
            persist,
        )
    }

    /// Dynamic-cap variant for wide pro apps (`> 860pt` up to `max_credible_width`, `INV-036a`).
    pub fn record_verified_with_cap(
        &mut self,
        entity_id: &str,
        bundle_id: &str,
        width: f64,
        max_credible_width: f64,
        persist: bool,
    ) -> bool {
        let cap = if max_credible_width.is_finite()
            && max_credible_width >= StageLayout::MIN_RIBBON_COLUMN_WIDTH
        {
            max_credible_width
        } else {
            StageLayout::MAX_CREDIBLE_MIN_WIDTH
        };
        if !width.is_finite() || width < StageLayout::MIN_RIBBON_COLUMN_WIDTH || width > cap {
            return false;
        }
        let mut changed = false;
        if !bundle_id.is_empty() {
            self.entity_bundle_by_id
                .insert(entity_id.to_string(), bundle_id.to_string());
        }
        let prev_ent = self.session_by_entity_id.get(entity_id).copied().unwrap_or(0.0);
        if width > prev_ent + 4.0 {
            self.session_by_entity_id.insert(entity_id.to_string(), width);
            changed = true;
        }
        if persist && !bundle_id.is_empty() {
            let prev_bun = self.verified_by_bundle_id.get(bundle_id).copied().unwrap_or(0.0);
            if width > prev_bun + 4.0 {
                self.verified_by_bundle_id.insert(bundle_id.to_string(), width);
                changed = true;
            }
        }
        changed
    }

    /// Heals stale/overestimated min widths if the OS reports the window actually shrank narrower.
    /// Protects multi-window same-bundle peers (`w1` vs `w2`) from deleting each other's
    /// persisted bundle entry in an infinite ping-pong cycle (`INV-037a`).
    pub fn heal_if_narrower(
        &mut self,
        entity_id: &str,
        bundle_id: &str,
        actual_width: f64,
    ) -> bool {
        if !actual_width.is_finite() || actual_width < StageLayout::MIN_MANAGEABLE_WINDOW_WIDTH {
            return false;
        }
        let mut changed = false;
        if let Some(&old) = self.session_by_entity_id.get(entity_id) {
            if actual_width + 4.0 < old {
                self.session_by_entity_id.remove(entity_id);
                changed = true;
            }
        }
        if !bundle_id.is_empty() {
            // Do not erase shared bundle min-width if a sibling session window of the same bundle
            // still strictly requires a wider minimum width (`INV-037a`).
            let peer_needs_wider = self.session_by_entity_id.iter().any(|(other_id, &w)| {
                other_id != entity_id
                    && self
                        .entity_bundle_by_id
                        .get(other_id)
                        .map(|b| b == bundle_id)
                        .unwrap_or(false)
                    && w > actual_width + 4.0
            });
            if !peer_needs_wider {
                if let Some(&old_persisted) = self.verified_by_bundle_id.get(bundle_id) {
                    if actual_width + 4.0 < old_persisted {
                        self.verified_by_bundle_id.remove(bundle_id);
                        changed = true;
                    }
                }
            }
        }
        changed
    }
}
