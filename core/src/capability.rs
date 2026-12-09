//! Universal stranger-app window capability learner, Lyapunov-convergent anti-oscillation
//! feedback loop, adaptive centered slot framing, column degradation planner, and
//! universal main-vs-popup/sheet/utility window role classifier.
//!
//! Pure Rust, zero OS dependencies, panic-free on arbitrary/adversarial inputs.

use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{self, Write};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};

use serde::{Deserialize, Serialize};

use crate::layout::StageLayout;
use crate::model::Rect;
use crate::ribbon::RibbonViewport;

static CAP_STORE_TMP_SEQ: AtomicU64 = AtomicU64::new(0);

/// Maximum number of consecutive frame mismatches before the learner locks stubborn axes
/// and marks converged (`INV-037`: strict bounded convergence in `<= 3` observations).
pub const MAX_UNSETTLED_OBSERVATIONS: u32 = 3;

/// Default frame-settling tolerance in logical points/pixels.
pub const DEFAULT_SETTLE_TOLERANCE: f64 = 6.0;

/// Maximum shortfall (px/pt) attributed to character-grid quantization (e.g. terminal cells)
/// rather than a hard `max_w`/`max_h` ceiling.
pub const MAX_GRID_STEP_PX: f64 = 32.0;

/// Minimum dimensions for a compact standalone stranger app (e.g. Stickies `300x140`,
/// mini-players, compact calculators) to be tileable as `WindowRole::Main` (`BUG-074`).
pub const MIN_COMPACT_MANAGEABLE_WIDTH: f64 = 160.0;
pub const MIN_COMPACT_MANAGEABLE_HEIGHT: f64 = 110.0;

/// Minimum dimensions for a window to be considered a popup/dialog rather than an ignorable
/// tooltip/HUD/ghost utility window.
pub const MIN_POPUP_WIDTH: f64 = 120.0;
pub const MIN_POPUP_HEIGHT: f64 = 80.0;

/// OS-probed resizability and size-constraint hints fed into [`observe_actual_frame`].
///
/// - On macOS: derived from `AXUIElementIsAttributeSettable(AXSize / AXPosition)` and subrole.
/// - On Windows: derived from `GWL_STYLE` (`WS_THICKFRAME`), `WM_GETMINMAXINFO`, and UIPI
///   `ERROR_ACCESS_DENIED` (`access_denied = true`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResizableHint {
    pub resizable_w: Option<bool>,
    pub resizable_h: Option<bool>,
    pub min_w: Option<f64>,
    pub min_h: Option<f64>,
    pub max_w: Option<f64>,
    pub max_h: Option<f64>,
    /// True when the OS denied window manipulation (e.g. Windows UIPI elevated process).
    #[serde(default)]
    pub access_denied: bool,
}

impl ResizableHint {
    #[inline]
    pub const fn unknown() -> Self {
        Self {
            resizable_w: None,
            resizable_h: None,
            min_w: None,
            min_h: None,
            max_w: None,
            max_h: None,
            access_denied: false,
        }
    }

    #[inline]
    pub const fn fixed() -> Self {
        Self {
            resizable_w: Some(false),
            resizable_h: Some(false),
            min_w: None,
            min_h: None,
            max_w: None,
            max_h: None,
            access_denied: false,
        }
    }

    #[inline]
    pub const fn resizable(w: bool, h: bool) -> Self {
        Self {
            resizable_w: Some(w),
            resizable_h: Some(h),
            min_w: None,
            min_h: None,
            max_w: None,
            max_h: None,
            access_denied: false,
        }
    }

    #[inline]
    pub const fn access_denied() -> Self {
        Self {
            resizable_w: Some(false),
            resizable_h: Some(false),
            min_w: None,
            min_h: None,
            max_w: None,
            max_h: None,
            access_denied: true,
        }
    }
}

/// Outcome of a single [`observe_actual_frame`] feedback step.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum FrameObservationOutcome {
    /// Actual frame matched requested frame within tolerance (or access denied settled immediately).
    Settled,
    /// Constraints were refined from a mismatch; caller should re-fit once with updated capabilities.
    Updated,
    /// Hit [`MAX_UNSETTLED_OBSERVATIONS`]; stubborn axes were locked to actual dimensions and settled.
    ConvergedByBound,
}

/// Learned geometric capabilities and anti-oscillation state for any stranger app window.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowCapabilities {
    pub resizable_w: bool,
    pub resizable_h: bool,
    pub min_w: Option<f64>,
    pub min_h: Option<f64>,
    pub max_w: Option<f64>,
    pub max_h: Option<f64>,
    pub fixed_w: Option<f64>,
    pub fixed_h: Option<f64>,
    /// Learned `width / height` ratio for aspect-locked windows (e.g. video players).
    pub aspect_ratio: Option<f64>,
    /// Learned horizontal character-grid increment (e.g. terminal font cell width).
    pub grid_step_w: Option<f64>,
    /// Learned vertical character-grid increment (e.g. terminal font cell height).
    pub grid_step_h: Option<f64>,
    /// Optional base chrome width offset (`w = grid_base_w + k * grid_step_w`).
    #[serde(default)]
    pub grid_base_w: Option<f64>,
    /// Optional base chrome height offset (`h = grid_base_h + k * grid_step_h`).
    #[serde(default)]
    pub grid_base_h: Option<f64>,
    pub settle_tolerance: f64,
    pub consecutive_mismatches: u32,
    pub converged: bool,
    #[serde(default)]
    pub observation_count: u32,
    #[serde(default)]
    pub access_denied: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    last_actual_w: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    last_actual_h: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    last_requested_w: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    last_requested_h: Option<f64>,
}

impl Default for WindowCapabilities {
    fn default() -> Self {
        Self::new()
    }
}

#[inline]
fn clean_pos(v: Option<f64>) -> Option<f64> {
    v.filter(|x| x.is_finite() && *x > 0.0)
}

#[inline]
fn clean_aspect(v: Option<f64>) -> Option<f64> {
    v.filter(|x| x.is_finite() && *x >= 0.05 && *x <= 20.0)
}

#[inline]
fn clean_grid_step(v: Option<f64>) -> Option<f64> {
    v.filter(|x| x.is_finite() && *x >= 2.0 && *x <= 64.0)
}

#[inline]
fn clean_grid_base(v: Option<f64>) -> Option<f64> {
    v.filter(|x| x.is_finite() && *x >= 0.0 && *x <= 4096.0)
}

/// Exact zero-epsilon maximum enclosed character-grid snap (`INV-049`):
/// returns the largest `base + k * step <= limit` with `k >= 0` integer that satisfies `>= lb`,
/// guaranteeing ZERO overflow past `limit` and exact bitwise idempotence on fractional steps!
#[inline]
fn snap_to_grid_max_enclosed(limit: f64, lb: f64, base: f64, step: f64) -> f64 {
    if !limit.is_finite() || limit <= 0.0 || !step.is_finite() || step < 2.0 {
        return limit;
    }
    let b = if base.is_finite() && base >= 0.0 {
        base
    } else {
        0.0
    };
    if limit < b {
        return limit;
    }
    let mut k = ((limit - b) / step).floor().max(0.0);
    if !k.is_finite() {
        return limit;
    }
    // Recover exact grid points lost to 1-ULP division error (e.g. `(128.2 - 0.1) / 2.1 == 60.99999999999999`)
    // without ever overshooting `limit` (`INV-049`).
    if (k + 1.0) > k && (b + (k + 1.0) * step) <= limit {
        k += 1.0;
    }
    for _ in 0..4 {
        if k <= 0.0 || (b + k * step) <= limit {
            break;
        }
        k -= 1.0;
    }
    let snapped = b + k * step;
    if snapped.is_finite() && snapped <= limit && snapped >= lb && snapped > 0.0 {
        snapped
    } else {
        limit
    }
}

#[inline]
fn clean_tolerance(v: f64) -> f64 {
    if v.is_finite() && v >= 1.0 {
        v.min(64.0)
    } else {
        DEFAULT_SETTLE_TOLERANCE
    }
}

/// Decrements `span` by at most 2 ULPs if IEEE-754 rounding makes `origin + span > max_edge`.
#[inline]
fn clamp_span_inside(origin: f64, span: f64, max_edge: f64) -> f64 {
    if !span.is_finite() || span <= 0.0 {
        return 0.0;
    }
    // Preserve `span` verbatim when `origin + span <= max_edge` already holds so repeated
    // calls do not lose 1 ULP via `(origin + span) - origin < span` (`INV-036` idempotence).
    if (origin + span).is_finite() && origin + span <= max_edge {
        return span;
    }
    let mut s = (max_edge - origin).max(0.0).min(span);
    if !s.is_finite() || s <= 0.0 {
        return 0.0;
    }
    for _ in 0..4 {
        if origin + s <= max_edge {
            break;
        }
        let bits = s.to_bits();
        if bits == 0 {
            return 0.0;
        }
        s = f64::from_bits(bits - 1);
    }
    if origin + s > max_edge {
        0.0
    } else {
        s
    }
}

impl WindowCapabilities {
    pub const fn new() -> Self {
        Self {
            resizable_w: true,
            resizable_h: true,
            min_w: None,
            min_h: None,
            max_w: None,
            max_h: None,
            fixed_w: None,
            fixed_h: None,
            aspect_ratio: None,
            grid_step_w: None,
            grid_step_h: None,
            grid_base_w: None,
            grid_base_h: None,
            settle_tolerance: DEFAULT_SETTLE_TOLERANCE,
            consecutive_mismatches: 0,
            converged: false,
            observation_count: 0,
            access_denied: false,
            last_actual_w: None,
            last_actual_h: None,
            last_requested_w: None,
            last_requested_h: None,
        }
    }

    /// Returns a sanitized copy with finite positive bounds, consistent `min <= max`,
    /// and coherent `fixed_w/h` vs `resizable_w/h`.
    pub fn sanitized(&self) -> Self {
        let tol = clean_tolerance(self.settle_tolerance);
        let fixed_w = clean_pos(self.fixed_w);
        let fixed_h = clean_pos(self.fixed_h);

        let (resizable_w, min_w, max_w) = if let Some(fw) = fixed_w {
            (false, Some(fw), Some(fw))
        } else {
            let mn = clean_pos(self.min_w);
            let mut mx = clean_pos(self.max_w);
            if let (Some(lo), Some(hi)) = (mn, mx) {
                if lo > hi {
                    mx = Some(lo);
                }
            }
            (self.resizable_w, mn, mx)
        };

        let (resizable_h, min_h, max_h) = if let Some(fh) = fixed_h {
            (false, Some(fh), Some(fh))
        } else {
            let mn = clean_pos(self.min_h);
            let mut mx = clean_pos(self.max_h);
            if let (Some(lo), Some(hi)) = (mn, mx) {
                if lo > hi {
                    mx = Some(lo);
                }
            }
            (self.resizable_h, mn, mx)
        };

        let aspect_ratio = clean_aspect(self.aspect_ratio);
        let grid_step_w = clean_grid_step(self.grid_step_w);
        let grid_step_h = clean_grid_step(self.grid_step_h);
        let grid_base_w = if grid_step_w.is_some() {
            clean_grid_base(self.grid_base_w)
        } else {
            None
        };
        let grid_base_h = if grid_step_h.is_some() {
            clean_grid_base(self.grid_base_h)
        } else {
            None
        };

        let cm = self.consecutive_mismatches.min(MAX_UNSETTLED_OBSERVATIONS);
        let converged = self.converged || cm >= MAX_UNSETTLED_OBSERVATIONS || self.access_denied;

        Self {
            resizable_w,
            resizable_h,
            min_w,
            min_h,
            max_w,
            max_h,
            fixed_w,
            fixed_h,
            aspect_ratio,
            grid_step_w,
            grid_step_h,
            grid_base_w,
            grid_base_h,
            settle_tolerance: tol,
            consecutive_mismatches: cm,
            converged,
            observation_count: self.observation_count,
            access_denied: self.access_denied,
            last_actual_w: clean_pos(self.last_actual_w),
            last_actual_h: clean_pos(self.last_actual_h),
            last_requested_w: clean_pos(self.last_requested_w),
            last_requested_h: clean_pos(self.last_requested_h),
        }
    }

    /// Strict validation predicate for persisted capability records (`INV-047`):
    /// returns `false` if ANY present numeric field is NaN, infinite, negative, absurdly huge
    /// (`> 32768pt`), out-of-range, or has inverted `min > max`.
    pub fn is_persistently_valid(&self) -> bool {
        const MAX_SANE_DIM: f64 = 32_768.0;
        let ok_opt_dim = |v: Option<f64>| match v {
            None => true,
            Some(x) => x.is_finite() && x > 0.0 && x <= MAX_SANE_DIM,
        };
        if !ok_opt_dim(self.min_w)
            || !ok_opt_dim(self.min_h)
            || !ok_opt_dim(self.max_w)
            || !ok_opt_dim(self.max_h)
            || !ok_opt_dim(self.fixed_w)
            || !ok_opt_dim(self.fixed_h)
        {
            return false;
        }
        if let (Some(lo), Some(hi)) = (self.min_w, self.max_w) {
            if lo > hi {
                return false;
            }
        }
        if let (Some(lo), Some(hi)) = (self.min_h, self.max_h) {
            if lo > hi {
                return false;
            }
        }
        if let Some(ar) = self.aspect_ratio {
            if !ar.is_finite() || !(0.05..=20.0).contains(&ar) {
                return false;
            }
        }
        for gs in [self.grid_step_w, self.grid_step_h] {
            if let Some(step) = gs {
                if !step.is_finite() || !(2.0..=64.0).contains(&step) {
                    return false;
                }
            }
        }
        for gb in [self.grid_base_w, self.grid_base_h] {
            if let Some(base) = gb {
                if !base.is_finite() || !(0.0..=4096.0).contains(&base) {
                    return false;
                }
            }
        }
        if self.access_denied {
            return false;
        }
        if !self.settle_tolerance.is_finite()
            || self.settle_tolerance < 1.0
            || self.settle_tolerance > 64.0
        {
            return false;
        }
        true
    }

    /// Effective minimum width required by this window for column degradation checks (`0.0` if unconstrained).
    #[inline]
    pub fn effective_min_width(&self) -> f64 {
        let s = self.sanitized();
        s.fixed_w.or(s.min_w).unwrap_or(0.0)
    }

    /// Effective minimum height required by this window (`0.0` if unconstrained).
    #[inline]
    pub fn effective_min_height(&self) -> f64 {
        let s = self.sanitized();
        s.fixed_h.or(s.min_h).unwrap_or(0.0)
    }

    /// Effective horizontal match tolerance (incorporating any learned character-grid step).
    /// Covers the full single-cell quantization remainder `[0, step)` so character-grid terminals
    /// never falsely trigger mismatch #3 and lock `fixed_w` (`BUG-088`, `INV-049`).
    #[inline]
    pub fn effective_tolerance_w(&self) -> f64 {
        let tol = clean_tolerance(self.settle_tolerance);
        match clean_grid_step(self.grid_step_w) {
            Some(step) => tol.max(step + 1.0),
            None => tol,
        }
    }

    /// Effective vertical match tolerance (incorporating any learned character-grid step).
    /// Covers the full single-cell quantization remainder `[0, step)` so character-grid terminals
    /// never falsely trigger mismatch #3 and lock `fixed_h` (`BUG-088`, `INV-049`).
    #[inline]
    pub fn effective_tolerance_h(&self) -> f64 {
        let tol = clean_tolerance(self.settle_tolerance);
        match clean_grid_step(self.grid_step_h) {
            Some(step) => tol.max(step + 1.0),
            None => tol,
        }
    }

    /// Returns `true` if `current` is already close enough to `target` (or the window is
    /// access-denied) that issuing another OS resize/move would be redundant noise.
    #[inline]
    pub fn is_settled_for(&self, current: Rect, target: Rect) -> bool {
        if self.access_denied {
            return true;
        }
        if !current.is_finite() || !target.is_finite() {
            return false;
        }
        let tw = self.effective_tolerance_w();
        let th = self.effective_tolerance_h();
        let pos_tol = clean_tolerance(self.settle_tolerance);
        (current.x - target.x).abs() <= pos_tol
            && (current.y - target.y).abs() <= pos_tol
            && (current.width - target.width).abs() <= tw
            && (current.height - target.height).abs() <= th
    }

    /// Explicitly resets convergence tracking (e.g. when a user restarts an app or changes display mode),
    /// while preserving previously learned physical bounds.
    pub fn reset_convergence(&mut self) {
        if !self.access_denied {
            self.consecutive_mismatches = 0;
            self.converged = false;
        }
    }

