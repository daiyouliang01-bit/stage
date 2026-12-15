//! Spatial Card Wall & zero-permission hardware live window thumbnails via `DwmRegisterThumbnail`.
//!
//! Computes balanced responsive card grids, aspect-preserving ROI/letterbox destination rectangles,
//! and manages DWM thumbnail handles (`HTHUMBNAIL`) without requiring any screen-recording or
//! elevation permissions on Windows 10/11.

use std::collections::HashMap;
use std::fs;
use std::io::{self, Write};
use std::path::Path;

use macstage_core::model::{CropRoi, Point, Rect, Size, StageEntity};
use serde::{Deserialize, Serialize};

use crate::platform::windows::RawHwnd;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SpatialWindow {
    pub hwnd: RawHwnd,
    pub pid: u32,
}

/// A positioned card in the Spatial Card Wall.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SpatialCardLayout {
    pub entity_id: String,
    pub title: String,
    pub subtitle: String,
    pub source_hwnd: Option<RawHwnd>,
    #[serde(default)]
    pub source_pid: u32,
    pub app_path: Option<String>,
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
    pub is_running: bool,
    pub unread_count: usize,
}

impl SpatialCardLayout {
    pub fn window(&self) -> Option<SpatialWindow> {
        let hwnd = self.source_hwnd.filter(|&hwnd| hwnd != 0)?;
        Some(SpatialWindow { hwnd, pid: self.source_pid })
    }

    pub fn offset_y(&mut self, delta: f64) {
        self.card_rect.y += delta;
        self.header_rect.y += delta;
        self.preview_rect.y += delta;
    }

    pub fn set_rect(&mut self, rect: Rect) {
        let header = self.header_rect.height;
        self.card_rect = rect;
        self.header_rect = Rect::new(rect.x, rect.y, rect.width, header);
        self.preview_rect = Rect::new(rect.x + 6.0, rect.y + header + 2.0,
            (rect.width - 12.0).max(1.0), (rect.height - header - 8.0).max(1.0));
    }

    pub fn resize_handle(&self) -> Rect {
        Rect::new(self.card_rect.max_x() - 18.0, self.card_rect.max_y() - 18.0, 18.0, 18.0)
    }
}

/// Per-window canvas coordinates stored in logical pixels, in back-to-front drawing order.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SpatialLayoutMemory {
    pub manual: bool,
    pub cards: Vec<(String, Rect)>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub ribbon_order: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub pane_widths: Vec<(String, f64)>,
}

impl SpatialLayoutMemory {
    pub fn load(path: &Path) -> Self {
        let mut state = fs::read(path).ok().filter(|bytes| bytes.len() <= 512 * 1024)
            .and_then(|bytes| serde_json::from_slice::<Self>(&bytes).ok()).unwrap_or_default();
        state.cards.retain(|(id, r)| !id.is_empty() && !r.is_empty());
        state.cards.truncate(512);
        state.ribbon_order.retain(|id| !id.is_empty());
        state.ribbon_order.truncate(512);
        state.pane_widths.retain(|(id, w)| !id.is_empty() && w.is_finite() && *w > 0.0);
        state.pane_widths.truncate(512);
        state
    }

    pub fn save(&self, path: &Path) -> io::Result<()> {
        if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
            fs::create_dir_all(parent)?;
        }
        let temporary = path.with_extension(format!("{}.tmp", std::process::id()));
        let result = (|| {
            let data = serde_json::to_vec(self).map_err(io::Error::other)?;
            let mut file = fs::File::create(&temporary)?;
            file.write_all(&data)?;
            file.sync_all()?;
            drop(file);
            fs::rename(&temporary, path)
        })();
        if result.is_err() {
            let _ = fs::remove_file(temporary);
        }
        result
    }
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
    layout_spatial_grid(content_rect, entities, selected_id, pinned_ids, scroll_y, cfg, |entity| {
        entity.window_bounds
    })
}

