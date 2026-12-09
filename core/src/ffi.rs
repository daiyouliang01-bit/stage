//! Zero-overhead, panic-free C-ABI (`extern "C"`) bindings for Swift, C/C++, and Windows callers.
//!
//! Every exported function catches invalid pointers, null inputs, non-finite numbers, and buffer
//! size bounds without panicking across the FFI boundary.

use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::ptr;
use std::slice;

use crate::capability::{
    classify_foreground_activation, classify_window_class, classify_window_role,
    compute_backdrop_z_order_action, fit_window_in_slot, is_untracked_same_pid_new_window,
    neighbor_prewarm_ids, observe_actual_frame, plan_adaptive_columns, pre_classify_window,
    CapabilityStore, ForegroundActivationInput, FrameObservationOutcome, PreClassifyInput,
    ResizableHint, SnapshotCachePolicy, TilingOp, TilingWavePlanner, WindowCapabilities,
    WindowClass, WindowClassInput, WindowPrepAction, WindowRole, WindowStateFlags,
    ZOrderWindowEntry,
};
use crate::feed::{
    advance_marquee_phase, compute_marquee_frame, extract_title_activity, marquee_hit_test_x,
    MarqueeFrame, NotificationInbox, SystemNotificationItem, UniversalActivityFeed,
    UniversalAppSignal,
};
use crate::layout::{
    BackdropTransitionAction, BackdropTransitionContext, BottomRailPartition, DwmBorderInsets,
    MonotonicBackdropPolicy, PanelFadeGuard, StageLayout, TopBarDensity, TopBarPartition,
};
use crate::merger::{EntityMerger, MergeInput};
use crate::model::{Point, Rect};
use crate::quota::{
    LocalQuotaParser, QuotaAccountInfo, QuotaEntityQuery, QuotaMatcher, QuotaParser,
};
use crate::ribbon::{FocusRailCandidate, FocusRailOrder, FocusUsageStat, RibbonStrip};
use crate::tail::TranscriptIncremental;

/// C-ABI 2D point.
#[repr(C)]
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct MsPoint {
    pub x: f64,
    pub y: f64,
}

impl From<MsPoint> for Point {
    #[inline]
    fn from(p: MsPoint) -> Self {
        Point::new(p.x, p.y)
    }
}

impl From<Point> for MsPoint {
    #[inline]
    fn from(p: Point) -> Self {
        Self { x: p.x, y: p.y }
    }
}

/// C-ABI rectangle.
#[repr(C)]
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct MsRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl From<MsRect> for Rect {
    #[inline]
    fn from(r: MsRect) -> Self {
        Rect::new(r.x, r.y, r.width, r.height)
    }
}

impl From<Rect> for MsRect {
    #[inline]
    fn from(r: Rect) -> Self {
        Self {
            x: r.x,
            y: r.y,
            width: r.width,
            height: r.height,
        }
    }
}

/// C-ABI Windows DWM shadow-border insets.
#[repr(C)]
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct MsDwmInsets {
    pub left: f64,
    pub top: f64,
    pub right: f64,
    pub bottom: f64,
}

impl From<MsDwmInsets> for DwmBorderInsets {
    #[inline]
    fn from(v: MsDwmInsets) -> Self {
        Self {
            left: v.left,
            top: v.top,
            right: v.right,
            bottom: v.bottom,
        }
    }
}

impl From<DwmBorderInsets> for MsDwmInsets {
    #[inline]
    fn from(v: DwmBorderInsets) -> Self {
        Self {
            left: v.left,
            top: v.top,
            right: v.right,
            bottom: v.bottom,
        }
    }
}

/// C-ABI stage layout geometry.
#[repr(C)]
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct MsStageLayout {
    pub top_bar: MsRect,
    pub left_rail: MsRect,
    pub right_drawer: MsRect,
    pub ribbon_scroll_bar: MsRect,
    pub stage_slot: MsRect,
    pub shows_left_rail: u8,
    pub shows_right_drawer: u8,
    pub shows_ribbon_scroll_bar: u8,
}

impl From<StageLayout> for MsStageLayout {
    fn from(l: StageLayout) -> Self {
        Self {
            top_bar: l.top_bar.into(),
            left_rail: l.left_rail.into(),
            right_drawer: l.right_drawer.into(),
            ribbon_scroll_bar: l.ribbon_scroll_bar.into(),
            stage_slot: l.stage_slot.into(),
            shows_left_rail: u8::from(l.shows_left_rail),
            shows_right_drawer: u8::from(l.shows_right_drawer),
            shows_ribbon_scroll_bar: u8::from(l.shows_ribbon_scroll_bar),
        }
    }
}

/// Frees a heap-allocated NUL-terminated UTF-8 string returned by `ms_*_json` / `ms_stable_hash_hex`.
/// Safe to call with NULL.
///
/// # Safety
/// `ptr` must be either null or a pointer previously returned by this library and not yet freed.
#[no_mangle]
pub unsafe extern "C" fn ms_string_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr));
    }
}

fn into_c_string(s: String) -> *mut c_char {
    // Strip interior NULs defensively so CString::new never fails.
    match CString::new(s) {
        Ok(c) => c.into_raw(),
        Err(e) => {
            let clean: Vec<u8> = e.into_vec().into_iter().filter(|&b| b != 0).collect();
            CString::new(clean).map(CString::into_raw).unwrap_or(ptr::null_mut())
        }
    }
}

unsafe fn c_str_to_str<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    CStr::from_ptr(ptr).to_str().ok()
}

/// Returns unified single top-bar height (`44.0` across all 4 toggle states, `#116`/`INV-044`).
#[no_mangle]
pub extern "C" fn ms_layout_effective_top_bar_height(show_quota: u8, show_marquee: u8) -> f64 {
    StageLayout::effective_top_bar_height(show_quota != 0, show_marquee != 0)
}

/// Computes stage layout in AppKit coordinates (Y-up, bottom-left origin).
#[no_mangle]
pub extern "C" fn ms_layout_compute(visible: MsRect, has_right_drawer: u8) -> MsStageLayout {
    StageLayout::compute(visible.into(), has_right_drawer != 0).into()
}

/// Computes stage layout in AppKit coordinates (Y-up) with explicit `top_bar_height` (unified `44.0`).
#[no_mangle]
pub extern "C" fn ms_layout_compute_with_top_bar(
    visible: MsRect,
    has_right_drawer: u8,
    top_bar_height: f64,
) -> MsStageLayout {
    StageLayout::compute_with_top_bar(visible.into(), has_right_drawer != 0, top_bar_height).into()
}

/// Computes stage layout in Win32 / Quartz coordinates (Y-down, top-left origin).
#[no_mangle]
pub extern "C" fn ms_layout_compute_top_down(visible: MsRect, has_right_drawer: u8) -> MsStageLayout {
    StageLayout::compute_top_down(visible.into(), has_right_drawer != 0).into()
}

/// Computes stage layout in Win32 / Quartz coordinates (Y-down) with explicit `top_bar_height` (unified `44.0`).
#[no_mangle]
pub extern "C" fn ms_layout_compute_top_down_with_top_bar(
    visible: MsRect,
    has_right_drawer: u8,
    top_bar_height: f64,
) -> MsStageLayout {
    StageLayout::compute_top_down_with_top_bar(
        visible.into(),
        has_right_drawer != 0,
        top_bar_height,
    )
    .into()
}

