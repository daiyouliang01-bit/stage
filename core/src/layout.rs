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
    /// Unified 44pt symmetric bottom control & drag-to-reorder ribbon bar.
    pub ribbon_scroll_bar: Rect,
    /// Main stage slot split into 1/2/3 equal-width real-window columns.
    pub stage_slot: Rect,
    pub shows_left_rail: bool,
    pub shows_right_drawer: bool,
    pub shows_ribbon_scroll_bar: bool,
}

impl StageLayout {
    /// Zero outer padding for flush edge-to-edge Stage geometry (`#76`, `INV-001d`, `INV-045`).
    pub const OUTER_PAD: f64 = 0.0;
    /// Alias of [`Self::OUTER_PAD`] kept for backward compatibility (`0.0` flush edges).
    pub const MARGIN: f64 = 0.0;
    /// Zero seam gap between Stage slot and top/bottom chrome bars (`INV-045`).
    pub const BAR_GAP: f64 = 0.0;
    /// Backward-compatible alias of [`Self::BAR_GAP`] (`0.0` flush chrome seams).
    pub const GAP: f64 = 0.0;
    /// Crisp `6pt` visual gutter between adjacent side-by-side tiled windows in 2/3-col mode
    /// (`INV-045`, `INV-050`), while outer Stage edges stay flush (`OUTER_PAD = 0.0`).
    pub const COLUMN_GAP: f64 = 6.0;
    /// Crisp `4pt` visual breathing room between `stage_slot` and `right_drawer` in 1-col mode
    /// (`INV-045`), keeping `right_drawer.max_x == visible.max_x` flush with the right screen edge.
    pub const DRAWER_GAP: f64 = 4.0;
    /// Unified single-row top bar height (`44pt`, ALWAYS `44pt` across all 4 Quota/Marquee toggle
    /// states — Quota strip & Activity Marquee live inside the spacious center of the single `44pt`
    /// bar with NO Row 2, granting Stage +40pt vertical height uniformly, `#116`/`INV-044`).
    pub const SINGLE_ROW_TOP_BAR_HEIGHT: f64 = 44.0;
    /// Default & unified top bar height (`44pt` single row, NO Row 2).
    pub const TOP_BAR_HEIGHT: f64 = 44.0;
    pub const LEFT_RAIL_WIDTH: f64 = 74.0;
    pub const RIGHT_DRAWER_WIDTH: f64 = 266.0;
    /// Unified `44pt` bottom control & ribbon bar height (100% symmetric with `TOP_BAR_HEIGHT = 44.0`,
    /// yielding exact integer physical pixels across all 8 Windows DPIs `100%..300%`).
    pub const RIBBON_SCROLL_BAR_HEIGHT: f64 = 44.0;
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
        let top_y = vis.max_y() - Self::OUTER_PAD - top_h;
        let bot_y = vis.min_y() + Self::OUTER_PAD;
        let bot_h = Self::RIBBON_SCROLL_BAR_HEIGHT
            .min((inner_h - top_h).max(0.0))
            .min((top_y - bot_y).max(0.0));

        let top_bar = Rect::new(
            vis.min_x() + Self::OUTER_PAD,
            top_y,
            bar_w,
            top_h,
        );
        let ribbon_scroll_bar = Rect::new(
            vis.min_x() + Self::OUTER_PAD,
            bot_y,
            bar_w,
            bot_h,
        );
        let slot_y = ribbon_scroll_bar.max_y() + Self::RIBBON_SCROLL_BAR_GAP;
        let slot_h = (top_bar.min_y() - Self::BAR_GAP - slot_y).max(0.0);

        let can_show_drawer = has_right_drawer
            && eff_w >= Self::OUTER_PAD * 2.0 + Self::RIGHT_DRAWER_WIDTH + Self::DRAWER_GAP;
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
        let mut slot_w = if can_show_drawer {
            (right_drawer.min_x() - Self::DRAWER_GAP - slot_x).max(0.0)
        } else {
            bar_w
        };
        if can_show_drawer {
            for _ in 0..4 {
                if slot_w <= 0.0 || right_drawer.min_x() - (slot_x + slot_w) >= Self::DRAWER_GAP {
                    break;
                }
                let dec = slot_w.abs().max(slot_x.abs()).max(1.0) * f64::EPSILON;
                slot_w = (slot_w - dec.max(Self::DRAWER_GAP * 1e-12)).max(0.0);
            }
            if slot_w > 0.0 && right_drawer.min_x() - (slot_x + slot_w) < Self::DRAWER_GAP {
                slot_w = 0.0;
            }
        }
        let stage_slot = Rect::new(slot_x, slot_y, slot_w, slot_h);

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
        let top_y = vis.min_y() + Self::OUTER_PAD;
        let top_max_y = top_y + top_h;
        let bot_h = Self::RIBBON_SCROLL_BAR_HEIGHT
            .min((inner_h - top_h).max(0.0))
            .min((vis.max_y() - Self::OUTER_PAD - top_max_y).max(0.0));
        let bot_y = (vis.max_y() - Self::OUTER_PAD - bot_h).max(top_max_y);

        let top_bar = Rect::new(
            vis.min_x() + Self::OUTER_PAD,
            top_y,
            bar_w,
            top_h,
        );
        let ribbon_scroll_bar = Rect::new(
            vis.min_x() + Self::OUTER_PAD,
            bot_y,
            bar_w,
            bot_h,
        );
        let slot_y = top_bar.max_y() + Self::BAR_GAP;
        let slot_bottom = ribbon_scroll_bar.min_y() - Self::RIBBON_SCROLL_BAR_GAP;
        let slot_h = (slot_bottom - slot_y).max(0.0);

        let can_show_drawer = has_right_drawer
            && eff_w >= Self::OUTER_PAD * 2.0 + Self::RIGHT_DRAWER_WIDTH + Self::DRAWER_GAP;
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
        let mut slot_w = if can_show_drawer {
            (right_drawer.min_x() - Self::DRAWER_GAP - slot_x).max(0.0)
        } else {
            bar_w
        };
        if can_show_drawer {
            for _ in 0..4 {
                if slot_w <= 0.0 || right_drawer.min_x() - (slot_x + slot_w) >= Self::DRAWER_GAP {
                    break;
                }
                let dec = slot_w.abs().max(slot_x.abs()).max(1.0) * f64::EPSILON;
                slot_w = (slot_w - dec.max(Self::DRAWER_GAP * 1e-12)).max(0.0);
            }
            if slot_w > 0.0 && right_drawer.min_x() - (slot_x + slot_w) < Self::DRAWER_GAP {
                slot_w = 0.0;
            }
        }
        let stage_slot = Rect::new(slot_x, slot_y, slot_w, slot_h);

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