pub(crate) fn layout_spatial_grid(
    content_rect: Rect,
    entities: &[StageEntity],
    selected_id: Option<&str>,
    pinned_ids: &[String],
    scroll_y: f64,
    cfg: SpatialGridConfig,
    bounds: impl Fn(&StageEntity) -> Option<Rect>,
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
    let header_h = cfg.header_height.clamp(24.0, 56.0);
    let scroll = if scroll_y.is_finite() && scroll_y > 0.0 {
        scroll_y
    } else {
        0.0
    };

    let mut cards = Vec::with_capacity(entities.len());
    let mut column_y = vec![content_rect.min_y() + pad; cols];
    for ent in entities {
        let col = column_y.iter().enumerate().min_by(|a, b| a.1.total_cmp(b.1))
            .map_or(0, |(index, _)| index);
        let aspect = bounds(ent).filter(|rect| !rect.is_empty())
            .map_or(cfg.card_aspect_ratio, |rect| rect.width / rect.height);
        let preview_h = (card_w / aspect.clamp(0.95, 2.35)).floor().max(80.0);
        let card_h = header_h + preview_h + 10.0;
        let x = content_rect.min_x() + pad + (col as f64) * (card_w + gap);
        let y = column_y[col] - scroll;
        column_y[col] += card_h + gap;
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
            source_pid: ent.pid,
            app_path: ent.app_path.clone(),
            card_rect,
            header_rect,
            preview_rect,
            is_selected: selected_id == Some(ent.id.as_str()),
            is_pinned: pinned_ids.iter().any(|p| p == &ent.id),
            is_streaming: ent.is_streaming,
            is_running: ent.is_running,
            unread_count: ent.unread_count,
        });
    }
    cards
}

/// The indicator occupies the right padding, outside the card hit areas.
#[derive(Debug, Clone, Copy)]
pub struct SpatialScrollbar {
    pub track: Rect,
    pub thumb: Rect,
}

impl SpatialScrollbar {
    pub fn new(viewport: Rect, max_scroll: f64, scroll_y: f64) -> Option<Self> {
        if max_scroll <= 0.5 || viewport.height < 40.0 {
            return None;
        }
        let track = Rect::new(viewport.max_x() - 14.0, viewport.y + 6.0, 11.0, viewport.height - 12.0);
        let thumb_height = (track.height * viewport.height / (viewport.height + max_scroll))
            .clamp(24.0, track.height - 1.0);
        let thumb = Rect::new(track.x, track.y + (track.height - thumb_height) * (scroll_y / max_scroll),
            track.width, thumb_height);
        Some(Self { track, thumb })
    }

    pub fn fraction_at(self, y: f64, grab_offset: f64) -> i16 {
        let fraction = (y - grab_offset - self.track.y) / (self.track.height - self.thumb.height);
        (fraction.clamp(0.0, 1.0) * 1000.0).round() as i16
    }
}

/// Hit-tests a client-coordinate point against the Spatial Card Wall cards.
pub fn hit_test_card(cards: &[SpatialCardLayout], point: Point) -> Option<&SpatialCardLayout> {
    cards.iter().rev().find(|c| c.card_rect.contains_point(point))
}

/// Computed source crop + aspect-preserving destination rectangle for `DwmUpdateThumbnailProperties`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ThumbnailProjection {
    pub source_rect: Rect,
    pub dest_rect: Rect,
    pub opacity: u8,
    pub visible: bool,
}

impl ThumbnailProjection {
    /// Crop the matching source region when the viewport cuts through a preview.
    fn clipped_to(mut self, viewport: Rect) -> Self {
        let dest = self.dest_rect;
        let Some(clip) = viewport.intersection(dest).filter(|rect| !rect.is_empty()) else {
            self.visible = false;
            return self;
        };
        if self.visible && clip != dest {
            let source = self.source_rect;
            let x_scale = source.width / dest.width;
            let y_scale = source.height / dest.height;
            self.source_rect = Rect::new(
                source.x + (clip.x - dest.x) * x_scale,
                source.y + (clip.y - dest.y) * y_scale,
                clip.width * x_scale,
                clip.height * y_scale,
            );
            self.dest_rect = clip;
        }
        self
    }
}

