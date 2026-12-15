//! Multi-monitor work-area discovery and virtual-desktop coordinate bridging.
//!
//! Discovers monitors via `EnumDisplayMonitors` + `GetMonitorInfoW(MONITORINFOEXW)` +
//! `GetDpiForMonitor` and converts monitor work areas cleanly to `macstage_core` types.

use macstage_core::layout::StageLayout;
use macstage_core::model::{DisplayDescriptor, Point, Rect};
use serde::{Deserialize, Serialize};

use super::dpi::DpiScale;

/// Discovered Windows display monitor with physical bounds, taskbar-free work area, and DPI.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct WinMonitor {
    /// Stable deterministic 32-bit display ID hashed from `device_name`.
    pub id: u32,
    /// Raw Win32 `HMONITOR` value.
    pub hmonitor: u64,
    /// Win32 GDI device name (e.g. `\\.\DISPLAY1`).
    pub device_name: String,
    /// Human-readable display label (e.g. `Display 1`).
    pub friendly_name: String,
    /// Full physical monitor rectangle (`rcMonitor`) in virtual-desktop pixels (top-left Y-down).
    pub physical_bounds: Rect,
    /// Taskbar-excluded physical work area (`rcWork`) in virtual-desktop pixels (top-left Y-down).
    pub work_area: Rect,
    /// Per-Monitor V2 effective DPI scale.
    pub dpi: DpiScale,
    /// True if this is the Windows primary monitor (`MONITORINFOF_PRIMARY`).
    pub is_primary: bool,
}

impl WinMonitor {
    /// Constructs a simulated monitor (for unit/property tests and `--self-test`).
    pub fn simulated(
        device_name: impl Into<String>,
        physical_bounds: Rect,
        taskbar_bottom_px: f64,
        dpi_percent: u32,
        is_primary: bool,
    ) -> Self {
        let device_name = device_name.into();
        let dpi = DpiScale::from_percent(dpi_percent);
        let work_h = (physical_bounds.height - taskbar_bottom_px.max(0.0)).max(240.0);
        let work_area = Rect::new(
            physical_bounds.x,
            physical_bounds.y,
            physical_bounds.width,
            work_h,
        );
        let id = stable_display_id(&device_name);
        let friendly_name = friendly_display_name(&device_name, 1);
        Self {
            id,
            hmonitor: id as u64,
            device_name,
            friendly_name,
            physical_bounds,
            work_area,
            dpi,
            is_primary,
        }
    }

    /// Logical DIP size of this monitor's work area anchored at `(0, 0)`.
    pub fn local_logical_work_area(&self) -> Rect {
        let scaled = self.dpi.physical_to_logical_rect(Rect::new(
            0.0,
            0.0,
            self.work_area.width,
            self.work_area.height,
        ));
        Rect::new(0.0, 0.0, scaled.width.floor(), scaled.height.floor())
    }

    /// Computes Stage's top-down logical layout for this monitor using `macstage_core::layout::StageLayout`.
    pub fn compute_logical_stage_layout(&self, has_right_drawer: bool) -> StageLayout {
        self.compute_logical_stage_layout_with_top_bar(has_right_drawer, StageLayout::TOP_BAR_HEIGHT)
    }

    /// Computes Stage's zero-edge-gap flush top-down logical layout with explicit `top_bar_height`
    /// (unified single `44pt` top bar across all 4 Quota/Marquee toggle states, `#116`/`INV-044`).
    pub fn compute_logical_stage_layout_with_top_bar(
        &self,
        has_right_drawer: bool,
        top_bar_height: f64,
    ) -> StageLayout {
        StageLayout::compute_top_down_with_top_bar(
            self.local_logical_work_area(),
            has_right_drawer,
            top_bar_height,
        )
    }

    /// Computes Stage's layout mapped into virtual-desktop physical pixels for Win32 `SetWindowPos` /
    /// `DeferWindowPos`, preserving exact origin anchoring across mixed-DPI negative-offset monitors.
    pub fn compute_physical_stage_layout(&self, has_right_drawer: bool) -> StageLayout {
        self.compute_physical_stage_layout_with_top_bar(
            has_right_drawer,
            StageLayout::TOP_BAR_HEIGHT,
        )
    }

    /// Computes Stage's zero-edge-gap flush physical layout with explicit logical `top_bar_height`
    /// (unified `44pt`), using Z3-proved endpoint rounding for 0px seams across all Windows DPIs.
    pub fn compute_physical_stage_layout_with_top_bar(
        &self,
        has_right_drawer: bool,
        top_bar_height: f64,
    ) -> StageLayout {
        let logical =
            self.compute_logical_stage_layout_with_top_bar(has_right_drawer, top_bar_height);
        let map = |r: Rect| {
            if r == Rect::ZERO {
                Rect::ZERO
            } else {
                self.dpi
                    .local_logical_to_virtual_physical(r, self.work_area.x, self.work_area.y)
            }
        };
        StageLayout {
            top_bar: map(logical.top_bar),
            left_rail: map(logical.left_rail),
            right_drawer: map(logical.right_drawer),
            ribbon_scroll_bar: map(logical.ribbon_scroll_bar),
            stage_slot: map(logical.stage_slot),
            shows_left_rail: logical.shows_left_rail,
            shows_right_drawer: logical.shows_right_drawer,
            shows_ribbon_scroll_bar: logical.shows_ribbon_scroll_bar,
        }
    }