/// Clamps a popup rect into `safe_rect` between top and bottom stage bars.
#[no_mangle]
pub extern "C" fn ms_layout_clamp_popup(
    rect: MsRect,
    safe_rect: MsRect,
    stage_bounds: MsRect,
) -> MsRect {
    StageLayout::clamp_popup_rect(rect.into(), safe_rect.into(), stage_bounds.into()).into()
}

/// Fits strict equal-width zero-overlap ribbon columns into `out_rects`.
/// Returns number of written columns (`>= 0`), or `-1` if columns cannot fit without overlap.
///
/// # Safety
/// `min_widths` must point to `count` readable `f64` values (when `count > 0`), and `out_rects`
/// must point to at least `out_capacity` writable `MsRect` slots (when `out_capacity > 0`).
#[no_mangle]
pub unsafe extern "C" fn ms_layout_fit_ribbon_columns(
    slot: MsRect,
    min_widths: *const f64,
    count: usize,
    min_column_width: f64,
    out_rects: *mut MsRect,
    out_capacity: usize,
) -> i32 {
    if count == 0 {
        return 0;
    }
    if min_widths.is_null() || out_rects.is_null() || out_capacity < count {
        return -1;
    }
    let mw = slice::from_raw_parts(min_widths, count);
    let Some(cols) = StageLayout::fit_ribbon_columns_zero_overlap(slot.into(), mw, min_column_width)
    else {
        return -1;
    };
    if cols.len() > out_capacity {
        return -1;
    }
    let dst = slice::from_raw_parts_mut(out_rects, cols.len());
    for (slot_out, col) in dst.iter_mut().zip(cols.into_iter()) {
        *slot_out = col.into();
    }
    dst.len() as i32
}

/// AppKit <-> Quartz Y-axis involution around primary display height.
#[no_mangle]
pub extern "C" fn ms_layout_flip_y(rect: MsRect, main_screen_height: f64) -> MsRect {
    StageLayout::appkit_to_quartz(rect.into(), main_screen_height).into()
}

/// Computes Windows DWM invisible shadow-border insets from outer and extended-frame rects.
#[no_mangle]
pub extern "C" fn ms_dwm_insets(outer_rect: MsRect, visible_rect: MsRect) -> MsDwmInsets {
    DwmBorderInsets::from_outer_and_visible(outer_rect.into(), visible_rect.into()).into()
}

/// Expands a desired visible slot outward by invisible DWM borders for `SetWindowPos` / `DeferWindowPos`.
#[no_mangle]
pub extern "C" fn ms_dwm_compensate_target(desired_visible: MsRect, insets: MsDwmInsets) -> MsRect {
    DwmBorderInsets::from(insets)
        .compensate_target(desired_visible.into())
        .into()
}

/// Strips invisible DWM borders from an outer window rect (exact inverse of `ms_dwm_compensate_target`).
#[no_mangle]
pub extern "C" fn ms_dwm_visible_from_outer(outer_rect: MsRect, insets: MsDwmInsets) -> MsRect {
    DwmBorderInsets::from(insets)
        .visible_from_outer(outer_rect.into())
        .into()
}

/// Scales logical DIP coordinates into physical pixels.
#[no_mangle]
pub extern "C" fn ms_layout_logical_to_physical(rect: MsRect, dpi_scale: f64) -> MsRect {
    StageLayout::logical_to_physical(rect.into(), dpi_scale).into()
}

/// Scales physical pixels back to logical DIP coordinates.
#[no_mangle]
pub extern "C" fn ms_layout_physical_to_logical(rect: MsRect, dpi_scale: f64) -> MsRect {
    StageLayout::physical_to_logical(rect.into(), dpi_scale).into()
}

/// Checks if a foreign window meaningfully overlaps stage bounds (> 12pt on both axes).
#[no_mangle]
pub extern "C" fn ms_layout_is_foreign_in_stage(window_rect: MsRect, stage_bounds: MsRect) -> u8 {
    u8::from(StageLayout::is_foreign_window_in_stage(
        Some(window_rect.into()),
        Some(stage_bounds.into()),
    ))
}

/// Checks whether a movement crosses displays. Pass `0` for unknown display IDs to use center fallback.
#[no_mangle]
pub extern "C" fn ms_layout_is_cross_display_move(
    from_display_id: u32,
    to_display_id: u32,
    from_center: MsPoint,
    to_center: MsPoint,
) -> u8 {
    let from_opt = (from_display_id != 0).then_some(from_display_id);
    let to_opt = (to_display_id != 0).then_some(to_display_id);
    u8::from(StageLayout::is_cross_display_move(
        from_opt,
        to_opt,
        from_center.into(),
        to_center.into(),
    ))
}

/// Deterministic 64-bit FNV-1a lowercase hex hash matching Swift `TranscriptIncrementalHelper.stableHashHex`.
/// Caller must free returned string with `ms_string_free`.
///
/// # Safety
/// `input` must be a valid NUL-terminated UTF-8 string (or NULL, which returns NULL).
#[no_mangle]
pub unsafe extern "C" fn ms_stable_hash_hex(input: *const c_char) -> *mut c_char {
    let Some(s) = c_str_to_str(input) else {
        return ptr::null_mut();
    };
    into_c_string(TranscriptIncremental::stable_hash_hex(s))
}

/// Fast lock-free ISO-8601 / RFC3339 parser returning Unix epoch seconds (`f64::NAN` on invalid input).
///
/// # Safety
/// `input` must be a valid NUL-terminated UTF-8 string (or NULL).
#[no_mangle]
pub unsafe extern "C" fn ms_parse_iso8601(input: *const c_char) -> f64 {
    let Some(s) = c_str_to_str(input) else {
        return f64::NAN;
    };
    QuotaParser::parse_iso8601_timestamp(s).unwrap_or(f64::NAN)
}

/// JSON bridge for `EntityMerger::merge`. Accepts JSON-serialized `MergeInput`, returns JSON `MergeOutput`.
/// Caller must free returned string with `ms_string_free`. Returns NULL on invalid input.
///
/// # Safety
/// `input_json` must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ms_entity_merge_json(input_json: *const c_char) -> *mut c_char {
    let Some(raw) = c_str_to_str(input_json) else {
        return ptr::null_mut();
    };
    let Ok(input) = serde_json::from_str::<MergeInput>(raw) else {
        return ptr::null_mut();
    };
    let out = EntityMerger::merge(&input);
    serde_json::to_string(&out)
        .map(into_c_string)
        .unwrap_or(ptr::null_mut())
}

/// JSON bridge for `QuotaParser::parse_magpie_quotas`. Returns JSON array of `QuotaAccountInfo`.
/// Caller must free returned string with `ms_string_free`.
///
/// # Safety
/// `data` must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn ms_quota_parse_magpie_json(data: *const u8, len: usize) -> *mut c_char {
    if data.is_null() || len == 0 {
        return into_c_string("[]".to_string());
    }
    let bytes = slice::from_raw_parts(data, len);
    let parsed = QuotaParser::parse_magpie_quotas(bytes);
    serde_json::to_string(&parsed)
        .map(into_c_string)
        .unwrap_or(ptr::null_mut())
}