    /// Self-heals stale login/splash window capabilities when a newly materialized replacement main
    /// window's live size contradicts cached `fixed_w/h`, `min_w/h`, `max_w/h`, `aspect_ratio`
    /// (`> 15%` mismatch), or `access_denied` (`BUG-101`: e.g. QQ `320×448` login -> `820×580` main).
    ///
    /// Strictly preserves genuine fixed-size apps (e.g. Calculator `230×408`) and genuine `min_w`
    /// apps (e.g. System Settings `740pt`), and ignores non-finite or sub-manageable sizes.
    pub fn reconciled_with_live_window_size(&self, live_w: f64, live_h: f64) -> Self {
        if !live_w.is_finite()
            || !live_h.is_finite()
            || live_w < StageLayout::MIN_MANAGEABLE_WINDOW_WIDTH
            || live_h < StageLayout::MIN_MANAGEABLE_WINDOW_HEIGHT
        {
            return self.clone();
        }
        let s = self.sanitized();
        let tol_w = (s.effective_tolerance_w() * 2.0).max(24.0);
        let tol_h = (s.effective_tolerance_h() * 2.0).max(24.0);

        let contradicts_fixed_w = s
            .fixed_w
            .map(|fw| (live_w - fw).abs() > tol_w)
            .unwrap_or(false);
        let contradicts_fixed_h = s
            .fixed_h
            .map(|fh| (live_h - fh).abs() > tol_h)
            .unwrap_or(false);
        let contradicts_min_w = s.min_w.map(|mn| live_w < mn - tol_w).unwrap_or(false);
        let contradicts_max_w = s.max_w.map(|mx| live_w > mx + tol_w).unwrap_or(false);
        let contradicts_min_h = s.min_h.map(|mn| live_h < mn - tol_h).unwrap_or(false);
        let contradicts_max_h = s.max_h.map(|mx| live_h > mx + tol_h).unwrap_or(false);
        let contradicts_aspect = s
            .aspect_ratio
            .map(|ar| {
                let live_ar = live_w / live_h;
                !live_ar.is_finite() || (live_ar - ar).abs() / ar.max(0.05) > 0.15
            })
            .unwrap_or(false);
        let contradicts_access_denied = s.access_denied
            && match (s.fixed_w.or(s.last_actual_w), s.fixed_h.or(s.last_actual_h)) {
                (Some(w), Some(h)) => (live_w - w).abs() > tol_w || (live_h - h).abs() > tol_h,
                (Some(w), None) => (live_w - w).abs() > tol_w,
                (None, Some(h)) => (live_h - h).abs() > tol_h,
                (None, None) => true,
            };

        if contradicts_fixed_w
            || contradicts_fixed_h
            || contradicts_min_w
            || contradicts_max_w
            || contradicts_min_h
            || contradicts_max_h
            || contradicts_aspect
            || contradicts_access_denied
        {
            return Self::new();
        }
        self.clone()
    }

    /// Lyapunov-convergent feedback observer: updates capability bounds from one
    /// `(requested, actual, resizable_hint)` read-back and guarantees convergence in
    /// `<= MAX_UNSETTLED_OBSERVATIONS` (`3`) steps (`INV-037`).
    pub fn observe_actual_frame(
        &mut self,
        requested: Rect,
        actual: Rect,
        resizable_hint: ResizableHint,
    ) -> FrameObservationOutcome {
        // Normalize existing state first so adversarial struct fields never poison math.
        *self = self.sanitized();
        self.observation_count = self.observation_count.saturating_add(1);

        let tol = self.settle_tolerance;

        // UIPI / privilege boundary (`ERROR_ACCESS_DENIED`): never retry or corrupt journal.
        if resizable_hint.access_denied {
            self.access_denied = true;
            self.resizable_w = false;
            self.resizable_h = false;
            if actual.is_finite() && actual.width > 0.0 && actual.height > 0.0 {
                self.fixed_w = Some(actual.width);
                self.fixed_h = Some(actual.height);
                self.min_w = Some(actual.width);
                self.max_w = Some(actual.width);
                self.min_h = Some(actual.height);
                self.max_h = Some(actual.height);
                self.last_actual_w = Some(actual.width);
                self.last_actual_h = Some(actual.height);
            }
            self.consecutive_mismatches = 0;
            self.converged = true;
            return FrameObservationOutcome::Settled;
        }

        // Apply explicit OS-probed min/max/resizable hints.
        if let Some(mn_w) = clean_pos(resizable_hint.min_w) {
            self.min_w = Some(mn_w);
        }
        if let Some(mx_w) = clean_pos(resizable_hint.max_w) {
            self.max_w = Some(mx_w);
        }
        if let Some(mn_h) = clean_pos(resizable_hint.min_h) {
            self.min_h = Some(mn_h);
        }
        if let Some(mx_h) = clean_pos(resizable_hint.max_h) {
            self.max_h = Some(mx_h);
        }
        if resizable_hint.resizable_w == Some(false) {
            self.resizable_w = false;
            if actual.is_finite() && actual.width > 0.0 {
                self.fixed_w = Some(actual.width);
                self.min_w = Some(actual.width);
                self.max_w = Some(actual.width);
            }
        }
        if resizable_hint.resizable_h == Some(false) {
            self.resizable_h = false;
            if actual.is_finite() && actual.height > 0.0 {
                self.fixed_h = Some(actual.height);
                self.min_h = Some(actual.height);
                self.max_h = Some(actual.height);
            }
        }
        if let (Some(lo), Some(hi)) = (self.min_w, self.max_w) {
            if (hi - lo).abs() <= tol || lo > hi {
                let fw = if actual.is_finite() && actual.width > 0.0 {
                    actual.width.clamp(lo.min(hi), lo.max(hi))
                } else {
                    lo
                };
                self.fixed_w = Some(fw);
                self.resizable_w = false;
                self.min_w = Some(fw);
                self.max_w = Some(fw);
            }
        }
        if let (Some(lo), Some(hi)) = (self.min_h, self.max_h) {
            if (hi - lo).abs() <= tol || lo > hi {
                let fh = if actual.is_finite() && actual.height > 0.0 {
                    actual.height.clamp(lo.min(hi), lo.max(hi))
                } else {
                    lo
                };
                self.fixed_h = Some(fh);
                self.resizable_h = false;
                self.min_h = Some(fh);
                self.max_h = Some(fh);
            }
        }

        // Degenerate / non-finite actual or requested rects: never emit NaN, never un-converge
        // an already-converged window, and strictly obey Lyapunov cap (`INV-037`).
        if !actual.is_finite()
            || !requested.is_finite()
            || actual.width <= 0.0
            || actual.height <= 0.0
            || requested.width <= 0.0
            || requested.height <= 0.0
        {
            if self.converged {
                return if self.consecutive_mismatches >= MAX_UNSETTLED_OBSERVATIONS {
                    FrameObservationOutcome::ConvergedByBound
                } else {
                    FrameObservationOutcome::Settled
                };
            }
            self.consecutive_mismatches = self
                .consecutive_mismatches
                .saturating_add(1)
                .min(MAX_UNSETTLED_OBSERVATIONS);
            if self.consecutive_mismatches >= MAX_UNSETTLED_OBSERVATIONS {
                self.converged = true;
                return FrameObservationOutcome::ConvergedByBound;
            }
            self.converged = false;
            return FrameObservationOutcome::Updated;
        }

        let eff_tol_w = self.effective_tolerance_w();
        let eff_tol_h = self.effective_tolerance_h();
        let dw = actual.width - requested.width;
        let dh = actual.height - requested.height;
        let w_matched = dw.abs() <= eff_tol_w;
        let h_matched = dh.abs() <= eff_tol_h;

        if w_matched && h_matched {
            // Heal stale overly-tight bounds if the window genuinely accepted this size.
            if let Some(mn_w) = self.min_w {
                if self.fixed_w.is_none() && actual.width + tol < mn_w {
                    self.min_w = None;
                }
            }
            if let Some(mx_w) = self.max_w {
                if self.fixed_w.is_none() && actual.width > mx_w + tol {
                    self.max_w = None;
                }
            }
            if let Some(mn_h) = self.min_h {
                if self.fixed_h.is_none() && actual.height + tol < mn_h {
                    self.min_h = None;
                }
            }
            if let Some(mx_h) = self.max_h {
                if self.fixed_h.is_none() && actual.height > mx_h + tol {
                    self.max_h = None;
                }
            }
            self.last_actual_w = Some(actual.width);
            self.last_actual_h = Some(actual.height);
            self.last_requested_w = Some(requested.width);
            self.last_requested_h = Some(requested.height);
            self.consecutive_mismatches = 0;
            self.converged = true;
            return FrameObservationOutcome::Settled;
        }

        // Absorbing convergence guard (`INV-037`): once converged, neither a previously hard-locked
        // window nor hostile jitter on the exact same requested dimensions may re-open oscillation!
        let same_request = match (self.last_requested_w, self.last_requested_h) {
            (Some(prw), Some(prh)) => {
                (requested.width - prw).abs() <= tol && (requested.height - prh).abs() <= tol
            }
            _ => false,
        };
        if self.converged
            && (self.consecutive_mismatches >= MAX_UNSETTLED_OBSERVATIONS
                || (self.fixed_w.is_some() && self.fixed_h.is_some())
                || same_request)
        {
            return FrameObservationOutcome::ConvergedByBound;
        }

        self.consecutive_mismatches = self
            .consecutive_mismatches
            .saturating_add(1)
            .min(MAX_UNSETTLED_OBSERVATIONS);

        // Detect aspect-ratio lock across two distinct observed sizes where both axes moved
        // significantly while maintaining an invariant width/height ratio within 3%.
        let mut learned_aspect_now = false;
        if let (Some(prev_aw), Some(prev_ah)) = (self.last_actual_w, self.last_actual_h) {
            if prev_aw > 10.0
                && prev_ah > 10.0
                && actual.width > 10.0
                && actual.height > 10.0
                && (actual.width - prev_aw).abs() > tol
                && (actual.height - prev_ah).abs() > tol
            {
                let r_prev = prev_aw / prev_ah;
                let r_curr = actual.width / actual.height;
                if r_prev.is_finite()
                    && r_curr.is_finite()
                    && (0.05..=20.0).contains(&r_curr)
                    && (r_curr - r_prev).abs() / r_prev.max(0.05) <= 0.03
                {
                    self.aspect_ratio = Some((r_prev + r_curr) * 0.5);
                    // Clear heuristic max/fixed locks since aspect ratio explains the shrink.
                    if resizable_hint.max_w.is_none() {
                        self.max_w = None;
                    }
                    if resizable_hint.max_h.is_none() {
                        self.max_h = None;
                    }
                    if resizable_hint.resizable_w != Some(false) {
                        self.fixed_w = None;
                        self.resizable_w = true;
                    }
                    if resizable_hint.resizable_h != Some(false) {
                        self.fixed_h = None;
                        self.resizable_h = true;
                    }
                    learned_aspect_now = true;
                }
            }
        }

        if !learned_aspect_now {
            // Learn horizontal constraint
            if !w_matched {
                if dw > eff_tol_w {
                    // Window refused to shrink narrower than `actual.width` -> min_w (or fixed_w).
                    self.min_w = Some(actual.width);
                    if let Some(mx_w) = self.max_w {
                        if mx_w <= actual.width + tol {
                            self.fixed_w = Some(actual.width);
                            self.resizable_w = false;
                            self.min_w = Some(actual.width);
                            self.max_w = Some(actual.width);
                        }
                    }
                } else {
                    // Window stayed narrower than requested (`actual.width < requested.width - tol`).
                    let shortfall = requested.width - actual.width;
                    let unchanged_across_diff_req =
                        match (self.last_actual_w, self.last_requested_w) {
                            (Some(prev_aw), Some(prev_rw)) => {
                                (actual.width - prev_aw).abs() <= 1.5
                                    && (requested.width - prev_rw).abs() > tol
                            }
                            _ => false,
                        };
                    if unchanged_across_diff_req && shortfall > MAX_GRID_STEP_PX {
                        self.fixed_w = Some(actual.width);
                        self.resizable_w = false;
                        self.min_w = Some(actual.width);
                        self.max_w = Some(actual.width);
                    } else if shortfall <= MAX_GRID_STEP_PX
                        && actual.width >= MIN_POPUP_WIDTH
                        && self.resizable_w
                        && self.fixed_w.is_none()
                    {
                        // Small shortfall -> character-grid / quantization step (do not cap max_w!).
                        let step = self
                            .grid_step_w
                            .map_or(shortfall, |g| g.max(shortfall))
                            .clamp(2.0, MAX_GRID_STEP_PX);
                        self.grid_step_w = Some(step);
                        let rem = actual.width.rem_euclid(step);
                        self.grid_base_w = Some(if rem.is_finite() { rem } else { 0.0 });
                    } else if self.aspect_ratio.is_none() {
                        self.max_w = Some(actual.width);
                        if let Some(mn_w) = self.min_w {
                            if mn_w >= actual.width - tol {
                                self.fixed_w = Some(actual.width);
                                self.resizable_w = false;
                                self.min_w = Some(actual.width);
                                self.max_w = Some(actual.width);
                            }
                        }
                    }
                }
            }

            // Learn vertical constraint (symmetric to horizontal)
            if !h_matched {
                if dh > eff_tol_h {
                    self.min_h = Some(actual.height);
                    if let Some(mx_h) = self.max_h {
                        if mx_h <= actual.height + tol {
                            self.fixed_h = Some(actual.height);
                            self.resizable_h = false;
                            self.min_h = Some(actual.height);
                            self.max_h = Some(actual.height);
                        }
                    }
                } else {
                    let shortfall = requested.height - actual.height;
                    let unchanged_across_diff_req =
                        match (self.last_actual_h, self.last_requested_h) {
                            (Some(prev_ah), Some(prev_rh)) => {
                                (actual.height - prev_ah).abs() <= 1.5
                                    && (requested.height - prev_rh).abs() > tol
                            }
                            _ => false,
                        };
                    if unchanged_across_diff_req && shortfall > MAX_GRID_STEP_PX {
                        self.fixed_h = Some(actual.height);
                        self.resizable_h = false;
                        self.min_h = Some(actual.height);
                        self.max_h = Some(actual.height);
                    } else if shortfall <= MAX_GRID_STEP_PX
                        && actual.height >= MIN_POPUP_HEIGHT
                        && self.resizable_h
                        && self.fixed_h.is_none()
                    {
                        let step = self
                            .grid_step_h
                            .map_or(shortfall, |g| g.max(shortfall))
                            .clamp(2.0, MAX_GRID_STEP_PX);
                        self.grid_step_h = Some(step);
                        let rem = actual.height.rem_euclid(step);
                        self.grid_base_h = Some(if rem.is_finite() { rem } else { 0.0 });
                    } else if self.aspect_ratio.is_none() {
                        self.max_h = Some(actual.height);
                        if let Some(mn_h) = self.min_h {
                            if mn_h >= actual.height - tol {
                                self.fixed_h = Some(actual.height);
                                self.resizable_h = false;
                                self.min_h = Some(actual.height);
                                self.max_h = Some(actual.height);
                            }
                        }
                    }
                }
            }
        }

        self.last_actual_w = Some(actual.width);
        self.last_actual_h = Some(actual.height);
        self.last_requested_w = Some(requested.width);
        self.last_requested_h = Some(requested.height);

        // Lyapunov bound: after `MAX_UNSETTLED_OBSERVATIONS` consecutive mismatches, lock
        // stubborn mismatched axes to observed dimensions and mark converged so oscillation
        // is strictly impossible (`INV-037`). Preserve resizability for character-grid terminals
        // whose shortfall is strictly within `MAX_GRID_STEP_PX` (`BUG-088`).
        if self.consecutive_mismatches >= MAX_UNSETTLED_OBSERVATIONS {
            if !w_matched {
                let shortfall_w = requested.width - actual.width;
                if self.grid_step_w.is_some()
                    && self.resizable_w
                    && self.fixed_w.is_none()
                    && shortfall_w > 0.0
                    && shortfall_w <= MAX_GRID_STEP_PX
                {
                    let step = self
                        .grid_step_w
                        .map_or(shortfall_w, |g| g.max(shortfall_w))
                        .clamp(2.0, MAX_GRID_STEP_PX);
                    self.grid_step_w = Some(step);
                } else {
                    self.fixed_w = Some(actual.width);
                    self.resizable_w = false;
                    self.min_w = Some(actual.width);
                    self.max_w = Some(actual.width);
                }
            }
            if !h_matched {
                let shortfall_h = requested.height - actual.height;
                if self.grid_step_h.is_some()
                    && self.resizable_h
                    && self.fixed_h.is_none()
                    && shortfall_h > 0.0
                    && shortfall_h <= MAX_GRID_STEP_PX
                {
                    let step = self
                        .grid_step_h
                        .map_or(shortfall_h, |g| g.max(shortfall_h))
                        .clamp(2.0, MAX_GRID_STEP_PX);
                    self.grid_step_h = Some(step);
                } else {
                    self.fixed_h = Some(actual.height);
                    self.resizable_h = false;
                    self.min_h = Some(actual.height);
                    self.max_h = Some(actual.height);
                }
            }
            self.converged = true;
            return FrameObservationOutcome::ConvergedByBound;
        }

        self.converged = false;
        FrameObservationOutcome::Updated
    }
}

