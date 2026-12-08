//! Spatial Card Wall & zero-permission hardware live window thumbnails via `DwmRegisterThumbnail`.
//!
//! Computes balanced responsive card grids, aspect-preserving ROI/letterbox destination rectangles,
//! and manages DWM thumbnail handles (`HTHUMBNAIL`) without requiring any screen-recording or
//! elevation permissions on Windows 10/11.

use std::collections::HashMap;

use macstage_core::model::{CropRoi, Point, Rect, Size, StageEntity};
use serde::{Deserialize, Serialize};

use crate::platform::windows::RawHwnd;

/// A positioned card in the Spatial Card Wall.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SpatialCardLayout {
    pub entity_id: String,
    pub title: String,
    pub subtitle: String,
    pub source_hwnd: Option<RawHwnd>,
    /// Outer card rectangle in host-window client physical pixels.
    pub card_rect: Rect,
    /// Header bar rectangle inside the card (title, badge, live status dot).
    pub header_rect: Rect,
    /// Inner thumbnail viewport rectangle inside the card.
    pub preview_rect: Rect,
    /// Whether this card is currently selected/highlighted.
    pub is_selected: bool,
    /// Whether this card is pinned to the Stage ribbon.
    pub is_pinned: bool,
    /// Whether this entity is an AI agent with live streaming activity.
    pub is_streaming: bool,
}

/// Pure grid parameters for the Spatial Card Wall.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct SpatialGridConfig {
    pub padding: f64,
    pub gap: f64,
    pub header_height: f64,
    pub min_card_width: f64,
    pub max_columns: usize,
    pub card_aspect_ratio: f64,
}

impl Default for SpatialGridConfig {
    fn default() -> Self {
        Self {
            padding: 18.0,
            gap: 14.0,
            header_height: 34.0,
            min_card_width: 300.0,
            max_columns: 4,
            card_aspect_ratio: 16.0 / 10.0,
        }
    }
}

/// Computes a non-overlapping responsive Spatial Card Wall layout inside `content_rect`
/// (typically the area below the top ambient marquee bar and above the bottom 40pt rail).
pub fn compute_spatial_grid(
    content_rect: Rect,
    entities: &[StageEntity],
    selected_id: Option<&str>,
    pinned_ids: &[String],
    scroll_y: f64,
    cfg: SpatialGridConfig,
) -> Vec<SpatialCardLayout> {
    if entities.is_empty() || content_rect.is_empty() {
        return Vec::new();
    }
    let pad = cfg.padding.max(0.0);
    let gap = cfg.gap.max(0.0);
    let avail_w = (content_rect.width - pad * 2.0).max(120.0);
    let max_cols = cfg.max_columns.max(1);
    let ideal_cols = (((avail_w + gap) / (cfg.min_card_width.max(120.0) + gap)).floor() as usize)
        .clamp(1, max_cols);
    let cols = ideal_cols.min(entities.len()).max(1);

    let card_w = ((avail_w - gap * ((cols - 1) as f64)) / (cols as f64))
        .floor()
        .max(120.0);
    let preview_h = (card_w / cfg.card_aspect_ratio.clamp(0.5, 3.0))
        .floor()
        .max(80.0);
    let header_h = cfg.header_height.clamp(24.0, 56.0);
    let card_h = header_h + preview_h + 10.0;
    let scroll = if scroll_y.is_finite() && scroll_y > 0.0 {
        scroll_y
    } else {
        0.0
    };

    let mut cards = Vec::with_capacity(entities.len());
    for (idx, ent) in entities.iter().enumerate() {
        let col = idx % cols;
        let row = idx / cols;
        let x = content_rect.min_x() + pad + (col as f64) * (card_w + gap);
        let y = content_rect.min_y() + pad + (row as f64) * (card_h + gap) - scroll;
        let card_rect = Rect::new(x, y, card_w, card_h);
        let header_rect = Rect::new(x, y, card_w, header_h);
        let preview_rect = Rect::new(
            x + 6.0,
            y + header_h + 2.0,
            (card_w - 12.0).max(1.0),
            (card_h - header_h - 8.0).max(1.0),
        );
        let subtitle = if !ent.window_title.is_empty() && ent.window_title != ent.name {
            ent.window_title.clone()
        } else {
            ent.mode_label.clone()
        };
        cards.push(SpatialCardLayout {
            entity_id: ent.id.clone(),
            title: ent.name.clone(),
            subtitle,
            source_hwnd: ent.window_id,
            card_rect,
            header_rect,
            preview_rect,
            is_selected: selected_id == Some(ent.id.as_str()),
            is_pinned: pinned_ids.iter().any(|p| p == &ent.id),
            is_streaming: ent.is_streaming,
        });
    }
    cards
}

/// Hit-tests a client-coordinate point against the Spatial Card Wall cards.
pub fn hit_test_card(cards: &[SpatialCardLayout], point: Point) -> Option<&SpatialCardLayout> {
    cards.iter().find(|c| c.card_rect.contains_point(point))
}