/// JSON bridge for `LocalQuotaParser::parse_custom_quota_drop_file`.
/// Returns `{"accounts":[...],"speeds":[...]}`. Caller frees via `ms_string_free`.
///
/// # Safety
/// `data` must point to `len` readable bytes; `file_name` must be a NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ms_quota_parse_drop_json(
    data: *const u8,
    len: usize,
    fallback_updated_at: f64,
    file_name: *const c_char,
) -> *mut c_char {
    if data.is_null() || len == 0 {
        return into_c_string("{\"accounts\":[],\"speeds\":[]}".to_string());
    }
    let bytes = slice::from_raw_parts(data, len);
    let fname = c_str_to_str(file_name).unwrap_or("custom.json");
    let fb = fallback_updated_at.is_finite().then_some(fallback_updated_at);
    let (accounts, speeds) = LocalQuotaParser::parse_custom_quota_drop_file(bytes, fb, fname);
    #[derive(serde::Serialize)]
    struct DropOut {
        accounts: Vec<crate::quota::QuotaAccountInfo>,
        speeds: Vec<crate::quota::TokenSpeedSample>,
    }
    serde_json::to_string(&DropOut { accounts, speeds })
        .map(into_c_string)
        .unwrap_or(ptr::null_mut())
}

/// JSON bridge for `RibbonStrip::reorder`.
/// Input JSON: `{"orderedIds":[...],"pinnedIds":[...],"fromId":"...","toIndex":0}`.
///
/// # Safety
/// `input_json` must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ms_ribbon_reorder_json(input_json: *const c_char) -> *mut c_char {
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct ReorderReq {
        ordered_ids: Vec<String>,
        pinned_ids: Vec<String>,
        from_id: String,
        to_index: isize,
    }
    let Some(raw) = c_str_to_str(input_json) else {
        return ptr::null_mut();
    };
    let Ok(req) = serde_json::from_str::<ReorderReq>(raw) else {
        return ptr::null_mut();
    };
    let res = RibbonStrip::reorder(&req.ordered_ids, &req.pinned_ids, &req.from_id, req.to_index);
    serde_json::to_string(&res)
        .map(into_c_string)
        .unwrap_or(ptr::null_mut())
}

/// JSON bridge for `FocusRailOrder::order`.
/// Input JSON: `{"items":[...],"usage":{...},"now":1000.0}`.
///
/// # Safety
/// `input_json` must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ms_focus_rail_order_json(input_json: *const c_char) -> *mut c_char {
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct OrderReq {
        items: Vec<FocusRailCandidate>,
        usage: std::collections::HashMap<String, FocusUsageStat>,
        now: f64,
    }
    let Some(raw) = c_str_to_str(input_json) else {
        return ptr::null_mut();
    };
    let Ok(req) = serde_json::from_str::<OrderReq>(raw) else {
        return ptr::null_mut();
    };
    let res = FocusRailOrder::order(&req.items, &req.usage, req.now);
    serde_json::to_string(&res)
        .map(into_c_string)
        .unwrap_or(ptr::null_mut())
}

// ===========================================================================
// Round 2 C-ABI: Universal Capability Learning, Universal Quota & Marquee
// ===========================================================================

/// C-ABI representation of [`WindowCapabilities`].
/// Optional positive dimensions use `<= 0.0` (or `NaN`) to encode `None`.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct MsWindowCapabilities {
    pub resizable_w: u8,
    pub resizable_h: u8,
    pub converged: u8,
    pub access_denied: u8,
    pub consecutive_mismatches: u32,
    pub observation_count: u32,
    pub min_w: f64,
    pub min_h: f64,
    pub max_w: f64,
    pub max_h: f64,
    pub fixed_w: f64,
    pub fixed_h: f64,
    pub aspect_ratio: f64,
    pub grid_step_w: f64,
    pub grid_step_h: f64,
    pub grid_base_w: f64,
    pub grid_base_h: f64,
    pub settle_tolerance: f64,
}

/// C-ABI representation of [`ResizableHint`].
/// `resizable_w`/`resizable_h`: `-1` = unknown, `0` = false, `1` = true.
/// Optional positive bounds use `<= 0.0` (or `NaN`) to encode `None`.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct MsResizableHint {
    pub resizable_w: i8,
    pub resizable_h: i8,
    pub access_denied: u8,
    pub min_w: f64,
    pub min_h: f64,
    pub max_w: f64,
    pub max_h: f64,
}

#[inline]
fn ffi_opt_pos(v: f64) -> Option<f64> {
    if v.is_finite() && v > 0.0 {
        Some(v)
    } else {
        None
    }
}

#[inline]
fn ffi_opt_nonneg(v: f64) -> Option<f64> {
    if v.is_finite() && v >= 0.0 {
        Some(v)
    } else {
        None
    }
}

impl From<MsWindowCapabilities> for WindowCapabilities {
    fn from(c: MsWindowCapabilities) -> Self {
        let mut caps = WindowCapabilities::new();
        caps.resizable_w = c.resizable_w != 0;
        caps.resizable_h = c.resizable_h != 0;
        caps.converged = c.converged != 0;
        caps.access_denied = c.access_denied != 0;
        caps.consecutive_mismatches = c.consecutive_mismatches;
        caps.observation_count = c.observation_count;
        caps.min_w = ffi_opt_pos(c.min_w);
        caps.min_h = ffi_opt_pos(c.min_h);
        caps.max_w = ffi_opt_pos(c.max_w);
        caps.max_h = ffi_opt_pos(c.max_h);
        caps.fixed_w = ffi_opt_pos(c.fixed_w);
        caps.fixed_h = ffi_opt_pos(c.fixed_h);
        caps.aspect_ratio = ffi_opt_pos(c.aspect_ratio);
        caps.grid_step_w = ffi_opt_pos(c.grid_step_w);
        caps.grid_step_h = ffi_opt_pos(c.grid_step_h);
        caps.grid_base_w = ffi_opt_nonneg(c.grid_base_w);
        caps.grid_base_h = ffi_opt_nonneg(c.grid_base_h);
        caps.settle_tolerance = c.settle_tolerance;
        caps.sanitized()
    }
}

impl From<&WindowCapabilities> for MsWindowCapabilities {
    fn from(c: &WindowCapabilities) -> Self {
        Self {
            resizable_w: u8::from(c.resizable_w),
            resizable_h: u8::from(c.resizable_h),
            converged: u8::from(c.converged),
            access_denied: u8::from(c.access_denied),
            consecutive_mismatches: c.consecutive_mismatches,
            observation_count: c.observation_count,
            min_w: c.min_w.unwrap_or(0.0),
            min_h: c.min_h.unwrap_or(0.0),
            max_w: c.max_w.unwrap_or(0.0),
            max_h: c.max_h.unwrap_or(0.0),
            fixed_w: c.fixed_w.unwrap_or(0.0),
            fixed_h: c.fixed_h.unwrap_or(0.0),
            aspect_ratio: c.aspect_ratio.unwrap_or(0.0),
            grid_step_w: c.grid_step_w.unwrap_or(0.0),
            grid_step_h: c.grid_step_h.unwrap_or(0.0),
            grid_base_w: c.grid_base_w.unwrap_or(-1.0),
            grid_base_h: c.grid_base_h.unwrap_or(-1.0),
            settle_tolerance: c.settle_tolerance,
        }
    }
}