    /// Maps a monitor-local logical rectangle (e.g. from `StageLayout::fit_ribbon_columns_zero_overlap`)
    /// into virtual-desktop physical pixels on this monitor.
    #[inline]
    pub fn logical_to_physical(&self, local_logical: Rect) -> Rect {
        self.dpi.local_logical_to_virtual_physical(
            local_logical,
            self.work_area.x,
            self.work_area.y,
        )
    }

    /// Maps a virtual-desktop physical rectangle into monitor-local logical DIP coordinates.
    #[inline]
    pub fn physical_to_logical(&self, virtual_phys: Rect) -> Rect {
        self.dpi.virtual_physical_to_local_logical(
            virtual_phys,
            self.work_area.x,
            self.work_area.y,
        )
    }

    /// Converts this Win32 monitor into a cross-platform `macstage_core::model::DisplayDescriptor`.
    pub fn to_display_descriptor(&self) -> DisplayDescriptor {
        let local = self.local_logical_work_area();
        DisplayDescriptor {
            id: self.id,
            name: self.friendly_name.clone(),
            raw_name: self.device_name.clone(),
            hardware_key: self.device_name.clone(),
            width_pt: local.width.round() as i32,
            height_pt: local.height.round() as i32,
            is_primary: self.is_primary,
            dpi_scale_percent: self.dpi.percent(),
        }
    }

    /// Returns true if the given physical point lies inside this monitor's full bounds.
    #[inline]
    pub fn contains_physical_point(&self, p: Point) -> bool {
        self.physical_bounds.contains_point(p)
    }
}

/// Like MonitorFromWindow, choose the screen with the largest intersecting area.
pub fn window_monitor(monitors: &[WinMonitor], bounds: Rect, prefer: Option<u32>) -> Option<u32> {
    monitors.iter().filter_map(|monitor| {
        let intersection = monitor.physical_bounds.intersection(bounds)?;
        Some((monitor.id, intersection.width * intersection.height))
    }).max_by(|a, b| a.1.total_cmp(&b.1).then_with(|| (Some(a.0) == prefer).cmp(&(Some(b.0) == prefer))))
        .map(|(id, _)| id)
}

/// Deterministic FNV-1a 32-bit hash for stable cross-session display IDs.
pub fn stable_display_id(device_name: &str) -> u32 {
    let mut hash: u32 = 0x811c_9dc5;
    for b in device_name.as_bytes() {
        hash ^= *b as u32;
        hash = hash.wrapping_mul(0x0100_0193);
    }
    if hash == 0 {
        1
    } else {
        hash
    }
}

/// Formats `\\.\DISPLAY1` -> `Display 1` (falling back to index if unparseable).
pub fn friendly_display_name(device_name: &str, fallback_index: usize) -> String {
    if let Some(pos) = device_name.to_ascii_uppercase().find("DISPLAY") {
        let tail = &device_name[pos + 7..];
        let digits: String = tail.chars().take_while(|c| c.is_ascii_digit()).collect();
        if !digits.is_empty() {
            return format!("Display {}", digits);
        }
    }
    format!("Display {}", fallback_index.max(1))
}

/// Resolves which `WinMonitor` hosts the stage using `macstage_core::layout::StageLayout::resolve_stage_display_id`.
pub fn resolve_stage_monitor<'a>(
    monitors: &'a [WinMonitor],
    preferred_key: &str,
    preferred_name_fallback: &str,
    pinned_display_id: Option<u32>,
    main_window_display_id: Option<u32>,
    active_main_display_id: Option<u32>,
) -> Option<&'a WinMonitor> {
    let descriptors: Vec<DisplayDescriptor> =
        monitors.iter().map(WinMonitor::to_display_descriptor).collect();
    let target_id = StageLayout::resolve_stage_display_id(
        &descriptors,
        preferred_key,
        preferred_name_fallback,
        pinned_display_id,
        main_window_display_id,
        active_main_display_id,
    )?;
    monitors.iter().find(|m| m.id == target_id)
}

/// Cycles to the next monitor via `macstage_core::layout::StageLayout::next_stage_display_id`.
pub fn next_stage_monitor<'a>(
    monitors: &'a [WinMonitor],
    current_id: Option<u32>,
) -> Option<&'a WinMonitor> {
    let descriptors: Vec<DisplayDescriptor> =
        monitors.iter().map(WinMonitor::to_display_descriptor).collect();
    let next_id = StageLayout::next_stage_display_id(&descriptors, current_id)?;
    monitors.iter().find(|m| m.id == next_id)
}

