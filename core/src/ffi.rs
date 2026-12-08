//! Zero-overhead, panic-free C-ABI (`extern "C"`) bindings for Swift, C/C++, and Windows callers.
//!
//! Every exported function catches invalid pointers, null inputs, non-finite numbers, and buffer
//! size bounds without panicking across the FFI boundary.

use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::ptr;
use std::slice;

use crate::layout::{DwmBorderInsets, StageLayout};
use crate::merger::{EntityMerger, MergeInput};
use crate::model::{Point, Rect};
use crate::quota::{LocalQuotaParser, QuotaParser};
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

/// Computes stage layout in AppKit coordinates (Y-up, bottom-left origin).
#[no_mangle]
pub extern "C" fn ms_layout_compute(visible: MsRect, has_right_drawer: u8) -> MsStageLayout {
    StageLayout::compute(visible.into(), has_right_drawer != 0).into()
}

/// Computes stage layout in Win32 / Quartz coordinates (Y-down, top-left origin).
#[no_mangle]
pub extern "C" fn ms_layout_compute_top_down(visible: MsRect, has_right_drawer: u8) -> MsStageLayout {
    StageLayout::compute_top_down(visible.into(), has_right_drawer != 0).into()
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