impl From<MsResizableHint> for ResizableHint {
    fn from(h: MsResizableHint) -> Self {
        Self {
            resizable_w: if h.resizable_w < 0 {
                None
            } else {
                Some(h.resizable_w != 0)
            },
            resizable_h: if h.resizable_h < 0 {
                None
            } else {
                Some(h.resizable_h != 0)
            },
            min_w: ffi_opt_pos(h.min_w),
            min_h: ffi_opt_pos(h.min_h),
            max_w: ffi_opt_pos(h.max_w),
            max_h: ffi_opt_pos(h.max_h),
            access_denied: h.access_denied != 0,
        }
    }
}

/// Returns default unconstrained [`MsWindowCapabilities`].
#[no_mangle]
pub extern "C" fn ms_capability_default() -> MsWindowCapabilities {
    MsWindowCapabilities::from(&WindowCapabilities::new())
}

/// Adaptively fits and centers a window inside `slot` honoring `caps` (`INV-036`).
/// If `caps` is NULL, assumes unconstrained resizable capabilities.
///
/// # Safety
/// `caps` must be either NULL or point to a valid [`MsWindowCapabilities`].
#[no_mangle]
pub unsafe extern "C" fn ms_capability_fit_in_slot(
    slot: MsRect,
    caps: *const MsWindowCapabilities,
) -> MsRect {
    let rust_caps = if caps.is_null() {
        WindowCapabilities::new()
    } else {
        WindowCapabilities::from(*caps)
    };
    fit_window_in_slot(slot.into(), &rust_caps).into()
}

/// Updates `caps` in-place from a `(requested, actual, hint)` frame observation (`INV-037`).
/// Returns `0` = Settled, `1` = Updated, `2` = ConvergedByBound, `-1` = NULL `caps`.
///
/// # Safety
/// `caps` must be either NULL or a valid writable pointer to [`MsWindowCapabilities`].
#[no_mangle]
pub unsafe extern "C" fn ms_capability_observe_frame(
    caps: *mut MsWindowCapabilities,
    requested: MsRect,
    actual: MsRect,
    hint: MsResizableHint,
) -> i32 {
    if caps.is_null() {
        return -1;
    }
    let mut rust_caps = WindowCapabilities::from(*caps);
    let outcome = observe_actual_frame(&mut rust_caps, requested.into(), actual.into(), hint.into());
    *caps = MsWindowCapabilities::from(&rust_caps);
    match outcome {
        FrameObservationOutcome::Settled => 0,
        FrameObservationOutcome::Updated => 1,
        FrameObservationOutcome::ConvergedByBound => 2,
    }
}

/// Universal stranger-app window role classifier (`INV-038`).
/// Returns `0` = Main, `1` = Sheet, `2` = Popup, `3` = Utility.
#[no_mangle]
pub extern "C" fn ms_capability_classify_role(
    is_main_candidate: u8,
    has_owner: u8,
    is_dialog_or_floating: u8,
    is_sheet: u8,
    rect: MsRect,
    has_parent: u8,
    parent_rect: MsRect,
) -> i32 {
    let parent = if has_parent != 0 {
        Some(parent_rect.into())
    } else {
        None
    };
    match classify_window_role(
        is_main_candidate != 0,
        has_owner != 0,
        is_dialog_or_floating != 0,
        is_sheet != 0,
        rect.into(),
        parent,
    ) {
        WindowRole::Main => 0,
        WindowRole::Sheet => 1,
        WindowRole::Popup => 2,
        WindowRole::Utility => 3,
    }
}

/// JSON bridge for `plan_adaptive_columns`.
/// Input: `{"stageSlot":{...},"caps":[...],"desiredCols":3,"minColumnWidth":240.0}`.
/// Caller frees returned string via `ms_string_free`.
///
/// # Safety
/// `input_json` must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ms_capability_plan_columns_json(input_json: *const c_char) -> *mut c_char {
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct PlanReq {
        stage_slot: Rect,
        caps: Vec<WindowCapabilities>,
        desired_cols: usize,
        #[serde(default = "default_min_col_w")]
        min_column_width: f64,
    }
    fn default_min_col_w() -> f64 {
        StageLayout::MIN_RIBBON_COLUMN_WIDTH
    }
    let Some(raw) = c_str_to_str(input_json) else {
        return ptr::null_mut();
    };
    let Ok(req) = serde_json::from_str::<PlanReq>(raw) else {
        return ptr::null_mut();
    };
    let plan = plan_adaptive_columns(req.stage_slot, &req.caps, req.desired_cols, req.min_column_width);
    serde_json::to_string(&plan)
        .map(into_c_string)
        .unwrap_or(ptr::null_mut())
}

/// JSON bridge for `LocalQuotaParser::parse_universal_quota_json` (`INV-039`).
/// Returns normalized `{"accounts":[...],"speeds":[...]}`. Caller frees via `ms_string_free`.
///
/// # Safety
/// `data` must point to `len` readable bytes; `file_name` must be a NUL-terminated UTF-8 string (or NULL).
#[no_mangle]
pub unsafe extern "C" fn ms_quota_parse_universal_json(
    data: *const u8,
    len: usize,
    fallback_updated_at: f64,
    file_name: *const c_char,
) -> *mut c_char {
    if data.is_null() || len == 0 {
        return into_c_string("{\"accounts\":[],\"speeds\":[]}".to_string());
    }
    let bytes = slice::from_raw_parts(data, len);
    let fname = c_str_to_str(file_name).unwrap_or("custom.json");
    let fb = fallback_updated_at.is_finite().then_some(fallback_updated_at);
    let bundle = LocalQuotaParser::parse_universal_quota_json(bytes, fb, fname);
    serde_json::to_string(&bundle)
        .map(into_c_string)
        .unwrap_or(ptr::null_mut())
}

/// JSON bridge for `QuotaMatcher::match_entity_to_quota` (`INV-039`).
/// Input: `{"bundleId":...,"processName":...,"appName":"...","windowTitle":...,"boundProvider":...,"accounts":[...]}`.
/// Returns matched `QuotaAccountInfo[]` JSON. Caller frees via `ms_string_free`.
///
/// # Safety
/// `input_json` must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ms_quota_match_entity_json(input_json: *const c_char) -> *mut c_char {
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct MatchReq {
        #[serde(default)]
        bundle_id: Option<String>,
        #[serde(default)]
        process_name: Option<String>,
        #[serde(default)]
        app_name: String,
        #[serde(default)]
        window_title: Option<String>,
        #[serde(default)]
        bound_provider: Option<String>,
        #[serde(default)]
        accounts: Vec<QuotaAccountInfo>,
    }
    let Some(raw) = c_str_to_str(input_json) else {
        return ptr::null_mut();
    };
    let Ok(req) = serde_json::from_str::<MatchReq>(raw) else {
        return ptr::null_mut();
    };
    let query = QuotaEntityQuery {
        bundle_id: req.bundle_id.as_deref(),
        process_name: req.process_name.as_deref(),
        app_name: &req.app_name,
        window_title: req.window_title.as_deref(),
        bound_provider: req.bound_provider.as_deref(),
    };
    let matched: Vec<&QuotaAccountInfo> = QuotaMatcher::match_entity_to_quota(&query, &req.accounts);
    serde_json::to_string(&matched)
        .map(into_c_string)
        .unwrap_or(ptr::null_mut())
}