/// Free-function entry point mirroring [`WindowCapabilities::observe_actual_frame`].
#[inline]
pub fn observe_actual_frame(
    caps: &mut WindowCapabilities,
    requested: Rect,
    actual: Rect,
    resizable_hint: ResizableHint,
) -> FrameObservationOutcome {
    caps.observe_actual_frame(requested, actual, resizable_hint)
}

/// Adaptively fits and centers a stranger app window inside `slot` according to `caps`.
///
/// Guarantees (`INV-036`):
/// 1. **Finite & non-negative**: result is always finite with `width >= 0.0`, `height >= 0.0`.
/// 2. **Strict containment**: `fitted.min_x() >= slot.min_x()`, `fitted.max_x() <= slot.max_x()`,
///    `fitted.min_y() >= slot.min_y()`, `fitted.max_y() <= slot.max_y()` (zero overflow into neighbor slots!).
/// 3. **Constraint fidelity**: honors `fixed_w/h`, `min_w/h`, `max_w/h`, `aspect_ratio`, and
///    `grid_step_w/h` whenever feasible inside `slot`.
/// 4. **Centered framing**: centers along any axis where fitted size is smaller than `slot`.
/// 5. **Idempotent**: `fit_window_in_slot(fit_window_in_slot(slot, caps), caps) == fit_window_in_slot(slot, caps)`.
pub fn fit_window_in_slot(slot: Rect, caps: &WindowCapabilities) -> Rect {
    let s = slot.sanitized();
    if !s.is_valid_finite() || s.is_empty() {
        return Rect::new(s.x, s.y, 0.0, 0.0);
    }
    let c = caps.sanitized();

    let ub_w = c.fixed_w.or(c.max_w).map_or(s.width, |m| m.min(s.width));
    let ub_h = c.fixed_h.or(c.max_h).map_or(s.height, |m| m.min(s.height));
    let lb_w = c.fixed_w.or(c.min_w).map_or(0.0, |m| m.min(ub_w));
    let lb_h = c.fixed_h.or(c.min_h).map_or(0.0, |m| m.min(ub_h));

    let mut w = ub_w.max(lb_w).min(s.width);
    let mut h = ub_h.max(lb_h).min(s.height);

    if let Some(ar) = c.aspect_ratio {
        // Optimal enclosed aspect-ratio locked fitting strictly inside `[lb_w, ub_w] x [lb_h, ub_h]`
        // (`INV-049`): never violates `fixed_w/h` or `min_w/h`/`max_w/h`, maximizes enclosed area
        // whenever a feasible aspect-locked rect exists, and is exact bitwise idempotent!
        let target_w_from_h = h * ar;
        let scale = w.max(target_w_from_h).max(1.0);
        if (w - target_w_from_h).abs() > 1e-9 * scale {
            let h_lo = lb_h.max(lb_w / ar);
            let h_hi = ub_h.min(ub_w / ar);
            if h_hi >= h_lo - 1e-9 * h_hi.max(1.0) {
                // Feasible: maximize `h` (hence area `ar * h^2`) strictly inside bounds.
                if ub_w <= ub_h * ar {
                    w = ub_w.clamp(lb_w, ub_w);
                    h = (w / ar).clamp(lb_h, ub_h);
                } else {
                    h = ub_h.clamp(lb_h, ub_h);
                    w = (h * ar).clamp(lb_w, ub_w);
                }
            } else if lb_w > ub_h * ar {
                // Infeasible because `lb_w` (e.g. `fixed_w` or `min_w`) exceeds `ub_h * ar`:
                // clamp to closest aspect point honoring `lb_w` and `ub_h` without violating fixed/min!
                w = lb_w;
                h = ub_h;
            } else {
                // Infeasible because `lb_h * ar > ub_w`: honor `ub_w` and `lb_h`.
                w = ub_w;
                h = lb_h;
            }
        }
    } else {
        // Optimal character-grid snapping (`INV-049`): largest `grid_base + k * grid_step <= dim`
        // without overflowing `slot`, respecting `lb_w/h`, and exact bitwise idempotent!
        if c.resizable_w && c.fixed_w.is_none() {
            if let Some(step) = c.grid_step_w {
                let base = c.grid_base_w.unwrap_or(0.0);
                w = snap_to_grid_max_enclosed(w, lb_w, base, step);
            }
        }
        if c.resizable_h && c.fixed_h.is_none() {
            if let Some(step) = c.grid_step_h {
                let base = c.grid_base_h.unwrap_or(0.0);
                h = snap_to_grid_max_enclosed(h, lb_h, base, step);
            }
        }
    }

    w = w.clamp(0.0, s.width);
    h = h.clamp(0.0, s.height);

    let x = (s.x + ((s.width - w).max(0.0) * 0.5).floor()).clamp(s.min_x(), s.max_x());
    let y = (s.y + ((s.height - h).max(0.0) * 0.5).floor()).clamp(s.min_y(), s.max_y());
    let w = clamp_span_inside(x, w, s.max_x());
    let h = clamp_span_inside(y, h, s.max_y());

    if w <= 0.0 || h <= 0.0 {
        return Rect::new(x, y, 0.0, 0.0);
    }
    let out = Rect::new(x, y, w, h);
    if out.is_valid_finite() {
        out
    } else {
        Rect::new(s.x, s.y, 0.0, 0.0)
    }
}

/// Output of [`plan_adaptive_columns`]: automatic column degradation + strictly disjoint
/// centered adaptive frames for arbitrary stranger apps.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AdaptiveColumnPlan {
    pub effective_cols: usize,
    pub degraded: bool,
    pub column_slots: Vec<Rect>,
    pub fitted_rects: Vec<Rect>,
}

/// Plans equal-width zero-overlap columns inside `stage_slot` for `caps_list`, automatically
/// degrading from `desired_cols` down to `1` when learned minimum/fixed widths exceed column
/// capacity, then adaptively fitting & centering each window inside its column slot (`INV-036`).
pub fn plan_adaptive_columns(
    stage_slot: Rect,
    caps_list: &[WindowCapabilities],
    desired_cols: usize,
    min_column_width: f64,
) -> AdaptiveColumnPlan {
    let slot = stage_slot.sanitized();
    let max_cols = desired_cols.min(caps_list.len());
    if max_cols == 0 || slot.is_empty() {
        return AdaptiveColumnPlan::default();
    }

    let min_col = if min_column_width.is_finite() && min_column_width > 0.0 {
        min_column_width
    } else {
        StageLayout::MIN_RIBBON_COLUMN_WIDTH
    };

    let req_mins: Vec<f64> = caps_list[..max_cols]
        .iter()
        .map(|c| c.effective_min_width())
        .collect();

    for cols in (1..=max_cols).rev() {
        if let Some(col_slots) =
            StageLayout::fit_ribbon_columns_zero_overlap(slot, &req_mins[..cols], min_col)
        {
            let fitted_rects: Vec<Rect> = col_slots
                .iter()
                .zip(&caps_list[..cols])
                .map(|(&cs, cap)| fit_window_in_slot(cs, cap))
                .collect();
            return AdaptiveColumnPlan {
                effective_cols: cols,
                degraded: cols < max_cols,
                column_slots: col_slots,
                fitted_rects,
            };
        }
    }

    // Even 1 column couldn't satisfy `req_mins[0]` (e.g. a 1200px fixed window on a 1024px screen):
    // degrade cleanly to 1 column strictly contained inside `stage_slot`.
    let fitted = fit_window_in_slot(slot, &caps_list[0]);
    AdaptiveColumnPlan {
        effective_cols: 1,
        degraded: max_cols > 1,
        column_slots: vec![slot],
        fitted_rects: vec![fitted],
    }
}

/// Universal window role classification across macOS (`AXRole`/`AXSubrole`) and Windows
/// (`GWL_STYLE`/`GWL_EXSTYLE`/`GW_OWNER`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum WindowRole {
    /// Primary tileable Stage window (including frameless Electron/CEF/Qt/Java/UWP main windows).
    Main,
    /// Modal sheet attached to a parent window (`AXSheet`).
    Sheet,
    /// Secondary owned dialog, floating inspector, media viewer, or popover clamped to safe-zone.
    Popup,
    /// Ignorable tiny tooltip, HUD, drag ghost, zero-area helper, or offscreen artifact.
    Utility,
}

/// Universal stranger-app window classifier (`INV-038`).
///
/// Guarantees:
/// - Degenerate/non-finite or tiny (`< 120x80`) windows are always [`WindowRole::Utility`].
/// - Attached sheets (`is_sheet == true` with valid finite bounds) are always [`WindowRole::Sheet`].
/// - Primary workspace windows (`is_main_candidate && !has_owner && !is_dialog_or_floating && !is_sheet`
///   with size `>= 220x150`) are **never** misclassified as popups.
/// - Frameless/unknown-subrole stranger windows (`!is_main_candidate && !has_owner && !is_dialog_or_floating`
///   with no larger parent and size `>= 220x150`) cleanly promote to [`WindowRole::Main`].
/// - Hidden `0x0` owner windows (common in WinForms/Delphi/Qt/Chromium on Windows) do not demote
///   a main candidate window to a popup.
pub fn classify_window_role(
    is_main_candidate: bool,
    has_owner: bool,
    is_dialog_or_floating: bool,
    is_sheet: bool,
    rect: Rect,
    parent_rect: Option<Rect>,
) -> WindowRole {
    if !rect.is_finite() || rect.width <= 0.0 || rect.height <= 0.0 {
        return WindowRole::Utility;
    }
    if is_sheet {
        return WindowRole::Sheet;
    }
    if rect.width < MIN_POPUP_WIDTH || rect.height < MIN_POPUP_HEIGHT {
        return WindowRole::Utility;
    }

    let is_manageable_size = rect.width >= MIN_COMPACT_MANAGEABLE_WIDTH
        && rect.height >= MIN_COMPACT_MANAGEABLE_HEIGHT;

    if !is_manageable_size {
        return if is_dialog_or_floating || has_owner {
            WindowRole::Popup
        } else {
            WindowRole::Utility
        };
    }

    if is_dialog_or_floating {
        return WindowRole::Popup;
    }

    if has_owner {
        // On Windows/Java/Qt/Electron, top-level main forms often have a hidden `0x0` message owner.
        let hidden_owner = parent_rect
            .map(|pr| !pr.is_finite() || pr.width < MIN_POPUP_WIDTH || pr.height < MIN_POPUP_HEIGHT)
            .unwrap_or(false);
        if is_main_candidate && hidden_owner {
            return WindowRole::Main;
        }
        return WindowRole::Popup;
    }

    if is_main_candidate {
        return WindowRole::Main;
    }

    // Unowned, non-dialog, manageable-size window whose OS subrole wasn't explicitly standard
    // (e.g. frameless Electron `AXUnknown`, custom-chrome JetBrains/Qt/UWP):
    // If a visibly larger sibling main window already exists, treat a much smaller secondary
    // window (e.g. media viewer / quick preview) as a Popup; otherwise tile as Main!
    if let Some(pr) = parent_rect.filter(|p| p.is_finite() && p.width > 0.0 && p.height > 0.0) {
        let my_area = rect.width * rect.height;
        let parent_area = pr.width * pr.height;
        if my_area.is_finite() && parent_area.is_finite() && my_area < parent_area * 0.65 {
            return WindowRole::Popup;
        }
    }

    WindowRole::Main
}

/// Applies safe-zone clamping for popup/sheet roles (`INV-038`), returning `None` for
/// `Main` or `Utility` roles.
#[inline]
pub fn clamp_role_rect(
    role: WindowRole,
    rect: Rect,
    safe_rect: Rect,
    stage_bounds: Rect,
) -> Option<Rect> {
    match role {
        WindowRole::Popup | WindowRole::Sheet => {
            Some(StageLayout::clamp_popup_rect(rect, safe_rect, stage_bounds))
        }
        WindowRole::Main | WindowRole::Utility => None,
    }
}

/// Convenience per-window/per-entity registry storing learned [`WindowCapabilities`].
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct CapabilityRegistry {
    by_key: HashMap<String, WindowCapabilities>,
}

impl CapabilityRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn len(&self) -> usize {
        self.by_key.len()
    }

    pub fn is_empty(&self) -> bool {
        self.by_key.is_empty()
    }

    pub fn get(&self, key: &str) -> Option<&WindowCapabilities> {
        self.by_key.get(key)
    }

    pub fn get_or_default(&self, key: &str) -> WindowCapabilities {
        self.by_key.get(key).cloned().unwrap_or_default()
    }

    pub fn observe(
        &mut self,
        key: &str,
        requested: Rect,
        actual: Rect,
        resizable_hint: ResizableHint,
    ) -> FrameObservationOutcome {
        let entry = self.by_key.entry(key.to_string()).or_default();
        entry.observe_actual_frame(requested, actual, resizable_hint)
    }

    pub fn fit(&self, key: &str, slot: Rect) -> Rect {
        match self.by_key.get(key) {
            Some(caps) => fit_window_in_slot(slot, caps),
            None => fit_window_in_slot(slot, &WindowCapabilities::new()),
        }
    }

    pub fn remove(&mut self, key: &str) -> Option<WindowCapabilities> {
        self.by_key.remove(key)
    }

    pub fn clear(&mut self) {
        self.by_key.clear();
    }
}

// ===========================================================================
// Round 3: 1000x Stranger-App Adaptation Engine
// - Persistent Cross-Launch `CapabilityStore` (atomic write-fsync-rename, scale bucket, LRU, TTL)
// - `WindowStateFlags` & `WindowPrepAction` (minimized / hidden / native fullscreen / utility palette)
// - Concurrent Per-PID `TilingWavePlanner` & displaced-window sinking
// - Predictive neighbor pre-warm (`neighbor_prewarm_ids`)
// - Universal External-Launch Auto-Adoption FSM (`AdoptionDecision` / `AdoptionGuard`, BUG-081 / INV-051)
// ===========================================================================

/// Default time-to-live for persisted capability records (30 days in seconds).
pub const DEFAULT_CAPABILITY_TTL_SECONDS: f64 = 30.0 * 86_400.0;
/// Default LRU entry capacity for [`CapabilityStore`].
pub const DEFAULT_CAPABILITY_MAX_ENTRIES: usize = 512;

/// Canonical scale-bucket key `(app_key, display_scale_milli)` (`INV-047`).
/// `display_scale_milli` encodes display DPI/Retina scaling in milli-units (`1000` = 1.0x/100%,
/// `1250` = 125%, `1500` = 150%, `2000` = 200%, `3000` = 300%) so switching displays or DPIs
/// cleanly isolates stale pixel bounds.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CapabilityCacheKey {
    pub app_key: String,
    pub display_scale_milli: u32,
}

impl CapabilityCacheKey {
    /// Converts floating-point DPI scale (e.g. `1.0`, `1.25`, `1.5`, `2.0`) to canonical
    /// milli-units clamped to `[500, 8000]` (invalid/non-finite defaults to `1000`).
    #[inline]
    pub fn scale_to_milli(dpi_scale: f64) -> u32 {
        if !dpi_scale.is_finite() || dpi_scale <= 0.0 {
            return 1000;
        }
        (dpi_scale * 1000.0).round().clamp(500.0, 8000.0) as u32
    }

    #[inline]
    pub fn is_valid_scale_milli(scale_milli: u32) -> bool {
        (500..=8000).contains(&scale_milli)
    }

    pub fn new(app_key: impl Into<String>, display_scale_milli: u32) -> Self {
        let clamped_scale = if Self::is_valid_scale_milli(display_scale_milli) {
            display_scale_milli
        } else {
            1000
        };
        Self {
            app_key: app_key.into().trim().to_string(),
            display_scale_milli: clamped_scale,
        }
    }

    pub fn from_scale(app_key: impl Into<String>, dpi_scale: f64) -> Self {
        Self::new(app_key, Self::scale_to_milli(dpi_scale))
    }

    pub fn composite_key(&self) -> String {
        format!("{}@{}", self.app_key, self.display_scale_milli)
    }
}

/// One persisted stranger-app capability record with TTL, confidence, and LRU metadata (`INV-047`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PersistedCapabilityRecord {
    pub app_key: String,
    pub display_scale_milli: u32,
    pub capabilities: WindowCapabilities,
    pub updated_at: f64,
    pub confidence: f64,
    #[serde(default)]
    pub lru_seq: u64,
}