/// Computed source crop + aspect-preserving destination rectangle for `DwmUpdateThumbnailProperties`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ThumbnailProjection {
    pub source_rect: Rect,
    pub dest_rect: Rect,
    pub opacity: u8,
    pub visible: bool,
}

/// Computes an aspect-preserving letterboxed DWM thumbnail projection from `source_size`
/// cropped by normalized `CropRoi` into `preview_rect`.
///
/// Guarantees:
/// - `dest_rect` is strictly contained within `preview_rect`,
/// - `source_rect` is strictly contained within `[0, source_size.width] x [0, source_size.height]`,
/// - Zero division or NaN/Inf inputs never panic and degrade to `visible = false`.
pub fn compute_thumbnail_projection(
    source_size: Size,
    roi: CropRoi,
    preview_rect: Rect,
    opacity: u8,
) -> ThumbnailProjection {
    let preview = preview_rect.sanitized();
    if !source_size.is_finite()
        || source_size.width <= 1.0
        || source_size.height <= 1.0
        || preview.is_empty()
    {
        return ThumbnailProjection {
            source_rect: Rect::ZERO,
            dest_rect: Rect::ZERO,
            opacity,
            visible: false,
        };
    }

    let crop = roi.clamped();
    let src_x = (crop.x * source_size.width).floor().clamp(0.0, source_size.width - 1.0);
    let src_y = (crop.y * source_size.height).floor().clamp(0.0, source_size.height - 1.0);
    let src_w = (crop.width * source_size.width)
        .round()
        .clamp(1.0, source_size.width - src_x);
    let src_h = (crop.height * source_size.height)
        .round()
        .clamp(1.0, source_size.height - src_y);
    let source_rect = Rect::new(src_x, src_y, src_w, src_h);

    // Fit aspect ratio cleanly inside preview_rect.
    let scale = (preview.width / src_w).min(preview.height / src_h);
    let dst_w = (src_w * scale).floor().clamp(1.0, preview.width);
    let dst_h = (src_h * scale).floor().clamp(1.0, preview.height);
    let dst_x = preview.min_x() + ((preview.width - dst_w) * 0.5).floor();
    let dst_y = preview.min_y() + ((preview.height - dst_h) * 0.5).floor();

    ThumbnailProjection {
        source_rect,
        dest_rect: Rect::new(dst_x, dst_y, dst_w, dst_h),
        opacity,
        visible: true,
    }
}

/// Abstract backend for DWM live thumbnail operations (real `dwmapi.dll` on Windows,
/// deterministic recorder on host tests / `--self-test`).
pub trait DwmThumbnailBackend {
    fn register(&mut self, dest_hwnd: RawHwnd, src_hwnd: RawHwnd) -> Option<isize>;
    fn unregister(&mut self, handle: isize);
    fn query_source_size(&self, handle: isize) -> Option<Size>;
    fn update_properties(&mut self, handle: isize, proj: ThumbnailProjection) -> bool;
}

/// Real Windows DWM hardware live-thumbnail backend (`DwmRegisterThumbnail`,
/// `DwmQueryThumbnailSourceSize`, `DwmUpdateThumbnailProperties`, `DwmUnregisterThumbnail`).
#[cfg(windows)]
#[derive(Default)]
pub struct Win32DwmThumbnailBackend;

#[cfg(windows)]
impl DwmThumbnailBackend for Win32DwmThumbnailBackend {
    fn register(&mut self, dest_hwnd: RawHwnd, src_hwnd: RawHwnd) -> Option<isize> {
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::Graphics::Dwm::DwmRegisterThumbnail;
        if dest_hwnd == 0 || src_hwnd == 0 || dest_hwnd == src_hwnd {
            return None;
        }
        let mut handle: isize = 0;
        let hr = unsafe {
            DwmRegisterThumbnail(
                dest_hwnd as usize as HWND,
                src_hwnd as usize as HWND,
                &mut handle,
            )
        };
        if hr >= 0 && handle != 0 {
            Some(handle)
        } else {
            None
        }
    }

    fn unregister(&mut self, handle: isize) {
        use windows_sys::Win32::Graphics::Dwm::DwmUnregisterThumbnail;
        if handle != 0 {
            unsafe {
                let _ = DwmUnregisterThumbnail(handle);
            }
        }
    }

    fn query_source_size(&self, handle: isize) -> Option<Size> {
        use windows_sys::Win32::Foundation::SIZE;
        use windows_sys::Win32::Graphics::Dwm::DwmQueryThumbnailSourceSize;
        if handle == 0 {
            return None;
        }
        let mut sz = SIZE { cx: 0, cy: 0 };
        let hr = unsafe { DwmQueryThumbnailSourceSize(handle, &mut sz) };
        if hr >= 0 && sz.cx > 0 && sz.cy > 0 {
            Some(Size::new(sz.cx as f64, sz.cy as f64))
        } else {
            None
        }
    }