/// C-ABI marquee layout & scroll frame geometry (`INV-040`).
#[repr(C)]
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct MsMarqueeFrame {
    pub should_scroll: u8,
    pub cycle_width: f64,
    pub primary_offset: f64,
    pub primary_x: f64,
    pub secondary_x: f64,
    pub repeat_count: u32,
}

impl From<MarqueeFrame> for MsMarqueeFrame {
    fn from(f: MarqueeFrame) -> Self {
        Self {
            should_scroll: u8::from(f.should_scroll),
            cycle_width: f.cycle_width,
            primary_offset: f.primary_offset,
            primary_x: f.primary_x,
            secondary_x: f.secondary_x,
            repeat_count: f.repeat_count as u32,
        }
    }
}

impl From<MsMarqueeFrame> for MarqueeFrame {
    fn from(f: MsMarqueeFrame) -> Self {
        Self {
            should_scroll: f.should_scroll != 0,
            cycle_width: f.cycle_width,
            primary_offset: f.primary_offset,
            primary_x: f.primary_x,
            secondary_x: f.secondary_x,
            repeat_count: f.repeat_count as usize,
        }
    }
}

/// Computes seamless marquee frame geometry across `[640, 10000]` screen widths (`INV-040`).
#[no_mangle]
pub extern "C" fn ms_marquee_compute_frame(
    viewport_width: f64,
    content_width: f64,
    gap: f64,
    elapsed_seconds: f64,
    speed_px_per_sec: f64,
) -> MsMarqueeFrame {
    compute_marquee_frame(
        viewport_width,
        content_width,
        gap,
        elapsed_seconds,
        speed_px_per_sec,
    )
    .into()
}

/// Advances marquee scroll phase continuously without resetting to `x = 0` (`BUG-066`).
#[no_mangle]
pub extern "C" fn ms_marquee_advance_phase(
    prev_offset: f64,
    dt_seconds: f64,
    speed_px_per_sec: f64,
    new_cycle_width: f64,
) -> f64 {
    advance_marquee_phase(prev_offset, dt_seconds, speed_px_per_sec, new_cycle_width)
}

/// Maps visual tap coordinate `tap_x` into canonical track offset `[0, cycle_width)` (`f64::NAN` if invalid).
#[no_mangle]
pub extern "C" fn ms_marquee_hit_test_x(tap_x: f64, frame: MsMarqueeFrame) -> f64 {
    marquee_hit_test_x(tap_x, &frame.into()).unwrap_or(f64::NAN)
}

/// JSON bridge for `extract_title_activity` (`BUG-063`).
/// Pass `progress_pct = NaN` (or negative) when no explicit progress is known.
/// Returns JSON `ExtractedTitleActivity` or `"null"`. Caller frees via `ms_string_free`.
///
/// # Safety
/// Non-NULL string arguments must be valid NUL-terminated UTF-8 strings.
#[no_mangle]
pub unsafe extern "C" fn ms_feed_extract_title_json(
    prev_title: *const c_char,
    curr_title: *const c_char,
    badge_label: *const c_char,
    progress_pct: f64,
    is_busy: u8,
) -> *mut c_char {
    let Some(curr) = c_str_to_str(curr_title) else {
        return into_c_string("null".to_string());
    };
    let prev = c_str_to_str(prev_title);
    let badge = c_str_to_str(badge_label);
    let pct = if progress_pct.is_finite() && progress_pct >= 0.0 {
        Some(progress_pct)
    } else {
        None
    };
    let extracted = extract_title_activity(prev, curr, badge, pct, is_busy != 0);
    serde_json::to_string(&extracted)
        .map(into_c_string)
        .unwrap_or(ptr::null_mut())
}

/// JSON bridge for `UniversalActivityFeed` anti-spam + fair round-robin ticker scheduling (`INV-040`).
/// Input: `{"rounds":[[...signals...], ...], "now": 1000.0, "limit": 8, "maxEvents": 24, "maxPerEntity": 3, "coalesceWindowSecs": 30.0}`.
/// Returns JSON array of `UniversalFeedItem`. Caller frees via `ms_string_free`.
///
/// # Safety
/// `input_json` must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ms_feed_fair_ticker_json(input_json: *const c_char) -> *mut c_char {
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct FeedReq {
        #[serde(default)]
        rounds: Vec<Vec<UniversalAppSignal>>,
        #[serde(default)]
        signals: Vec<UniversalAppSignal>,
        #[serde(default)]
        now: f64,
        #[serde(default = "default_limit")]
        limit: usize,
        #[serde(default)]
        max_events: Option<usize>,
        #[serde(default)]
        max_per_entity: Option<usize>,
        #[serde(default)]
        coalesce_window_secs: Option<f64>,
    }
    fn default_limit() -> usize {
        8
    }
    let Some(raw) = c_str_to_str(input_json) else {
        return ptr::null_mut();
    };
    let Ok(req) = serde_json::from_str::<FeedReq>(raw) else {
        return ptr::null_mut();
    };
    let mut feed = UniversalActivityFeed::with_limits(
        req.max_events.unwrap_or(UniversalActivityFeed::DEFAULT_MAX_EVENTS),
        req.max_per_entity.unwrap_or(UniversalActivityFeed::DEFAULT_MAX_PER_ENTITY),
        req.coalesce_window_secs.unwrap_or(UniversalActivityFeed::DEFAULT_COALESCE_WINDOW),
    );
    let safe_now = if req.now.is_finite() { req.now } else { 0.0 };
    for (i, round) in req.rounds.iter().enumerate() {
        feed.ingest(round, safe_now + (i as f64));
    }
    let live_signals = if !req.signals.is_empty() {
        req.signals.as_slice()
    } else {
        req.rounds.last().map(Vec::as_slice).unwrap_or(&[])
    };
    let items = feed.ticker_items(live_signals, safe_now + (req.rounds.len() as f64), req.limit);
    serde_json::to_string(&items)
        .map(into_c_string)
        .unwrap_or(ptr::null_mut())
}

// ===========================================================================
// Round 3 C-ABI: 6pt Column Gutter, 4pt Drawer Gap, Right-Grouped 44pt Top Bar,
// Persistent CapabilityStore, Per-PID Wave Planner, Neighbor Pre-Warm & Auto-Adoption
// ===========================================================================

/// Returns the crisp inter-column visual gutter (`6.0pt`, `INV-045`, `INV-050`).
#[no_mangle]
pub extern "C" fn ms_layout_column_gap() -> f64 {
    StageLayout::COLUMN_GAP
}

/// Returns the crisp 1-col stage-to-drawer separation (`4.0pt`, `INV-045`).
#[no_mangle]
pub extern "C" fn ms_layout_drawer_gap() -> f64 {
    StageLayout::DRAWER_GAP
}

/// Endpoint-rounded logical-to-physical conversion preserving `>= floor(6 * scale)` physical gutter (`INV-050`).
#[no_mangle]
pub extern "C" fn ms_layout_logical_to_physical_rounded(
    rect: MsRect,
    origin_phys_x: f64,
    origin_phys_y: f64,
    scale_x: f64,
    scale_y: f64,
) -> MsRect {
    StageLayout::logical_to_physical_endpoint_rounded(
        rect.into(),
        origin_phys_x,
        origin_phys_y,
        scale_x,
        scale_y,
    )
    .into()
}