impl PersistedCapabilityRecord {
    /// Strict corruption guard (`INV-047`): rejects empty keys, invalid scale buckets,
    /// non-finite/negative timestamps, out-of-range confidence, or poisoned capabilities.
    pub fn is_valid(&self) -> bool {
        !self.app_key.trim().is_empty()
            && CapabilityCacheKey::is_valid_scale_milli(self.display_scale_milli)
            && self.updated_at.is_finite()
            && self.updated_at >= 0.0
            && self.confidence.is_finite()
            && (0.0..=1.0).contains(&self.confidence)
            && self.capabilities.is_persistently_valid()
    }

    #[inline]
    pub fn is_expired(&self, now: f64, ttl_seconds: f64) -> bool {
        if !now.is_finite() || now < 0.0 || !ttl_seconds.is_finite() || ttl_seconds <= 0.0 {
            return false;
        }
        now - self.updated_at > ttl_seconds
    }
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CapabilityStoreEnvelope {
    version: u32,
    ttl_seconds: f64,
    max_entries: usize,
    records: Vec<PersistedCapabilityRecord>,
}

/// Persistent cross-launch stranger-app capability store (`INV-047`):
/// - Scale-bucket isolated by `(app_key, display_scale_milli)`.
/// - Strict load-time sanitization (rejects corrupt/NaN/Inf/negative/expired entries per-record
///   without poisoning layout or discarding valid sibling records).
/// - Deterministic LRU eviction bounded by `max_entries`.
/// - Atomic disk persistence (`write -> fsync -> rename`).
/// - Supports 1-shot warm hit (`warm_fit` / `get_warm`) and 1-click `reset_key(app_key)`.
#[derive(Debug, Clone, PartialEq)]
pub struct CapabilityStore {
    entries: HashMap<CapabilityCacheKey, PersistedCapabilityRecord>,
    ttl_seconds: f64,
    max_entries: usize,
    next_lru_seq: u64,
}

impl Default for CapabilityStore {
    fn default() -> Self {
        Self::new()
    }
}

impl CapabilityStore {
    pub fn new() -> Self {
        Self::with_config(DEFAULT_CAPABILITY_TTL_SECONDS, DEFAULT_CAPABILITY_MAX_ENTRIES)
    }

    pub fn with_config(ttl_seconds: f64, max_entries: usize) -> Self {
        let ttl = if ttl_seconds.is_finite() && ttl_seconds > 0.0 {
            ttl_seconds
        } else {
            DEFAULT_CAPABILITY_TTL_SECONDS
        };
        Self {
            entries: HashMap::new(),
            ttl_seconds: ttl,
            max_entries: max_entries.max(1),
            next_lru_seq: 1,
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
    pub fn ttl_seconds(&self) -> f64 {
        self.ttl_seconds
    }

    #[inline]
    pub fn max_entries(&self) -> usize {
        self.max_entries
    }

    pub fn records(&self) -> impl Iterator<Item = &PersistedCapabilityRecord> {
        self.entries.values()
    }

    /// Read-only warm lookup enforcing exact `(app_key, display_scale_milli)` isolation and TTL.
    pub fn get_warm(
        &self,
        app_key: &str,
        display_scale_milli: u32,
        now: f64,
    ) -> Option<WindowCapabilities> {
        self.get_warm_record(app_key, display_scale_milli, now)
            .map(|r| r.capabilities.sanitized())
    }

    /// Returns the full non-expired persisted record for `(app_key, display_scale_milli)`.
    pub fn get_warm_record(
        &self,
        app_key: &str,
        display_scale_milli: u32,
        now: f64,
    ) -> Option<&PersistedCapabilityRecord> {
        let trimmed = app_key.trim();
        if trimmed.is_empty() || !CapabilityCacheKey::is_valid_scale_milli(display_scale_milli) {
            return None;
        }
        let key = CapabilityCacheKey {
            app_key: trimmed.to_string(),
            display_scale_milli,
        };
        let rec = self.entries.get(&key)?;
        if !rec.is_valid() || rec.is_expired(now, self.ttl_seconds) {
            return None;
        }
        Some(rec)
    }

    /// Warm lookup that updates LRU recency on hit and evicts expired entries on miss.
    pub fn touch_warm(
        &mut self,
        app_key: &str,
        display_scale_milli: u32,
        now: f64,
    ) -> Option<WindowCapabilities> {
        let trimmed = app_key.trim();
        if trimmed.is_empty() || !CapabilityCacheKey::is_valid_scale_milli(display_scale_milli) {
            return None;
        }
        let key = CapabilityCacheKey {
            app_key: trimmed.to_string(),
            display_scale_milli,
        };
        let expired = self
            .entries
            .get(&key)
            .map(|r| !r.is_valid() || r.is_expired(now, self.ttl_seconds))
            .unwrap_or(false);
        if expired {
            self.entries.remove(&key);
            return None;
        }
        let seq = self.alloc_lru_seq();
        if let Some(rec) = self.entries.get_mut(&key) {
            rec.lru_seq = seq;
            return Some(rec.capabilities.sanitized());
        }
        None
    }

    /// 1-shot warm pre-fit BEFORE issuing the very first OS move/resize (`INV-047`):
    /// returns `(fitted_rect, was_warm_hit)`. On warm hit, the window lands directly at its
    /// converged target geometry on frame 1 with ZERO bounce!
    pub fn warm_fit(
        &self,
        app_key: &str,
        display_scale_milli: u32,
        slot: Rect,
        now: f64,
    ) -> (Rect, bool) {
        match self.get_warm(app_key, display_scale_milli, now) {
            Some(caps) => (fit_window_in_slot(slot, &caps), true),
            None => (fit_window_in_slot(slot, &WindowCapabilities::new()), false),
        }
    }

    /// Inserts or refreshes a strictly validated capability record, enforcing LRU `max_entries`.
    pub fn put(
        &mut self,
        app_key: &str,
        display_scale_milli: u32,
        capabilities: WindowCapabilities,
        now: f64,
        confidence: f64,
    ) -> bool {
        let trimmed = app_key.trim();
        if trimmed.is_empty()
            || !CapabilityCacheKey::is_valid_scale_milli(display_scale_milli)
            || !now.is_finite()
            || now < 0.0
            || !confidence.is_finite()
            || !capabilities.is_persistently_valid()
        {
            return false;
        }
        let key = CapabilityCacheKey {
            app_key: trimmed.to_string(),
            display_scale_milli,
        };
        let seq = self.alloc_lru_seq();
        let rec = PersistedCapabilityRecord {
            app_key: trimmed.to_string(),
            display_scale_milli,
            capabilities: capabilities.sanitized(),
            updated_at: now,
            confidence: confidence.clamp(0.0, 1.0),
            lru_seq: seq,
        };
        self.entries.insert(key, rec);
        self.enforce_lru_cap();
        true
    }

    /// Convenience loop step: loads warm capabilities (if non-expired), observes one OS frame
    /// read-back, updates confidence, persists back into the store, and returns `(outcome, caps)`.
    pub fn observe_and_store(
        &mut self,
        app_key: &str,
        display_scale_milli: u32,
        requested: Rect,
        actual: Rect,
        hint: ResizableHint,
        now: f64,
    ) -> (FrameObservationOutcome, WindowCapabilities) {
        let mut caps = self
            .touch_warm(app_key, display_scale_milli, now)
            .unwrap_or_default();
        let outcome = caps.observe_actual_frame(requested, actual, hint);
        let confidence = match outcome {
            FrameObservationOutcome::Settled | FrameObservationOutcome::ConvergedByBound => 1.0,
            FrameObservationOutcome::Updated => 0.5,
        };
        let safe_now = if now.is_finite() && now >= 0.0 { now } else { 0.0 };
        let _ = self.put(app_key, display_scale_milli, caps.clone(), safe_now, confidence);
        (outcome, caps)
    }

    /// 1-click capability reset for `app_key` across ALL display scale buckets (`INV-047`).
    /// Returns the number of removed scale-bucket records.
    pub fn reset_key(&mut self, app_key: &str) -> usize {
        let trimmed = app_key.trim();
        if trimmed.is_empty() {
            return 0;
        }
        let before = self.entries.len();
        self.entries.retain(|k, _| k.app_key != trimmed);
        before - self.entries.len()
    }

    /// Resets only a single `(app_key, display_scale_milli)` bucket.
    pub fn reset_key_for_scale(&mut self, app_key: &str, display_scale_milli: u32) -> bool {
        let trimmed = app_key.trim();
        if trimmed.is_empty() || !CapabilityCacheKey::is_valid_scale_milli(display_scale_milli) {
            return false;
        }
        let key = CapabilityCacheKey {
            app_key: trimmed.to_string(),
            display_scale_milli,
        };
        self.entries.remove(&key).is_some()
    }

    /// Removes all expired or invalid records relative to `now`, returning the removed count.
    pub fn prune_expired(&mut self, now: f64) -> usize {
        let before = self.entries.len();
        let ttl = self.ttl_seconds;
        self.entries
            .retain(|_, rec| rec.is_valid() && !rec.is_expired(now, ttl));
        before - self.entries.len()
    }

    pub fn clear(&mut self) {
        self.entries.clear();
    }

    fn alloc_lru_seq(&mut self) -> u64 {
        let seq = self.next_lru_seq;
        self.next_lru_seq = self.next_lru_seq.saturating_add(1);
        seq
    }

    fn enforce_lru_cap(&mut self) {
        while self.entries.len() > self.max_entries {
            let victim = self
                .entries
                .iter()
                .min_by(|(ka, ra), (kb, rb)| {
                    ra.lru_seq
                        .cmp(&rb.lru_seq)
                        .then_with(|| ra.updated_at.total_cmp(&rb.updated_at))
                        .then_with(|| ka.cmp(kb))
                })
                .map(|(k, _)| k.clone());
            match victim {
                Some(k) => {
                    self.entries.remove(&k);
                }
                None => break,
            }
        }
    }

    /// Serializes the store deterministically to canonical UTF-8 JSON bytes.
    pub fn to_json_bytes(&self) -> io::Result<Vec<u8>> {
        let mut records: Vec<PersistedCapabilityRecord> = self
            .entries
            .values()
            .filter(|r| r.is_valid())
            .cloned()
            .collect();
        records.sort_by(|a, b| {
            a.app_key
                .cmp(&b.app_key)
                .then_with(|| a.display_scale_milli.cmp(&b.display_scale_milli))
        });
        let env = CapabilityStoreEnvelope {
            version: 1,
            ttl_seconds: self.ttl_seconds,
            max_entries: self.max_entries,
            records,
        };
        serde_json::to_vec(&env).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
    }

    /// Parses and strictly sanitizes JSON bytes (`INV-047`):
    /// - Tolerates corrupt top-level JSON by returning a clean empty store.
    /// - Restores valid finite `ttlSeconds` / `maxEntries` from the JSON envelope (clamped safely),
    ///   falling back to defaults if absent or corrupt.
    /// - Evaluates each record independently so one corrupt/NaN/negative/expired entry
    ///   is cleanly rejected without poisoning layout or dropping valid sibling records.
    pub fn from_json_bytes(bytes: &[u8], now: f64) -> Self {
        let (ttl, max_entries) = serde_json::from_slice::<serde_json::Value>(bytes)
            .ok()
            .and_then(|v| {
                let obj = v.as_object()?;
                let ttl = obj
                    .get("ttlSeconds")
                    .and_then(|x| x.as_f64())
                    .filter(|x| x.is_finite() && *x > 0.0 && *x <= 3650.0 * 86_400.0)
                    .unwrap_or(DEFAULT_CAPABILITY_TTL_SECONDS);
                let cap = obj
                    .get("maxEntries")
                    .and_then(|x| x.as_u64())
                    .filter(|&x| (1..=65_536).contains(&x))
                    .map(|x| x as usize)
                    .unwrap_or(DEFAULT_CAPABILITY_MAX_ENTRIES);
                Some((ttl, cap))
            })
            .unwrap_or((DEFAULT_CAPABILITY_TTL_SECONDS, DEFAULT_CAPABILITY_MAX_ENTRIES));
        Self::from_json_bytes_with_config(bytes, now, ttl, max_entries)
    }

    /// Configurable variant of [`Self::from_json_bytes`] allowing explicit TTL & LRU cap overrides.
    pub fn from_json_bytes_with_config(
        bytes: &[u8],
        now: f64,
        ttl_seconds: f64,
        max_entries: usize,
    ) -> Self {
        let mut store = Self::with_config(ttl_seconds, max_entries);
        let Ok(root) = serde_json::from_slice::<serde_json::Value>(bytes) else {
            return store;
        };

        let raw_records: Vec<serde_json::Value> = match root {
            serde_json::Value::Object(mut obj) => {
                if let Some(arr) = obj.remove("records").and_then(|v| v.as_array().cloned()) {
                    arr
                } else {
                    // Also accept flat map `{ "key@scale": record }` defensively.
                    obj.into_values().collect()
                }
            }
            serde_json::Value::Array(arr) => arr,
            _ => return store,
        };

        let mut max_seq = 0u64;
        for val in raw_records {
            let Ok(mut rec) = serde_json::from_value::<PersistedCapabilityRecord>(val) else {
                continue;
            };
            if !rec.is_valid() || rec.is_expired(now, store.ttl_seconds) {
                continue;
            }
            rec.app_key = rec.app_key.trim().to_string();
            rec.capabilities = rec.capabilities.sanitized();
            if rec.lru_seq == 0 {
                max_seq = max_seq.saturating_add(1);
                rec.lru_seq = max_seq;
            } else {
                max_seq = max_seq.max(rec.lru_seq);
            }
            let key = CapabilityCacheKey {
                app_key: rec.app_key.clone(),
                display_scale_milli: rec.display_scale_milli,
            };
            // Keep freshest record if duplicate key appears in raw JSON.
            let replace = match store.entries.get(&key) {
                Some(existing) => rec.updated_at >= existing.updated_at,
                None => true,
            };
            if replace {
                store.entries.insert(key, rec);
            }
        }
        store.next_lru_seq = max_seq.saturating_add(1);
        store.enforce_lru_cap();
        store
    }

    /// Atomically persists the capability store via write -> `fsync` -> atomic `rename`.
    pub fn save_atomic(&self, path: &Path) -> io::Result<()> {
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)?;
            }
        }
        let payload = self.to_json_bytes()?;
        let seq = CAP_STORE_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let pid = std::process::id();
        let file_name = path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("capabilities.json");
        let tmp_path = path.with_file_name(format!(".{}.tmp.{}.{}", file_name, pid, seq));

        let write_result = (|| -> io::Result<()> {
            let mut f = File::create(&tmp_path)?;
            f.write_all(&payload)?;
            f.sync_all()?;
            Ok(())
        })();

        if let Err(e) = write_result {
            let _ = fs::remove_file(&tmp_path);
            return Err(e);
        }

        #[cfg(windows)]
        {
            if path.exists() {
                let _ = fs::remove_file(path);
            }
        }
        if let Err(e) = fs::rename(&tmp_path, path) {
            let _ = fs::remove_file(&tmp_path);
            return Err(e);
        }
        Ok(())
    }

    /// Loads and strictly sanitizes a persisted capability store from disk.
    /// Returns an empty store cleanly if `path` does not yet exist or contains corrupt JSON.
    pub fn load_from_disk(path: &Path, now: f64) -> io::Result<Self> {
        let bytes = match fs::read(path) {
            Ok(b) => b,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Self::new()),
            Err(e) => return Err(e),
        };
        Ok(Self::from_json_bytes(&bytes, now))
    }
}

/// Live OS window-state flags observed before tiling any stranger app (`INV-048`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowStateFlags {
    /// Window is minimized (`AXMinimized` on macOS, `IsIconic` on Windows).
    #[serde(default)]
    pub is_minimized: bool,
    /// Owning app is hidden (`NSRunningApplication.isHidden` on macOS, cloaked/hidden on Windows).
    #[serde(default)]
    pub is_hidden: bool,
    /// Window is in native OS fullscreen (`AXFullScreen` macOS Space) — Stage NEVER fights it!
    #[serde(default)]
    pub is_native_fullscreen: bool,
    /// Window is a floating tool/inspector utility palette (`AXFloatingWindow`/`NSPanel`/`WS_EX_TOOLWINDOW`).
    #[serde(default)]
    pub is_utility_palette: bool,
    /// Window is zoomed/maximized (`IsZoomed` on Windows) and must be restored before tiling.
    #[serde(default)]
    pub is_maximized: bool,
}

/// Deterministic pre-tiling preparation action derived from [`WindowStateFlags`] (`INV-048`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum WindowPrepAction {
    TileDirectly,
    UnminimizeAndTile,
    UnhideAndTile,
    UnhideUnminimizeAndTile,
    UnmaximizeAndTile,
    SkipNativeFullscreen,
    SkipUtilityPalette,
}