    /// Splits `slot` into `count` equal-width zero-overlap columns enforcing strict
    /// `>= COLUMN_GAP` (`6.0pt`) inter-column visual gutter with flush outer edges (`INV-045`, `INV-050`).
    /// Returns empty if `count == 0`, `slot` is invalid/overflowing, or `slot.width` cannot fit positive-width columns.
    pub fn ribbon_columns(slot: Rect, count: usize) -> Vec<Rect> {
        if count == 0 || !slot.is_valid_finite() || slot.width <= 0.0 {
            return Vec::new();
        }
        if count == 1 {
            let col_w = slot.width.floor();
            if !col_w.is_finite() || col_w <= 0.0 {
                return Vec::new();
            }
            let r = Rect::new(slot.min_x(), slot.min_y(), col_w, slot.height);
            return if r.is_valid_finite() && r.max_x() <= slot.max_x() {
                vec![r]
            } else {
                Vec::new()
            };
        }
        let n = count as f64;
        let total_gaps = Self::COLUMN_GAP * (n - 1.0);
        if !total_gaps.is_finite() || slot.width <= total_gaps {
            return Vec::new();
        }
        let col_w = ((slot.width - total_gaps) / n).floor();
        if !col_w.is_finite() || col_w <= 0.0 {
            return Vec::new();
        }
        let used = col_w * n;
        if !used.is_finite() || used > slot.width {
            return Vec::new();
        }
        let actual_gap = ((slot.width - used) / (n - 1.0))
            .floor()
            .max(Self::COLUMN_GAP);
        if !actual_gap.is_finite() {
            return Vec::new();
        }
        let mut out = Vec::with_capacity(count);
        for idx in 0..count {
            let x = if idx == count - 1 {
                let pinned = slot.max_x() - col_w;
                if pinned.is_finite() && pinned >= slot.min_x() && pinned + col_w <= slot.max_x() {
                    pinned
                } else {
                    slot.min_x() + (idx as f64) * (col_w + Self::COLUMN_GAP)
                }
            } else {
                slot.min_x() + (idx as f64) * (col_w + actual_gap)
            };
            let r = Rect::new(x, slot.min_y(), col_w, slot.height);
            if !r.is_valid_finite() {
                return Vec::new();
            }
            out.push(r);
        }
        if out.first().map(|r| r.min_x() < slot.min_x()).unwrap_or(false)
            || out.last().map(|r| r.max_x() > slot.max_x()).unwrap_or(false)
            || out.windows(2).any(|p| {
                let g = p[1].min_x() - p[0].max_x();
                !g.is_finite() || g < Self::COLUMN_GAP || p[1].min_x() <= p[0].min_x()
            })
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
    ///
    /// Guarantees (`INV-045`, `INV-050`):
    /// - For `n == 1`: returns `[slot]` flush with both outer edges.
    /// - For `n >= 2`: enforces strict inter-column visual gutter `col[i+1].min_x() - col[i].max_x() >= COLUMN_GAP` (`6.0pt`),
    ///   strict equal column width `>= max(min_column_width, ceil(min_widths[i]))`, strict containment inside `slot`,
    ///   flush outer edges (`col[0].min_x() == slot.min_x()`, `col[n-1].max_x() == slot.max_x()`), and zero overlap.
    ///   Never silently degrades the gutter below `COLUMN_GAP`; returns `false` so caller degrades column count.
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
        if n == 1 {
            out.push(slot);
            return true;
        }
        let nf = n as f64;
        let total_gaps = Self::COLUMN_GAP * (nf - 1.0);
        if !total_gaps.is_finite() || slot.width < total_gaps {
            return false;
        }
        let col_w = ((slot.width - total_gaps) / nf).floor();
        if !col_w.is_finite() || col_w < required_w || col_w <= 0.0 {
            return false;
        }
        let used = col_w * nf;
        if !used.is_finite() || used > slot.width {
            return false;
        }
        let actual_gap = ((slot.width - used) / (nf - 1.0))
            .floor()
            .max(Self::COLUMN_GAP);
        if !actual_gap.is_finite() {
            return false;
        }
        out.reserve(n);
        for idx in 0..n {
            let x = if idx == n - 1 {
                let pinned = slot.max_x() - col_w;
                if pinned.is_finite() && pinned >= slot.min_x() && pinned + col_w <= slot.max_x() {
                    pinned
                } else {
                    slot.min_x() + (idx as f64) * (col_w + Self::COLUMN_GAP)
                }
            } else {
                slot.min_x() + (idx as f64) * (col_w + actual_gap)
            };
            let r = Rect::new(x, slot.min_y(), col_w, slot.height);
            if !r.is_valid_finite() {
                out.clear();
                return false;
            }
            out.push(r);
        }
        let valid = out.first().map(|r| r.min_x() >= slot.min_x()).unwrap_or(true)
            && out.last().map(|r| r.max_x() <= slot.max_x()).unwrap_or(true)
            && out.windows(2).all(|p| {
                let g = p[1].min_x() - p[0].max_x();
                g.is_finite() && g >= Self::COLUMN_GAP && p[1].min_x() > p[0].min_x()
            });
        if valid {
            return true;
        }
        out.clear();
        false
    }

    /// Adaptive strict equal-width, zero-overlap column fitter enforcing strict `>= COLUMN_GAP` (`6.0pt`)
    /// inter-column visual gutter with flush outer edges (`INV-045`, `INV-050`).
    /// Returns `None` if `min_widths` + `COLUMN_GAP` cannot fit so caller cleanly degrades column count.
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

