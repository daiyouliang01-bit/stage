//! Click-through DWM previews for user-initiated changes to a multi-pane stage.
use std::ptr::{null, null_mut};
use std::time::Instant;
use macstage_core::model::Rect;
use windows_sys::Win32::Foundation::{HWND, RECT};
use windows_sys::Win32::Graphics::Dwm::{
    DwmUpdateThumbnailProperties, DWM_THUMBNAIL_PROPERTIES, DWM_TNP_OPACITY,
    DWM_TNP_RECTDESTINATION, DWM_TNP_VISIBLE,
};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DestroyWindow, SetLayeredWindowAttributes, SetWindowPos, HWND_TOPMOST,
    LWA_ALPHA, ShowWindow, SW_HIDE, SWP_NOACTIVATE, SWP_SHOWWINDOW,
    WS_EX_LAYERED, WS_EX_TRANSPARENT, WS_POPUP,
};
use super::chrome::{win32::to_wide, NON_ACTIVATING_PANEL_EX_STYLE};
use super::spatial::{DwmThumbnailBackend, Win32DwmThumbnailBackend};

struct Pane {
    source: u64,
    thumbnail: isize,
    from: Rect,
    shown: Rect,
    to: Rect,
    start_alpha: f64,
    alpha: f64,
    end_alpha: f64,
}

impl Drop for Pane {
    fn drop(&mut self) {
        Win32DwmThumbnailBackend.unregister(self.thumbnail);
    }
}

impl Pane {
    fn paint(&mut self, area: Rect, progress: f64) -> bool {
        let mix = |a, b| a + (b - a) * progress;
        self.shown = Rect::new(mix(self.from.x, self.to.x), mix(self.from.y, self.to.y),
            mix(self.from.width, self.to.width), mix(self.from.height, self.to.height));
        self.alpha = mix(self.start_alpha, self.end_alpha);
        let r = self.shown;
        let dest = RECT {
            left: (r.x - area.x).round() as i32, top: (r.y - area.y).round() as i32,
            right: (r.max_x() - area.x).round() as i32, bottom: (r.max_y() - area.y).round() as i32,
        };
        let props = DWM_THUMBNAIL_PROPERTIES {
            dwFlags: DWM_TNP_VISIBLE | DWM_TNP_OPACITY | DWM_TNP_RECTDESTINATION,
            rcDestination: dest, opacity: self.alpha.round() as u8, fVisible: 1,
            rcSource: RECT { left: 0, top: 0, right: 0, bottom: 0 }, fSourceClientAreaOnly: 0,
        };
        unsafe { DwmUpdateThumbnailProperties(self.thumbnail, &props) >= 0 }
    }
}

pub(super) struct PaneTransition {
    hwnd: HWND,
    area: Rect,
    panes: Vec<Pane>,
    previous: Vec<(u64, Rect)>,
    started: Option<Instant>,
    single: bool,
}

impl PaneTransition {
    pub(super) fn clear(&mut self) {
        if !self.panes.is_empty() { unsafe { ShowWindow(self.hwnd, SW_HIDE); } }
        self.panes.clear();
        self.previous.clear();
        self.started = None;
    }

    fn add(&mut self, source: u64, r: Rect, alpha: f64) -> Option<()> {
        let thumbnail = Win32DwmThumbnailBackend.register(self.hwnd as usize as u64, source)?;
        self.panes.push(Pane { source, thumbnail, from: r, shown: r, to: r,
            start_alpha: alpha, alpha, end_alpha: alpha });
        self.panes.last_mut()?.paint(self.area, 0.0).then_some(())
    }

    pub(super) fn create() -> Option<Self> {
        let class = to_wide("STATIC");
        let title = to_wide("Stage Pane Transition");
        let hwnd = unsafe { CreateWindowExW(
            NON_ACTIVATING_PANEL_EX_STYLE | WS_EX_LAYERED | WS_EX_TRANSPARENT,
            class.as_ptr(), title.as_ptr(), WS_POPUP | 4, // SS_BLACKRECT
            0, 0, 1, 1,
            null_mut(), null_mut(), GetModuleHandleW(null()), null(),
        ) };
        if hwnd.is_null() { return None; }
        Some(Self { hwnd, area: Rect::ZERO, panes: Vec::new(), previous: Vec::new(), started: None, single: false })
    }