/// C-ABI representation of [`TopBarPartition`] (`INV-046`, `BUG-082`, Round 4).
#[repr(C)]
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct MsTopBarPartition {
    pub bounds: MsRect,
    pub left_info_x: f64,
    pub left_info_rect: MsRect,
    pub center_rect: MsRect,
    pub has_quota_rect: u8,
    pub quota_rect: MsRect,
    pub has_marquee_rect: u8,
    pub marquee_rect: MsRect,
    pub right_group_x: f64,
    pub right_group_width: f64,
    pub right_group_rect: MsRect,
    pub contextual_actions_rect: MsRect,
    pub utility_x: f64,
    pub utility_width: f64,
    pub utility_rect: MsRect,
    pub workspace_dock_rect: MsRect,
    pub utility_in_right_group: u8,
    pub is_compact: u8,
    /// `0` = Regular, `1` = Compact, `2` = UltraCompact.
    pub density: u8,
}

impl From<TopBarPartition> for MsTopBarPartition {
    fn from(p: TopBarPartition) -> Self {
        Self {
            bounds: p.bounds.into(),
            left_info_x: p.left_info_x,
            left_info_rect: p.left_info_rect.into(),
            center_rect: p.center_rect.into(),
            has_quota_rect: u8::from(p.quota_rect.is_some()),
            quota_rect: p.quota_rect.unwrap_or(Rect::ZERO).into(),
            has_marquee_rect: u8::from(p.marquee_rect.is_some()),
            marquee_rect: p.marquee_rect.unwrap_or(Rect::ZERO).into(),
            right_group_x: p.right_group_x,
            right_group_width: p.right_group_width,
            right_group_rect: p.right_group_rect.into(),
            contextual_actions_rect: p.contextual_actions_rect.into(),
            utility_x: p.utility_x,
            utility_width: p.utility_width,
            utility_rect: p.utility_rect.into(),
            workspace_dock_rect: p.workspace_dock_rect.into(),
            utility_in_right_group: u8::from(p.utility_in_right_group),
            is_compact: u8::from(p.is_compact),
            density: match p.density {
                TopBarDensity::Regular => 0,
                TopBarDensity::Compact => 1,
                TopBarDensity::UltraCompact => 2,
            },
        }
    }
}

/// Computes the right-grouped unified `44pt` top-bar partition (`INV-046`, `BUG-082`, Round 4).
#[no_mangle]
pub extern "C" fn ms_layout_top_bar_partition(
    bar_width: f64,
    show_quota: u8,
    show_marquee: u8,
    is_stage_mode: u8,
    has_multi_display: u8,
    quota_is_empty: u8,
) -> MsTopBarPartition {
    TopBarPartition::compute(
        bar_width,
        show_quota != 0,
        show_marquee != 0,
        is_stage_mode != 0,
        has_multi_display != 0,
        quota_is_empty != 0,
    )
    .into()
}

/// Returns the unified symmetric bottom ribbon bar height (`44.0pt`, Round 4).
#[no_mangle]
pub extern "C" fn ms_layout_ribbon_scroll_bar_height() -> f64 {
    StageLayout::RIBBON_SCROLL_BAR_HEIGHT
}

/// C-ABI representation of [`BottomRailPartition`] (Round 4 unified `44pt` bottom rail).
#[repr(C)]
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct MsBottomRailPartition {
    pub bounds: MsRect,
    pub total_width: f64,
    pub height: f64,
    pub pad_x: f64,
    pub item_spacing: f64,
    pub switcher_x: f64,
    pub switcher_width: f64,
    pub switcher_rect: MsRect,
    pub app_track_x: f64,
    pub app_track_width: f64,
    pub app_track_rect: MsRect,
    pub max_inline_dock_count: u32,
    pub dock_cluster_width: f64,
    pub show_slider_track: u8,
    pub slider_width: f64,
    pub show_return_front_button: u8,
    pub fixed_chrome_width: f64,
}

impl From<BottomRailPartition> for MsBottomRailPartition {
    fn from(p: BottomRailPartition) -> Self {
        Self {
            bounds: p.bounds.into(),
            total_width: p.total_width,
            height: p.height,
            pad_x: p.pad_x,
            item_spacing: p.item_spacing,
            switcher_x: p.switcher_x,
            switcher_width: p.switcher_width,
            switcher_rect: p.switcher_rect.into(),
            app_track_x: p.app_track_x,
            app_track_width: p.app_track_width,
            app_track_rect: p.app_track_rect.into(),
            max_inline_dock_count: p.max_inline_dock_count as u32,
            dock_cluster_width: p.dock_cluster_width,
            show_slider_track: u8::from(p.show_slider_track),
            slider_width: p.slider_width,
            show_return_front_button: u8::from(p.show_return_front_button),
            fixed_chrome_width: p.fixed_chrome_width,
        }
    }
}

/// Computes the widened monotonic `44pt` bottom-rail partition (Round 4).
#[no_mangle]
pub extern "C" fn ms_layout_bottom_rail_partition(
    total_width: f64,
    dock_enabled: u8,
    max_inline_dock_apps: usize,
    has_scroll_range: u8,
    has_return_front: u8,
) -> MsBottomRailPartition {
    BottomRailPartition::compute(
        total_width,
        dock_enabled != 0,
        max_inline_dock_apps,
        has_scroll_range != 0,
        has_return_front != 0,
    )
    .into()
}

/// Self-heals stale login/splash window capabilities against a replacement main window's live size (`BUG-101`).
///
/// # Safety
/// `caps` must be either NULL or a valid readable pointer to [`MsWindowCapabilities`].
#[no_mangle]
pub unsafe extern "C" fn ms_capability_reconcile_live_size(
    caps: *const MsWindowCapabilities,
    live_w: f64,
    live_h: f64,
) -> MsWindowCapabilities {
    let rust_caps = if caps.is_null() {
        WindowCapabilities::new()
    } else {
        WindowCapabilities::from(*caps)
    };
    let reconciled = rust_caps.reconciled_with_live_window_size(live_w, live_h);
    MsWindowCapabilities::from(&reconciled)
}

/// Pure pre-tiling window state preparation decision (`INV-048`).
/// Returns `0`=TileDirectly, `1`=UnminimizeAndTile, `2`=UnhideAndTile,
/// `3`=UnhideUnminimizeAndTile, `4`=UnmaximizeAndTile, `5`=SkipNativeFullscreen, `6`=SkipUtilityPalette.
#[no_mangle]
pub extern "C" fn ms_capability_window_prep_action(
    is_minimized: u8,
    is_hidden: u8,
    is_native_fullscreen: u8,
    is_utility_palette: u8,
    is_maximized: u8,
) -> i32 {
    let flags = WindowStateFlags {
        is_minimized: is_minimized != 0,
        is_hidden: is_hidden != 0,
        is_native_fullscreen: is_native_fullscreen != 0,
        is_utility_palette: is_utility_palette != 0,
        is_maximized: is_maximized != 0,
    };
    match flags.prep_action() {
        WindowPrepAction::TileDirectly => 0,
        WindowPrepAction::UnminimizeAndTile => 1,
        WindowPrepAction::UnhideAndTile => 2,
        WindowPrepAction::UnhideUnminimizeAndTile => 3,
        WindowPrepAction::UnmaximizeAndTile => 4,
        WindowPrepAction::SkipNativeFullscreen => 5,
        WindowPrepAction::SkipUtilityPalette => 6,
    }
}