    /// Gently clamps a secondary media lightbox / image-or-video preview rectangle into `safe_rect`
    /// without ever distorting aspect ratio or upscaling (`BUG-112`, `INV-061`):
    ///
    /// 1. Already completely inside `safe_rect` -> exact identity return (0 move, 0 resize).
    /// 2. Fits inside `safe_rect` (`w <= safe.w && h <= safe.h`) but overflows an edge ->
    ///    pure 2D translation preserving `width` and `height` bit-for-bit.
    /// 3. Strictly exceeds `safe_rect` on either axis -> proportional downscale
    ///    `scale = min(safe.w / w, safe.h / h) < 1.0`, centered inside `safe_rect`
    ///    (never upscales, aspect error `<= 1pt`, strictly contained, idempotent, NaN/Inf-safe).
    pub fn clamp_media_lightbox_rect(rect: Rect, safe_rect: Rect) -> Rect {
        if !safe_rect.is_valid_finite() || safe_rect.width <= 0.0 || safe_rect.height <= 0.0 {
            return rect.sanitized();
        }
        let safe = safe_rect.sanitized();
        if !rect.is_finite() {
            let cx = safe.min_x() + (safe.width * 0.5).floor();
            let cy = safe.min_y() + (safe.height * 0.5).floor();
            return Rect::new(cx, cy, 0.0, 0.0);
        }
        let r = rect.sanitized();
        if !r.is_valid_finite() {
            let cx = safe.min_x() + (safe.width * 0.5).floor();
            let cy = safe.min_y() + (safe.height * 0.5).floor();
            return Rect::new(cx, cy, 0.0, 0.0);
        }

        // Case 1: Already completely inside `safe` -> exact bit-for-bit identity return!
        if r.min_x() >= safe.min_x()
            && r.max_x() <= safe.max_x()
            && r.min_y() >= safe.min_y()
            && r.max_y() <= safe.max_y()
        {
            return r;
        }

        #[inline]
        fn nudge_origin_inside(mut origin: f64, span: f64, min_edge: f64, max_edge: f64) -> f64 {
            origin = origin.clamp(min_edge, (max_edge - span).max(min_edge));
            for _ in 0..4 {
                if origin + span <= max_edge || origin <= min_edge {
                    break;
                }
                let next = origin.next_down();
                if !next.is_finite() || next < min_edge {
                    origin = min_edge;
                    break;
                }
                origin = next;
            }
            origin
        }

        // Case 2: Fits inside `safe` -> pure 2D translation preserving original width & height bit-for-bit!
        if r.width <= safe.width && r.height <= safe.height {
            let x = nudge_origin_inside(r.min_x(), r.width, safe.min_x(), safe.max_x());
            let y = nudge_origin_inside(r.min_y(), r.height, safe.min_y(), safe.max_y());
            return Rect::new(x, y, r.width, r.height);
        }

        // Case 3: Strictly exceeds `safe` in at least one dimension -> proportional downscale (< 1.0) only!
        let scale_w = if r.width > 0.0 { safe.width / r.width } else { 1.0 };
        let scale_h = if r.height > 0.0 { safe.height / r.height } else { 1.0 };
        let scale = scale_w.min(scale_h).min(1.0);
        if !scale.is_finite() || scale <= 0.0 {
            let cx = safe.min_x() + (safe.width * 0.5).floor();
            let cy = safe.min_y() + (safe.height * 0.5).floor();
            return Rect::new(cx, cy, 0.0, 0.0);
        }

        let raw_w = (r.width * scale).min(safe.width).min(r.width);
        let raw_h = (r.height * scale).min(safe.height).min(r.height);
        let mut out_w = if raw_w >= 1.0 { raw_w.floor() } else { raw_w.max(0.0) };
        let mut out_h = if raw_h >= 1.0 { raw_h.floor() } else { raw_h.max(0.0) };

        let x = nudge_origin_inside(
            safe.min_x() + ((safe.width - out_w) * 0.5).max(0.0).floor(),
            out_w,
            safe.min_x(),
            safe.max_x(),
        );
        let y = nudge_origin_inside(
            safe.min_y() + ((safe.height - out_h) * 0.5).max(0.0).floor(),
            out_h,
            safe.min_y(),
            safe.max_y(),
        );
        if x + out_w > safe.max_x() {
            out_w = (safe.max_x() - x).max(0.0);
        }
        if y + out_h > safe.max_y() {
            out_h = (safe.max_y() - y).max(0.0);
        }
        let out = Rect::new(x, y, out_w, out_h);
        if out.is_valid_finite() {
            out
        } else {
            Rect::new(safe.min_x(), safe.min_y(), 0.0, 0.0)
        }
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

    /// Identifies every non-target window appearing ABOVE `backdrop_wid` in a front-to-back Z-order list
    /// (`BUG-083`, `INV-051`) — catching both windows floating in front of all active targets
    /// (`[A, C, B, Backdrop]`) AND displaced windows sandwiched between active targets (`[C, A, B, Backdrop]`)
    /// so Stage deterministically sinks every stale/displaced window below the backdrop!
    pub fn displaced_windows_above_backdrop(
        front_to_back_wids: &[u64],
        active_tiled_wids: &[u64],
        backdrop_wid: u64,
    ) -> Vec<u64> {
        let mut to_sink = Vec::new();
        for &wid in front_to_back_wids {
            if wid == backdrop_wid {
                break;
            }
            if wid == 0 || active_tiled_wids.contains(&wid) || to_sink.contains(&wid) {
                continue;
            }
            to_sink.push(wid);
        }
        to_sink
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

    /// Maps a monitor-local logical rect onto virtual physical pixel coordinates using endpoint
    /// rounding (`left = round(ox + min_x * sx)`, `right = round(ox + max_x * sx)`), preserving
    /// strict positive physical inter-column gutters `>= floor(COLUMN_GAP * scale)` across ALL 8
    /// Windows DPIs (`100%..300%`) and negative multi-monitor origins (`INV-050`).
    #[inline]
    pub fn logical_to_physical_endpoint_rounded(
        rect: Rect,
        origin_phys_x: f64,
        origin_phys_y: f64,
        scale_x: f64,
        scale_y: f64,
    ) -> Rect {
        let r = rect.sanitized();
        let ox = if origin_phys_x.is_finite() { origin_phys_x } else { 0.0 };
        let oy = if origin_phys_y.is_finite() { origin_phys_y } else { 0.0 };
        let sx = if scale_x.is_finite() && scale_x > 0.0 { scale_x } else { 1.0 };
        let sy = if scale_y.is_finite() && scale_y > 0.0 { scale_y } else { 1.0 };
        let left = (ox + r.min_x() * sx).round();
        let top = (oy + r.min_y() * sy).round();
        let right = (ox + r.max_x() * sx).round();
        let bottom = (oy + r.max_y() * sy).round();
        let out = Rect::new(left, top, (right - left).max(0.0), (bottom - top).max(0.0));
        if out.is_finite() { out } else { Rect::ZERO }
    }
}

/// Progressive density tier for the right-grouped unified `44pt` top bar (`BUG-082`, `INV-046`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TopBarDensity {
    /// Wide displays (`>= 1240pt`): full labels, contextual actions, and expansive quota & marquee.
    Regular,
    /// Medium displays (`900..1240pt`): icon-collapsed secondary actions, compact folder utility & workspace dock.
    Compact,
    /// Narrow displays (`< 900pt`, down through `660pt` floor): icon-only right dock + compact `[Finder/Explorer | Downloads]`
    /// utility pill, guaranteeing traffic lights, online count, and utility controls never clip off-screen.
    UltraCompact,
}

/// Pure non-overlapping horizontal partition of the right-grouped unified `44pt` top bar
/// (`INV-046`, `BUG-082`, Round 4):
/// - Left/Center zone: `[TrafficLights + Online]` followed by expansive 4-state `[Quota | Marquee]`.
/// - Right unified group: `[ContextualActions + [Finder/Explorer | Downloads] Utility + Workspace Dock]`
///   anchored flush to the right padding edge (`utility_in_right_group == true` ALWAYS; mode switching
///   lives exclusively in the unified `44pt` bottom rail `[⊞ | 1 | 2 | 3]`).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TopBarPartition {
    pub bounds: Rect,
    /// Leading X coordinate of the left info cluster (`>= bounds.min_x()`).
    pub left_info_x: f64,
    /// Bounding rect of `[TrafficLights + Online]`.
    pub left_info_rect: Rect,
    /// Flexible center band strictly between `left_info_rect` and `right_group_rect`.
    pub center_rect: Rect,
    /// Optional Quota strip rect (present iff `show_quota` and usable width `>= 2pt`).
    pub quota_rect: Option<Rect>,
    /// Optional Activity Marquee rect (present iff `show_marquee` and usable width `>= 2pt`).
    pub marquee_rect: Option<Rect>,
    /// Leading X coordinate of the unified right group (`>= left_info_rect.max_x()`).
    pub right_group_x: f64,
    /// Total width of the unified right group (`right_group_x + right_group_width <= bounds.max_x()`).
    pub right_group_width: f64,
    /// Full bounding rect of `[ContextualActions + FolderUtility + Workspace Dock]`.
    pub right_group_rect: Rect,
    /// Contextual action sub-rect inside `right_group_rect` (may collapse to 0 width on narrow screens).
    pub contextual_actions_rect: Rect,
    /// Leading X coordinate of the compact `[Finder/Explorer | Downloads]` folder-utility pill.
    pub utility_x: f64,
    /// Width of the compact `[Finder/Explorer | Downloads]` folder-utility pill (`60..=68pt` for `W >= 660pt`).
    pub utility_width: f64,
    /// Compact `[Finder/Explorer | Downloads]` folder-utility pill sub-rect strictly contained inside `right_group_rect`.
    pub utility_rect: Rect,
    /// Workspace dock (`[书签耳/Agent/任务/多屏/主题/⌘K/设置]` or Windows workspace controls)
    /// strictly contained inside `right_group_rect`.
    pub workspace_dock_rect: Rect,
    /// Invariant: `[Finder/Explorer | Downloads]` folder utility always resides in the unified right group.
    pub utility_in_right_group: bool,
    /// True when density is `Compact` or `UltraCompact`.
    pub is_compact: bool,
    /// Selected responsive density tier.
    pub density: TopBarDensity,
}

impl TopBarPartition {
    pub const HEIGHT: f64 = StageLayout::TOP_BAR_HEIGHT;

    /// Computes the right-grouped unified `44pt` top-bar partition guaranteed non-overlapping
    /// across `[660, 5120]pt` (and panic-free/contained on arbitrary adversarial widths) for all
    /// 4 `(show_quota, show_marquee)` states in both Stage and Spatial modes (`INV-046`, `BUG-082`).
    #[inline]
    pub fn compute(
        bar_width: f64,
        show_quota: bool,
        show_marquee: bool,
        is_stage_mode: bool,
        has_multi_display: bool,
        quota_is_empty: bool,
    ) -> Self {
        Self::compute_with_height(
            bar_width,
            Self::HEIGHT,
            show_quota,
            show_marquee,
            is_stage_mode,
            has_multi_display,
            quota_is_empty,
        )
    }

