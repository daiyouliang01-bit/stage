//! Universal stranger-app window capability learner, Lyapunov-convergent anti-oscillation
//! feedback loop, adaptive centered slot framing, column degradation planner, and
//! universal main-vs-popup/sheet/utility window role classifier.
//!
//! Pure Rust, zero OS dependencies, panic-free on arbitrary/adversarial inputs.

use std::collections::HashMap;

use serde::{Deserialize, Serialize};

use crate::layout::StageLayout;
use crate::model::Rect;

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
    v.filter(|x| x.is_finite() && *x >= 0.0)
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
            consecutive_mismatches: self.consecutive_mismatches.min(MAX_UNSETTLED_OBSERVATIONS),
            converged: self.converged,
            observation_count: self.observation_count,
            access_denied: self.access_denied,
            last_actual_w: clean_pos(self.last_actual_w),
            last_actual_h: clean_pos(self.last_actual_h),
            last_requested_w: clean_pos(self.last_requested_w),
            last_requested_h: clean_pos(self.last_requested_h),
        }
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
    #[inline]
    pub fn effective_tolerance_w(&self) -> f64 {
        let tol = clean_tolerance(self.settle_tolerance);
        match clean_grid_step(self.grid_step_w) {
            Some(step) => tol.max(step * 0.5 + 1.0),
            None => tol,
        }
    }

    /// Effective vertical match tolerance (incorporating any learned character-grid step).
    #[inline]
    pub fn effective_tolerance_h(&self) -> f64 {
        let tol = clean_tolerance(self.settle_tolerance);
        match clean_grid_step(self.grid_step_h) {
            Some(step) => tol.max(step * 0.5 + 1.0),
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
        // is strictly impossible (`INV-037`).
        if self.consecutive_mismatches >= MAX_UNSETTLED_OBSERVATIONS {
            if !w_matched {
                self.fixed_w = Some(actual.width);
                self.resizable_w = false;
                self.min_w = Some(actual.width);
                self.max_w = Some(actual.width);
            }
            if !h_matched {
                self.fixed_h = Some(actual.height);
                self.resizable_h = false;
                self.min_h = Some(actual.height);
                self.max_h = Some(actual.height);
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
        // Apply aspect ratio lock when at least one axis is not fixed to an incompatible ratio.
        if c.fixed_w.is_none() || c.fixed_h.is_none() {
            let target_w_from_h = h * ar;
            let scale = w.max(target_w_from_h).max(1.0);
            // Relative tolerance guard guarantees exact bitwise idempotence across IEEE-754 rounding.
            if (w - target_w_from_h).abs() > 1e-9 * scale {
                if w > target_w_from_h {
                    w = target_w_from_h.clamp(0.0, s.width);
                } else {
                    h = (w / ar).clamp(0.0, s.height);
                }
            }
        }
    } else {
        // Snap resizable axes down to learned character-grid multiples when feasible.
        if c.resizable_w && c.fixed_w.is_none() {
            if let Some(step) = c.grid_step_w {
                let base = c.grid_base_w.unwrap_or(0.0).rem_euclid(step);
                if w > base {
                    let k = ((w - base) / step + 1e-9).floor().max(0.0);
                    let snapped = (base + k * step).min(w);
                    if snapped >= lb_w && snapped > 0.0 {
                        w = snapped;
                    }
                }
            }
        }
        if c.resizable_h && c.fixed_h.is_none() {
            if let Some(step) = c.grid_step_h {
                let base = c.grid_base_h.unwrap_or(0.0).rem_euclid(step);
                if h > base {
                    let k = ((h - base) / step + 1e-9).floor().max(0.0);
                    let snapped = (base + k * step).min(h);
                    if snapped >= lb_h && snapped > 0.0 {
                        h = snapped;
                    }
                }
            }
        }
    }

    w = w.clamp(0.0, s.width);
    h = h.clamp(0.0, s.height);

    let x = (s.x + (s.width - w) * 0.5).clamp(s.min_x(), s.max_x());
    let y = (s.y + (s.height - h) * 0.5).clamp(s.min_y(), s.max_y());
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