    fn update_properties(&mut self, handle: isize, proj: ThumbnailProjection) -> bool {
        use windows_sys::Win32::Foundation::RECT;
        use windows_sys::Win32::Graphics::Dwm::{
            DwmUpdateThumbnailProperties, DWM_THUMBNAIL_PROPERTIES, DWM_TNP_OPACITY,
            DWM_TNP_RECTDESTINATION, DWM_TNP_RECTSOURCE, DWM_TNP_SOURCECLIENTAREAONLY,
            DWM_TNP_VISIBLE,
        };
        if handle == 0 {
            return false;
        }
        let to_rect = |r: Rect| RECT {
            left: r.min_x().round() as i32,
            top: r.min_y().round() as i32,
            right: r.max_x().round() as i32,
            bottom: r.max_y().round() as i32,
        };
        let props = DWM_THUMBNAIL_PROPERTIES {
            dwFlags: DWM_TNP_RECTDESTINATION
                | DWM_TNP_RECTSOURCE
                | DWM_TNP_OPACITY
                | DWM_TNP_VISIBLE
                | DWM_TNP_SOURCECLIENTAREAONLY,
            rcDestination: to_rect(proj.dest_rect),
            rcSource: to_rect(proj.source_rect),
            opacity: proj.opacity,
            fVisible: if proj.visible { 1 } else { 0 },
            fSourceClientAreaOnly: 0,
        };
        unsafe { DwmUpdateThumbnailProperties(handle, &props) >= 0 }
    }
}

/// Manages active DWM hardware thumbnails for the Spatial Card Wall, diffing registrations
/// cleanly so surviving cards keep zero-flicker GPU streams while removed cards are unregistered.
pub struct DwmThumbnailManager<B: DwmThumbnailBackend> {
    backend: B,
    dest_hwnd: RawHwnd,
    /// Map `source_hwnd -> HTHUMBNAIL`.
    active: HashMap<RawHwnd, isize>,
}

impl<B: DwmThumbnailBackend> DwmThumbnailManager<B> {
    pub fn new(backend: B, dest_hwnd: RawHwnd) -> Self {
        Self {
            backend,
            dest_hwnd,
            active: HashMap::new(),
        }
    }

    pub fn backend(&self) -> &B {
        &self.backend
    }

    pub fn active_count(&self) -> usize {
        self.active.len()
    }

    /// Synchronizes hardware DWM thumbnails with the currently visible Spatial Card Wall cards.
    /// Cards scrolled outside `viewport_clip` are hidden cleanly without leaking handles.
    pub fn sync_cards(
        &mut self,
        cards: &[SpatialCardLayout],
        viewport_clip: Rect,
        roi_overrides: &HashMap<String, CropRoi>,
    ) -> usize {
        let wanted: HashMap<RawHwnd, (&SpatialCardLayout, CropRoi)> = cards
            .iter()
            .filter_map(|c| {
                let hwnd = c.source_hwnd?;
                if hwnd == 0 || hwnd == self.dest_hwnd {
                    return None;
                }
                let roi = roi_overrides
                    .get(&c.entity_id)
                    .copied()
                    .unwrap_or(CropRoi::FULL);
                Some((hwnd, (c, roi)))
            })
            .collect();

        // Unregister stale thumbnails for closed/removed windows.
        let stale: Vec<RawHwnd> = self
            .active
            .keys()
            .copied()
            .filter(|h| !wanted.contains_key(h))
            .collect();
        for src_hwnd in stale {
            if let Some(handle) = self.active.remove(&src_hwnd) {
                self.backend.unregister(handle);
            }
        }

        let mut visible_count = 0usize;
        for (src_hwnd, (card, roi)) in wanted {
            let handle = if let Some(&h) = self.active.get(&src_hwnd) {
                h
            } else if let Some(h) = self.backend.register(self.dest_hwnd, src_hwnd) {
                self.active.insert(src_hwnd, h);
                h
            } else {
                continue;
            };

            let clipped = viewport_clip.intersection(card.preview_rect);
            let is_onscreen = clipped
                .map(|r| r.width >= 24.0 && r.height >= 24.0)
                .unwrap_or(false);

            if !is_onscreen {
                let _ = self.backend.update_properties(
                    handle,
                    ThumbnailProjection {
                        source_rect: Rect::ZERO,
                        dest_rect: Rect::ZERO,
                        opacity: 0,
                        visible: false,
                    },
                );
                continue;
            }

            if let Some(src_size) = self.backend.query_source_size(handle) {
                let proj = compute_thumbnail_projection(src_size, roi, card.preview_rect, 255);
                if self.backend.update_properties(handle, proj) && proj.visible {
                    visible_count += 1;
                }
            }
        }
        visible_count
    }

    /// Unregisters every active DWM thumbnail (called when switching out of Spatial mode or exiting).
    pub fn clear(&mut self) {
        for (_, handle) in self.active.drain() {
            self.backend.unregister(handle);
        }
    }
}

impl<B: DwmThumbnailBackend> Drop for DwmThumbnailManager<B> {
    fn drop(&mut self) {
        self.clear();
    }
}