    /// Explicit-height variant of [`Self::compute`].
    pub fn compute_with_height(
        bar_width: f64,
        bar_height: f64,
        show_quota: bool,
        show_marquee: bool,
        is_stage_mode: bool,
        has_multi_display: bool,
        quota_is_empty: bool,
    ) -> Self {
        let w = if bar_width.is_finite() && bar_width > 0.0 {
            bar_width.min(1_000_000.0)
        } else {
            0.0
        };
        let h = if bar_height.is_finite() && bar_height > 0.0 {
            bar_height.min(10_000.0)
        } else {
            Self::HEIGHT
        };
        let bounds = Rect::new(0.0, 0.0, w, h);
        let pad_y = 6.0_f64.min((h - 16.0).max(0.0) * 0.5);
        let item_h = (h - pad_y * 2.0).max(0.0).min(h);

        let density = if w >= 1240.0 {
            TopBarDensity::Regular
        } else if w >= 900.0 {
            TopBarDensity::Compact
        } else {
            TopBarDensity::UltraCompact
        };
        let is_compact = density != TopBarDensity::Regular;

        let pad_x: f64 = match density {
            TopBarDensity::Regular => 10.0_f64,
            TopBarDensity::Compact | TopBarDensity::UltraCompact => 8.0_f64,
        }
        .min((w * 0.04).floor());
        let inner_min_x = pad_x;
        let inner_max_x = (w - pad_x).max(inner_min_x);
        let inner_w = (inner_max_x - inner_min_x).max(0.0);

        let cluster_gap: f64 = match density {
            TopBarDensity::Regular => 10.0_f64,
            TopBarDensity::Compact => 8.0_f64,
            TopBarDensity::UltraCompact => 6.0_f64,
        }
        .min((inner_w * 0.05).floor());

        let sub_gap: f64 = match density {
            TopBarDensity::Regular => 6.0,
            TopBarDensity::Compact => 4.0,
            TopBarDensity::UltraCompact => 3.0,
        };

        // Left info cluster (`[TrafficLights + Online]`): compact & never clips off left edge.
        let desired_left: f64 = match density {
            TopBarDensity::Regular => 118.0,
            TopBarDensity::Compact => 96.0,
            TopBarDensity::UltraCompact => 84.0,
        };
        let left_w = desired_left.min((inner_w * 0.28).floor());
        let left_info_x = inner_min_x;
        let left_info_rect = Rect::new(left_info_x, pad_y, left_w, item_h);

        // Unified right group (`[ContextualActions + [Finder/Explorer | Downloads] Utility + Workspace Dock]`).
        let desired_ctx: f64 = match density {
            TopBarDensity::Regular => {
                if is_stage_mode {
                    if w >= 1520.0 { 220.0 } else { 154.0 }
                } else {
                    144.0
                }
            }
            TopBarDensity::Compact => 56.0,
            TopBarDensity::UltraCompact => {
                if w >= 740.0 { 48.0 } else { 0.0 }
            }
        };
        // Compact `[Finder/Explorer | Downloads]` folder-utility pill (`60..=68pt` across all densities).
        let desired_utility: f64 = match density {
            TopBarDensity::Regular => 68.0,
            TopBarDensity::Compact => 64.0,
            TopBarDensity::UltraCompact => 60.0,
        };
        // Reserve compact notification bell + unread badge width (+26pt Regular, +24pt Compact,
        // +22pt UltraCompact) inside `workspace_dock_rect` while preserving 44pt height, zero
        // overlap, unchanged `left_info_rect`, and `[660, 5120]pt` full-width budgets (`BUG-118`, `INV-065`).
        let desired_dock: f64 = match density {
            TopBarDensity::Regular => 262.0 + if has_multi_display { 26.0 } else { 0.0 },
            TopBarDensity::Compact => 192.0 + if has_multi_display { 24.0 } else { 0.0 },
            TopBarDensity::UltraCompact => 154.0 + if has_multi_display { 20.0 } else { 0.0 },
        };

        let rem_after_left = (inner_max_x - left_info_rect.max_x()).max(0.0);
        let max_right = if inner_w >= 480.0 {
            (rem_after_left - cluster_gap * 2.0).max(0.0)
        } else {
            rem_after_left
        };

        // Allocate strictly inside `max_right` in priority order: FolderUtility -> WorkspaceDock -> ContextualActions.
        let util_w = desired_utility.min(max_right);
        let r1 = (max_right - util_w).max(0.0);
        let dock_gap = if desired_dock > 0.0 && r1 > sub_gap {
            sub_gap
        } else {
            0.0
        };
        let dock_w = desired_dock.min((r1 - dock_gap).max(0.0));
        let r2 = (r1 - dock_gap - dock_w).max(0.0);
        let ctx_gap = if desired_ctx > 0.0 && r2 >= sub_gap + 24.0 {
            sub_gap
        } else {
            0.0
        };
        let ctx_w = if ctx_gap > 0.0 {
            desired_ctx.min((r2 - ctx_gap).max(0.0))
        } else {
            0.0
        };

        let right_w = (ctx_w + ctx_gap + util_w + dock_gap + dock_w).min(rem_after_left);
        let right_group_x = (inner_max_x - right_w).max(left_info_rect.max_x());
        let right_group_width = (inner_max_x - right_group_x).max(0.0);
        let right_group_rect = Rect::new(right_group_x, pad_y, right_group_width, item_h);

        // Partition sub-rects strictly inside `right_group_rect`:
        // `[ContextualActions] [FolderUtility] [WorkspaceDock]`
        let ctx_w_final = ctx_w.min(right_group_width);
        let contextual_actions_rect = Rect::new(right_group_x, pad_y, ctx_w_final, item_h);
        let utility_x = (contextual_actions_rect.max_x()
            + if ctx_w_final > 0.0 { ctx_gap } else { 0.0 })
        .min(right_group_rect.max_x());
        let utility_width = util_w.min((right_group_rect.max_x() - utility_x).max(0.0));
        let utility_rect = Rect::new(utility_x, pad_y, utility_width, item_h);
        let dock_x = (utility_rect.max_x()
            + if dock_w > 0.0 && utility_width > 0.0 { dock_gap } else { 0.0 })
        .min(right_group_rect.max_x());
        let dock_w_final = dock_w.min((right_group_rect.max_x() - dock_x).max(0.0));
        let workspace_dock_rect = Rect::new(dock_x, pad_y, dock_w_final, item_h);

        // Expansive center band strictly between `left_info_rect` and `right_group_rect`.
        let avail_between = (right_group_x - left_info_rect.max_x()).max(0.0);
        let eff_cgap = cluster_gap.min((avail_between * 0.25).floor());
        let center_x = (left_info_rect.max_x() + eff_cgap).min(right_group_x);
        let center_max_x = (right_group_x - eff_cgap).max(center_x);
        let center_w = (center_max_x - center_x).max(0.0);
        let center_rect = Rect::new(center_x, pad_y, center_w, item_h);

        let (quota_rect, marquee_rect) = if center_w < 2.0 {
            (None, None)
        } else {
            match (show_quota, show_marquee) {
                (false, false) => (None, None),
                (true, false) => (Some(center_rect), None),
                (false, true) => (None, Some(center_rect)),
                (true, true) => {
                    let split_gap = 10.0_f64.min((center_w * 0.1).floor());
                    let usable = (center_w - split_gap).max(0.0);
                    let q_cap = if quota_is_empty { 124.0 } else { 480.0 };
                    let q_w = (usable * 0.42).min(q_cap).floor().min(usable);
                    let m_x = (center_x + q_w + split_gap).min(center_max_x);
                    let m_w = (center_max_x - m_x).max(0.0);
                    (
                        if q_w >= 2.0 {
                            Some(Rect::new(center_x, pad_y, q_w, item_h))
                        } else {
                            None
                        },
                        if m_w >= 2.0 {
                            Some(Rect::new(m_x, pad_y, m_w, item_h))
                        } else {
                            None
                        },
                    )
                }
            }
        };

        Self {
            bounds,
            left_info_x,
            left_info_rect,
            center_rect,
            quota_rect,
            marquee_rect,
            right_group_x,
            right_group_width,
            right_group_rect,
            contextual_actions_rect,
            utility_x,
            utility_width,
            utility_rect,
            workspace_dock_rect,
            utility_in_right_group: true,
            is_compact,
            density,
        }
    }
}