impl WindowStateFlags {
    /// Pure pre-tiling state transition rule (`INV-048`).
    #[inline]
    pub const fn prep_action(self) -> WindowPrepAction {
        if self.is_native_fullscreen {
            WindowPrepAction::SkipNativeFullscreen
        } else if self.is_utility_palette {
            WindowPrepAction::SkipUtilityPalette
        } else if self.is_hidden && self.is_minimized {
            WindowPrepAction::UnhideUnminimizeAndTile
        } else if self.is_hidden {
            WindowPrepAction::UnhideAndTile
        } else if self.is_minimized {
            WindowPrepAction::UnminimizeAndTile
        } else if self.is_maximized {
            WindowPrepAction::UnmaximizeAndTile
        } else {
            WindowPrepAction::TileDirectly
        }
    }

    #[inline]
    pub const fn is_tileable(self) -> bool {
        !self.is_native_fullscreen && !self.is_utility_palette
    }
}

/// State-aware role classifier augmenting [`classify_window_role`]: guarantees floating utility
/// palettes and native fullscreen spaces are NEVER promoted to `WindowRole::Main` (`INV-048`).
#[inline]
pub fn classify_window_role_with_state(
    is_main_candidate: bool,
    has_owner: bool,
    is_dialog_or_floating: bool,
    is_sheet: bool,
    rect: Rect,
    parent_rect: Option<Rect>,
    state_flags: WindowStateFlags,
) -> WindowRole {
    if state_flags.is_utility_palette || state_flags.is_native_fullscreen {
        return WindowRole::Utility;
    }
    classify_window_role(
        is_main_candidate,
        has_owner,
        is_dialog_or_floating,
        is_sheet,
        rect,
        parent_rect,
    )
}

/// One tiling or sinking operation scheduled into a concurrent per-PID wave (`INV-048`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TilingOp {
    pub entity_id: String,
    pub pid: u32,
    #[serde(default)]
    pub window_handle: Option<u64>,
    pub target_rect: Rect,
    #[serde(default)]
    pub state_flags: WindowStateFlags,
    /// True if this op sinks a displaced window below `StageBackdropWindow` (`BUG-083`).
    #[serde(default)]
    pub is_sink: bool,
}

/// One parallel-safe wave whose operations have strictly pairwise distinct PIDs (`INV-048`).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TilingWave {
    pub wave_index: usize,
    pub ops: Vec<TilingOp>,
}

/// Output of [`TilingWavePlanner::plan_waves`].
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TilingWavePlan {
    pub generation: u64,
    pub waves: Vec<TilingWave>,
    pub skipped_entity_ids: Vec<String>,
}

/// Concurrent per-PID tiling wave planner (`INV-048`, `BUG-083`).
pub struct TilingWavePlanner;

impl TilingWavePlanner {
    /// Groups `ops` into the minimum number of sequential waves such that:
    /// - Every wave has strictly distinct PIDs (safe for concurrent cross-PID IPC execution!).
    /// - Same-PID operations are strictly serialized in exact input FIFO order across waves
    ///   (prevents macOS `AXEnhancedUserInterface` process-wide races and Win32 same-thread races!).
    /// - Non-sink ops with `is_native_fullscreen` or `is_utility_palette` are cleanly skipped.
    /// - Every input op appears exactly once in `waves` or `skipped_entity_ids` (bijection).
    pub fn plan_waves(generation: u64, ops: &[TilingOp]) -> TilingWavePlan {
        let mut waves: Vec<TilingWave> = Vec::new();
        let mut skipped_entity_ids: Vec<String> = Vec::new();
        let mut next_wave_by_pid: HashMap<u32, usize> = HashMap::new();
        let mut next_zero_pid_wave: usize = 0;

        for op in ops {
            if !op.is_sink && !op.state_flags.is_tileable() {
                skipped_entity_ids.push(op.entity_id.clone());
                continue;
            }
            let wave_idx = if op.pid == 0 {
                let w = next_zero_pid_wave;
                next_zero_pid_wave = next_zero_pid_wave.saturating_add(1);
                w
            } else {
                let slot = next_wave_by_pid.entry(op.pid).or_insert(0);
                let w = *slot;
                *slot = slot.saturating_add(1);
                w
            };
            while waves.len() <= wave_idx {
                let idx = waves.len();
                waves.push(TilingWave {
                    wave_index: idx,
                    ops: Vec::new(),
                });
            }
            waves[wave_idx].ops.push(op.clone());
        }

        TilingWavePlan {
            generation,
            waves,
            skipped_entity_ids,
        }
    }

    /// Computes every previously visible entity displaced by a Stage slot switch (`BUG-083`),
    /// preserving original order without duplicates so Stage deterministically sinks every
    /// displaced window below `StageBackdropWindow`.
    pub fn displaced_entity_ids(prev_visible: &[String], next_visible: &[String]) -> Vec<String> {
        let next_set: HashSet<&str> = next_visible.iter().map(String::as_str).collect();
        let mut seen: HashSet<&str> = HashSet::new();
        let mut displaced = Vec::new();
        for id in prev_visible {
            let s = id.as_str();
            if !s.is_empty() && !next_set.contains(s) && seen.insert(s) {
                displaced.push(id.clone());
            }
        }
        displaced
    }
}

/// Computes predictive neighbor entity IDs immediately adjacent to the visible ribbon slice
/// `[offset, offset + visible_cols)` (`offset + visible_cols` first, then `offset - 1`),
/// excluding all currently visible IDs and deduplicating cleanly without panic or overflow.
pub fn neighbor_prewarm_ids(ordered: &[String], offset: usize, visible_cols: usize) -> Vec<String> {
    neighbor_prewarm_ids_with_radius(ordered, offset, visible_cols, 1)
}

/// Radius-parameterized predictive neighbor pre-warm selector (up to `radius` neighbors on each
/// side of the visible slice, right-first for forward scroll locality).
pub fn neighbor_prewarm_ids_with_radius(
    ordered: &[String],
    offset: usize,
    visible_cols: usize,
    radius: usize,
) -> Vec<String> {
    if ordered.is_empty() || radius == 0 {
        return Vec::new();
    }
    let cols = visible_cols.max(1);
    if ordered.len() <= cols {
        return Vec::new();
    }
    let max_offset = ordered.len().saturating_sub(cols);
    let start = offset.min(max_offset);
    let end = ordered.len().min(start.saturating_add(cols));

    let mut excluded: HashSet<&str> =
        HashSet::with_capacity(ordered.len().min(cols.saturating_add(radius.saturating_mul(2))));
    for id in &ordered[start..end] {
        excluded.insert(id.as_str());
    }

    let mut out =
        Vec::with_capacity(radius.saturating_mul(2).min(ordered.len().saturating_sub(cols)));
    let max_steps = radius.min(ordered.len());
    for step in 0..max_steps {
        if let Some(r_idx) = end.checked_add(step) {
            if r_idx < ordered.len() {
                let id = &ordered[r_idx];
                if !id.is_empty() && excluded.insert(id.as_str()) {
                    out.push(id.clone());
                }
            }
        }
        if let Some(l_idx) = start.checked_sub(step.saturating_add(1)) {
            let id = &ordered[l_idx];
            if !id.is_empty() && excluded.insert(id.as_str()) {
                out.push(id.clone());
            }
        }
    }
    out
}

/// Computes predictive neighbor pre-warm IDs directly from a frozen+scrollable [`RibbonViewport`].
pub fn neighbor_prewarm_ids_for_viewport(vp: &RibbonViewport) -> Vec<String> {
    let raw = neighbor_prewarm_ids(&vp.scrollable_ids, vp.offset, vp.free_slots.max(1));
    if vp.frozen_ids.is_empty() {
        return raw;
    }
    let frozen: HashSet<&str> = vp.frozen_ids.iter().map(String::as_str).collect();
    raw.into_iter()
        .filter(|id| !frozen.contains(id.as_str()))
        .collect()
}

/// Result of classifying a foreground window/app activation while Stage is active (`BUG-081`, `INV-051`).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum AdoptionDecision {
    /// Foreground window belongs to an entity already tiled in a visible Stage column:
    /// update active highlight ONLY (0ms, zero re-tile, zero recursion).
    AlreadyTiledVisible {
        #[serde(rename = "entityId")]
        entity_id: String,
    },
    /// Manageable external or newly launched regular app became frontmost on the Stage display:
    /// immediately adopt into Stage slot, fit inside `stage_slot`, and sink displaced windows!
    AdoptNewOrExternalApp {
        #[serde(rename = "entityId")]
        entity_id: String,
    },
    /// Transient child dialog/sheet/media-viewer popup belonging to an already-tiled visible app:
    /// clamp strictly inside safe zone (`stage_slot`, never overlapping `right_drawer` or bars).
    ClampTransientPopup {
        #[serde(rename = "windowId")]
        window_id: u64,
    },
    /// Spotlight, Raycast, IME, menubar popover, accessory, Stage's own UI, other display,
    /// native fullscreen, utility palette, or within programmatic switch grace -> ignore cleanly!
    IgnoreNonManageable,
}

/// Pure input snapshot for [`classify_foreground_activation`] (`BUG-081`, `INV-051`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ForegroundActivationInput {
    pub stage_active: bool,
    pub is_own_stage_app: bool,
    pub is_accessory_or_overlay: bool,
    pub is_on_stage_display: bool,
    pub within_programmatic_grace: bool,
    pub is_manageable_regular_window: bool,
    pub window_role: WindowRole,
    #[serde(default)]
    pub state_flags: WindowStateFlags,
    #[serde(default)]
    pub entity_id: Option<String>,
    #[serde(default)]
    pub window_id: u64,
    #[serde(default)]
    pub visible_tiled_entity_ids: Vec<String>,
    #[serde(default)]
    pub visible_tiled_pids: Vec<u32>,
    #[serde(default)]
    pub foreground_pid: u32,
}

/// Universal Stage external-launch auto-adoption classifier (`BUG-081`, `INV-051`).
pub fn classify_foreground_activation(input: &ForegroundActivationInput) -> AdoptionDecision {
    if !input.stage_active
        || input.is_own_stage_app
        || input.is_accessory_or_overlay
        || !input.is_on_stage_display
        || input.state_flags.is_native_fullscreen
        || input.state_flags.is_utility_palette
        || input.window_role == WindowRole::Utility
    {
        return AdoptionDecision::IgnoreNonManageable;
    }

    let trimmed_eid = input
        .entity_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let is_visible_entity = trimmed_eid
        .map(|eid| input.visible_tiled_entity_ids.iter().any(|v| v == eid))
        .unwrap_or(false);
    let is_visible_pid = input.foreground_pid != 0
        && input.visible_tiled_pids.contains(&input.foreground_pid);

    match input.window_role {
        WindowRole::Popup | WindowRole::Sheet => {
            if (is_visible_entity || is_visible_pid) && input.window_id != 0 {
                AdoptionDecision::ClampTransientPopup {
                    window_id: input.window_id,
                }
            } else {
                AdoptionDecision::IgnoreNonManageable
            }
        }
        WindowRole::Main => {
            if let Some(eid) = trimmed_eid {
                if is_visible_entity {
                    return AdoptionDecision::AlreadyTiledVisible {
                        entity_id: eid.to_string(),
                    };
                }
                if input.within_programmatic_grace || !input.is_manageable_regular_window {
                    return AdoptionDecision::IgnoreNonManageable;
                }
                AdoptionDecision::AdoptNewOrExternalApp {
                    entity_id: eid.to_string(),
                }
            } else {
                AdoptionDecision::IgnoreNonManageable
            }
        }
        WindowRole::Utility => AdoptionDecision::IgnoreNonManageable,
    }
}

/// Stateful anti-recursion & anti-thrash guard wrapping [`classify_foreground_activation`] (`INV-051`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AdoptionGuard {
    pub programmatic_grace_secs: f64,
    pub debounce_secs: f64,
    pub min_adoption_interval_secs: f64,
    last_programmatic_switch_at: Option<f64>,
    last_adoption_at: Option<f64>,
    last_adopted_entity_id: Option<String>,
}

impl Default for AdoptionGuard {
    fn default() -> Self {
        Self::new()
    }
}

impl AdoptionGuard {
    pub const DEFAULT_PROGRAMMATIC_GRACE_SECS: f64 = 0.35;
    pub const DEFAULT_DEBOUNCE_SECS: f64 = 0.40;
    pub const DEFAULT_MIN_ADOPTION_INTERVAL_SECS: f64 = 0.15;

    pub const fn new() -> Self {
        Self {
            programmatic_grace_secs: Self::DEFAULT_PROGRAMMATIC_GRACE_SECS,
            debounce_secs: Self::DEFAULT_DEBOUNCE_SECS,
            min_adoption_interval_secs: Self::DEFAULT_MIN_ADOPTION_INTERVAL_SECS,
            last_programmatic_switch_at: None,
            last_adoption_at: None,
            last_adopted_entity_id: None,
        }
    }

    pub fn with_timings(
        programmatic_grace_secs: f64,
        debounce_secs: f64,
        min_adoption_interval_secs: f64,
    ) -> Self {
        Self {
            programmatic_grace_secs: if programmatic_grace_secs.is_finite()
                && programmatic_grace_secs >= 0.0
            {
                programmatic_grace_secs
            } else {
                Self::DEFAULT_PROGRAMMATIC_GRACE_SECS
            },
            debounce_secs: if debounce_secs.is_finite() && debounce_secs >= 0.0 {
                debounce_secs
            } else {
                Self::DEFAULT_DEBOUNCE_SECS
            },
            min_adoption_interval_secs: if min_adoption_interval_secs.is_finite()
                && min_adoption_interval_secs >= 0.0
            {
                min_adoption_interval_secs
            } else {
                Self::DEFAULT_MIN_ADOPTION_INTERVAL_SECS
            },
            last_programmatic_switch_at: None,
            last_adoption_at: None,
            last_adopted_entity_id: None,
        }
    }

    /// Marks the start of a programmatic Stage focus/tile switch so OS focus echoes within
    /// `programmatic_grace_secs` NEVER recursively trigger external-app adoption (`INV-051`).
    pub fn mark_programmatic_switch(&mut self, now: f64) {
        if now.is_finite() && now >= 0.0 {
            self.last_programmatic_switch_at = Some(now);
        }
    }

    /// Returns `true` if `now` falls within the active programmatic-switch grace window.
    pub fn is_within_programmatic_grace(&self, now: f64) -> bool {
        if !now.is_finite() {
            return true;
        }
        match self.last_programmatic_switch_at {
            Some(t) if now >= t => (now - t) < self.programmatic_grace_secs,
            _ => false,
        }
    }

    /// Evaluates one foreground activation event with full anti-recursion & anti-thrash guards.
    pub fn evaluate(
        &mut self,
        mut input: ForegroundActivationInput,
        now: f64,
    ) -> AdoptionDecision {
        if !now.is_finite() {
            input.within_programmatic_grace = true;
            return classify_foreground_activation(&input);
        }
        // Recover cleanly if system wall-clock stepped backward (NTP jump).
        if self.last_programmatic_switch_at.is_some_and(|t| now < t) {
            self.last_programmatic_switch_at = None;
        }
        if self.last_adoption_at.is_some_and(|t| now < t) {
            self.last_adoption_at = None;
            self.last_adopted_entity_id = None;
        }
        if self.is_within_programmatic_grace(now) {
            input.within_programmatic_grace = true;
        }
        let decision = classify_foreground_activation(&input);
        if let AdoptionDecision::AdoptNewOrExternalApp { ref entity_id } = decision {
            if let Some(last_at) = self.last_adoption_at {
                let dt = now - last_at;
                if dt < self.min_adoption_interval_secs {
                    return AdoptionDecision::IgnoreNonManageable;
                }
                if self.last_adopted_entity_id.as_deref() == Some(entity_id.as_str())
                    && dt < self.debounce_secs
                {
                    return AdoptionDecision::IgnoreNonManageable;
                }
            }
            self.last_adoption_at = Some(now);
            self.last_adopted_entity_id = Some(entity_id.clone());
            // Auto-open programmatic grace window so tiling the newly adopted app cannot recurse!
            self.last_programmatic_switch_at = Some(now);
        }
        decision
    }

    pub fn reset(&mut self) {
        self.last_programmatic_switch_at = None;
        self.last_adoption_at = None;
        self.last_adopted_entity_id = None;
    }
}

// ===========================================================================
// Round 5: 5-Class Smart Window Classification, O(1) Pre-Filter & Z-Order
// (`BUG-111..115`, `INV-060..063`)
// ===========================================================================