/// JSON bridge for `TilingWavePlanner::plan_waves` (`INV-048`, `BUG-083`).
/// Input: `{"generation": 1, "ops": [...]}`. Returns `TilingWavePlan` JSON. Caller frees via `ms_string_free`.
///
/// # Safety
/// `input_json` must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ms_capability_plan_waves_json(input_json: *const c_char) -> *mut c_char {
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct WaveReq {
        #[serde(default)]
        generation: u64,
        #[serde(default)]
        ops: Vec<TilingOp>,
    }
    let Some(raw) = c_str_to_str(input_json) else {
        return ptr::null_mut();
    };
    let Ok(req) = serde_json::from_str::<WaveReq>(raw) else {
        return ptr::null_mut();
    };
    let plan = TilingWavePlanner::plan_waves(req.generation, &req.ops);
    serde_json::to_string(&plan)
        .map(into_c_string)
        .unwrap_or(ptr::null_mut())
}

/// JSON bridge for `neighbor_prewarm_ids`.
/// Input: `{"ordered": [...], "offset": 0, "visibleCols": 2}`. Returns JSON array of IDs. Caller frees via `ms_string_free`.
///
/// # Safety
/// `input_json` must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ms_capability_neighbor_prewarm_json(
    input_json: *const c_char,
) -> *mut c_char {
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct PrewarmReq {
        #[serde(default)]
        ordered: Vec<String>,
        #[serde(default)]
        offset: usize,
        #[serde(default = "default_vis_cols")]
        visible_cols: usize,
    }
    fn default_vis_cols() -> usize {
        1
    }
    let Some(raw) = c_str_to_str(input_json) else {
        return ptr::null_mut();
    };
    let Ok(req) = serde_json::from_str::<PrewarmReq>(raw) else {
        return ptr::null_mut();
    };
    let ids = neighbor_prewarm_ids(&req.ordered, req.offset, req.visible_cols);
    serde_json::to_string(&ids)
        .map(into_c_string)
        .unwrap_or(ptr::null_mut())
}

/// JSON bridge for `classify_foreground_activation` (`BUG-081`, `INV-051`).
/// Input: `ForegroundActivationInput` JSON. Returns `AdoptionDecision` JSON. Caller frees via `ms_string_free`.
///
/// # Safety
/// `input_json` must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ms_capability_classify_foreground_json(
    input_json: *const c_char,
) -> *mut c_char {
    let Some(raw) = c_str_to_str(input_json) else {
        return ptr::null_mut();
    };
    let Ok(req) = serde_json::from_str::<ForegroundActivationInput>(raw) else {
        return ptr::null_mut();
    };
    let decision = classify_foreground_activation(&req);
    serde_json::to_string(&decision)
        .map(into_c_string)
        .unwrap_or(ptr::null_mut())
}

/// Loads and strictly sanitizes a persisted JSON [`CapabilityStore`] (`INV-047`), returning
/// canonical clean UTF-8 JSON bytes (rejects NaN/Inf/negative/expired/corrupt records cleanly).
/// Caller frees via `ms_string_free`.
///
/// # Safety
/// `data` must point to `len` readable bytes (or NULL with `len == 0`).
#[no_mangle]
pub unsafe extern "C" fn ms_capability_store_sanitize_json(
    data: *const u8,
    len: usize,
    now: f64,
    ttl_seconds: f64,
    max_entries: usize,
) -> *mut c_char {
    let bytes = if data.is_null() || len == 0 {
        &[][..]
    } else {
        slice::from_raw_parts(data, len)
    };
    let store = CapabilityStore::from_json_bytes_with_config(bytes, now, ttl_seconds, max_entries);
    match store.to_json_bytes().ok().and_then(|v| String::from_utf8(v).ok()) {
        Some(s) => into_c_string(s),
        None => ptr::null_mut(),
    }
}

// ===========================================================================
// Round 5 C-ABI: 5-Class Smart Window Classifier, Media Lightbox Clamping,
// Z-Order Hosted Lightbox Protection & In-Memory NotificationInbox
// ===========================================================================

/// Gently clamps a media lightbox rect into `safe_rect` without distorting aspect ratio or
/// upscaling (`BUG-112`, `INV-061`).
#[no_mangle]
pub extern "C" fn ms_layout_clamp_media_lightbox(rect: MsRect, safe_rect: MsRect) -> MsRect {
    StageLayout::clamp_media_lightbox_rect(rect.into(), safe_rect.into()).into()
}

#[inline]
fn window_class_to_c_code(class: WindowClass) -> i32 {
    match class {
        WindowClass::AdaptiveMain => 0,
        WindowClass::FixedConstraintMain => 1,
        WindowClass::MediaLightbox => 2,
        WindowClass::TransientMenuOrPopover => 3,
        WindowClass::SystemOverlayOrNotification => 4,
    }
}

/// O(1) Pre-AX window filter JSON bridge (`BUG-113`, `INV-062`).
/// Returns `0..4` matching `WindowClass`, `-1` for ambiguous (`None`), or `-2` on invalid input.
///
/// # Safety
/// `input_json` must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ms_capability_pre_classify_json(input_json: *const c_char) -> i32 {
    let Some(raw) = c_str_to_str(input_json) else {
        return -2;
    };
    let Ok(req) = serde_json::from_str::<PreClassifyInput>(raw) else {
        return -2;
    };
    match pre_classify_window(&req) {
        Some(class) => window_class_to_c_code(class),
        None => -1,
    }
}

/// Complete 5-class smart window classifier JSON bridge (`INV-060`, `BUG-111..115`).
/// Returns `0`=AdaptiveMain, `1`=FixedConstraintMain, `2`=MediaLightbox,
/// `3`=TransientMenuOrPopover, `4`=SystemOverlayOrNotification, or `-1` on invalid input.
///
/// # Safety
/// `input_json` must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ms_capability_classify_class_json(input_json: *const c_char) -> i32 {
    let Some(raw) = c_str_to_str(input_json) else {
        return -1;
    };
    let Ok(req) = serde_json::from_str::<WindowClassInput>(raw) else {
        return -1;
    };
    window_class_to_c_code(classify_window_class(&req))
}

/// JSON bridge for `compute_backdrop_z_order_action` with `isHostedLightbox` support (`BUG-114`, `INV-063`).
/// Input: `{"stack":[...],"backdropWindowId":100,"targetWindowIds":[1,2],"stageBounds":{...}}`.
/// Caller frees returned JSON string via `ms_string_free`.
///
/// # Safety
/// `input_json` must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ms_capability_backdrop_z_order_json(
    input_json: *const c_char,
) -> *mut c_char {
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct ZOrderReq {
        #[serde(default)]
        stack: Vec<ZOrderWindowEntry>,
        #[serde(default)]
        backdrop_window_id: u64,
        #[serde(default)]
        target_window_ids: Vec<u64>,
        #[serde(default)]
        stage_bounds: Option<Rect>,
    }
    let Some(raw) = c_str_to_str(input_json) else {
        return ptr::null_mut();
    };
    let Ok(req) = serde_json::from_str::<ZOrderReq>(raw) else {
        return ptr::null_mut();
    };
    let action = compute_backdrop_z_order_action(
        &req.stack,
        req.backdrop_window_id,
        &req.target_window_ids,
        req.stage_bounds,
    );
    serde_json::to_string(&action)
        .map(into_c_string)
        .unwrap_or(ptr::null_mut())
}