/// Pure non-overflow, strictly monotonic horizontal partition for the unified `44pt` bottom rail
/// (Round 4 parity across macOS & Windows):
/// - Left cluster: optional compact Dock toggle/inline dock (`DEFAULT_MAX_INLINE_DOCK_APPS = 0`)
///   followed by the unified **`[⊞ | 1 | 2 | 3]`** 4-state mode switcher (`switcher_rect`).
/// - Center track: widened monotonic App track (`app_track_rect`), guaranteeing:
///   * Zero dead slider when `!has_scroll_range` (`show_slider_track == false`, `slider_width == 0.0`).
///   * `app_track_width >= max(240.0, 0.55 * W)` for ALL `W >= 1000` (and `>= 240.0` for `W >= 660`).
///   * Monotonic non-decreasing growth (`W1 <= W2 => app_track_width(W1) <= app_track_width(W2)`)
///     across ALL `W in [660, 5120]` for every `(dock_enabled, max_inline_dock_apps, has_scroll_range, has_return_front)`.
///   * Zero overflow (`fixed_chrome_width + app_track_width <= total_width`, all rects contained & disjoint)
///     for ALL `W >= 0` (and panic-free/finite on negative/NaN/Inf widths).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BottomRailPartition {
    pub bounds: Rect,
    pub total_width: f64,
    pub height: f64,
    pub pad_x: f64,
    pub item_spacing: f64,
    /// Leading X of the unified `[⊞ | 1 | 2 | 3]` 4-state switcher.
    pub switcher_x: f64,
    /// Width of the unified `[⊞ | 1 | 2 | 3]` 4-state switcher.
    pub switcher_width: f64,
    /// Bounding rect of the unified `[⊞ | 1 | 2 | 3]` 4-state switcher.
    pub switcher_rect: Rect,
    /// Leading X of the widened monotonic App track.
    pub app_track_x: f64,
    /// Width of the widened monotonic App track.
    pub app_track_width: f64,
    /// Bounding rect of the widened monotonic App track.
    pub app_track_rect: Rect,
    /// Number of inline Dock app icons granted (`0` by default).
    pub max_inline_dock_count: usize,
    /// Total horizontal width reserved for the optional Dock cluster (`0.0` when `!dock_enabled`).
    pub dock_cluster_width: f64,
    /// True iff `has_scroll_range` and the rail has room for the scroll slider track.
    pub show_slider_track: bool,
    /// Width of the scroll slider track (`0.0` whenever `!show_slider_track` / `!has_scroll_range`).
    pub slider_width: f64,
    /// True iff `has_return_front` and the rail has room for the return-to-front trigger.
    pub show_return_front_button: bool,
    /// Total non-app-track chrome width (`fixed_chrome_width + app_track_width == total_width`).
    pub fixed_chrome_width: f64,
}

impl BottomRailPartition {
    pub const HEIGHT: f64 = StageLayout::RIBBON_SCROLL_BAR_HEIGHT;
    pub const DEFAULT_MAX_INLINE_DOCK_APPS: usize = 0;
    const SWITCHER_WIDTH: f64 = 124.0;
    const DOCK_TOGGLE_WIDTH: f64 = 28.0;
    const DOCK_ICON_STRIDE: f64 = 28.0;
    const DIVIDER_AND_GAP: f64 = 9.0;
    const ARROWS_WIDTH: f64 = 44.0;
    const RANGE_PILL_WIDTH: f64 = 40.0;
    const RETURN_FRONT_WIDTH: f64 = 26.0;

    /// Computes the widened, strictly monotonic `44pt` bottom rail partition.
    #[inline]
    pub fn compute(
        total_width: f64,
        dock_enabled: bool,
        max_inline_dock_apps: usize,
        has_scroll_range: bool,
        has_return_front: bool,
    ) -> Self {
        Self::compute_with_height(
            total_width,
            Self::HEIGHT,
            dock_enabled,
            max_inline_dock_apps,
            has_scroll_range,
            has_return_front,
        )
    }