/// Cross-platform 5-class smart window classification (`INV-060`, `BUG-111..115`).
///
/// Maps deterministically onto legacy [`WindowRole`] via [`WindowClass::legacy_role`] without
/// altering any existing Round 1–4 `WindowRole` / `classify_window_role` / `AdoptionDecision` APIs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum WindowClass {
    /// Freely resizable primary workspace window -> enters `EntityMerger`, tiles smoothly in 1/2/3 cols.
    AdaptiveMain,
    /// Fixed-size, aspect-locked, or wide-min-width primary window -> enters `EntityMerger`,
    /// centered via `fit_window_in_slot` with automatic 3->2->1 column degradation.
    FixedConstraintMain,
    /// Secondary image/video preview, QuickLook, PiP, modal Sheet/Dialog, or media lightbox ->
    /// NEVER creates a Stage entity (`#win-<id>`), NEVER occupies a main column, NEVER triggers
    /// external auto-adoption; gently handled via `StageLayout::clamp_media_lightbox_rect`.
    MediaLightbox,
    /// Transient menu, browser extension popup, omnibox dropdown, tooltip, or borderless floating bar ->
    /// 100% ignored (0 entities, 0 auto-adoption, 0 move/resize/raise).
    TransientMenuOrPopover,
    /// OS system overlay, Notification Center, Spotlight, Control Center, IME, ScreenCapture, or
    /// non-regular layer != 0 chrome -> 100% isolated (0 entities, 0 auto-adoption, 0 interference).
    SystemOverlayOrNotification,
}

impl WindowClass {
    /// Deterministic compatibility projection onto legacy [`WindowRole`] (`INV-060`).
    #[inline]
    pub const fn legacy_role(self) -> WindowRole {
        match self {
            Self::AdaptiveMain | Self::FixedConstraintMain => WindowRole::Main,
            Self::MediaLightbox => WindowRole::Popup,
            Self::TransientMenuOrPopover | Self::SystemOverlayOrNotification => WindowRole::Utility,
        }
    }

    /// True iff this window class is allowed to materialize a Stage ribbon/spatial entity.
    #[inline]
    pub const fn creates_stage_entity(self) -> bool {
        matches!(self, Self::AdaptiveMain | Self::FixedConstraintMain)
    }

    /// True iff this window class may occupy a primary Stage tiling column.
    #[inline]
    pub const fn is_tileable_main(self) -> bool {
        matches!(self, Self::AdaptiveMain | Self::FixedConstraintMain)
    }

    /// True iff this window class is a hosted secondary media lightbox / modal sheet/dialog.
    #[inline]
    pub const fn is_media_lightbox(self) -> bool {
        matches!(self, Self::MediaLightbox)
    }

    /// True iff this window class must be completely untouched (zero entity, zero adopt, zero move/resize).
    #[inline]
    pub const fn is_ignored(self) -> bool {
        matches!(
            self,
            Self::TransientMenuOrPopover | Self::SystemOverlayOrNotification
        )
    }

    /// True iff foreground activation of this window class may ever trigger external auto-adoption.
    #[inline]
    pub const fn can_auto_adopt(self) -> bool {
        matches!(self, Self::AdaptiveMain | Self::FixedConstraintMain)
    }
}

/// Returns `true` for macOS & Windows transient system overlay / launcher / notification / IME
/// bundle identifiers and executable stems (`BUG-111`, `BUG-113`, `BUG-118`, `INV-062`, `INV-065`).
pub fn is_transient_system_overlay_bundle_id(bundle_id: &str) -> bool {
    let lower = bundle_id.trim().to_ascii_lowercase();
    if lower.is_empty() {
        return false;
    }
    const EXACT: &[&str] = &[
        "com.apple.spotlight",
        "com.raycast.macos",
        "com.runningwithcrayons.alfred",
        "at.obdev.launchbar",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.loginwindow",
        "com.apple.screensaver.engine",
        "com.apple.usernotificationcenter",
        "com.apple.dock",
        "com.apple.systemuiserver",
        "com.apple.windowmanager",
        "com.apple.textinputmenuagent",
        "com.apple.textinputswitcher",
        "com.apple.characterpaletteim",
        "com.apple.emojipicker",
        "com.apple.securityagent",
        "com.apple.universalaccessauthwarn",
        "com.apple.coreservices.uiagent",
        "com.apple.coreservices.cuaservice",
        "com.apple.siri",
        "com.apple.siri.launcher",
        "com.apple.screencaptureui",
        "com.apple.cursoruiviewservice",
        "com.apple.safariplatformsupport.helper",
        "com.apple.appkit.xpc.openandsavepanelservice",
        "com.apple.autofillpanelservice",
        "com.apple.campo",
        // Windows shell overlays / Start / Search / IME / Notification host stems
        "searchhost",
        "searchapp",
        "startmenuexperiencehost",
        "shellexperiencehost",
        "textinputhost",
        "lockapp",
        "screenclippinghost",
        "win32.searchhost",
        "win32.searchapp",
        "win32.startmenuexperiencehost",
        "win32.shellexperiencehost",
        "win32.textinputhost",
        "win32.lockapp",
        "win32.screenclippinghost",
    ];
    if EXACT.contains(&lower.as_str()) {
        return true;
    }
    lower.contains(".inputmethod.")
        || lower.starts_with("com.apple.inputmethod")
        || lower.starts_with("com.apple.textinput")
        || lower.starts_with("com.apple.screencapture")
        || lower.contains("notificationcenter")
        || lower.contains("controlcenter")
        || lower.contains("screensaver")
        || lower.contains("cursoruiviewservice")
        || lower.contains("openandsavepanelservice")
        || lower.contains("autofillpanel")
        || lower.contains("siri.launcher")
}

/// Returns `true` if the window owner/bundle/title identifies QuickLook or Picture-in-Picture (`BUG-112`).
pub fn is_quicklook_or_pip_owner(bundle_id: &str, owner_name: &str, title: &str) -> bool {
    let bid = bundle_id.trim().to_ascii_lowercase();
    let owner = owner_name.trim().to_ascii_lowercase();
    let ttl = title.trim().to_ascii_lowercase();
    bid == "com.apple.quicklook.uiservice"
        || bid.contains("quicklook")
        || bid == "com.apple.pipagent"
        || bid.contains("pipagent")
        || owner == "qlmanage"
        || owner.contains("quick look")
        || owner.contains("quicklook")
        || owner == "picture in picture"
        || owner == "pipagent"
        || ttl == "picture in picture"
        || ttl == "picture-in-picture"
        || ttl == "画中画"
}

/// Returns `true` for media lightbox / image-or-video preview titles and pure media file names (`BUG-112`).
pub fn is_media_lightbox_title(title: &str) -> bool {
    let trimmed = title.trim();
    if trimmed.is_empty() {
        return false;
    }
    let lower = trimmed.to_ascii_lowercase();
    const KEYWORDS: &[&str] = &[
        "图片查看",
        "图片预览",
        "视频播放",
        "视频预览",
        "媒体预览",
        "媒体查看",
        "画中画",
        "quick look",
        "quicklook",
        "image preview",
        "image viewer",
        "photo viewer",
        "media viewer",
        "media preview",
        "video preview",
        "video player",
        "picture in picture",
        "picture-in-picture",
    ];
    if KEYWORDS.iter().any(|kw| lower.contains(kw)) {
        return true;
    }
    const MEDIA_EXTS: &[&str] = &[
        ".png", ".jpg", ".jpeg", ".webp", ".gif", ".heic", ".bmp", ".avif", ".mp4", ".mov",
        ".mkv", ".webm", ".m4v", ".avi",
    ];
    // Strip optional trailing dimension annotation like `photo.png (1920×1080)` or `clip.mp4 - 100%`.
    let candidate = lower
        .split(" (")
        .next()
        .unwrap_or(lower.as_str())
        .trim_end();
    MEDIA_EXTS.iter().any(|ext| candidate.ends_with(ext))
}

/// Returns `true` for known Win32 / cross-platform transient menu, dropdown, or tooltip class names.
pub fn is_transient_menu_window_class_name(class_name: &str) -> bool {
    let trimmed = class_name.trim();
    if trimmed.is_empty() {
        return false;
    }
    let lower = trimmed.to_ascii_lowercase();
    const EXACT: &[&str] = &[
        "#32768",
        "chrome_widgetwin_2",
        "tooltips_class32",
        "tooltip",
        "sysshadow",
        "combolbox",
        "dropdown",
        "popuphost",
        "net ui tool window",
        "xaml_windowedpopupclass",
        "mozilladropshadowwindowclass",
        "qt5qwindowpopupdropshadowsavebits",
        "qt6qwindowpopupdropshadowsavebits",
        "qt5qwindowtooltipdropshadowsavebits",
        "qt6qwindowtooltipdropshadowsavebits",
    ];
    if EXACT.contains(&lower.as_str()) {
        return true;
    }
    lower.contains("tooltip") || lower.contains("dropdown")
}

/// Returns `true` for OS shell/system overlay window class names (Win32 taskbar, IME, toast, Stage chrome).
pub fn is_system_overlay_window_class_name(class_name: &str) -> bool {
    let trimmed = class_name.trim();
    if trimmed.is_empty() {
        return false;
    }
    let lower = trimmed.to_ascii_lowercase();
    const EXACT: &[&str] = &[
        "progman",
        "workerw",
        "shell_traywnd",
        "shell_secondarytraywnd",
        "notifyiconoverflowwindow",
        "toplevelwindowforoverflowxamlisland",
        "windows.ui.core.corewindow",
        "windows.ui.input.inputsite.windowclass",
        "windows.ui.notifications.toast",
        "shell_inputswitchtoplevelwindow",
        "ime",
        "msctfime ui",
        "tasklistthumbnailwnd",
        "taskswitcherwnd",
        "taskswitcheroverlaywnd",
        "multitaskingviewframe",
        "foregroundstaging",
        "applicationmanager_desktopshellwindow",
        "xamlexplorerhostislandwindow",
        "edgeuiinputtopwndclass",
        "applicationframeinputsinkwindow",
        "notifyiconwindow",
        "shell_dim",
        "stagebackdropwnd",
        "stagetopbarwnd",
        "stagebottomrailwnd",
        "stageshelfwnd",
        "stagespatialwnd",
        "stagenotificationwnd",
    ];
    EXACT.contains(&lower.as_str())
}

/// O(1) pre-filter input snapshot populated strictly from lightweight window metadata
/// (`CGWindowList` on macOS or Win32 `GWL_STYLE`/class/title on Windows) with ZERO AX IPC (`INV-062`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PreClassifyInput {
    #[serde(default)]
    pub is_own_app: bool,
    #[serde(default = "default_true_bool")]
    pub is_regular_app: bool,
    #[serde(default = "default_true_bool")]
    pub is_on_screen: bool,
    #[serde(default)]
    pub layer: i32,
    #[serde(default = "default_one_f64")]
    pub alpha: f64,
    #[serde(default = "default_one_i32")]
    pub sharing_state: i32,
    pub rect: Rect,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub bundle_id: String,
    #[serde(default)]
    pub owner_name: String,
    #[serde(default)]
    pub has_main_sibling: bool,
    #[serde(default)]
    pub is_quicklook_or_pip: bool,
    /// Optional OS window class name (e.g. Win32 `#32768`, `Chrome_WidgetWin_2`, `Shell_TrayWnd`).
    #[serde(default)]
    pub window_class_name: String,
    /// True when Win32/OS marks the window as `WS_EX_TOOLWINDOW` / `WS_EX_NOACTIVATE` without `WS_EX_APPWINDOW`.
    #[serde(default)]
    pub is_tool_or_no_activate: bool,
    /// True when OS marks the window cloaked (`DWMWA_CLOAKED != 0`).
    #[serde(default)]
    pub is_cloaked: bool,
}

fn default_true_bool() -> bool {
    true
}

fn default_one_f64() -> f64 {
    1.0
}

fn default_one_i32() -> i32 {
    1
}

impl Default for PreClassifyInput {
    fn default() -> Self {
        Self {
            is_own_app: false,
            is_regular_app: true,
            is_on_screen: true,
            layer: 0,
            alpha: 1.0,
            sharing_state: 1,
            rect: Rect::ZERO,
            title: String::new(),
            bundle_id: String::new(),
            owner_name: String::new(),
            has_main_sibling: false,
            is_quicklook_or_pip: false,
            window_class_name: String::new(),
            is_tool_or_no_activate: false,
            is_cloaked: false,
        }
    }
}

/// O(1) Pre-AX / Pre-IPC fast window filter (`BUG-113`, `INV-062`).
///
/// Returns `Some(WindowClass)` when the window can be decisively classified in O(1) without any
/// expensive AX IPC, or `None` when the window is an ambiguous on-screen `layer == 0` regular
/// candidate that proceeds to [`classify_window_class`].
///
/// Guarantees:
/// - 100% rejects own app, non-finite/non-positive bounds, `alpha <= 0.01`, `sharing_state == 0`,
///   cloaked windows, transient system overlay bundle IDs/classes, non-zero layers (except QuickLook/PiP),
///   and non-regular processes (except QuickLook/PiP) as `SystemOverlayOrNotification`.
/// - 100% rejects `< 120x80` tiny windows, Win32 transient menu classes (`#32768`, `Chrome_WidgetWin_2`),
///   tool/no-activate overlays, untitled flat strips (e.g. Chrome `1290x178` omnibox dropdown), and
///   offscreen untitled ghost windows as `TransientMenuOrPopover`.
/// - Zero false kills on standard on-screen `layer == 0` regular main windows (including compact
///   `160x110` tools and single-window untitled stranger apps).
pub fn pre_classify_window(input: &PreClassifyInput) -> Option<WindowClass> {
    if input.is_own_app
        || input.is_cloaked
        || !input.rect.is_valid_finite()
        || input.rect.width <= 0.0
        || input.rect.height <= 0.0
        || !input.alpha.is_finite()
        || input.alpha <= 0.01
        || input.sharing_state == 0
        || is_system_overlay_window_class_name(&input.window_class_name)
    {
        return Some(WindowClass::SystemOverlayOrNotification);
    }

    let is_ql_pip = input.is_quicklook_or_pip
        || is_quicklook_or_pip_owner(&input.bundle_id, &input.owner_name, &input.title);

    if !is_ql_pip
        && (is_transient_system_overlay_bundle_id(&input.bundle_id)
            || input.layer != 0
            || !input.is_regular_app)
    {
        return Some(WindowClass::SystemOverlayOrNotification);
    }

    if is_ql_pip {
        return if input.rect.width >= MIN_POPUP_WIDTH && input.rect.height >= MIN_POPUP_HEIGHT {
            Some(WindowClass::MediaLightbox)
        } else {
            Some(WindowClass::TransientMenuOrPopover)
        };
    }

    if input.is_tool_or_no_activate
        || is_transient_menu_window_class_name(&input.window_class_name)
        || input.rect.width < MIN_POPUP_WIDTH
        || input.rect.height < MIN_POPUP_HEIGHT
    {
        return Some(WindowClass::TransientMenuOrPopover);
    }

    let title_empty = input.title.trim().is_empty();
    if title_empty {
        if !input.is_on_screen {
            return Some(WindowClass::TransientMenuOrPopover);
        }
        let aspect = input.rect.width / input.rect.height.max(1.0);
        if input.rect.height < 64.0
            || input.rect.width < 90.0
            || (input.rect.height < 220.0 && aspect > 5.0)
        {
            return Some(WindowClass::TransientMenuOrPopover);
        }
    }

    if input.has_main_sibling && is_media_lightbox_title(&input.title) {
        return Some(WindowClass::MediaLightbox);
    }

    None
}

/// Full input snapshot for [`classify_window_class`] combining O(1) pre-filter metadata with
/// single-batch AX / Win32 window chrome and capability attributes (`INV-060`, `BUG-111..115`).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowClassInput {
    pub pre: PreClassifyInput,
    #[serde(default)]
    pub role: String,
    #[serde(default)]
    pub subrole: String,
    #[serde(default)]
    pub is_modal: bool,
    #[serde(default)]
    pub is_sheet: bool,
    #[serde(default)]
    pub is_main: bool,
    #[serde(default)]
    pub has_owner: bool,
    #[serde(default)]
    pub is_dialog_or_floating: bool,
    #[serde(default)]
    pub is_utility_palette: bool,
    #[serde(default)]
    pub is_native_fullscreen: bool,
    #[serde(default)]
    pub has_close_button: bool,
    #[serde(default)]
    pub has_zoom_button: bool,
    #[serde(default)]
    pub has_minimize_button: bool,
    #[serde(default)]
    pub has_fullscreen_button: bool,
    #[serde(default)]
    pub size_settable: Option<bool>,
    #[serde(default)]
    pub parent_rect: Option<Rect>,
    #[serde(default)]
    pub learned_caps: Option<WindowCapabilities>,
}

