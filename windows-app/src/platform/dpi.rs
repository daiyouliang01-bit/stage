//! Per-Monitor V2 DPI awareness and DPI scaling normalization for Windows 10/11.
//!
//! All pure scaling math delegates to `macstage_core::layout::StageLayout` while
//! handling Win32 Per-Monitor V2 virtual-desktop origin anchoring cleanly.

use macstage_core::layout::StageLayout;
use macstage_core::model::Rect;
use serde::{Deserialize, Serialize};

/// Standard 100% Windows DPI (96 dots per inch).
pub const STANDARD_DPI: u32 = 96;
/// Minimum clamped DPI (50% scaling = 48 DPI).
pub const MIN_DPI: u32 = 48;
/// Maximum clamped DPI (800% scaling = 768 DPI).
pub const MAX_DPI: u32 = 768;

/// Result of attempting to enable Per-Monitor V2 DPI awareness at process startup.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum DpiAwarenessStatus {
    /// `DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2` active (Windows 10 1703+ / Windows 11).
    PerMonitorV2,
    /// Fallback to `DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE` (Windows 8.1 / early Windows 10).
    PerMonitorV1Fallback,
    /// Fallback to legacy system DPI awareness (`SetProcessDPIAware`).
    SystemAwareFallback,
    /// Could not change DPI awareness (or already set via embedded manifest).
    AlreadySetOrManifested,
    /// Running on a non-Windows host (macOS/Linux test runner).
    Simulated,
}

/// Normalized horizontal/vertical DPI scale for a monitor or window.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DpiScale {
    pub dpi_x: u32,
    pub dpi_y: u32,
}

impl Default for DpiScale {
    fn default() -> Self {
        Self::STANDARD
    }
}

impl DpiScale {
    pub const STANDARD: Self = Self {
        dpi_x: STANDARD_DPI,
        dpi_y: STANDARD_DPI,
    };

    /// Creates a sanitized `DpiScale`, clamping invalid/zero/extreme DPIs to `[48, 768]`.
    #[inline]
    pub fn from_dpi(dpi_x: u32, dpi_y: u32) -> Self {
        let sx = if dpi_x == 0 {
            STANDARD_DPI
        } else {
            dpi_x.clamp(MIN_DPI, MAX_DPI)
        };
        let sy = if dpi_y == 0 {
            sx
        } else {
            dpi_y.clamp(MIN_DPI, MAX_DPI)
        };
        Self {
            dpi_x: sx,
            dpi_y: sy,
        }
    }

    /// Creates a uniform `DpiScale` from a scale percentage (e.g. `100`, `125`, `150`, `200`).
    #[inline]
    pub fn from_percent(percent: u32) -> Self {
        let pct = percent.clamp(50, 800);
        let dpi = ((pct as f64) * (STANDARD_DPI as f64) / 100.0).round() as u32;
        Self::from_dpi(dpi, dpi)
    }

    /// Horizontal scale factor (`1.0` at 96 DPI, `1.5` at 144 DPI, `2.0` at 192 DPI).
    #[inline]
    pub fn scale_x(self) -> f64 {
        (self.dpi_x.clamp(MIN_DPI, MAX_DPI) as f64) / (STANDARD_DPI as f64)
    }

    /// Vertical scale factor.
    #[inline]
    pub fn scale_y(self) -> f64 {
        (self.dpi_y.clamp(MIN_DPI, MAX_DPI) as f64) / (STANDARD_DPI as f64)
    }

    /// Uniform scale factor (average of X/Y; identical on standard square-pixel displays).
    #[inline]
    pub fn factor(self) -> f64 {
        if self.dpi_x == self.dpi_y {
            self.scale_x()
        } else {
            (self.scale_x() + self.scale_y()) * 0.5
        }
    }

    /// Integer DPI scaling percentage (e.g. `100`, `125`, `150`, `200`).
    #[inline]
    pub fn percent(self) -> u32 {
        (self.factor() * 100.0).round().clamp(50.0, 800.0) as u32
    }

    /// Integer scale bucket in milli-units (`1000` = 100%, `1250` = 125%, `1500` = 150%, `2000` = 200%)
    /// used to isolate persisted `CapabilityStore` entries across DPI changes (`INV-047`).
    #[inline]
    pub fn scale_milli(self) -> u32 {
        (self.factor() * 1000.0).round().clamp(500.0, 8000.0) as u32
    }

    /// Converts a logical DIP length into physical pixels (rounded).
    #[inline]
    pub fn logical_to_physical_px(self, dip: f64) -> i32 {
        if !dip.is_finite() {
            return 0;
        }
        (dip * self.scale_x())
            .round()
            .clamp(i32::MIN as f64 / 2.0, i32::MAX as f64 / 2.0) as i32
    }

    /// Converts a physical pixel length into logical DIPs.
    #[inline]
    pub fn physical_to_logical_px(self, px: i32) -> f64 {
        (px as f64) / self.scale_x()
    }

    /// Scales a logical rectangle into physical pixels using `macstage_core::layout::StageLayout`.
    #[inline]
    pub fn logical_to_physical_rect(self, rect: Rect) -> Rect {
        if self.dpi_x == self.dpi_y {
            StageLayout::logical_to_physical(rect, self.scale_x())
        } else {
            let r = rect.sanitized();
            let sx = self.scale_x();
            let sy = self.scale_y();
            Rect::new(r.x * sx, r.y * sy, r.width * sx, r.height * sy)
        }
    }