    /// Explicit-height variant of [`Self::compute`] (supports physical DPI-scaled rail heights).
    pub fn compute_with_height(
        total_width: f64,
        rail_height: f64,
        dock_enabled: bool,
        max_inline_dock_apps: usize,
        has_scroll_range: bool,
        has_return_front: bool,
    ) -> Self {
        let safe_w = if total_width.is_finite() && total_width > 0.0 {
            total_width.min(1_000_000.0)
        } else {
            0.0
        };
        let safe_h = if rail_height.is_finite() && rail_height > 0.0 {
            rail_height.min(10_000.0)
        } else {
            Self::HEIGHT
        };
        let bounds = Rect::new(0.0, 0.0, safe_w, safe_h);
        let pad_y = 6.0_f64.min((safe_h - 16.0).max(0.0) * 0.5);
        let item_h = (safe_h - pad_y * 2.0).max(0.0).min(safe_h);

        let pad_x = 10.0_f64.min((safe_w * 0.04).floor());
        let item_spacing = 8.0_f64.min((safe_w * 0.02).floor());
        let inner_min_x = pad_x;
        let inner_max_x = (safe_w - pad_x).max(inner_min_x);
        let inner_w = (inner_max_x - inner_min_x).max(0.0);

        let req_dock = if dock_enabled {
            max_inline_dock_apps.min(10)
        } else {
            0
        };

        // Smooth inline-dock width reservation above 1000pt (slope 0.25) so `app_track_width`
        // NEVER drops across integer icon thresholds and stays >= 0.55 * W for ALL W >= 1000!
        let inline_zone_w = if req_dock > 0 && safe_w >= 1000.0 {
            ((safe_w - 1000.0) * 0.25).min((req_dock as f64) * Self::DOCK_ICON_STRIDE)
        } else {
            0.0
        };
        let max_inline_dock_count = if inline_zone_w > 0.0 {
            ((inline_zone_w / Self::DOCK_ICON_STRIDE).floor() as usize).min(req_dock)
        } else {
            0
        };

        let dock_gap = if dock_enabled { 6.0_f64.min(item_spacing) } else { 0.0 };
        let desired_dock_w = if dock_enabled {
            Self::DOCK_TOGGLE_WIDTH + inline_zone_w
        } else {
            0.0
        };

        // Never show a dead slider when `!has_scroll_range`!
        // When `has_scroll_range`, grow slider smoothly from 56pt (@660pt) to 96pt (@1060pt+, slope 0.10).
        let mut show_slider_track = has_scroll_range && safe_w >= 660.0;
        let mut slider_width = if show_slider_track {
            56.0 + ((safe_w - 660.0).max(0.0) * 0.10).min(40.0)
        } else {
            0.0
        };
        let mut show_return_front_button = has_return_front && safe_w >= 540.0;
        let show_scroll_nav = has_scroll_range && safe_w >= 460.0;

        let measure_right = |nav: bool, slider: bool, sw: f64, ret: bool| -> f64 {
            let mut rw = 0.0;
            if nav {
                rw += Self::ARROWS_WIDTH + 6.0 + Self::RANGE_PILL_WIDTH;
                if slider && sw > 0.0 {
                    rw += 6.0 + sw;
                }
            }
            if ret {
                if rw > 0.0 {
                    rw += 6.0;
                }
                rw += Self::RETURN_FRONT_WIDTH;
            }
            if rw > 0.0 {
                rw += item_spacing;
            }
            rw
        };

        // For narrow degenerate widths `< 660pt`, progressively drop optional right chrome cleanly.
        let base_left_desired = desired_dock_w
            + if desired_dock_w > 0.0 { dock_gap } else { 0.0 }
            + Self::SWITCHER_WIDTH
            + Self::DIVIDER_AND_GAP;
        let mut right_w = measure_right(
            show_scroll_nav,
            show_slider_track,
            slider_width,
            show_return_front_button,
        );
        if safe_w < 660.0 {
            if show_slider_track && base_left_desired + right_w > inner_w {
                show_slider_track = false;
                slider_width = 0.0;
                right_w = measure_right(show_scroll_nav, false, 0.0, show_return_front_button);
            }
            if show_return_front_button && base_left_desired + right_w > inner_w {
                show_return_front_button = false;
                right_w = measure_right(show_scroll_nav, false, 0.0, false);
            }
            if show_scroll_nav && base_left_desired + right_w > inner_w {
                right_w = 0.0;
            }
        }

        // Lay out strictly left-to-right inside `[inner_min_x, inner_max_x]` with zero overflow.
        let dock_cluster_width = desired_dock_w.min(inner_w);
        let eff_dock_gap = if dock_cluster_width > 0.0 {
            dock_gap.min((inner_w - dock_cluster_width).max(0.0))
        } else {
            0.0
        };
        let switcher_x = (inner_min_x + dock_cluster_width + eff_dock_gap).min(inner_max_x);
        let switcher_width = Self::SWITCHER_WIDTH.min((inner_max_x - switcher_x).max(0.0));
        let switcher_rect = Rect::new(switcher_x, pad_y, switcher_width, item_h);

        let after_switcher = switcher_rect.max_x();
        let rem_after_switcher = (inner_max_x - after_switcher).max(0.0);
        let eff_divider = if switcher_width > 0.0 && rem_after_switcher > Self::DIVIDER_AND_GAP {
            Self::DIVIDER_AND_GAP
        } else {
            0.0
        };
        let app_track_x = (after_switcher + eff_divider).min(inner_max_x);
        let avail_for_track_and_right = (inner_max_x - app_track_x).max(0.0);
        let clamped_right_w = right_w.min(avail_for_track_and_right);
        if clamped_right_w < right_w {
            show_slider_track = false;
            slider_width = 0.0;
            show_return_front_button = false;
        }
        let app_track_width = (avail_for_track_and_right - clamped_right_w).max(0.0);
        let app_track_rect = Rect::new(app_track_x, pad_y, app_track_width, item_h);
        let fixed_chrome_width = (safe_w - app_track_width).max(0.0);

        Self {
            bounds,
            total_width: safe_w,
            height: safe_h,
            pad_x,
            item_spacing,
            switcher_x,
            switcher_width,
            switcher_rect,
            app_track_x,
            app_track_width,
            app_track_rect,
            max_inline_dock_count,
            dock_cluster_width,
            show_slider_track,
            slider_width,
            show_return_front_button,
            fixed_chrome_width,
        }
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

// ===========================================================================
// Round 6: Zero-Flicker Monotonic Backdrop Policy, PanelFrameDiffCache &
// Generation-Guarded PanelFadeGuard (`BUG-119`, `BUG-120`, `BUG-123`, `INV-066`, `INV-067`)
// ===========================================================================

/// Deterministic monotonic backdrop Z-order transition action (`BUG-119`, `BUG-120`, `INV-066`).
///
/// By construction, this enum has **NO** variant that hoists the backdrop ahead of surviving or
/// newly adopting Stage target windows (`orderFrontRegardless` before target raise is impossible).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum BackdropTransitionAction {
    /// Leave backdrop at its current Z-order without redundant OS mutations or flicker.
    KeepCurrent,
    /// Monotonically anchor backdrop strictly below `window_id` (lowest visible target or hosted lightbox).
    AnchorBelowWindow(u64),
    /// Order backdrop safely to the back (used only when no surviving/pending targets can anchor it,
    /// or when backdrop accidentally ended up above an un-anchored target).
    OrderBackSafely,
    /// Defer backdrop Z-order mutation until async target window raising completes (Raise-Before-Anchor).
    DeferUntilTargetsRaised,
}

impl BackdropTransitionAction {
    /// Always `false`: no action emitted by [`MonotonicBackdropPolicy`] may hoist the backdrop
    /// in front of surviving or adopting Stage windows (`INV-066`).
    #[inline]
    pub const fn hoists_above_targets(self) -> bool {
        false
    }

    /// Returns the anchor window ID when this action is [`Self::AnchorBelowWindow`].
    #[inline]
    pub const fn anchor_window_id(self) -> Option<u64> {
        match self {
            Self::AnchorBelowWindow(wid) => Some(wid),
            _ => None,
        }
    }
}

/// Pure decision context for [`MonotonicBackdropPolicy::decide`] (`INV-066`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BackdropTransitionContext {
    pub stage_active: bool,
    /// True when at least one already-tiled Stage window survives on screen.
    pub has_surviving_targets: bool,
    /// True when a newly opened / cold-launching / `Cmd+N` window is being adopted or reserved.
    pub has_pending_adopted_targets: bool,
    /// True only AFTER target windows have been raised/placed (or are raised in the same atomic batch).
    pub targets_raised: bool,
    /// Lowest Z-order visible target window or hosted media lightbox (`> 0`), if any.
    #[serde(default)]
    pub lowest_visible_anchor_wid: Option<u64>,
    /// Window ID the backdrop is currently anchored below (`> 0`), if known.
    #[serde(default)]
    pub current_anchor_wid: Option<u64>,
    pub backdrop_currently_visible: bool,
    /// True if an OS probe detected the backdrop currently sitting ABOVE any surviving/adopted target.
    pub backdrop_above_any_target: bool,
    /// True if a displaced or unrelated foreign window on Stage is currently sitting above the backdrop.
    pub has_foreign_above_backdrop: bool,
}

/// Pure, panic-free monotonic backdrop Z-order state machine (`BUG-119`, `BUG-120`, `INV-066`).
///
/// Guarantees:
/// 1. Whenever `has_surviving_targets || has_pending_adopted_targets`, NEVER hoists the backdrop
///    before targets are raised (`DeferUntilTargetsRaised` while `!targets_raised`).
/// 2. If `backdrop_above_any_target` is ever observed, IMMEDIATELY recovers without waiting by
///    anchoring below `lowest_visible_anchor_wid` (if non-zero) or `OrderBackSafely`.
/// 3. Once `targets_raised` holds, monotonically anchors strictly below `lowest_visible_anchor_wid`
///    (or emits `KeepCurrent` when already cleanly anchored with zero foreign windows above).
/// 4. When Stage is inactive or genuinely empty (no surviving and no pending targets), never traps
///    the desktop behind a hoisted backdrop (`OrderBackSafely` if visible, else `KeepCurrent`).
pub struct MonotonicBackdropPolicy;

