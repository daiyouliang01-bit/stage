//! Windows platform abstraction layer: Per-Monitor V2 DPI, multi-monitor work areas,
//! and universal Win32/UWP/Electron/elevated window discovery.

pub mod dpi;
pub mod monitors;
pub mod windows;

pub use dpi::{enable_per_monitor_v2_dpi, DpiAwarenessStatus, DpiScale, STANDARD_DPI};
pub use monitors::{enumerate_monitors, WinMonitor};
pub use windows::{
    canonical_bundle_id, enumerate_windows, windows_to_running_apps, DiscoveredWindow, RawHwnd,
    WindowRuntimeKind,
};