/// Finds the monitor whose bounds contain the rectangle's center (or greatest intersection fallback).
pub fn monitor_for_rect<'a>(monitors: &'a [WinMonitor], rect: Rect) -> Option<&'a WinMonitor> {
    let center = rect.center();
    if let Some(m) = monitors.iter().find(|m| m.contains_physical_point(center)) {
        return Some(m);
    }
    monitors
        .iter()
        .max_by(|a, b| {
            let area = |m: &WinMonitor| {
                m.physical_bounds
                    .intersection(rect)
                    .map(|r| r.width * r.height)
                    .unwrap_or(0.0)
            };
            area(a)
                .partial_cmp(&area(b))
                .unwrap_or(std::cmp::Ordering::Equal)
        })
        .or_else(|| monitors.iter().find(|m| m.is_primary))
        .or_else(|| monitors.first())
}

/// Enumerates all connected Windows displays via `EnumDisplayMonitors`, `GetMonitorInfoW`, and
/// `GetDpiForMonitor(MDT_EFFECTIVE_DPI)`.
pub fn enumerate_monitors() -> Vec<WinMonitor> {
    #[cfg(windows)]
    {
        use std::mem::{size_of, zeroed};
        use windows_sys::Win32::Foundation::{BOOL, LPARAM, RECT};
        use windows_sys::Win32::Graphics::Gdi::{
            EnumDisplayMonitors, GetMonitorInfoW, HDC, HMONITOR, MONITORINFO, MONITORINFOEXW,
        };
        use windows_sys::Win32::UI::WindowsAndMessaging::MONITORINFOF_PRIMARY;

        use super::dpi::dpi_for_monitor;

        unsafe extern "system" fn callback(
            hmon: HMONITOR,
            _hdc: HDC,
            _lprc: *mut RECT,
            dwdata: LPARAM,
        ) -> BOOL {
            let list = &mut *(dwdata as *mut Vec<WinMonitor>);
            let mut info: MONITORINFOEXW = zeroed();
            info.monitorInfo.cbSize = size_of::<MONITORINFOEXW>() as u32;
            if GetMonitorInfoW(hmon, &mut info.monitorInfo as *mut MONITORINFO) == 0 {
                return 1;
            }
            let nul = info
                .szDevice
                .iter()
                .position(|&c| c == 0)
                .unwrap_or(info.szDevice.len());
            let device_name = String::from_utf16_lossy(&info.szDevice[..nul]);
            let rc_mon = info.monitorInfo.rcMonitor;
            let rc_work = info.monitorInfo.rcWork;
            let physical_bounds = Rect::new(
                rc_mon.left as f64,
                rc_mon.top as f64,
                (rc_mon.right - rc_mon.left).max(0) as f64,
                (rc_mon.bottom - rc_mon.top).max(0) as f64,
            );
            let work_area = Rect::new(
                rc_work.left as f64,
                rc_work.top as f64,
                (rc_work.right - rc_work.left).max(0) as f64,
                (rc_work.bottom - rc_work.top).max(0) as f64,
            );
            let hmon_raw = hmon as usize as u64;
            let dpi = dpi_for_monitor(hmon_raw);
            let is_primary = (info.monitorInfo.dwFlags & MONITORINFOF_PRIMARY) != 0;
            let idx = list.len() + 1;
            let id = stable_display_id(&device_name);
            let friendly_name = friendly_display_name(&device_name, idx);
            list.push(WinMonitor {
                id,
                hmonitor: hmon_raw,
                device_name,
                friendly_name,
                physical_bounds,
                work_area,
                dpi,
                is_primary,
            });
            1
        }

        let mut monitors: Vec<WinMonitor> = Vec::new();
        unsafe {
            EnumDisplayMonitors(
                std::ptr::null_mut(),
                std::ptr::null(),
                Some(callback),
                &mut monitors as *mut Vec<WinMonitor> as LPARAM,
            );
        }
        // Sort primary display first, then left-to-right, top-to-bottom for deterministic ordering.
        monitors.sort_by(|a, b| {
            b.is_primary
                .cmp(&a.is_primary)
                .then_with(|| {
                    a.physical_bounds
                        .x
                        .partial_cmp(&b.physical_bounds.x)
                        .unwrap_or(std::cmp::Ordering::Equal)
                })
                .then_with(|| {
                    a.physical_bounds
                        .y
                        .partial_cmp(&b.physical_bounds.y)
                        .unwrap_or(std::cmp::Ordering::Equal)
                })
        });
        monitors
    }

    #[cfg(not(windows))]
    {
        Vec::new()
    }
}