impl MonotonicBackdropPolicy {
    /// Evaluates the exact monotonic backdrop transition for `ctx`.
    #[inline]
    pub const fn decide(ctx: &BackdropTransitionContext) -> BackdropTransitionAction {
        if !ctx.stage_active {
            return if ctx.backdrop_currently_visible {
                BackdropTransitionAction::OrderBackSafely
            } else {
                BackdropTransitionAction::KeepCurrent
            };
        }

        let valid_anchor = match ctx.lowest_visible_anchor_wid {
            Some(wid) if wid != 0 => Some(wid),
            _ => None,
        };
        let valid_current = match ctx.current_anchor_wid {
            Some(wid) if wid != 0 => Some(wid),
            _ => None,
        };
        let has_any_target = ctx.has_surviving_targets || ctx.has_pending_adopted_targets;

        // Emergency blackout recovery: if backdrop is above ANY surviving/adopted target,
        // uncover targets immediately (never defer while targets are buried!).
        if ctx.backdrop_above_any_target {
            return match valid_anchor {
                Some(wid) => BackdropTransitionAction::AnchorBelowWindow(wid),
                None => BackdropTransitionAction::OrderBackSafely,
            };
        }

        if !has_any_target {
            return if ctx.backdrop_currently_visible {
                BackdropTransitionAction::OrderBackSafely
            } else {
                BackdropTransitionAction::KeepCurrent
            };
        }

        // Core INV-066 Raise-Before-Anchor rule: while targets have not yet been raised,
        // never hoist backdrop ahead of surviving/adopting targets.
        if !ctx.targets_raised {
            return BackdropTransitionAction::DeferUntilTargetsRaised;
        }

        match valid_anchor {
            Some(wid) => {
                let already_anchored = ctx.backdrop_currently_visible
                    && !ctx.has_foreign_above_backdrop
                    && match valid_current {
                        Some(cur) => cur == wid,
                        None => false,
                    };
                if already_anchored {
                    BackdropTransitionAction::KeepCurrent
                } else {
                    BackdropTransitionAction::AnchorBelowWindow(wid)
                }
            }
            None => {
                if ctx.has_pending_adopted_targets {
                    BackdropTransitionAction::DeferUntilTargetsRaised
                } else if ctx.backdrop_currently_visible {
                    BackdropTransitionAction::OrderBackSafely
                } else {
                    BackdropTransitionAction::KeepCurrent
                }
            }
        }
    }

    /// Convenience predicate confirming pre-raise backdrop hoisting is strictly forbidden whenever
    /// any surviving or adopting Stage window exists (`INV-066`).
    #[inline]
    pub const fn forbids_pre_raise_hoist(
        has_surviving_targets: bool,
        has_pending_adopted_targets: bool,
    ) -> bool {
        has_surviving_targets || has_pending_adopted_targets
    }

    /// Computes a [`BackdropTransitionAction`] directly from a front-to-back window stack probe
    /// (`BUG-119`, `BUG-120`, `INV-066`).
    ///
    /// - `front_to_back_wids`: OS Z-order list, index 0 = frontmost.
    /// - `backdrop_wid`: Backdrop window ID (`0` -> `KeepCurrent`).
    /// - `target_wids`: Active tiled target window IDs.
    /// - `hosted_lightbox_wids`: Hosted secondary media lightbox window IDs protected alongside targets.
    /// - `ignored_wids`: Own Stage chrome / transient overlay window IDs exempt from foreign checks.
    #[allow(clippy::too_many_arguments)]
    pub fn decide_from_stack(
        stage_active: bool,
        front_to_back_wids: &[u64],
        backdrop_wid: u64,
        target_wids: &[u64],
        hosted_lightbox_wids: &[u64],
        ignored_wids: &[u64],
        has_pending_adopted_targets: bool,
        targets_raised: bool,
        current_anchor_wid: Option<u64>,
        backdrop_currently_visible: bool,
    ) -> BackdropTransitionAction {
        if backdrop_wid == 0 {
            return BackdropTransitionAction::KeepCurrent;
        }
        let mut seen_bd = false;
        let mut lowest_visible_anchor: Option<u64> = None;
        let mut any_target_visible = false;
        let mut backdrop_above_any_target = false;
        let mut has_foreign_above_backdrop = false;

        for &wid in front_to_back_wids {
            if wid == 0 {
                continue;
            }
            if wid == backdrop_wid {
                seen_bd = true;
                continue;
            }
            if ignored_wids.contains(&wid) {
                continue;
            }
            let is_target = target_wids.contains(&wid);
            let is_lightbox = hosted_lightbox_wids.contains(&wid);
            if is_target || is_lightbox {
                if is_target {
                    any_target_visible = true;
                }
                lowest_visible_anchor = Some(wid);
                if seen_bd {
                    backdrop_above_any_target = true;
                }
            } else if !seen_bd {
                has_foreign_above_backdrop = true;
            }
        }

        let has_surviving_targets = any_target_visible || target_wids.iter().any(|&w| w != 0);
        let ctx = BackdropTransitionContext {
            stage_active,
            has_surviving_targets,
            has_pending_adopted_targets,
            targets_raised,
            lowest_visible_anchor_wid: lowest_visible_anchor,
            current_anchor_wid,
            backdrop_currently_visible: backdrop_currently_visible || seen_bd,
            backdrop_above_any_target,
            has_foreign_above_backdrop,
        };
        Self::decide(&ctx)
    }
}

/// Visual & Z-level state snapshot for a single Stage chrome/backdrop panel (`BUG-123`, `INV-067`).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PanelVisualState {
    pub frame: Rect,
    pub level: i32,
    pub alpha: f64,
    pub ignores_mouse_events: bool,
    pub is_visible: bool,
    pub background_tag: u64,
}

impl Default for PanelVisualState {
    fn default() -> Self {
        Self {
            frame: Rect::ZERO,
            level: 0,
            alpha: 1.0,
            ignores_mouse_events: false,
            is_visible: false,
            background_tag: 0,
        }
    }
}

impl PanelVisualState {
    /// Returns a NaN/Inf-free canonical snapshot so adversarial floats never trigger dirty loops.
    #[inline]
    pub fn sanitized(self) -> Self {
        let frame = self.frame.sanitized();
        let alpha = if self.alpha.is_finite() {
            self.alpha.clamp(0.0, 1.0)
        } else {
            1.0
        };
        Self {
            frame,
            level: self.level,
            alpha,
            ignores_mouse_events: self.ignores_mouse_events,
            is_visible: self.is_visible,
            background_tag: self.background_tag,
        }
    }
}

/// Minimal set of OS panel mutations required to transition from `prev` to `next` (`INV-067`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PanelDiff {
    pub frame_changed: bool,
    pub level_changed: bool,
    pub alpha_changed: bool,
    pub ignores_mouse_changed: bool,
    pub visibility_changed: bool,
    pub background_changed: bool,
}

impl PanelDiff {
    pub const NONE: Self = Self {
        frame_changed: false,
        level_changed: false,
        alpha_changed: false,
        ignores_mouse_changed: false,
        visibility_changed: false,
        background_changed: false,
    };

    pub const ALL: Self = Self {
        frame_changed: true,
        level_changed: true,
        alpha_changed: true,
        ignores_mouse_changed: true,
        visibility_changed: true,
        background_changed: true,
    };

    /// Returns `true` iff at least one OS mutation is needed (`prev != next`).
    #[inline]
    pub const fn needs_update(self) -> bool {
        self.frame_changed
            || self.level_changed
            || self.alpha_changed
            || self.ignores_mouse_changed
            || self.visibility_changed
            || self.background_changed
    }

    /// Returns `true` iff window frame, Z-level, or visibility changed (`SetWindowPos` / `setFrame`).
    #[inline]
    pub const fn needs_window_pos(self) -> bool {
        self.frame_changed || self.level_changed || self.visibility_changed
    }

    /// Number of distinct panel properties that changed (`0..=6`).
    #[inline]
    pub const fn mutation_count(self) -> u32 {
        (self.frame_changed as u32)
            + (self.level_changed as u32)
            + (self.alpha_changed as u32)
            + (self.ignores_mouse_changed as u32)
            + (self.visibility_changed as u32)
            + (self.background_changed as u32)
    }
}