// A single rectangular DWM destination cannot represent an L-shaped exposed area.
// Each piece keeps the scale and source coordinates of the original preview.
fn visible_previews(projection: ThumbnailProjection, higher: &[SpatialCardLayout]) -> Vec<ThumbnailProjection> {
    if !projection.visible || higher.is_empty() {
        return vec![projection];
    }
    let mut regions = vec![projection.dest_rect];
    for card in higher.iter().filter(|c| c.card_rect.overlaps_strictly(projection.dest_rect)) {
        let mut remaining = Vec::new();
        for rect in regions {
            if let Some(overlap) = rect.intersection(card.card_rect) {
                remaining.extend([
                    Rect::new(rect.x, rect.y, rect.width, overlap.y - rect.y),
                    Rect::new(rect.x, overlap.max_y(), rect.width, rect.max_y() - overlap.max_y()),
                    Rect::new(rect.x, overlap.y, overlap.x - rect.x, overlap.height),
                    Rect::new(overlap.max_x(), overlap.y, rect.max_x() - overlap.max_x(), overlap.height),
                ].into_iter().filter(|region| !region.is_empty()));
            } else {
                remaining.push(rect);
            }
        }
        if remaining.is_empty() {
            return vec![projection.clipped_to(Rect::ZERO)];
        }
        // Bound GPU registrations for pathological stacks of overlapping cards.
        if remaining.len() > 32 {
            remaining.sort_by(|a, b| (b.width * b.height).total_cmp(&(a.width * a.height)));
            remaining.truncate(32);
        }
        regions = remaining;
    }
    regions.into_iter().map(|region| projection.clipped_to(region)).collect()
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
            dwFlags: if proj.visible {
                DWM_TNP_RECTDESTINATION | DWM_TNP_RECTSOURCE | DWM_TNP_OPACITY
                    | DWM_TNP_VISIBLE | DWM_TNP_SOURCECLIENTAREAONLY
            } else {
                DWM_TNP_VISIBLE
            },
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
    /// One primary handle per source plus temporary pieces where cards overlap.
    active: HashMap<RawHwnd, Vec<isize>>,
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
    /// Keep live thumbnails only for previews that intersect the viewport.
    pub fn sync_cards(
        &mut self,
        cards: &[SpatialCardLayout],
        viewport_clip: Rect,
        roi_overrides: &HashMap<String, CropRoi>,
    ) -> usize {
        self.sync_cards_with_opacity(cards, viewport_clip, roi_overrides, 255)
    }

    pub fn sync_cards_with_opacity(
        &mut self,
        cards: &[SpatialCardLayout],
        viewport_clip: Rect,
        roi_overrides: &HashMap<String, CropRoi>,
        opacity: u8,
    ) -> usize {
        let wanted: HashMap<RawHwnd, (usize, &SpatialCardLayout, CropRoi)> = cards
            .iter()
            .enumerate()
            .filter_map(|(index, c)| {
                let hwnd = c.source_hwnd?;
                if hwnd == 0 || hwnd == self.dest_hwnd
                    || !viewport_clip.overlaps_strictly(c.preview_rect)
                {
                    return None;
                }
                let roi = roi_overrides
                    .get(&c.entity_id)
                    .copied()
                    .unwrap_or(CropRoi::FULL);
                Some((hwnd, (index, c, roi)))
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
            if let Some(handles) = self.active.remove(&src_hwnd) {
                for h in handles { self.backend.unregister(h); }
            }
        }

        let mut visible_count = 0usize;
        for (src_hwnd, (index, card, roi)) in wanted {
            let handles = self.active.entry(src_hwnd).or_default();
            if handles.is_empty() {
                let Some(h) = self.backend.register(self.dest_hwnd, src_hwnd) else {
                    self.active.remove(&src_hwnd);
                    continue;
                };
                handles.push(h);
            }
            let Some(src_size) = self.backend.query_source_size(handles[0]) else {
                for h in handles.drain(..) { self.backend.unregister(h); }
                self.active.remove(&src_hwnd);
                continue;
            };
            let pieces = visible_previews(
                compute_thumbnail_projection(src_size, roi, card.preview_rect, opacity)
                    .clipped_to(viewport_clip),
                &cards[index + 1..],
            );
            while handles.len() < pieces.len() {
                let Some(h) = self.backend.register(self.dest_hwnd, src_hwnd) else { break };
                handles.push(h);
            }
            let mut visible = false;
            for (&h, piece) in handles.iter().zip(&pieces) {
                visible |= self.backend.update_properties(h, *piece) && piece.visible;
            }
            if handles.len() > pieces.len() {
                for h in handles.drain(pieces.len()..) { self.backend.unregister(h); }
            }
            visible_count += usize::from(visible);
        }
        visible_count
    }

    /// Unregisters every active DWM thumbnail (called when switching out of Spatial mode or exiting).
    pub fn clear(&mut self) {
        for (_, handles) in self.active.drain() {
            for h in handles { self.backend.unregister(h); }
        }
    }
}

impl<B: DwmThumbnailBackend> Drop for DwmThumbnailManager<B> {
    fn drop(&mut self) {
        self.clear();
    }
}