/// JSON bridge for pure in-memory `NotificationInbox` batch ingestion (`BUG-116`, `INV-064`).
/// Input: `{"items":[...],"now":1000.0,"dedupWindowSecs":5.0,"baselineUuids":[...]}`.
/// Returns `{"items":[...],"unreadCount":N}`. Caller frees via `ms_string_free`.
///
/// # Safety
/// `input_json` must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ms_feed_notification_inbox_ingest_json(
    input_json: *const c_char,
) -> *mut c_char {
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct InboxReq {
        #[serde(default)]
        items: Vec<SystemNotificationItem>,
        #[serde(default)]
        now: f64,
        #[serde(default)]
        dedup_window_secs: Option<f64>,
        #[serde(default)]
        baseline_uuids: Vec<String>,
    }
    #[derive(serde::Serialize)]
    #[serde(rename_all = "camelCase")]
    struct InboxResp {
        items: Vec<SystemNotificationItem>,
        unread_count: usize,
    }
    let Some(raw) = c_str_to_str(input_json) else {
        return ptr::null_mut();
    };
    let Ok(req) = serde_json::from_str::<InboxReq>(raw) else {
        return ptr::null_mut();
    };
    let mut inbox = NotificationInbox::with_dedup_window(
        req.dedup_window_secs
            .unwrap_or(NotificationInbox::DEFAULT_DEDUP_WINDOW_SECS),
    );
    inbox.seed_baseline_uuids(&req.baseline_uuids);
    for item in req.items {
        let _ = inbox.ingest(item, req.now);
    }
    let resp = InboxResp {
        items: inbox.items().to_vec(),
        unread_count: inbox.unread_count(),
    };
    serde_json::to_string(&resp)
        .map(into_c_string)
        .unwrap_or(ptr::null_mut())
}

// ===========================================================================
// Round 6 C-ABI: Zero-Flicker Monotonic Backdrop Policy, Panel Fade Guard,
// Same-PID New-Window Shield & Single-Cycle Snapshot Cache Validity
// ===========================================================================

/// C-ABI representation of [`BackdropTransitionAction`] (`BUG-119`, `BUG-120`, `INV-066`).
/// `kind`: `0` = KeepCurrent, `1` = AnchorBelowWindow, `2` = OrderBackSafely, `3` = DeferUntilTargetsRaised.
#[repr(C)]
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct MsBackdropTransitionAction {
    pub kind: i32,
    pub window_id: u64,
}

impl From<BackdropTransitionAction> for MsBackdropTransitionAction {
    fn from(action: BackdropTransitionAction) -> Self {
        match action {
            BackdropTransitionAction::KeepCurrent => Self {
                kind: 0,
                window_id: 0,
            },
            BackdropTransitionAction::AnchorBelowWindow(wid) => Self {
                kind: 1,
                window_id: wid,
            },
            BackdropTransitionAction::OrderBackSafely => Self {
                kind: 2,
                window_id: 0,
            },
            BackdropTransitionAction::DeferUntilTargetsRaised => Self {
                kind: 3,
                window_id: 0,
            },
        }
    }
}

/// Evaluates [`MonotonicBackdropPolicy::decide`] without ever emitting a pre-raise hoist (`INV-066`).
#[no_mangle]
#[allow(clippy::too_many_arguments)]
pub extern "C" fn ms_layout_monotonic_backdrop_action(
    stage_active: u8,
    has_surviving_targets: u8,
    has_pending_adopted_targets: u8,
    targets_raised: u8,
    lowest_visible_anchor_wid: u64,
    current_anchor_wid: u64,
    backdrop_currently_visible: u8,
    backdrop_above_any_target: u8,
    has_foreign_above_backdrop: u8,
) -> MsBackdropTransitionAction {
    let ctx = BackdropTransitionContext {
        stage_active: stage_active != 0,
        has_surviving_targets: has_surviving_targets != 0,
        has_pending_adopted_targets: has_pending_adopted_targets != 0,
        targets_raised: targets_raised != 0,
        lowest_visible_anchor_wid: (lowest_visible_anchor_wid != 0)
            .then_some(lowest_visible_anchor_wid),
        current_anchor_wid: (current_anchor_wid != 0).then_some(current_anchor_wid),
        backdrop_currently_visible: backdrop_currently_visible != 0,
        backdrop_above_any_target: backdrop_above_any_target != 0,
        has_foreign_above_backdrop: has_foreign_above_backdrop != 0,
    };
    MonotonicBackdropPolicy::decide(&ctx).into()
}

/// Stateless generation guard for [`PanelFadeGuard::can_hide`] (`BUG-123`, `INV-067`).
/// Returns `1` iff `fade_gen >= show_gen`, `0` whenever `fade_gen < show_gen`.
#[no_mangle]
pub extern "C" fn ms_layout_panel_fade_can_hide(fade_gen: u64, show_gen: u64) -> u8 {
    u8::from(PanelFadeGuard::can_hide(fade_gen, show_gen))
}

#[inline]
fn window_class_from_c_code(code: i32) -> Option<WindowClass> {
    match code {
        0 => Some(WindowClass::AdaptiveMain),
        1 => Some(WindowClass::FixedConstraintMain),
        2 => Some(WindowClass::MediaLightbox),
        3 => Some(WindowClass::TransientMenuOrPopover),
        4 => Some(WindowClass::SystemOverlayOrNotification),
        _ => None,
    }
}

/// Detects an untracked same-PID new main window (`Cmd+N` / `Ctrl+N`, `BUG-121`, `INV-069`).
///
/// # Safety
/// Pointer/length pairs must be valid readable slices when lengths are non-zero.
#[no_mangle]
pub unsafe extern "C" fn ms_capability_is_untracked_same_pid_new_window(
    foreground_wid: u64,
    foreground_pid: u32,
    visible_tiled_wids: *const u64,
    visible_tiled_wids_len: usize,
    visible_tiled_pids: *const u32,
    visible_tiled_pids_len: usize,
    window_class_code: i32,
) -> u8 {
    let Some(wc) = window_class_from_c_code(window_class_code) else {
        return 0;
    };
    let wids = if visible_tiled_wids.is_null() || visible_tiled_wids_len == 0 {
        &[][..]
    } else {
        slice::from_raw_parts(visible_tiled_wids, visible_tiled_wids_len)
    };
    let pids = if visible_tiled_pids.is_null() || visible_tiled_pids_len == 0 {
        &[][..]
    } else {
        slice::from_raw_parts(visible_tiled_pids, visible_tiled_pids_len)
    };
    u8::from(is_untracked_same_pid_new_window(
        foreground_wid,
        foreground_pid,
        wids,
        pids,
        wc,
    ))
}

/// Stateless TTL & clock-rollback validity check for [`SnapshotCachePolicy`] (`BUG-127`, `INV-072`).
#[no_mangle]
pub extern "C" fn ms_capability_snapshot_cache_is_valid(
    cached_at: f64,
    now: f64,
    ttl_secs: f64,
) -> u8 {
    u8::from(SnapshotCachePolicy::is_timestamp_valid(
        cached_at, now, ttl_secs,
    ))
}