/// Pure, panic-free diff cache suppressing redundant OS chrome/panel mutations (`BUG-123`, `INV-067`).
///
/// Guarantees:
/// - When `prev == next` (after finite sanitization and within tolerance), emits [`PanelDiff::NONE`]
///   (`needs_update() == false`, **0 OS panel mutations**!).
/// - Repeated identical or NaN-poisoned frames never cause flicker or dirty loops.
#[derive(Debug, Clone, PartialEq)]
pub struct PanelFrameDiffCache {
    entries: HashMap<String, PanelVisualState>,
    frame_tolerance: f64,
    alpha_tolerance: f64,
}

impl Default for PanelFrameDiffCache {
    fn default() -> Self {
        Self::new()
    }
}

impl PanelFrameDiffCache {
    pub const DEFAULT_FRAME_TOLERANCE: f64 = 0.25;
    pub const DEFAULT_ALPHA_TOLERANCE: f64 = 0.001;

    pub fn new() -> Self {
        Self::with_tolerances(Self::DEFAULT_FRAME_TOLERANCE, Self::DEFAULT_ALPHA_TOLERANCE)
    }

    pub fn with_tolerances(frame_tolerance: f64, alpha_tolerance: f64) -> Self {
        let ft = if frame_tolerance.is_finite() && frame_tolerance >= 0.0 {
            frame_tolerance.min(16.0)
        } else {
            Self::DEFAULT_FRAME_TOLERANCE
        };
        let at = if alpha_tolerance.is_finite() && alpha_tolerance >= 0.0 {
            alpha_tolerance.min(0.5)
        } else {
            Self::DEFAULT_ALPHA_TOLERANCE
        };
        Self {
            entries: HashMap::new(),
            frame_tolerance: ft,
            alpha_tolerance: at,
        }
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    #[inline]
    pub fn get(&self, panel_id: &str) -> Option<PanelVisualState> {
        self.entries.get(panel_id).copied()
    }

    #[inline]
    fn compute_diff(&self, prev: PanelVisualState, next: PanelVisualState) -> PanelDiff {
        let frame_changed = (prev.frame.x - next.frame.x).abs() > self.frame_tolerance
            || (prev.frame.y - next.frame.y).abs() > self.frame_tolerance
            || (prev.frame.width - next.frame.width).abs() > self.frame_tolerance
            || (prev.frame.height - next.frame.height).abs() > self.frame_tolerance;
        let alpha_changed = (prev.alpha - next.alpha).abs() > self.alpha_tolerance;
        PanelDiff {
            frame_changed,
            level_changed: prev.level != next.level,
            alpha_changed,
            ignores_mouse_changed: prev.ignores_mouse_events != next.ignores_mouse_events,
            visibility_changed: prev.is_visible != next.is_visible,
            background_changed: prev.background_tag != next.background_tag,
        }
    }

    /// Computes minimal diff against the cached state WITHOUT mutating the cache.
    pub fn diff_only(&self, panel_id: &str, next: PanelVisualState) -> PanelDiff {
        let clean = next.sanitized();
        match self.entries.get(panel_id) {
            Some(&prev) => self.compute_diff(prev, clean),
            None => PanelDiff::ALL,
        }
    }

    /// Computes minimal diff against the cached state and commits `next` if any field changed.
    /// Returns [`PanelDiff::NONE`] (`needs_update() == false`) whenever `prev == next` (`INV-067`).
    pub fn diff_and_commit(&mut self, panel_id: &str, next: PanelVisualState) -> PanelDiff {
        let clean = next.sanitized();
        match self.entries.get(panel_id).copied() {
            Some(prev) => {
                let diff = self.compute_diff(prev, clean);
                if diff.needs_update() {
                    self.entries.insert(panel_id.to_string(), clean);
                }
                diff
            }
            None => {
                self.entries.insert(panel_id.to_string(), clean);
                PanelDiff::ALL
            }
        }
    }

    pub fn invalidate(&mut self, panel_id: &str) -> bool {
        self.entries.remove(panel_id).is_some()
    }

    pub fn clear(&mut self) {
        self.entries.clear();
    }
}

/// Monotonic generation token guard preventing stale `animateOut` / delayed hide callbacks from
/// erroneously hiding a panel that was re-shown (`BUG-123`, `INV-067`).
///
/// Core invariants:
/// - `next_seq` is globally monotonic and NEVER rewinds across `reset()` / `invalidate_pending_fades()`,
///   eliminating `[begin_fade_out, reset, begin_fade_out/begin_show]` ABA token collisions.
/// - Whenever `fade_gen < show_gen`, `should_complete_fade_out(fade_gen)` and
///   `commit_fade_out(fade_gen)` strictly return `false`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PanelFadeGuard {
    next_seq: u64,
    show_gen: u64,
    active_fade_gen: Option<u64>,
    visible_intent: bool,
}

impl Default for PanelFadeGuard {
    #[inline]
    fn default() -> Self {
        Self::new()
    }
}

impl PanelFadeGuard {
    #[inline]
    pub const fn new() -> Self {
        Self {
            next_seq: 1,
            show_gen: 0,
            active_fade_gen: None,
            visible_intent: false,
        }
    }

    #[inline]
    fn alloc_seq(&mut self) -> u64 {
        let seq = if self.next_seq == 0 { 1 } else { self.next_seq };
        self.next_seq = seq.saturating_add(1);
        seq
    }

    /// Pure stateless generation check (`INV-067`): a fade token older than `show_gen` NEVER hides.
    #[inline]
    pub const fn can_hide(fade_gen: u64, show_gen: u64) -> bool {
        fade_gen >= show_gen
    }

    #[inline]
    pub const fn next_seq(&self) -> u64 {
        self.next_seq
    }

    #[inline]
    pub const fn show_gen(&self) -> u64 {
        self.show_gen
    }

    #[inline]
    pub const fn active_fade_gen(&self) -> Option<u64> {
        self.active_fade_gen
    }

    #[inline]
    pub const fn is_visible_intent(&self) -> bool {
        self.visible_intent
    }

    /// Marks the panel as shown, advancing `show_gen` and invalidating every older fade-out token.
    pub fn begin_show(&mut self) -> u64 {
        self.show_gen = self.alloc_seq();
        self.active_fade_gen = None;
        self.visible_intent = true;
        self.show_gen
    }

    /// Starts a fade-out animation and returns its unique monotonic `fade_gen` token.
    pub fn begin_fade_out(&mut self) -> u64 {
        let token = self.alloc_seq();
        self.active_fade_gen = Some(token);
        self.visible_intent = false;
        token
    }

    /// Returns `true` iff `fade_gen` is still authorized to hide (`orderOut` / `SW_HIDE`) the panel.
    /// Strictly returns `false` whenever `fade_gen < show_gen`, a newer fade superseded it, or the
    /// panel is currently meant to be visible (`INV-067`).
    #[inline]
    pub const fn should_complete_fade_out(&self, fade_gen: u64) -> bool {
        if self.visible_intent || fade_gen < self.show_gen {
            return false;
        }
        match self.active_fade_gen {
            Some(active) => active == fade_gen,
            None => false,
        }
    }

    /// Atomically authorizes and consumes `fade_gen` if still valid (idempotent: a duplicate call
    /// with the same `fade_gen` returns `false`).
    pub fn commit_fade_out(&mut self, fade_gen: u64) -> bool {
        if self.should_complete_fade_out(fade_gen) {
            self.active_fade_gen = None;
            true
        } else {
            false
        }
    }

    /// Cancels all in-flight fade-out tokens without changing `visible_intent` by advancing `show_gen`.
    pub fn invalidate_pending_fades(&mut self) {
        self.show_gen = self.alloc_seq();
        self.active_fade_gen = None;
    }

    /// Resets active visibility/fade state WITHOUT rewinding `next_seq` (zero ABA collision on reuse).
    pub fn reset(&mut self) {
        self.show_gen = self.alloc_seq();
        self.active_fade_gen = None;
        self.visible_intent = false;
    }
}