    pub(super) fn begin(&mut self, area: Rect, previous: &[(u64, Rect)], single: bool) -> bool {
        if previous.is_empty() || area.is_empty() { self.clear(); return false; }
        let continuing = self.started.is_some() && self.area == area && self.single == single;
        if !continuing {
            self.clear();
            self.area = area;
            self.single = single;
            for &(source, rect) in previous {
                if self.add(source, rect, 255.0).is_none() { self.clear(); return false; }
            }
            unsafe {
                if SetLayeredWindowAttributes(self.hwnd, 0, 255, LWA_ALPHA) == 0
                    || SetWindowPos(self.hwnd, HWND_TOPMOST, area.x.round() as i32, area.y.round() as i32,
                        area.width.round() as i32, area.height.round() as i32, SWP_NOACTIVATE | SWP_SHOWWINDOW) == 0 {
                    self.clear();
                    return false;
                }
            }
        }
        self.previous.clear();
        self.previous.extend_from_slice(previous);
        true
    }

    pub(super) fn retarget(&mut self, targets: &[(u64, Rect)]) -> bool {
        if targets.is_empty() || targets == self.previous { return false; }
        if self.single {
            self.started.get_or_insert_with(Instant::now);
            return true;
        }
        let lookup = |items: &[(u64, Rect)], id| items.iter().find(|(h, _)| *h == id).map(|(_, r)| *r);
        // Use a surviving pane's displacement to infer the direction of a ribbon step.
        // A pinned, stationary pane contributes zero and must not mask a moving pane.
        let slide = if targets.len() == self.previous.len() {
            self.previous.iter().filter_map(|(id, r)| lookup(targets, *id).map(|n| n.x - r.x))
                .max_by(|a,b| a.abs().total_cmp(&b.abs())).unwrap_or(0.0)
        } else { 0.0 };
        self.panes.retain(|p| lookup(targets, p.source).is_some() || lookup(&self.previous, p.source).is_some());
        for &(id, end) in targets {
            if !self.panes.iter().any(|p| p.source == id) {
                let start = if slide.abs() > 1.0 {
                    Rect { x: end.x - slide, ..end }
                } else {
                    Rect { width: end.width * 0.85, x: end.x + end.width * 0.075, ..end }
                };
                let alpha = if start.intersection(self.area).is_none() { 255.0 } else { 0.0 };
                if self.add(id, start, alpha).is_none() { return false; }
            }
        }
        for p in &mut self.panes {
            p.from = p.shown;
            p.start_alpha = p.alpha;
            if let Some(end) = lookup(targets, p.source) {
                p.to = end;
                p.end_alpha = 255.0;
            } else {
                let old = lookup(&self.previous, p.source).unwrap_or(p.from);
                p.to = Rect { x: old.x + slide, ..old };
                p.end_alpha = if p.to.intersection(self.area).is_none() { p.alpha } else { 0.0 };
            }
        }
        self.started = Some(Instant::now());
        true
    }

    pub(super) fn tick(&mut self) -> bool {
        let Some(start) = self.started else { return true };
        let t = start.elapsed().as_secs_f64() / if self.single { 0.12 } else { 0.18 };
        if t >= 1.0 { return false; }
        if self.single {
            return unsafe { SetLayeredWindowAttributes(self.hwnd, 0, ((1.0 - t) * 255.0).round() as u8, LWA_ALPHA) != 0 };
        }
        let progress = 1.0 - (1.0 - t).powi(3);
        self.panes.iter_mut().all(|p| p.paint(self.area, progress))
    }
}

impl Drop for PaneTransition {
    fn drop(&mut self) {
        self.panes.clear();
        unsafe { DestroyWindow(self.hwnd); }
    }
}