    /// Scales a physical rectangle back into logical DIPs using `macstage_core::layout::StageLayout`.
    #[inline]
    pub fn physical_to_logical_rect(self, rect: Rect) -> Rect {
        if self.dpi_x == self.dpi_y {
            StageLayout::physical_to_logical(rect, self.scale_x())
        } else {
            let r = rect.sanitized();
            let sx = self.scale_x();
            let sy = self.scale_y();
            Rect::new(r.x / sx, r.y / sy, r.width / sx, r.height / sy)
        }
    }

    /// Anchors a monitor-local logical rectangle onto a monitor's physical origin (`origin_x`, `origin_y`).
    ///
    /// Uses endpoint rounding (`left = round(ox + min_x * sx)`, `right = round(ox + max_x * sx)`,
    /// `width = right - left`) so adjacent logical columns ALWAYS map to strictly disjoint physical
    /// pixel boundaries across ALL Windows DPIs (`100%..300%`) and negative virtual-desktop origins
    /// (`INV-041a`).
    #[inline]
    pub fn local_logical_to_virtual_physical(
        self,
        local_logical: Rect,
        origin_phys_x: f64,
        origin_phys_y: f64,
    ) -> Rect {
        let r = local_logical.sanitized();
        let ox = if origin_phys_x.is_finite() {
            origin_phys_x
        } else {
            0.0
        };
        let oy = if origin_phys_y.is_finite() {
            origin_phys_y
        } else {
            0.0
        };
        let sx = self.scale_x();
        let sy = self.scale_y();
        let left = (ox + r.min_x() * sx).round();
        let right = (ox + r.max_x() * sx).round();
        let top = (oy + r.min_y() * sy).round();
        let bottom = (oy + r.max_y() * sy).round();
        Rect::new(left, top, (right - left).max(0.0), (bottom - top).max(0.0))
    }

    /// Inverse of [`Self::local_logical_to_virtual_physical`]: maps a virtual-desktop physical rect
    /// into monitor-local logical DIP coordinates relative to `(origin_phys_x, origin_phys_y)`.
    #[inline]
    pub fn virtual_physical_to_local_logical(
        self,
        virtual_phys: Rect,
        origin_phys_x: f64,
        origin_phys_y: f64,
    ) -> Rect {
        if !virtual_phys.is_finite() || !origin_phys_x.is_finite() || !origin_phys_y.is_finite() {
            return Rect::ZERO;
        }
        let local_phys = Rect::new(
            virtual_phys.x - origin_phys_x,
            virtual_phys.y - origin_phys_y,
            virtual_phys.width.max(0.0),
            virtual_phys.height.max(0.0),
        );
        self.physical_to_logical_rect(local_phys)
    }
}

/// Enables Per-Monitor V2 DPI awareness for the running process.
///
/// Safe to call even when the embedded `Stage.manifest` already declared `PerMonitorV2`.
pub fn enable_per_monitor_v2_dpi() -> DpiAwarenessStatus {
    #[cfg(windows)]
    unsafe {
        use windows_sys::Win32::UI::HiDpi::{
            SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE,
            DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
        };
        use windows_sys::Win32::UI::WindowsAndMessaging::SetProcessDPIAware;

        if SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) != 0 {
            return DpiAwarenessStatus::PerMonitorV2;
        }
        if SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE) != 0 {
            return DpiAwarenessStatus::PerMonitorV1Fallback;
        }
        if SetProcessDPIAware() != 0 {
            return DpiAwarenessStatus::SystemAwareFallback;
        }
        DpiAwarenessStatus::AlreadySetOrManifested
    }

    #[cfg(not(windows))]
    {
        DpiAwarenessStatus::Simulated
    }
}

/// Queries the effective DPI of an existing `HWND` (`GetDpiForWindow`).
pub fn dpi_for_window(hwnd: u64) -> DpiScale {
    #[cfg(windows)]
    unsafe {
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::UI::HiDpi::GetDpiForWindow;

        if hwnd == 0 {
            return DpiScale::STANDARD;
        }
        let dpi = GetDpiForWindow(hwnd as usize as HWND);
        DpiScale::from_dpi(dpi, dpi)
    }

    #[cfg(not(windows))]
    {
        let _ = hwnd;
        DpiScale::STANDARD
    }
}

/// Queries the effective DPI of an `HMONITOR` (`GetDpiForMonitor(MDT_EFFECTIVE_DPI)`).
pub fn dpi_for_monitor(hmonitor: u64) -> DpiScale {
    #[cfg(windows)]
    unsafe {
        use windows_sys::Win32::Graphics::Gdi::HMONITOR;
        use windows_sys::Win32::UI::HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI};

        if hmonitor == 0 {
            return DpiScale::STANDARD;
        }
        let mut dx: u32 = STANDARD_DPI;
        let mut dy: u32 = STANDARD_DPI;
        let hr = GetDpiForMonitor(hmonitor as usize as HMONITOR, MDT_EFFECTIVE_DPI, &mut dx, &mut dy);
        if hr >= 0 {
            DpiScale::from_dpi(dx, dy)
        } else {
            DpiScale::STANDARD
        }
    }

    #[cfg(not(windows))]
    {
        let _ = hmonitor;
        DpiScale::STANDARD
    }
}