/// Complete 5-class smart window classifier unifying macOS AX and Windows Win32 (`INV-060`, `BUG-111..115`).
pub fn classify_window_class(input: &WindowClassInput) -> WindowClass {
    if let Some(fast) = pre_classify_window(&input.pre) {
        return fast;
    }
    if input.is_native_fullscreen {
        return WindowClass::SystemOverlayOrNotification;
    }

    let role = input.role.trim();
    let subrole = input.subrole.trim();
    let is_sheet = input.is_sheet || role == "AXSheet" || subrole == "AXSheet";
    let is_standard = subrole == "AXStandardWindow";
    let title_empty = input.pre.title.trim().is_empty();
    let any_button = input.has_close_button
        || input.has_zoom_button
        || input.has_minimize_button
        || input.has_fullscreen_button;

    // 1. Transient menus, popovers, Chrome extension popups, tooltips, and utility palettes.
    if matches!(
        role,
        "AXMenu" | "AXPopover" | "AXHelpTag" | "AXMenuBar" | "AXMenuBarItem"
    ) || subrole == "AXPopover"
        || input.is_utility_palette
    {
        return WindowClass::TransientMenuOrPopover;
    }

    let is_manageable_size = input.pre.rect.width >= MIN_COMPACT_MANAGEABLE_WIDTH
        && input.pre.rect.height >= MIN_COMPACT_MANAGEABLE_HEIGHT;

    let hidden_owner = input.has_owner
        && input
            .parent_rect
            .map(|pr| !pr.is_valid_finite() || pr.width < MIN_POPUP_WIDTH || pr.height < MIN_POPUP_HEIGHT)
            .unwrap_or(false);
    let real_owner = input.has_owner && !hidden_owner;

    // Non-modal, non-sheet, non-standard, buttonless secondary/floating/untitled bubbles
    // (e.g. Chrome extension popups, dropdown menus, permission bubbles).
    if !input.is_modal && !is_sheet && !any_button && !input.is_main && !is_standard {
        let is_buttonless_transient = input.pre.has_main_sibling
            || real_owner
            || input.is_dialog_or_floating
            || title_empty
            || !is_manageable_size
            || subrole == "AXDialog"
            || subrole == "AXSystemDialog";
        if is_buttonless_transient {
            return WindowClass::TransientMenuOrPopover;
        }
    }

    // 2. Media lightboxes, secondary close-only image/video previews, QuickLook/PiP, modal sheets & dialogs.
    if is_sheet {
        return WindowClass::MediaLightbox;
    }

    let is_close_only_secondary = input.pre.has_main_sibling
        && input.has_close_button
        && !input.has_minimize_button
        && !input.has_zoom_button
        && !input.has_fullscreen_button;
    if is_close_only_secondary {
        return WindowClass::MediaLightbox;
    }

    if input.is_modal || input.is_dialog_or_floating || real_owner {
        return WindowClass::MediaLightbox;
    }

    if !is_manageable_size {
        return WindowClass::TransientMenuOrPopover;
    }

    // Non-standard secondary sibling without main flag: classify smaller/titled/close-button siblings
    // as MediaLightbox, and untitled buttonless siblings as TransientMenuOrPopover.
    if input.pre.has_main_sibling && !input.is_main && !is_standard {
        if input.has_close_button {
            return WindowClass::MediaLightbox;
        }
        if title_empty {
            return WindowClass::TransientMenuOrPopover;
        }
        if let Some(pr) = input
            .parent_rect
            .filter(|p| p.is_valid_finite() && p.width > 0.0 && p.height > 0.0)
        {
            let my_area = input.pre.rect.width * input.pre.rect.height;
            let parent_area = pr.width * pr.height;
            if my_area.is_finite() && parent_area.is_finite() && my_area < parent_area * 0.65 {
                return WindowClass::MediaLightbox;
            }
        }
    }

    // 3. Primary workspace windows: split FixedConstraintMain vs AdaptiveMain.
    let size_locked = input.size_settable == Some(false);
    let no_zoom_or_fs = any_button && !input.has_zoom_button && !input.has_fullscreen_button;
    let caps_constrained = input
        .learned_caps
        .as_ref()
        .map(|caps| {
            let s = caps.sanitized();
            !s.resizable_w
                || !s.resizable_h
                || s.fixed_w.is_some()
                || s.fixed_h.is_some()
                || s.aspect_ratio.is_some()
                || s.min_w
                    .is_some_and(|mw| mw > StageLayout::MIN_RIBBON_COLUMN_WIDTH)
        })
        .unwrap_or(false);

    if size_locked || no_zoom_or_fs || caps_constrained {
        WindowClass::FixedConstraintMain
    } else {
        WindowClass::AdaptiveMain
    }
}

/// 5-class aware wrapper over [`classify_foreground_activation`] (`INV-060`, `BUG-111`, `BUG-112`):
/// - `TransientMenuOrPopover` and `SystemOverlayOrNotification` ALWAYS return `IgnoreNonManageable`.
/// - `MediaLightbox` NEVER adopts as a main app; at most returns `ClampTransientPopup` if owned by
///   an already-tiled visible app.
/// - `AdaptiveMain` / `FixedConstraintMain` delegate directly to [`classify_foreground_activation`].
pub fn classify_foreground_activation_with_class(
    input: &ForegroundActivationInput,
    window_class: WindowClass,
) -> AdoptionDecision {
    if window_class.is_ignored() {
        return AdoptionDecision::IgnoreNonManageable;
    }
    let mut adjusted = input.clone();
    adjusted.window_role = window_class.legacy_role();
    if window_class.is_media_lightbox() {
        adjusted.is_manageable_regular_window = false;
    }
    classify_foreground_activation(&adjusted)
}

/// One front-to-back window entry in the Stage Z-order stack (`BUG-114`, `INV-063`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ZOrderWindowEntry {
    pub window_id: u64,
    #[serde(default)]
    pub bounds: Option<Rect>,
    #[serde(default)]
    pub is_own_stage_window: bool,
    /// True when this window is a hosted media lightbox / secondary preview belonging to an active
    /// tiled app: exempt from triggering backdrop hoisting and protected from being pushed behind backdrop.
    #[serde(default)]
    pub is_hosted_lightbox: bool,
    /// True when this window is a transient menu/popover/system overlay ignored by Z-order hoisting.
    #[serde(default)]
    pub is_transient_ignored: bool,
}

impl ZOrderWindowEntry {
    pub fn new(window_id: u64, bounds: Option<Rect>, is_own_stage_window: bool) -> Self {
        Self {
            window_id,
            bounds,
            is_own_stage_window,
            is_hosted_lightbox: false,
            is_transient_ignored: false,
        }
    }

    pub fn hosted_lightbox(window_id: u64, bounds: Option<Rect>) -> Self {
        Self {
            window_id,
            bounds,
            is_own_stage_window: false,
            is_hosted_lightbox: true,
            is_transient_ignored: false,
        }
    }

    pub fn transient_ignored(window_id: u64, bounds: Option<Rect>) -> Self {
        Self {
            window_id,
            bounds,
            is_own_stage_window: false,
            is_hosted_lightbox: false,
            is_transient_ignored: true,
        }
    }
}

/// Deterministic Z-order action computed for `StageBackdropWindow` (`BUG-083`, `BUG-114`, `INV-063`).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum BackdropZOrderAction {
    NoOp,
    AnchorBelow {
        #[serde(rename = "windowId")]
        window_id: u64,
    },
    HoistBackdropThenRaiseTargets {
        #[serde(rename = "targetWindowIds")]
        target_window_ids: Vec<u64>,
    },
}

/// Computes deterministic Stage backdrop Z-order action (`BUG-083`, `BUG-114`, `INV-063`):
/// - Hosted media lightboxes (`is_hosted_lightbox == true`) NEVER trigger backdrop hoisting and
///   are included in the protected anchor set so `AnchorBelow` places the backdrop strictly below
///   ALL `targets ∪ hosted_lightboxes`.
/// - Transient menus/popovers (`is_transient_ignored == true`) and own Stage chrome windows are
///   exempt from triggering backdrop hoisting.
/// - Genuine unrelated foreign windows on the Stage display above the backdrop are 100% sunk behind it.
pub fn compute_backdrop_z_order_action(
    stack: &[ZOrderWindowEntry],
    backdrop_window_id: u64,
    target_window_ids: &[u64],
    stage_bounds: Option<Rect>,
) -> BackdropZOrderAction {
    let mut ordered = Vec::new();
    let mut target_set = HashSet::new();
    for &wid in target_window_ids {
        if wid != 0 && target_set.insert(wid) {
            ordered.push(wid);
        }
    }
    if backdrop_window_id == 0 || ordered.is_empty() {
        return BackdropZOrderAction::NoOp;
    }

    let mut bd_idx: Option<usize> = None;
    let mut seen_targets: HashSet<u64> = HashSet::new();
    let mut lowest_protected_wid: Option<u64> = None;
    let mut lowest_protected_idx: Option<usize> = None;
    let mut any_protected_below_bd = false;
    let mut min_foreign_idx: Option<usize> = None;
    let mut any_foreign_above_bd = false;

    for (i, entry) in stack.iter().enumerate() {
        if entry.window_id == backdrop_window_id {
            if bd_idx.is_none() {
                bd_idx = Some(i);
            }
            continue;
        }
        if entry.is_own_stage_window || entry.is_transient_ignored {
            continue;
        }
        if target_set.contains(&entry.window_id) {
            seen_targets.insert(entry.window_id);
            lowest_protected_wid = Some(entry.window_id);
            lowest_protected_idx = Some(i);
            if bd_idx.is_some() {
                any_protected_below_bd = true;
            }
        } else if entry.is_hosted_lightbox {
            if entry.window_id != 0 {
                lowest_protected_wid = Some(entry.window_id);
                lowest_protected_idx = Some(i);
                if bd_idx.is_some() {
                    any_protected_below_bd = true;
                }
            }
        } else if StageLayout::is_foreign_window_in_stage(entry.bounds, stage_bounds) {
            if min_foreign_idx.is_none() {
                min_foreign_idx = Some(i);
            }
            if bd_idx.is_none() {
                any_foreign_above_bd = true;
            }
        }
    }

    let all_present = seen_targets.len() == target_set.len();
    if bd_idx.is_some() && !any_protected_below_bd && !any_foreign_above_bd && all_present {
        return BackdropZOrderAction::NoOp;
    }
    if all_present {
        if let (Some(low_wid), Some(low_idx)) = (lowest_protected_wid, lowest_protected_idx) {
            if min_foreign_idx.is_none_or(|f_idx| low_idx < f_idx) {
                return BackdropZOrderAction::AnchorBelow { window_id: low_wid };
            }
        }
    }
    BackdropZOrderAction::HoistBackdropThenRaiseTargets {
        target_window_ids: ordered,
    }
}

// ===========================================================================
// Round 6: High-Speed Coalescing, Slot Reservation & Single-Cycle Snapshot Cache
// (`BUG-121`, `BUG-124`, `BUG-127`, `BUG-128`, `INV-068`, `INV-069`, `INV-072`)
// ===========================================================================

/// Pure, panic-free leading+trailing event coalescer bounding burst storms (`BUG-124`, `INV-068`).
///
/// Guarantees:
/// 1. Within any half-open time window `[t0, t0 + window_secs)`, `N` bursts coalesce to `<= 1`
///    immediate execution.
/// 2. The latest submitted event overwrites older pending events so the latest state NEVER starves
///    once the coalescing window elapses (`poll_ready`).
/// 3. Immune to `NaN` / `±Inf` / negative timestamps and NTP clock rollbacks (`now < last_executed_at`),
///    recovering cleanly without stalling or panicking.
#[derive(Debug, Clone, PartialEq)]
pub struct ActivationCoalescer<T> {
    window_secs: f64,
    last_executed_at: Option<f64>,
    pending: Option<(T, f64)>,
    coalesced_count: u64,
    executed_count: u64,
}

impl<T> Default for ActivationCoalescer<T> {
    fn default() -> Self {
        Self::new()
    }
}

impl<T> ActivationCoalescer<T> {
    pub const DEFAULT_WINDOW_SECS: f64 = 0.048;
    pub const MAX_WINDOW_SECS: f64 = 5.0;

    pub fn new() -> Self {
        Self::with_window_secs(Self::DEFAULT_WINDOW_SECS)
    }

    pub fn with_window_secs(window_secs: f64) -> Self {
        let w = if window_secs.is_finite() && window_secs >= 0.0 {
            window_secs.min(Self::MAX_WINDOW_SECS)
        } else {
            Self::DEFAULT_WINDOW_SECS
        };
        Self {
            window_secs: w,
            last_executed_at: None,
            pending: None,
            coalesced_count: 0,
            executed_count: 0,
        }
    }

    #[inline]
    pub const fn window_secs(&self) -> f64 {
        self.window_secs
    }

    #[inline]
    pub const fn last_executed_at(&self) -> Option<f64> {
        self.last_executed_at
    }

    #[inline]
    pub const fn has_pending(&self) -> bool {
        self.pending.is_some()
    }

    #[inline]
    pub fn pending_event(&self) -> Option<&T> {
        self.pending.as_ref().map(|(ev, _)| ev)
    }

    #[inline]
    pub const fn coalesced_count(&self) -> u64 {
        self.coalesced_count
    }

    #[inline]
    pub const fn executed_count(&self) -> u64 {
        self.executed_count
    }

    /// IEEE-754 0.5-ULP-safe deadline check (`BUG-124`, `INV-068`):
    /// ensures `poll_ready(last + window_secs)` ALWAYS fires instead of starving when
    /// `(last + window_secs) - last < window_secs` due to Float64 rounding (e.g. `1000.0 + 0.05`).
    #[inline]
    fn is_window_elapsed(&self, last: f64, now: f64) -> bool {
        let deadline = last + self.window_secs;
        (now - last) >= self.window_secs || (deadline.is_finite() && now >= deadline)
    }

    /// Returns the exact deadline timestamp (`last_executed_at + window_secs`) at which a pending
    /// event is guaranteed to become ready (`None` if no pending event).
    #[inline]
    pub fn next_deadline(&self) -> Option<f64> {
        self.pending.as_ref()?;
        Some(match self.last_executed_at {
            Some(last) => last + self.window_secs,
            None => 0.0,
        })
    }

    /// Submits a new activation/sync event at timestamp `now`.
    ///
    /// - Returns `Some(event)` immediately if outside the active coalescing window (or on NTP rollback).
    /// - Returns `None` and stores `event` as the latest pending event if inside `window_secs` or if
    ///   `now` is non-finite/negative (guaranteed `<= 1` execution per window `W`, latest never starves).
    pub fn submit(&mut self, event: T, now: f64) -> Option<T> {
        if !now.is_finite() || now < 0.0 {
            let safe_ts = self.last_executed_at.unwrap_or(0.0);
            self.pending = Some((event, safe_ts));
            self.coalesced_count = self.coalesced_count.saturating_add(1);
            return None;
        }
        // Recover cleanly from NTP / system wall-clock rollback (`now < last_executed_at`).
        if self.last_executed_at.is_some_and(|last| now < last) {
            self.last_executed_at = None;
        }
        let ready = self
            .last_executed_at
            .is_none_or(|last| self.is_window_elapsed(last, now));
        if ready {
            self.pending = None;
            self.last_executed_at = Some(now);
            self.executed_count = self.executed_count.saturating_add(1);
            Some(event)
        } else {
            self.pending = Some((event, now));
            self.coalesced_count = self.coalesced_count.saturating_add(1);
            None
        }
    }

    /// Emits the latest coalesced pending event once `window_secs` has elapsed since `last_executed_at`
    /// (or immediately upon NTP clock rollback), preventing starvation (`INV-068`).
    pub fn poll_ready(&mut self, now: f64) -> Option<T> {
        if !now.is_finite() || now < 0.0 {
            return None;
        }
        if self.last_executed_at.is_some_and(|last| now < last) {
            self.last_executed_at = None;
        }
        if self.pending.is_none() {
            return None;
        }
        let ready = self
            .last_executed_at
            .is_none_or(|last| self.is_window_elapsed(last, now));
        if !ready {
            return None;
        }
        let (ev, _) = self.pending.take()?;
        self.last_executed_at = Some(now);
        self.executed_count = self.executed_count.saturating_add(1);
        Some(ev)
    }

    /// Returns remaining seconds until the pending event becomes ready to execute (`None` if idle).
    pub fn time_until_ready(&self, now: f64) -> Option<f64> {
        self.pending.as_ref()?;
        if !now.is_finite() || now < 0.0 {
            return Some(self.window_secs);
        }
        match self.last_executed_at {
            None => Some(0.0),
            Some(last) if now < last || self.is_window_elapsed(last, now) => Some(0.0),
            Some(last) => Some((self.window_secs - (now - last)).max(0.0)),
        }
    }

    /// Force-flushes any pending event immediately (e.g. on shutdown or explicit user barrier).
    pub fn force_flush(&mut self, now: f64) -> Option<T> {
        let (ev, _) = self.pending.take()?;
        if now.is_finite() && now >= 0.0 {
            self.last_executed_at = Some(now);
        }
        self.executed_count = self.executed_count.saturating_add(1);
        Some(ev)
    }

    pub fn reset(&mut self) {
        self.last_executed_at = None;
        self.pending = None;
    }
}

/// Reason a Stage column slot is temporarily reserved while a window materializes (`BUG-121`, `INV-069`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SlotReservationReason {
    ColdLaunch,
    SplashToMain,
    NewWindowSamePid,
}

/// One bounded Stage slot reservation protecting a launching, splash->main, or `Cmd+N` window
/// from disappearing or being buried behind the backdrop (`BUG-121`, `INV-069`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SlotReservation {
    pub key: String,
    #[serde(default)]
    pub bundle_id: String,
    #[serde(default)]
    pub pid: u32,
    pub slot_index: usize,
    pub reserved_at: f64,
    pub ttl_secs: f64,
    #[serde(default)]
    pub bound_window_id: Option<u64>,
    pub reason: SlotReservationReason,
}

impl SlotReservation {
    /// Returns `true` when the reservation has expired or clock rolled back (`now < reserved_at`)
    /// or `now` is non-finite/negative (`INV-069`: strictly bounded lifetime, IEEE-754 0.5-ULP safe).
    #[inline]
    pub fn is_expired(&self, now: f64) -> bool {
        if !now.is_finite() || now < 0.0 || !self.reserved_at.is_finite() || !self.ttl_secs.is_finite()
        {
            return true;
        }
        let expiry = self.reserved_at + self.ttl_secs;
        now < self.reserved_at
            || (now - self.reserved_at) >= self.ttl_secs
            || (expiry.is_finite() && now >= expiry)
    }
}

/// Pure, panic-free bounded store of active Stage slot reservations (`BUG-121`, `INV-069`).
///
/// Guarantees:
/// - Preserves reserved cold-launch / splash->main / `Cmd+N` slots throughout `ttl_secs`.
/// - Atomically binds a newly materialized real `window_id` to its reservation (by key, PID, or bundle).
/// - Strictly bounded capacity (`<= max_entries`) with deterministic eviction and bounded TTL expiry
///   (including NTP clock rollback recovery so reservations never leak).
#[derive(Debug, Clone, PartialEq)]
pub struct SlotReservationStore {
    reservations: HashMap<String, SlotReservation>,
    default_ttl_secs: f64,
    max_entries: usize,
}

impl Default for SlotReservationStore {
    fn default() -> Self {
        Self::new()
    }
}

impl SlotReservationStore {
    pub const DEFAULT_TTL_SECS: f64 = 3.0;
    pub const MIN_TTL_SECS: f64 = 0.1;
    pub const MAX_TTL_SECS: f64 = 30.0;
    pub const DEFAULT_MAX_ENTRIES: usize = 16;

    pub fn new() -> Self {
        Self::with_config(Self::DEFAULT_TTL_SECS, Self::DEFAULT_MAX_ENTRIES)
    }

    pub fn with_config(default_ttl_secs: f64, max_entries: usize) -> Self {
        let ttl = if default_ttl_secs.is_finite() && default_ttl_secs > 0.0 {
            default_ttl_secs.clamp(Self::MIN_TTL_SECS, Self::MAX_TTL_SECS)
        } else {
            Self::DEFAULT_TTL_SECS
        };
        Self {
            reservations: HashMap::new(),
            default_ttl_secs: ttl,
            max_entries: max_entries.clamp(1, 256),
        }
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.reservations.len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.reservations.is_empty()
    }

    #[inline]
    pub fn max_entries(&self) -> usize {
        self.max_entries
    }

    #[inline]
    pub fn default_ttl_secs(&self) -> f64 {
        self.default_ttl_secs
    }

    /// Reserves a Stage slot for `key` (e.g. `entity_id`, `bundle_id`, or `win-hwnd-<id>`).
    /// Returns `false` on empty key or non-finite/negative `now`.
    #[allow(clippy::too_many_arguments)]
    pub fn reserve(
        &mut self,
        key: &str,
        bundle_id: &str,
        pid: u32,
        slot_index: usize,
        reason: SlotReservationReason,
        now: f64,
        ttl_override: Option<f64>,
    ) -> bool {
        let trimmed = key.trim();
        if trimmed.is_empty() || !now.is_finite() || now < 0.0 {
            return false;
        }
        self.prune_expired(now);
        let ttl = ttl_override
            .filter(|v| v.is_finite() && *v > 0.0)
            .map(|v| v.clamp(Self::MIN_TTL_SECS, Self::MAX_TTL_SECS))
            .unwrap_or(self.default_ttl_secs);

        let entry = SlotReservation {
            key: trimmed.to_string(),
            bundle_id: bundle_id.trim().to_string(),
            pid,
            slot_index,
            reserved_at: now,
            ttl_secs: ttl,
            bound_window_id: None,
            reason,
        };
        self.reservations.insert(trimmed.to_string(), entry);
        self.enforce_cap();
        true
    }

    /// Atomically binds a real OS `window_id` to an active reservation matching `key` (or fallback by
    /// `pid` / non-empty `bundle_id` for splash->main / `Cmd+N` transitions).
    pub fn bind_matching_window(
        &mut self,
        key: Option<&str>,
        bundle_id: &str,
        pid: u32,
        window_id: u64,
        now: f64,
    ) -> Option<SlotReservation> {
        if window_id == 0 || !now.is_finite() || now < 0.0 {
            return None;
        }
        self.prune_expired(now);

        let matched_key = key
            .map(str::trim)
            .filter(|k| !k.is_empty() && self.reservations.contains_key(*k))
            .map(str::to_string)
            .or_else(|| {
                if pid == 0 {
                    return None;
                }
                let mut candidates: Vec<&String> = self
                    .reservations
                    .iter()
                    .filter(|(_, r)| {
                        r.pid == pid
                            && (r.bound_window_id.is_none() || r.bound_window_id == Some(window_id))
                    })
                    .map(|(k, _)| k)
                    .collect();
                candidates.sort();
                candidates.first().map(|s| (*s).clone())
            })
            .or_else(|| {
                let b = bundle_id.trim();
                if b.is_empty() {
                    return None;
                }
                let mut candidates: Vec<&String> = self
                    .reservations
                    .iter()
                    .filter(|(_, r)| {
                        r.bundle_id.eq_ignore_ascii_case(b)
                            && (r.bound_window_id.is_none() || r.bound_window_id == Some(window_id))
                    })
                    .map(|(k, _)| k)
                    .collect();
                candidates.sort();
                candidates.first().map(|s| (*s).clone())
            })?;

        if let Some(res) = self.reservations.get_mut(&matched_key) {
            res.bound_window_id = Some(window_id);
            if pid != 0 {
                res.pid = pid;
            }
            return Some(res.clone());
        }
        None
    }

    /// Returns the active (non-expired) reservation for `key`, if any.
    pub fn active_reservation(&self, key: &str, now: f64) -> Option<&SlotReservation> {
        let res = self.reservations.get(key.trim())?;
        if res.is_expired(now) {
            None
        } else {
            Some(res)
        }
    }

    /// Returns `true` iff `key` holds an active non-expired slot reservation at `now`.
    #[inline]
    pub fn is_reserved(&self, key: &str, now: f64) -> bool {
        self.active_reservation(key, now).is_some()
    }

    /// Returns `true` iff any active reservation protects `pid` or `window_id` at `now`.
    pub fn is_protected(&self, pid: u32, window_id: u64, now: f64) -> bool {
        if !now.is_finite() || now < 0.0 {
            return false;
        }
        self.reservations.values().any(|r| {
            !r.is_expired(now)
                && ((window_id != 0 && r.bound_window_id == Some(window_id))
                    || (pid != 0 && r.pid == pid))
        })
    }

    /// Returns `true` iff at least one active non-expired reservation exists at `now`.
    pub fn has_any_active(&self, now: f64) -> bool {
        if !now.is_finite() || now < 0.0 {
            return false;
        }
        self.reservations.values().any(|r| !r.is_expired(now))
    }

    /// Returns all active (non-expired) reservation keys in deterministic sorted order.
    pub fn active_keys(&self, now: f64) -> Vec<String> {
        if !now.is_finite() || now < 0.0 {
            return Vec::new();
        }
        let mut keys: Vec<String> = self
            .reservations
            .values()
            .filter(|r| !r.is_expired(now))
            .map(|r| r.key.clone())
            .collect();
        keys.sort();
        keys
    }

    /// Atomically removes a reservation once its window has been confirmed tiled.
    pub fn complete_and_release(&mut self, key: &str) -> Option<SlotReservation> {
        self.reservations.remove(key.trim())
    }

    /// Removes any reservations bound to `window_id` (e.g. confirmed tiled or closed).
    pub fn release_by_window_id(&mut self, window_id: u64) -> usize {
        if window_id == 0 {
            return 0;
        }
        let before = self.reservations.len();
        self.reservations
            .retain(|_, r| r.bound_window_id != Some(window_id));
        before - self.reservations.len()
    }

    /// Evicts all expired (or clock-rolled-back) reservations relative to `now`.
    pub fn prune_expired(&mut self, now: f64) -> usize {
        if !now.is_finite() || now < 0.0 {
            return 0;
        }
        let before = self.reservations.len();
        self.reservations.retain(|_, r| !r.is_expired(now));
        before - self.reservations.len()
    }

    pub fn clear(&mut self) {
        self.reservations.clear();
    }

    fn enforce_cap(&mut self) {
        while self.reservations.len() > self.max_entries {
            let victim = self
                .reservations
                .iter()
                .min_by(|(ka, ra), (kb, rb)| {
                    ra.reserved_at
                        .total_cmp(&rb.reserved_at)
                        .then_with(|| ka.cmp(kb))
                })
                .map(|(k, _)| k.clone());
            match victim {
                Some(k) => {
                    self.reservations.remove(&k);
                }
                None => break,
            }
        }
    }
}

/// Pure predicate detecting a newly opened same-PID main window (`Cmd+N` / `Ctrl+N`) that is NOT
/// yet in `visible_tiled_wids` (`BUG-121`, `INV-069`).
///
/// Prevents Stage from falling back by PID to the already-tiled older sibling (`AlreadyTiledVisible`)
/// and subsequently burying the newly created window behind the backdrop!
#[inline]
pub fn is_untracked_same_pid_new_window(
    foreground_wid: u64,
    foreground_pid: u32,
    visible_tiled_wids: &[u64],
    visible_tiled_pids: &[u32],
    window_class: WindowClass,
) -> bool {
    foreground_wid != 0
        && foreground_pid != 0
        && window_class.is_tileable_main()
        && visible_tiled_pids.contains(&foreground_pid)
        && !visible_tiled_wids.contains(&foreground_wid)
}

/// Pure, panic-free single-cycle window snapshot cache policy (`BUG-127`, `BUG-128`, `INV-072`).
///
/// Guarantees:
/// 1. Within `ttl_secs` (default `24ms`), repeated read queries reuse the same snapshot (`<= 1` IPC).
/// 2. Any window write (`invalidate()`) immediately clears validity so read-after-write is never stale.
/// 3. Any NTP / system clock rollback (`now < cached_at`) or non-finite timestamp immediately
///    invalidates the cache, preventing stale reads or permanent lock-in.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SnapshotCachePolicy {
    ttl_secs: f64,
    cached_at: Option<f64>,
    generation: u64,
    hit_count: u64,
    miss_count: u64,
    invalidation_count: u64,
}

impl Default for SnapshotCachePolicy {
    fn default() -> Self {
        Self::new()
    }
}

impl SnapshotCachePolicy {
    /// Default single-cycle TTL (`24ms` = ~1.5 60Hz frames, within the `16–32ms` spec).
    pub const DEFAULT_TTL_SECS: f64 = 0.024;
    pub const MAX_TTL_SECS: f64 = 1.0;

    #[inline]
    pub const fn new() -> Self {
        Self {
            ttl_secs: Self::DEFAULT_TTL_SECS,
            cached_at: None,
            generation: 0,
            hit_count: 0,
            miss_count: 0,
            invalidation_count: 0,
        }
    }

    pub fn with_ttl_secs(ttl_secs: f64) -> Self {
        let ttl = if ttl_secs.is_finite() && ttl_secs >= 0.0 {
            ttl_secs.min(Self::MAX_TTL_SECS)
        } else {
            Self::DEFAULT_TTL_SECS
        };
        Self {
            ttl_secs: ttl,
            ..Self::new()
        }
    }

    /// Pure stateless validity check (`INV-072`): handles NaN/Inf, negative timestamps, TTL expiry,
    /// and NTP clock rollback (`now < cached_at`).
    #[inline]
    pub fn is_timestamp_valid(cached_at: f64, now: f64, ttl_secs: f64) -> bool {
        if !cached_at.is_finite()
            || !now.is_finite()
            || !ttl_secs.is_finite()
            || cached_at < 0.0
            || now < 0.0
            || ttl_secs < 0.0
        {
            return false;
        }
        now >= cached_at && (now - cached_at) <= ttl_secs
    }

    #[inline]
    pub const fn ttl_secs(&self) -> f64 {
        self.ttl_secs
    }

    #[inline]
    pub const fn cached_at(&self) -> Option<f64> {
        self.cached_at
    }

    #[inline]
    pub const fn generation(&self) -> u64 {
        self.generation
    }

    #[inline]
    pub const fn hit_count(&self) -> u64 {
        self.hit_count
    }

    #[inline]
    pub const fn miss_count(&self) -> u64 {
        self.miss_count
    }

    #[inline]
    pub const fn invalidation_count(&self) -> u64 {
        self.invalidation_count
    }

    /// Read-only validity check at timestamp `now`.
    #[inline]
    pub fn is_valid_at(&self, now: f64) -> bool {
        match self.cached_at {
            Some(ts) => Self::is_timestamp_valid(ts, now, self.ttl_secs),
            None => false,
        }
    }

    /// Queries whether the cached snapshot can be reused at `now`.
    /// Returns `true` on cache hit (0 extra OS IPC), or `false` on miss/expiry/clock-rollback
    /// (clearing stale `cached_at` so caller performs 1 fresh capture and calls [`Self::record_capture`]).
    pub fn check_or_miss(&mut self, now: f64) -> bool {
        if self.is_valid_at(now) {
            self.hit_count = self.hit_count.saturating_add(1);
            true
        } else {
            if self.cached_at.is_some() {
                self.cached_at = None;
            }
            self.miss_count = self.miss_count.saturating_add(1);
            false
        }
    }

    /// Records a newly captured OS window snapshot at timestamp `now`.
    pub fn record_capture(&mut self, now: f64) -> u64 {
        self.generation = self.generation.saturating_add(1);
        if now.is_finite() && now >= 0.0 {
            self.cached_at = Some(now);
        } else {
            self.cached_at = None;
        }
        self.generation
    }

    /// Immediately invalidates the cached snapshot after any OS window mutation (`INV-072`).
    pub fn invalidate(&mut self) {
        self.cached_at = None;
        self.generation = self.generation.saturating_add(1);
        self.invalidation_count = self.invalidation_count.saturating_add(1);
    }
}

/// Generic single-cycle snapshot cache pairing [`SnapshotCachePolicy`] with a cached payload `T`.
#[derive(Debug, Clone, PartialEq)]
pub struct SnapshotCache<T> {
    policy: SnapshotCachePolicy,
    value: Option<T>,
}

impl<T> Default for SnapshotCache<T> {
    fn default() -> Self {
        Self::new()
    }
}

impl<T> SnapshotCache<T> {
    pub fn new() -> Self {
        Self {
            policy: SnapshotCachePolicy::new(),
            value: None,
        }
    }

    pub fn with_ttl_secs(ttl_secs: f64) -> Self {
        Self {
            policy: SnapshotCachePolicy::with_ttl_secs(ttl_secs),
            value: None,
        }
    }

    #[inline]
    pub const fn policy(&self) -> &SnapshotCachePolicy {
        &self.policy
    }

    /// Returns a reference to the cached snapshot if valid at `now`; otherwise calls `fetch` once,
    /// stores the result, and returns it (`INV-072`).
    pub fn get_or_refresh<F: FnOnce() -> T>(&mut self, now: f64, fetch: F) -> &T {
        if self.value.is_some() && self.policy.check_or_miss(now) {
            return self.value.as_ref().expect("checked is_some above");
        }
        if self.value.is_none() {
            let _ = self.policy.check_or_miss(now);
        }
        let fresh = fetch();
        self.policy.record_capture(now);
        self.value = Some(fresh);
        self.value.as_ref().expect("just inserted")
    }

    /// Immediately invalidates and drops any cached snapshot after a window write (`INV-072`).
    pub fn invalidate(&mut self) {
        self.value = None;
        self.policy.invalidate();
    }
}
