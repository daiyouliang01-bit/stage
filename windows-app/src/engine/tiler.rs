//! Atomic 1/2/3-column strict equal-width zero-overlap Win32 window tiling engine,
//! universal stranger-app capability learning (`macstage_core::capability::CapabilityRegistry`),
//! adaptive slot centering with zero resize ping-pong oscillation, automatic column degradation,
//! UIPI (`ERROR_ACCESS_DENIED`) safe fallback with zero journal corruption, universal child-popup
//! safe-zone clamping, and `SetWinEventHook` Z-order & clamp guardian.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;

use macstage_core::capability::{
    clamp_role_rect, classify_window_role, fit_window_in_slot, CapabilityRegistry, ResizableHint,
    WindowRole,
};
use macstage_core::journal::JournalEntry;
use macstage_core::layout::{DwmBorderInsets, MinWidthLearner, StageLayout};
use macstage_core::model::{Rect, StageEntity};
use macstage_core::ribbon::{FittedViewport, RibbonStrip};
use serde::{Deserialize, Serialize};

use crate::engine::journal::StageJournal;
use crate::platform::dpi::DpiScale;
use crate::platform::monitors::WinMonitor;
use crate::platform::windows::{DiscoveredWindow, RawHwnd, WindowStyleProbe};

/// One atomic positioning command inside a `BeginDeferWindowPos` / `DeferWindowPos` / `EndDeferWindowPos` batch.
#[derive(Debug, Clone, PartialEq)]
pub struct DeferPosCommand {
    pub hwnd: RawHwnd,
    pub insert_after: Option<RawHwnd>,
    /// Target outer `GetWindowRect` (already expanded by DWM invisible border insets).
    pub target_outer_rect: Rect,
    /// Target visible frame before DWM inset compensation (used for capability & min-width feedback).
    pub target_visible_rect: Rect,
    pub no_activate: bool,
}

/// Result of a single window's placement inside a tiling batch.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TiledWindowPlan {
    pub entity_id: String,
    pub bundle_id: String,
    pub hwnd: RawHwnd,
    /// Logical equal-width column slot inside the monitor's local stage slot.
    pub logical_column_rect: Rect,
    /// Adaptively fitted (centered/clamped) logical rect strictly contained inside `logical_column_rect`.
    pub logical_fitted_rect: Rect,
    /// Desired physical visible rectangle (after Per-Monitor V2 DPI scaling).
    pub physical_visible_rect: Rect,
    /// Compensated outer Win32 rectangle sent to `DeferWindowPos` (includes DWM shadow insets).
    pub physical_outer_rect: Rect,
    /// Measured visible rectangle read back from `GetWindowRect` minus DWM insets.
    pub actual_visible_rect: Rect,
    /// DWM shadow-border insets applied to this window.
    pub dwm_insets: DwmBorderInsets,
    /// True if the window was skipped because Windows denied access (e.g. elevated/UIPI admin app).
    pub skipped_elevated: bool,
    /// True if the window was already settled/converged in its slot (zero redundant Win32 moves).
    pub skipped_settled: bool,
    /// True if `WindowCapabilities` has converged for this window.
    pub converged: bool,
}

/// Outcome of an atomic tiling batch.
#[derive(Debug, Clone, PartialEq)]
pub struct TileBatchResult {
    pub generation: u64,
    pub fitted: FittedViewport,
    pub plans: Vec<TiledWindowPlan>,
    pub learned_min_width_entities: Vec<String>,
    pub degraded_from_feedback: bool,
    pub skipped_elevated_hwnds: Vec<RawHwnd>,
    pub skipped_settled_hwnds: Vec<RawHwnd>,
    pub converged_entities: Vec<String>,
}

/// Outcome of clamping a foreign/child popup window into the safe zone between top & bottom chrome bars.
#[derive(Debug, Clone, PartialEq)]
pub struct PopupClampOutcome {
    pub hwnd: RawHwnd,
    pub role: WindowRole,
    pub moved: bool,
    pub before_visible: Rect,
    pub after_visible: Rect,
}

/// Normalized Windows WinEvent emitted by `SetWinEventHook`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum WinEventKind {
    /// `EVENT_SYSTEM_FOREGROUND` (`0x0003`)
    Foreground,
    /// `EVENT_OBJECT_LOCATIONCHANGE` (`0x800B`)
    LocationChange,
    /// `EVENT_OBJECT_DESTROY` (`0x8001`)
    Destroy,
}

/// WinEvent payload routed to `WinEventGuardian::process_event`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WinEvent {
    pub kind: WinEventKind,
    pub hwnd: RawHwnd,
    pub pid: u32,
}

/// Corrective action decided by `WinEventGuardian` in response to a WinEvent.
#[derive(Debug, Clone, PartialEq)]
pub enum WinEventAction {
    None,
    /// Keep backdrop directly behind tiled windows and chrome topmost.
    SyncZOrder { foreground_hwnd: RawHwnd },
    /// Foreign or child popup overlapped top/bottom chrome -> clamp back into safe zone.
    ClampPopup { hwnd: RawHwnd },
    /// A tiled window closed -> remove from active set and request re-tile.
    PruneDestroyed { hwnd: RawHwnd },
}

/// Pure Win32 window-operation abstraction enabling BOTH zero-overhead native Win32 calls AND
/// deterministic cross-platform simulation/property tests on macOS/Linux/Windows.
pub trait Win32WindowOps {
    fn is_window(&self, hwnd: RawHwnd) -> bool;
    fn is_iconic(&self, hwnd: RawHwnd) -> bool;
    fn is_zoomed(&self, hwnd: RawHwnd) -> bool;
    fn get_window_rect(&self, hwnd: RawHwnd) -> Option<Rect>;
    fn get_dwm_extended_frame_bounds(&self, hwnd: RawHwnd) -> Option<Rect>;
    fn restore_window(&mut self, hwnd: RawHwnd) -> bool;
    fn maximize_window(&mut self, hwnd: RawHwnd) -> bool;
    /// Atomically moves/resizes all windows in `commands` via `BeginDeferWindowPos` /
    /// `DeferWindowPos` / `EndDeferWindowPos`. Returns the list of HWNDs that succeeded.
    fn apply_defer_window_pos_batch(&mut self, commands: &[DeferPosCommand]) -> Vec<RawHwnd>;
    fn set_window_rect_single(&mut self, hwnd: RawHwnd, outer_rect: Rect, no_activate: bool) -> bool;
    fn set_foreground(&mut self, hwnd: RawHwnd) -> bool;
    fn bring_backdrop_behind(&mut self, backdrop_hwnd: RawHwnd, lowest_tiled_hwnd: RawHwnd) -> bool;
    /// Probes Win32 `GWL_STYLE` / `GWL_EXSTYLE` / `GW_OWNER` for universal stranger-app capability & role checks.
    fn probe_style(&self, _hwnd: RawHwnd) -> Option<WindowStyleProbe> {
        None
    }
}

/// Native Windows implementation backed directly by `user32.dll` and `dwmapi.dll`.
#[cfg(windows)]
#[derive(Default)]
pub struct RealWin32Ops;

#[cfg(windows)]
impl RealWin32Ops {
    fn to_rect(r: windows_sys::Win32::Foundation::RECT) -> Rect {
        Rect::new(
            r.left as f64,
            r.top as f64,
            (r.right - r.left).max(0) as f64,
            (r.bottom - r.top).max(0) as f64,
        )
    }
}

#[cfg(windows)]
impl Win32WindowOps for RealWin32Ops {
    fn is_window(&self, hwnd: RawHwnd) -> bool {
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::UI::WindowsAndMessaging::IsWindow;
        hwnd != 0 && unsafe { IsWindow(hwnd as usize as HWND) != 0 }
    }

    fn is_iconic(&self, hwnd: RawHwnd) -> bool {
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::UI::WindowsAndMessaging::IsIconic;
        hwnd != 0 && unsafe { IsIconic(hwnd as usize as HWND) != 0 }
    }

    fn is_zoomed(&self, hwnd: RawHwnd) -> bool {
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::UI::WindowsAndMessaging::IsZoomed;
        hwnd != 0 && unsafe { IsZoomed(hwnd as usize as HWND) != 0 }
    }

    fn get_window_rect(&self, hwnd: RawHwnd) -> Option<Rect> {
        use std::mem::zeroed;
        use windows_sys::Win32::Foundation::{HWND, RECT};
        use windows_sys::Win32::UI::WindowsAndMessaging::GetWindowRect;
        if hwnd == 0 {
            return None;
        }
        let mut r: RECT = unsafe { zeroed() };
        if unsafe { GetWindowRect(hwnd as usize as HWND, &mut r) } != 0 {
            Some(Self::to_rect(r))
        } else {
            None
        }
    }

    fn get_dwm_extended_frame_bounds(&self, hwnd: RawHwnd) -> Option<Rect> {
        use std::ffi::c_void;
        use std::mem::{size_of, zeroed};
        use windows_sys::Win32::Foundation::{HWND, RECT};
        use windows_sys::Win32::Graphics::Dwm::{DwmGetWindowAttribute, DWMWA_EXTENDED_FRAME_BOUNDS};
        if hwnd == 0 {
            return None;
        }
        let mut r: RECT = unsafe { zeroed() };
        let hr = unsafe {
            DwmGetWindowAttribute(
                hwnd as usize as HWND,
                DWMWA_EXTENDED_FRAME_BOUNDS as u32,
                &mut r as *mut RECT as *mut c_void,
                size_of::<RECT>() as u32,
            )
        };
        if hr >= 0 {
            Some(Self::to_rect(r))
        } else {
            self.get_window_rect(hwnd)
        }
    }

    fn restore_window(&mut self, hwnd: RawHwnd) -> bool {
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::UI::WindowsAndMessaging::{ShowWindow, SW_RESTORE};
        if hwnd == 0 {
            return false;
        }
        unsafe {
            ShowWindow(hwnd as usize as HWND, SW_RESTORE);
        }
        true
    }

    fn maximize_window(&mut self, hwnd: RawHwnd) -> bool {
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::UI::WindowsAndMessaging::{ShowWindow, SW_MAXIMIZE};
        if hwnd == 0 {
            return false;
        }
        unsafe {
            ShowWindow(hwnd as usize as HWND, SW_MAXIMIZE);
        }
        true
    }

    fn apply_defer_window_pos_batch(&mut self, commands: &[DeferPosCommand]) -> Vec<RawHwnd> {
        use windows_sys::Win32::Foundation::{SetLastError, HWND};
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            BeginDeferWindowPos, DeferWindowPos, EndDeferWindowPos, HWND_TOP, SWP_NOACTIVATE,
            SWP_NOZORDER,
        };

        if commands.is_empty() {
            return Vec::new();
        }
        unsafe { SetLastError(0) };
        let mut hdwp = unsafe { BeginDeferWindowPos(commands.len() as i32) };
        if hdwp.is_null() {
            return commands
                .iter()
                .filter(|c| self.set_window_rect_single(c.hwnd, c.target_outer_rect, c.no_activate))
                .map(|c| c.hwnd)
                .collect();
        }

        let mut queued = Vec::with_capacity(commands.len());
        for cmd in commands {
            let mut flags = if cmd.no_activate { SWP_NOACTIVATE } else { 0 };
            let insert_after = match cmd.insert_after {
                Some(h) if h != 0 => h as usize as HWND,
                _ => {
                    flags |= SWP_NOZORDER;
                    HWND_TOP
                }
            };
            let next = unsafe {
                SetLastError(0);
                DeferWindowPos(
                    hdwp,
                    cmd.hwnd as usize as HWND,
                    insert_after,
                    cmd.target_outer_rect.min_x().round() as i32,
                    cmd.target_outer_rect.min_y().round() as i32,
                    cmd.target_outer_rect.width.round().max(1.0) as i32,
                    cmd.target_outer_rect.height.round().max(1.0) as i32,
                    flags,
                )
            };
            if next.is_null() {
                // `DeferWindowPos` failed (often because one window is elevated/UIPI);
                // gracefully fall back to per-window SetWindowPos so non-elevated siblings still tile!
                return commands
                    .iter()
                    .filter(|c| {
                        self.set_window_rect_single(c.hwnd, c.target_outer_rect, c.no_activate)
                    })
                    .map(|c| c.hwnd)
                    .collect();
            }
            hdwp = next;
            queued.push(cmd.hwnd);
        }

        unsafe { SetLastError(0) };
        if unsafe { EndDeferWindowPos(hdwp) } != 0 {
            queued
        } else {
            commands
                .iter()
                .filter(|c| self.set_window_rect_single(c.hwnd, c.target_outer_rect, c.no_activate))
                .map(|c| c.hwnd)
                .collect()
        }
    }

    fn set_window_rect_single(&mut self, hwnd: RawHwnd, outer_rect: Rect, no_activate: bool) -> bool {
        use windows_sys::Win32::Foundation::{GetLastError, SetLastError, ERROR_ACCESS_DENIED, HWND};
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            SetWindowPos, SWP_NOACTIVATE, SWP_NOZORDER,
        };
        if hwnd == 0 {
            return false;
        }
        let flags = SWP_NOZORDER | if no_activate { SWP_NOACTIVATE } else { 0 };
        unsafe {
            SetLastError(0);
            let ok = SetWindowPos(
                hwnd as usize as HWND,
                std::ptr::null_mut(),
                outer_rect.min_x().round() as i32,
                outer_rect.min_y().round() as i32,
                outer_rect.width.round().max(1.0) as i32,
                outer_rect.height.round().max(1.0) as i32,
                flags,
            ) != 0;
            if !ok {
                let err = GetLastError();
                if err == ERROR_ACCESS_DENIED {
                    return false;
                }
            }
            ok
        }
    }

    fn set_foreground(&mut self, hwnd: RawHwnd) -> bool {
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::UI::WindowsAndMessaging::SetForegroundWindow;
        hwnd != 0 && unsafe { SetForegroundWindow(hwnd as usize as HWND) != 0 }
    }

    fn bring_backdrop_behind(&mut self, backdrop_hwnd: RawHwnd, lowest_tiled_hwnd: RawHwnd) -> bool {
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            SetWindowPos, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE,
        };
        if backdrop_hwnd == 0 || lowest_tiled_hwnd == 0 {
            return false;
        }
        unsafe {
            SetWindowPos(
                backdrop_hwnd as usize as HWND,
                lowest_tiled_hwnd as usize as HWND,
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
            ) != 0
        }
    }

    fn probe_style(&self, hwnd: RawHwnd) -> Option<WindowStyleProbe> {
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            GetWindow, GetWindowLongPtrW, IsWindow, GWL_EXSTYLE, GWL_STYLE, GW_OWNER,
        };
        if hwnd == 0 {
            return None;
        }
        let h = hwnd as usize as HWND;
        unsafe {
            if IsWindow(h) == 0 {
                return None;
            }
            let style = GetWindowLongPtrW(h, GWL_STYLE) as u32;
            let ex_style = GetWindowLongPtrW(h, GWL_EXSTYLE) as u32;
            let owner = GetWindow(h, GW_OWNER);
            let owner_hwnd = if owner.is_null() {
                None
            } else {
                Some(owner as usize as u64)
            };
            Some(WindowStyleProbe::from_raw(style, ex_style, owner_hwnd))
        }
    }
}

/// Deterministic simulated Win32 window state supporting EVERY stranger-app constraint
/// (fixed-size, min/max clamped, aspect-locked video player, character-grid terminal,
/// UIPI elevated admin window, owned child dialog/popup) for host tests, `--self-test`, & `--bench`.
#[derive(Debug, Clone)]
pub struct MockWindowState {
    pub hwnd: RawHwnd,
    pub outer_rect: Rect,
    /// Windows 10/11 invisible drop-shadow insets (typically 7px left/right/bottom, 0px top).
    pub dwm_insets: DwmBorderInsets,
    /// Probed Win32 style flags (`GWL_STYLE` / `GWL_EXSTYLE` / `GW_OWNER`).
    pub style_probe: WindowStyleProbe,
    /// Simulated `WM_GETMINMAXINFO` physical minimum width/height (0 = unconstrained).
    pub hard_min_visible_width_px: f64,
    pub hard_min_visible_height_px: f64,
    /// Simulated `WM_GETMINMAXINFO` physical maximum width/height (0 = unconstrained).
    pub hard_max_visible_width_px: f64,
    pub hard_max_visible_height_px: f64,
    /// Simulated fixed-size window (ignores resize requests, accepts reposition `(x, y)`).
    pub fixed_visible_size_px: Option<(f64, f64)>,
    /// Simulated `WM_SIZING` aspect-ratio lock (`width / height`, e.g. `16.0 / 9.0`).
    pub aspect_ratio: Option<f64>,
    /// Simulated character-grid terminal cell snap (`(cell_w_px, cell_h_px)`, e.g. `(8.0, 16.0)`).
    pub grid_step_px: Option<(f64, f64)>,
    pub is_iconic: bool,
    pub is_zoomed: bool,
    /// Simulates UIPI / `ERROR_ACCESS_DENIED` on elevated admin windows.
    pub is_elevated: bool,
    /// Total number of Win32 move/resize operations actually executed on this mock window.
    pub move_count: usize,
}

impl MockWindowState {
    pub fn new(hwnd: RawHwnd, visible_rect: Rect, dwm_insets: DwmBorderInsets) -> Self {
        Self {
            hwnd,
            outer_rect: dwm_insets.compensate_target(visible_rect),
            dwm_insets,
            style_probe: WindowStyleProbe::standard_resizable(),
            hard_min_visible_width_px: 0.0,
            hard_min_visible_height_px: 0.0,
            hard_max_visible_width_px: 0.0,
            hard_max_visible_height_px: 0.0,
            fixed_visible_size_px: None,
            aspect_ratio: None,
            grid_step_px: None,
            is_iconic: false,
            is_zoomed: false,
            is_elevated: false,
            move_count: 0,
        }
    }

    pub fn visible_rect(&self) -> Rect {
        self.dwm_insets.visible_from_outer(self.outer_rect)
    }
}

/// Cross-platform deterministic Win32 backend recording every atomic `DeferWindowPos` batch.
#[derive(Debug, Default)]
pub struct MockWin32Ops {
    pub windows: HashMap<RawHwnd, MockWindowState>,
    pub batch_count: usize,
    pub last_batch: Vec<DeferPosCommand>,
    pub foreground_hwnd: Option<RawHwnd>,
    pub backdrop_z_syncs: usize,
}

impl MockWin32Ops {
    pub fn insert(&mut self, win: MockWindowState) {
        self.windows.insert(win.hwnd, win);
    }

    fn apply_rect_to_mock(win: &mut MockWindowState, outer_rect: Rect) -> bool {
        if win.is_elevated {
            return false;
        }
        let desired_visible = win.dwm_insets.visible_from_outer(outer_rect);
        let current_visible = win.visible_rect();

        let (mut actual_w, mut actual_h) = if let Some((fw, fh)) = win.fixed_visible_size_px {
            (fw.max(1.0), fh.max(1.0))
        } else if !win.style_probe.is_resizable_hint() {
            (current_visible.width.max(1.0), current_visible.height.max(1.0))
        } else {
            let mut w = desired_visible.width.max(1.0);
            let mut h = desired_visible.height.max(1.0);
            if win.hard_min_visible_width_px > 0.0 {
                w = w.max(win.hard_min_visible_width_px);
            }
            if win.hard_min_visible_height_px > 0.0 {
                h = h.max(win.hard_min_visible_height_px);
            }
            if win.hard_max_visible_width_px > 0.0 {
                w = w.min(win.hard_max_visible_width_px);
            }
            if win.hard_max_visible_height_px > 0.0 {
                h = h.min(win.hard_max_visible_height_px);
            }
            if let Some(ar) = win.aspect_ratio.filter(|v| v.is_finite() && *v > 0.05) {
                // Fit aspect ratio cleanly inside (w, h) without exceeding desired bounds.
                let h_from_w = (w / ar).round().max(1.0);
                if h_from_w <= h + 0.5 {
                    h = h_from_w;
                } else {
                    w = (h * ar).round().max(1.0);
                }
            }
            if let Some((gw, gh)) = win.grid_step_px {
                if gw >= 2.0 && gw.is_finite() {
                    w = ((w / gw).floor() * gw).max(gw);
                }
                if gh >= 2.0 && gh.is_finite() {
                    h = ((h / gh).floor() * gh).max(gh);
                }
            }
            (w, h)
        };

        actual_w = actual_w.max(1.0);
        actual_h = actual_h.max(1.0);
        let actual_visible = Rect::new(desired_visible.x, desired_visible.y, actual_w, actual_h);
        win.outer_rect = win.dwm_insets.compensate_target(actual_visible);
        win.move_count += 1;
        true
    }
}

impl Win32WindowOps for MockWin32Ops {
    fn is_window(&self, hwnd: RawHwnd) -> bool {
        self.windows.contains_key(&hwnd)
    }

    fn is_iconic(&self, hwnd: RawHwnd) -> bool {
        self.windows.get(&hwnd).map(|w| w.is_iconic).unwrap_or(false)
    }

    fn is_zoomed(&self, hwnd: RawHwnd) -> bool {
        self.windows.get(&hwnd).map(|w| w.is_zoomed).unwrap_or(false)
    }

    fn get_window_rect(&self, hwnd: RawHwnd) -> Option<Rect> {
        self.windows.get(&hwnd).map(|w| w.outer_rect)
    }

    fn get_dwm_extended_frame_bounds(&self, hwnd: RawHwnd) -> Option<Rect> {
        self.windows.get(&hwnd).map(MockWindowState::visible_rect)
    }

    fn restore_window(&mut self, hwnd: RawHwnd) -> bool {
        if let Some(w) = self.windows.get_mut(&hwnd) {
            if w.is_elevated {
                return false;
            }
            w.is_iconic = false;
            w.is_zoomed = false;
            true
        } else {
            false
        }
    }

    fn maximize_window(&mut self, hwnd: RawHwnd) -> bool {
        if let Some(w) = self.windows.get_mut(&hwnd) {
            if w.is_elevated {
                return false;
            }
            w.is_iconic = false;
            w.is_zoomed = true;
            true
        } else {
            false
        }
    }

    fn apply_defer_window_pos_batch(&mut self, commands: &[DeferPosCommand]) -> Vec<RawHwnd> {
        self.batch_count += 1;
        self.last_batch = commands.to_vec();
        let mut ok = Vec::with_capacity(commands.len());
        for cmd in commands {
            if let Some(w) = self.windows.get_mut(&cmd.hwnd) {
                if Self::apply_rect_to_mock(w, cmd.target_outer_rect) {
                    ok.push(cmd.hwnd);
                }
            }
        }
        ok
    }

    fn set_window_rect_single(&mut self, hwnd: RawHwnd, outer_rect: Rect, _no_activate: bool) -> bool {
        if let Some(w) = self.windows.get_mut(&hwnd) {
            Self::apply_rect_to_mock(w, outer_rect)
        } else {
            false
        }
    }

    fn set_foreground(&mut self, hwnd: RawHwnd) -> bool {
        if self.windows.contains_key(&hwnd) {
            self.foreground_hwnd = Some(hwnd);
            true
        } else {
            false
        }
    }

    fn bring_backdrop_behind(&mut self, _backdrop_hwnd: RawHwnd, _lowest_tiled_hwnd: RawHwnd) -> bool {
        self.backdrop_z_syncs += 1;
        true
    }

    fn probe_style(&self, hwnd: RawHwnd) -> Option<WindowStyleProbe> {
        self.windows.get(&hwnd).map(|w| w.style_probe)
    }
}

/// Core Windows Stage tiling engine coordinating `macstage_core` layout/ribbon/capability/
/// min-width learning, adaptive centering, DWM shadow compensation, atomic `DeferWindowPos`
/// batches, UIPI boundary isolation, and crash-safe borrow-and-return journal.
pub struct StageTiler<O: Win32WindowOps> {
    pub ops: O,
    pub journal: StageJournal,
    pub min_widths: MinWidthLearner,
    pub capabilities: CapabilityRegistry,
    pub style_hints: HashMap<RawHwnd, WindowStyleProbe>,
    pub uipi_blocked_hwnds: HashSet<RawHwnd>,
    /// Tracks the last logical column slot in which a converged window settled to guarantee
    /// zero resize ping-pong oscillation across repeated refresh/poll passes.
    last_settled_slot: HashMap<RawHwnd, Rect>,
    pub active_tiled_hwnds: Vec<RawHwnd>,
    pub active_tiled_entity_ids: Vec<String>,
    pub return_windows_on_leave: bool,
}

impl<O: Win32WindowOps> StageTiler<O> {
    pub fn new(ops: O, journal_path: PathBuf) -> Self {
        Self {
            ops,
            journal: StageJournal::new(journal_path),
            min_widths: MinWidthLearner::new(),
            capabilities: CapabilityRegistry::new(),
            style_hints: HashMap::new(),
            uipi_blocked_hwnds: HashSet::new(),
            last_settled_slot: HashMap::new(),
            active_tiled_hwnds: Vec::new(),
            active_tiled_entity_ids: Vec::new(),
            return_windows_on_leave: false,
        }
    }

    /// Updates cached Win32 style probes and UIPI elevation hints from freshly discovered windows.
    pub fn update_discovered_styles(&mut self, discovered: &[DiscoveredWindow]) {
        for w in discovered {
            self.style_hints.insert(w.hwnd, w.style_probe);
            if w.is_elevated {
                self.uipi_blocked_hwnds.insert(w.hwnd);
            }
        }
    }

    fn resizable_hint_for(&self, hwnd: RawHwnd) -> ResizableHint {
        if self.uipi_blocked_hwnds.contains(&hwnd) {
            return ResizableHint::access_denied();
        }
        let probe = self
            .style_hints
            .get(&hwnd)
            .copied()
            .or_else(|| self.ops.probe_style(hwnd));
        match probe {
            Some(p) if !p.is_resizable_hint() => ResizableHint::fixed(),
            Some(_) => ResizableHint::resizable(true, true),
            None => ResizableHint::unknown(),
        }
    }

    fn rects_close(a: Rect, b: Rect, tol: f64) -> bool {
        (a.x - b.x).abs() <= tol
            && (a.y - b.y).abs() <= tol
            && (a.width - b.width).abs() <= tol
            && (a.height - b.height).abs() <= tol
    }

    /// Computes and executes an atomic 1/2/3-column strict equal-width zero-overlap tiling batch.
    ///
    /// Automatically compensates Windows DWM invisible shadow borders, feeds post-tile
    /// `GetWindowRect` observations into `macstage_core::capability::CapabilityRegistry`,
    /// adaptively centers fixed-size/max-clamped/aspect-locked/grid-stepped stranger apps inside
    /// their column slot with zero resize oscillation, degrades column count when hard minimum
    /// widths require wider slots, and isolates UIPI elevated windows without corrupting journal.
    #[allow(clippy::too_many_arguments)]
    pub fn tile_ribbon_stage(
        &mut self,
        monitor: &WinMonitor,
        has_right_drawer: bool,
        all_ordered_ids: &[String],
        pinned_ids: &[String],
        desired_cap: usize,
        current_cap: Option<usize>,
        offset: usize,
        anchor_id: Option<&str>,
        entities_by_id: &HashMap<String, StageEntity>,
        backdrop_hwnd: Option<RawHwnd>,
    ) -> TileBatchResult {
        self.tile_ribbon_stage_with_top_bar(
            monitor,
            has_right_drawer,
            StageLayout::TOP_BAR_HEIGHT,
            all_ordered_ids,
            pinned_ids,
            desired_cap,
            current_cap,
            offset,
            anchor_id,
            entities_by_id,
            backdrop_hwnd,
        )
    }

    /// Executes an atomic tiling batch using an explicit logical top-bar height (unified `44pt`).
    #[allow(clippy::too_many_arguments)]
    pub fn tile_ribbon_stage_with_top_bar(
        &mut self,
        monitor: &WinMonitor,
        has_right_drawer: bool,
        top_bar_height: f64,
        all_ordered_ids: &[String],
        pinned_ids: &[String],
        desired_cap: usize,
        current_cap: Option<usize>,
        offset: usize,
        anchor_id: Option<&str>,
        entities_by_id: &HashMap<String, StageEntity>,
        backdrop_hwnd: Option<RawHwnd>,
    ) -> TileBatchResult {
        let gen = self.journal.bump_generation();
        let logical_layout =
            monitor.compute_logical_stage_layout_with_top_bar(has_right_drawer, top_bar_height);
        let logical_slot = logical_layout.stage_slot;

        // First fit using already-learned min widths + capability lower bounds.
        let mut fitted = self.fit_viewport_with_learner(
            all_ordered_ids,
            pinned_ids,
            desired_cap,
            current_cap,
            offset,
            anchor_id,
            logical_slot,
            entities_by_id,
        );

        let mut learned = Vec::new();
        let mut degraded_from_feedback = false;
        let (mut plans, mut skipped_elevated, mut skipped_settled) =
            self.execute_fitted_pass(gen, monitor, &fitted, entities_by_id, &mut learned);

        // If feedback revealed a newly learned hard minimum/fixed width that overflowed its column
        // slot (breaking zero-overlap in 3-col or 2-col), re-fit automatically (degrading 3 -> 2 -> 1)
        // and re-apply atomically!
        let feedback_overflow = plans.iter().any(|p| {
            if p.skipped_elevated {
                return false;
            }
            let phys_col_w = monitor.logical_to_physical(p.logical_column_rect).width;
            p.actual_visible_rect.width > phys_col_w + 6.0
        });
        if feedback_overflow && fitted.viewport.visible_ids.len() > 1 {
            let refitted = self.fit_viewport_with_learner(
                all_ordered_ids,
                pinned_ids,
                desired_cap,
                Some(fitted.viewport.cap),
                fitted.viewport.offset,
                anchor_id,
                logical_slot,
                entities_by_id,
            );
            if refitted.viewport.cap < fitted.viewport.cap || refitted.rects != fitted.rects {
                fitted = refitted;
                degraded_from_feedback = true;
                let (p2, s2, st2) =
                    self.execute_fitted_pass(gen, monitor, &fitted, entities_by_id, &mut learned);
                plans = p2;
                skipped_elevated = s2;
                skipped_settled = st2;
            }
        }

        // Update active tiled set & optionally return windows that left the stage.
        let next_ids: HashSet<String> = fitted.viewport.visible_ids.iter().cloned().collect();
        if self.return_windows_on_leave {
            let leaving: Vec<String> = self
                .active_tiled_entity_ids
                .iter()
                .filter(|id| !next_ids.contains(*id))
                .cloned()
                .collect();
            for left_id in leaving {
                self.return_single_window(&left_id, gen.saturating_sub(1));
            }
        }

        self.active_tiled_entity_ids = fitted.viewport.visible_ids.clone();
        self.active_tiled_hwnds = plans
            .iter()
            .filter(|p| !p.skipped_elevated)
            .map(|p| p.hwnd)
            .collect();

        // Keep backdrop positioned strictly behind tiled windows.
        if let (Some(bg), Some(&last_tiled)) = (backdrop_hwnd, self.active_tiled_hwnds.last()) {
            self.ops.bring_backdrop_behind(bg, last_tiled);
        }

        let converged_entities = plans
            .iter()
            .filter(|p| p.converged)
            .map(|p| p.entity_id.clone())
            .collect();

        TileBatchResult {
            generation: gen,
            fitted,
            plans,
            learned_min_width_entities: learned,
            degraded_from_feedback,
            skipped_elevated_hwnds: skipped_elevated,
            skipped_settled_hwnds: skipped_settled,
            converged_entities,
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn fit_viewport_with_learner(
        &self,
        all_ordered_ids: &[String],
        pinned_ids: &[String],
        desired_cap: usize,
        current_cap: Option<usize>,
        offset: usize,
        anchor_id: Option<&str>,
        logical_slot: Rect,
        entities_by_id: &HashMap<String, StageEntity>,
    ) -> FittedViewport {
        let learner = &self.min_widths;
        let caps_reg = &self.capabilities;
        RibbonStrip::fit_viewport(
            all_ordered_ids,
            pinned_ids,
            desired_cap,
            current_cap,
            offset,
            anchor_id,
            logical_slot,
            |id| {
                let bundle = entities_by_id
                    .get(id)
                    .map(|e| e.bundle_id.as_str())
                    .unwrap_or("");
                let mw = learner.known_min_width(id, bundle);
                let cap_min = caps_reg
                    .get(id)
                    .map(|c| c.effective_min_width())
                    .unwrap_or(0.0);
                mw.max(cap_min)
            },
        )
    }

    /// Rolls back a freshly recorded borrow entry when UIPI (`ERROR_ACCESS_DENIED`) or OS failure
    /// prevented the window from moving, keeping `journal.json` free of unmoved windows (`INV-041b`).
    fn handle_uipi_move_failure(
        &mut self,
        entity_id: &str,
        hwnd: RawHwnd,
        requested_logical: Rect,
        current_logical: Rect,
        newly_borrowed: bool,
        generation: u64,
    ) {
        self.uipi_blocked_hwnds.insert(hwnd);
        self.capabilities.observe(
            entity_id,
            requested_logical,
            current_logical,
            ResizableHint::access_denied(),
        );
        if newly_borrowed {
            let _ = self.journal.rollback_unmoved_borrow(entity_id, generation);
        }
    }

    fn execute_fitted_pass(
        &mut self,
        generation: u64,
        monitor: &WinMonitor,
        fitted: &FittedViewport,
        entities_by_id: &HashMap<String, StageEntity>,
        learned: &mut Vec<String>,
    ) -> (Vec<TiledWindowPlan>, Vec<RawHwnd>, Vec<RawHwnd>) {
        // Pre-skip known UIPI-blocked windows and rollback any newly recorded borrow entry
        // if `apply_defer_window_pos_batch` fails with `ERROR_ACCESS_DENIED` (`INV-041b`).
        struct PendingWindow {
            slot_idx: usize,
            entity_id: String,
            bundle_id: String,
            hwnd: RawHwnd,
            logical_col: Rect,
            logical_fitted: Rect,
            phys_vis: Rect,
            phys_out: Rect,
            insets: DwmBorderInsets,
            hint: ResizableHint,
            current_logical: Rect,
            newly_borrowed: bool,
        }

        let slot_count = fitted.viewport.visible_ids.len().min(fitted.rects.len());
        let mut commands = Vec::with_capacity(slot_count);
        let mut pending = Vec::with_capacity(slot_count);
        let mut plans_slots: Vec<Option<TiledWindowPlan>> = vec![None; slot_count];
        let mut skipped_elevated = Vec::new();
        let mut skipped_settled = Vec::new();

        for (slot_idx, (entity_id, &logical_col)) in fitted
            .viewport
            .visible_ids
            .iter()
            .zip(fitted.rects.iter())
            .enumerate()
        {
            let Some(entity) = entities_by_id.get(entity_id) else {
                continue;
            };
            let Some(hwnd) = entity.window_id else {
                continue;
            };
            if !self.ops.is_window(hwnd) {
                continue;
            }

            let outer_before = self.ops.get_window_rect(hwnd).unwrap_or(Rect::ZERO);
            let visible_before = self
                .ops
                .get_dwm_extended_frame_bounds(hwnd)
                .unwrap_or(outer_before);
            let dwm_insets = DwmBorderInsets::from_outer_and_visible(outer_before, visible_before);
            let current_logical = monitor.physical_to_logical(visible_before);

            // Fast-path UIPI isolation: never touch or journal known elevated windows!
            if self.uipi_blocked_hwnds.contains(&hwnd) {
                self.capabilities.observe(
                    entity_id,
                    logical_col,
                    current_logical,
                    ResizableHint::access_denied(),
                );
                skipped_elevated.push(hwnd);
                plans_slots[slot_idx] = Some(TiledWindowPlan {
                    entity_id: entity.id.clone(),
                    bundle_id: entity.bundle_id.clone(),
                    hwnd,
                    logical_column_rect: logical_col,
                    logical_fitted_rect: logical_col,
                    physical_visible_rect: monitor.logical_to_physical(logical_col),
                    physical_outer_rect: dwm_insets
                        .compensate_target(monitor.logical_to_physical(logical_col)),
                    actual_visible_rect: visible_before,
                    dwm_insets,
                    skipped_elevated: true,
                    skipped_settled: false,
                    converged: true,
                });
                continue;
            }

            let hint = self.resizable_hint_for(hwnd);
            // If Win32 styles declare a fixed-size window up front and we haven't observed it yet,
            // seed capabilities immediately so Pass 1 centers it directly without wasted resize!
            if self.capabilities.get(entity_id).is_none()
                && hint.resizable_w == Some(false)
                && hint.resizable_h == Some(false)
                && current_logical.width > 1.0
                && current_logical.height > 1.0
            {
                self.capabilities
                    .observe(entity_id, logical_col, current_logical, hint);
            }

            let caps_snapshot = self.capabilities.get(entity_id).cloned().unwrap_or_default();
            let logical_fitted = fit_window_in_slot(logical_col, &caps_snapshot);
            let physical_visible = monitor.logical_to_physical(logical_fitted);
            let physical_outer = dwm_insets.compensate_target(physical_visible);
            let was_maximized = self.ops.is_zoomed(hwnd);
            let was_iconic = self.ops.is_iconic(hwnd);

            // Zero-oscillation anti-ping-pong check:
            // Skip Win32 SetWindowPos / DeferWindowPos if already settled in this exact slot!
            let already_settled_in_slot = !was_maximized
                && !was_iconic
                && (caps_snapshot.is_settled_for(current_logical, logical_fitted)
                    || (caps_snapshot.converged
                        && self
                            .last_settled_slot
                            .get(&hwnd)
                            .map(|&prev| Self::rects_close(prev, logical_col, 1.5))
                            .unwrap_or(false)
                        && current_logical.min_x() >= logical_col.min_x() - 2.0
                        && current_logical.min_y() >= logical_col.min_y() - 2.0
                        && current_logical.max_x() <= logical_col.max_x() + 2.0
                        && current_logical.max_y() <= logical_col.max_y() + 2.0));

            if already_settled_in_slot {
                // Keep borrow generation current in journal (zero disk I/O if already borrowed)
                // so a stale return from an older generation can NEVER drop a live settled window!
                let _ = self.journal.record_borrow_window(
                    entity.id.clone(),
                    entity.pid,
                    Some(entity.bundle_id.clone()),
                    hwnd,
                    entity.window_title.clone(),
                    outer_before,
                    monitor.dpi.factor(),
                    was_maximized,
                );
                self.last_settled_slot.insert(hwnd, logical_col);
                skipped_settled.push(hwnd);
                plans_slots[slot_idx] = Some(TiledWindowPlan {
                    entity_id: entity.id.clone(),
                    bundle_id: entity.bundle_id.clone(),
                    hwnd,
                    logical_column_rect: logical_col,
                    logical_fitted_rect: logical_fitted,
                    physical_visible_rect: physical_visible,
                    physical_outer_rect: physical_outer,
                    actual_visible_rect: visible_before,
                    dwm_insets,
                    skipped_elevated: false,
                    skipped_settled: true,
                    converged: true,
                });
                continue;
            }

            // Borrow-once journal record persisted atomically before moving window.
            let newly_borrowed = self
                .journal
                .record_borrow_window(
                    entity.id.clone(),
                    entity.pid,
                    Some(entity.bundle_id.clone()),
                    hwnd,
                    entity.window_title.clone(),
                    outer_before,
                    monitor.dpi.factor(),
                    was_maximized,
                )
                .unwrap_or(false);

            // Un-minimize / un-maximize before atomic DeferWindowPos so Win32 honors exact bounds.
            if was_iconic || was_maximized {
                let _ = self.ops.restore_window(hwnd);
            }

            commands.push(DeferPosCommand {
                hwnd,
                insert_after: None,
                target_outer_rect: physical_outer,
                target_visible_rect: physical_visible,
                no_activate: true,
            });
            pending.push(PendingWindow {
                slot_idx,
                entity_id: entity.id.clone(),
                bundle_id: entity.bundle_id.clone(),
                hwnd,
                logical_col,
                logical_fitted,
                phys_vis: physical_visible,
                phys_out: physical_outer,
                insets: dwm_insets,
                hint,
                current_logical,
                newly_borrowed,
            });
        }

        let succeeded: HashSet<RawHwnd> = if commands.is_empty() {
            HashSet::new()
        } else {
            self.ops
                .apply_defer_window_pos_batch(&commands)
                .into_iter()
                .collect()
        };

        let mut recenter_cmds = Vec::new();
        let mut recenter_indices = Vec::new();

        for item in pending {
            if !succeeded.contains(&item.hwnd) {
                self.handle_uipi_move_failure(
                    &item.entity_id,
                    item.hwnd,
                    item.logical_fitted,
                    item.current_logical,
                    item.newly_borrowed,
                    generation,
                );
                skipped_elevated.push(item.hwnd);
                plans_slots[item.slot_idx] = Some(TiledWindowPlan {
                    entity_id: item.entity_id,
                    bundle_id: item.bundle_id,
                    hwnd: item.hwnd,
                    logical_column_rect: item.logical_col,
                    logical_fitted_rect: item.logical_fitted,
                    physical_visible_rect: item.phys_vis,
                    physical_outer_rect: item.phys_out,
                    actual_visible_rect: Rect::ZERO,
                    dwm_insets: item.insets,
                    skipped_elevated: true,
                    skipped_settled: false,
                    converged: true,
                });
                continue;
            }

            // Post-tile feedback loop: read back actual GetWindowRect / DWM extended bounds
            // and feed into `macstage_core::capability::CapabilityRegistry` + `MinWidthLearner`!
            let actual_outer = self.ops.get_window_rect(item.hwnd).unwrap_or(item.phys_out);
            let actual_visible = self
                .ops
                .get_dwm_extended_frame_bounds(item.hwnd)
                .unwrap_or_else(|| item.insets.visible_from_outer(actual_outer));
            let actual_logical = monitor.physical_to_logical(actual_visible);

            self.capabilities.observe(
                &item.entity_id,
                item.logical_fitted,
                actual_logical,
                item.hint,
            );
            let updated_caps = self
                .capabilities
                .get(&item.entity_id)
                .cloned()
                .unwrap_or_default();

            if actual_logical.width > item.logical_col.width + 4.0 {
                if self.min_widths.record_verified(
                    &item.entity_id,
                    &item.bundle_id,
                    actual_logical.width.ceil(),
                    true,
                ) {
                    learned.push(item.entity_id.clone());
                }
            } else if updated_caps.resizable_w {
                self.min_widths.heal_if_narrower(
                    &item.entity_id,
                    &item.bundle_id,
                    actual_logical.width,
                );
            }

            // Adaptive centering follow-up: if an unfamiliar window snapped to a smaller size
            // (fixed-size, max-clamped, aspect-locked, or terminal grid-stepped) inside its
            // column slot and landed off-center at top-left, center it immediately in physical
            // pixels while preserving its exact observed physical width/height (avoiding
            // fractional-DPI endpoint-rounding shrinkage that would drop a terminal cell).
            let recentered_logical = fit_window_in_slot(item.logical_col, &updated_caps);
            let phys_col = monitor.logical_to_physical(item.logical_col);
            let fits_inside_col = actual_visible.width <= phys_col.width + 2.0
                && actual_visible.height <= phys_col.height + 2.0;
            let ideal_phys_x = (phys_col.min_x()
                + ((phys_col.width - actual_visible.width) * 0.5).max(0.0))
            .round();
            let ideal_phys_y = (phys_col.min_y()
                + ((phys_col.height - actual_visible.height) * 0.5).max(0.0))
            .round();
            let needs_center = fits_inside_col
                && ((actual_visible.x - ideal_phys_x).abs() > 2.0
                    || (actual_visible.y - ideal_phys_y).abs() > 2.0);

            if needs_center {
                let target_phys_vis = Rect::new(
                    ideal_phys_x,
                    ideal_phys_y,
                    actual_visible.width,
                    actual_visible.height,
                );
                let target_logical = monitor.physical_to_logical(target_phys_vis);
                let target_phys_out = item.insets.compensate_target(target_phys_vis);
                recenter_cmds.push(DeferPosCommand {
                    hwnd: item.hwnd,
                    insert_after: None,
                    target_outer_rect: target_phys_out,
                    target_visible_rect: target_phys_vis,
                    no_activate: true,
                });
                recenter_indices.push((
                    item.slot_idx,
                    item.entity_id.clone(),
                    item.insets,
                    item.hint,
                    target_logical,
                    target_phys_vis,
                    item.logical_col,
                ));
            } else if fits_inside_col {
                self.last_settled_slot.insert(item.hwnd, item.logical_col);
            }

            plans_slots[item.slot_idx] = Some(TiledWindowPlan {
                entity_id: item.entity_id,
                bundle_id: item.bundle_id,
                hwnd: item.hwnd,
                logical_column_rect: item.logical_col,
                logical_fitted_rect: recentered_logical,
                physical_visible_rect: item.phys_vis,
                physical_outer_rect: item.phys_out,
                actual_visible_rect: actual_visible,
                dwm_insets: item.insets,
                skipped_elevated: false,
                skipped_settled: false,
                converged: updated_caps.converged,
            });
        }

        // Execute atomic centering batch if any unfamiliar window snapped smaller than its slot.
        if !recenter_cmds.is_empty() {
            let centered_ok: HashSet<RawHwnd> = self
                .ops
                .apply_defer_window_pos_batch(&recenter_cmds)
                .into_iter()
                .collect();
            for (slot_idx, entity_id, insets, hint, target_logical, target_phys_vis, logical_col) in
                recenter_indices
            {
                let Some(ref mut plan) = plans_slots[slot_idx] else {
                    continue;
                };
                let hwnd = plan.hwnd;
                if centered_ok.contains(&hwnd) {
                    let actual_outer = self
                        .ops
                        .get_window_rect(hwnd)
                        .unwrap_or(plan.physical_outer_rect);
                    let actual_visible = self
                        .ops
                        .get_dwm_extended_frame_bounds(hwnd)
                        .unwrap_or_else(|| insets.visible_from_outer(actual_outer));
                    let actual_logical = monitor.physical_to_logical(actual_visible);
                    self.capabilities
                        .observe(&entity_id, target_logical, actual_logical, hint);
                    let updated_caps = self
                        .capabilities
                        .get(&entity_id)
                        .cloned()
                        .unwrap_or_default();
                    plan.logical_fitted_rect = target_logical;
                    plan.physical_visible_rect = target_phys_vis;
                    plan.physical_outer_rect = insets.compensate_target(target_phys_vis);
                    plan.actual_visible_rect = actual_visible;
                    plan.converged = updated_caps.converged
                        || updated_caps.is_settled_for(actual_logical, target_logical);
                    self.last_settled_slot.insert(hwnd, logical_col);
                }
            }
        }

        let plans: Vec<TiledWindowPlan> = plans_slots.into_iter().flatten().collect();
        (plans, skipped_elevated, skipped_settled)
    }

    /// Universally classifies & clamps ANY stranger app's child popup/dialog/sheet/utility window
    /// into the safe zone between top ambient bar and bottom 40pt rail using
    /// `macstage_core::capability::{classify_window_role, clamp_role_rect}` + DWM inset compensation.
    /// Zero hardcoded app names!
    pub fn clamp_popup_into_safe_zone(
        &mut self,
        hwnd: RawHwnd,
        monitor: &WinMonitor,
        has_right_drawer: bool,
    ) -> Option<PopupClampOutcome> {
        self.clamp_popup_into_safe_zone_with_top_bar(
            hwnd,
            monitor,
            has_right_drawer,
            StageLayout::TOP_BAR_HEIGHT,
        )
    }

    /// Clamps a child popup/dialog into the safe zone for an explicit `top_bar_height` (unified `44pt`).
    pub fn clamp_popup_into_safe_zone_with_top_bar(
        &mut self,
        hwnd: RawHwnd,
        monitor: &WinMonitor,
        has_right_drawer: bool,
        top_bar_height: f64,
    ) -> Option<PopupClampOutcome> {
        if !self.ops.is_window(hwnd) || self.uipi_blocked_hwnds.contains(&hwnd) {
            return None;
        }
        let outer = self.ops.get_window_rect(hwnd)?;
        let visible = self
            .ops
            .get_dwm_extended_frame_bounds(hwnd)
            .unwrap_or(outer);
        let insets = DwmBorderInsets::from_outer_and_visible(outer, visible);

        let probe = self
            .style_hints
            .get(&hwnd)
            .copied()
            .or_else(|| self.ops.probe_style(hwnd));
        let parent_rect = probe
            .and_then(|p| p.owner_hwnd)
            .and_then(|oh| self.ops.get_dwm_extended_frame_bounds(oh));

        let role = if let Some(p) = probe {
            let has_owner = p.has_owner();
            let is_dialog_or_floating = p.is_dialog_or_floating_hint();
            let is_sheet = p.is_dlg_modal_frame && has_owner;
            let is_main_candidate = p.is_app_window && !has_owner && !is_dialog_or_floating;
            let classified = classify_window_role(
                is_main_candidate,
                has_owner,
                is_dialog_or_floating,
                is_sheet,
                visible,
                parent_rect,
            );
            // If this non-tiled foreign window entered Stage without explicit owner flags,
            // still treat it as Popup so it cannot occlude Stage top/bottom chrome.
            if matches!(classified, WindowRole::Main) && !self.active_tiled_hwnds.contains(&hwnd) {
                WindowRole::Popup
            } else {
                classified
            }
        } else {
            WindowRole::Popup
        };

        let phys_layout =
            monitor.compute_physical_stage_layout_with_top_bar(has_right_drawer, top_bar_height);
        let safe_rect = phys_layout.stage_slot;
        let clamped_visible = clamp_role_rect(role, visible, safe_rect, monitor.work_area)
            .unwrap_or_else(|| StageLayout::clamp_popup_rect(visible, safe_rect, monitor.work_area));

        let needs_move = (clamped_visible.x - visible.x).abs() > 1.0
            || (clamped_visible.y - visible.y).abs() > 1.0
            || (clamped_visible.width - visible.width).abs() > 1.0
            || (clamped_visible.height - visible.height).abs() > 1.0;

        let moved = if needs_move {
            let target_outer = insets.compensate_target(clamped_visible);
            if self.ops.set_window_rect_single(hwnd, target_outer, true) {
                true
            } else {
                // Elevated popup: degrade gracefully without stalling.
                self.uipi_blocked_hwnds.insert(hwnd);
                false
            }
        } else {
            false
        };

        Some(PopupClampOutcome {
            hwnd,
            role,
            moved,
            before_visible: visible,
            after_visible: if moved { clamped_visible } else { visible },
        })
    }

    /// Returns a single borrowed window to its pre-stage coordinates if not re-borrowed by a newer generation.
    pub fn return_single_window(&mut self, entity_id: &str, expected_generation: u64) -> bool {
        let Some(entry) = self.journal.get(entity_id).cloned() else {
            return false;
        };
        if let Some(hwnd) = entry.window_handle {
            self.last_settled_slot.remove(&hwnd);
        }
        let ok = self.apply_journal_entry_restore(&entry);
        let _ = self
            .journal
            .mark_returned_if_generation(entity_id, expected_generation);
        ok
    }

    /// Restores EVERY borrowed window currently tracked by the journal (and clears the journal file).
    /// Idempotent: calling twice restores 0 windows on the second call.
    pub fn restore_all_borrowed(&mut self) -> usize {
        let entries = match self.journal.take_all_and_clear() {
            Ok(e) => e,
            Err(_) => return 0,
        };
        let mut count = 0usize;
        for entry in &entries {
            if self.apply_journal_entry_restore(entry) {
                count += 1;
            }
        }
        self.active_tiled_hwnds.clear();
        self.active_tiled_entity_ids.clear();
        self.last_settled_slot.clear();
        count
    }

    /// Recovers and restores any leftover windows from a crashed session on disk.
    pub fn recover_crashed_session(&mut self) -> usize {
        let entries = match StageJournal::recover_from_disk(self.journal.path()) {
            Ok(e) => e,
            Err(_) => return 0,
        };
        let mut count = 0usize;
        for entry in &entries {
            if self.apply_journal_entry_restore(entry) {
                count += 1;
            }
        }
        self.last_settled_slot.clear();
        count
    }

    fn apply_journal_entry_restore(&mut self, entry: &JournalEntry) -> bool {
        let Some(hwnd) = entry.window_handle else {
            return false;
        };
        if !self.ops.is_window(hwnd) || !entry.is_valid() {
            return false;
        }
        let _ = self.ops.restore_window(hwnd);
        let ok = self.ops.set_window_rect_single(hwnd, entry.bounds(), true);
        if entry.was_maximized == Some(true) {
            let _ = self.ops.maximize_window(hwnd);
        }
        ok
    }
}

/// Pure-Rust Z-order & universal popup clamp guardian fed by Win32 `SetWinEventHook`
/// (`EVENT_SYSTEM_FOREGROUND`, `EVENT_OBJECT_LOCATIONCHANGE`, `EVENT_OBJECT_DESTROY`).
#[derive(Debug, Default)]
pub struct WinEventGuardian {
    pub self_pid: u32,
    pub stage_active: bool,
    pub tiled_hwnds: HashSet<RawHwnd>,
    pub chrome_hwnds: HashSet<RawHwnd>,
    pub last_foreground: Option<RawHwnd>,
}

impl WinEventGuardian {
    pub fn new(self_pid: u32) -> Self {
        Self {
            self_pid,
            stage_active: false,
            tiled_hwnds: HashSet::new(),
            chrome_hwnds: HashSet::new(),
            last_foreground: None,
        }
    }

    pub fn update_active_sets(
        &mut self,
        stage_active: bool,
        tiled: impl IntoIterator<Item = RawHwnd>,
        chrome: impl IntoIterator<Item = RawHwnd>,
    ) {
        self.stage_active = stage_active;
        self.tiled_hwnds = tiled.into_iter().collect();
        self.chrome_hwnds = chrome.into_iter().collect();
    }

    /// Processes a single WinEvent using default popup semantics (never hijacks unclassified
    /// unrelated foreground main windows — `INV-038a`).
    pub fn process_event(
        &mut self,
        event: WinEvent,
        window_rect: Option<Rect>,
        stage_bounds: Option<Rect>,
        safe_rect: Option<Rect>,
    ) -> WinEventAction {
        self.process_event_with_role(event, window_rect, stage_bounds, safe_rect, None, None)
    }

    /// Processes a single WinEvent with probed Win32 style flags & optional owner parent rect,
    /// classifying via `macstage_core::capability::classify_window_role` so ONLY true child
    /// popups/dialogs/sheets/utilities are clamped while unrelated foreign main windows are NEVER
    /// hijacked (`INV-038a`).
    pub fn process_event_with_role(
        &mut self,
        event: WinEvent,
        window_rect: Option<Rect>,
        stage_bounds: Option<Rect>,
        safe_rect: Option<Rect>,
        style_probe: Option<WindowStyleProbe>,
        parent_rect: Option<Rect>,
    ) -> WinEventAction {
        if event.hwnd == 0 || event.pid == self.self_pid || self.chrome_hwnds.contains(&event.hwnd)
        {
            return WinEventAction::None;
        }

        let is_clampable_role = |for_foreground: bool| -> bool {
            let Some(win) = window_rect else {
                return false;
            };
            match style_probe {
                Some(p) => {
                    let has_owner = p.has_owner();
                    let is_dialog_or_floating = p.is_dialog_or_floating_hint();
                    let is_sheet = p.is_dlg_modal_frame && has_owner;
                    let is_main_candidate = p.is_app_window && !has_owner && !is_dialog_or_floating;
                    let role = classify_window_role(
                        is_main_candidate,
                        has_owner,
                        is_dialog_or_floating,
                        is_sheet,
                        win,
                        parent_rect,
                    );
                    !matches!(role, WindowRole::Main)
                }
                // Without style probe: never hijack an unknown foreign foreground main window!
                None => !for_foreground,
            }
        };

        match event.kind {
            WinEventKind::Destroy => {
                if self.tiled_hwnds.remove(&event.hwnd) {
                    return WinEventAction::PruneDestroyed { hwnd: event.hwnd };
                }
                WinEventAction::None
            }
            WinEventKind::Foreground => {
                self.last_foreground = Some(event.hwnd);
                if !self.stage_active {
                    return WinEventAction::None;
                }
                if self.tiled_hwnds.contains(&event.hwnd) {
                    return WinEventAction::SyncZOrder {
                        foreground_hwnd: event.hwnd,
                    };
                }
                if is_clampable_role(true)
                    && Self::needs_popup_clamp(window_rect, stage_bounds, safe_rect)
                {
                    return WinEventAction::ClampPopup { hwnd: event.hwnd };
                }
                WinEventAction::None
            }
            WinEventKind::LocationChange => {
                if !self.stage_active || self.tiled_hwnds.contains(&event.hwnd) {
                    return WinEventAction::None;
                }
                if is_clampable_role(false)
                    && Self::needs_popup_clamp(window_rect, stage_bounds, safe_rect)
                {
                    return WinEventAction::ClampPopup { hwnd: event.hwnd };
                }
                WinEventAction::None
            }
        }
    }

    fn needs_popup_clamp(
        window_rect: Option<Rect>,
        stage_bounds: Option<Rect>,
        safe_rect: Option<Rect>,
    ) -> bool {
        let (Some(win), Some(safe)) = (window_rect, safe_rect) else {
            return false;
        };
        if !StageLayout::is_foreign_window_in_stage(Some(win), stage_bounds) {
            return false;
        }
        !safe.contains_rect(win)
    }
}

/// Native Win32 RAII hook installation for `SetWinEventHook` (`EVENT_SYSTEM_FOREGROUND`,
/// `EVENT_OBJECT_LOCATIONCHANGE`, `EVENT_OBJECT_DESTROY`).
#[cfg(windows)]
pub mod win_event_hooks {
    use std::ptr::null_mut;
    use std::sync::{Mutex, OnceLock};

    use windows_sys::Win32::Foundation::HWND;
    use windows_sys::Win32::UI::Accessibility::{SetWinEventHook, UnhookWinEvent, HWINEVENTHOOK};
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        GetWindowThreadProcessId, EVENT_OBJECT_DESTROY, EVENT_OBJECT_LOCATIONCHANGE,
        EVENT_SYSTEM_FOREGROUND, OBJID_WINDOW, WINEVENT_OUTOFCONTEXT, WINEVENT_SKIPOWNPROCESS,
    };

    use super::{WinEvent, WinEventKind};

    static EVENT_QUEUE: OnceLock<Mutex<Vec<WinEvent>>> = OnceLock::new();

    pub fn drain_win_events() -> Vec<WinEvent> {
        let cell = EVENT_QUEUE.get_or_init(|| Mutex::new(Vec::new()));
        if let Ok(mut guard) = cell.lock() {
            std::mem::take(&mut *guard)
        } else {
            Vec::new()
        }
    }

    unsafe extern "system" fn win_event_proc(
        _hook: HWINEVENTHOOK,
        event: u32,
        hwnd: HWND,
        id_object: i32,
        _id_child: i32,
        _thread: u32,
        _time: u32,
    ) {
        if hwnd.is_null() || id_object != OBJID_WINDOW {
            return;
        }
        let kind = match event {
            EVENT_SYSTEM_FOREGROUND => WinEventKind::Foreground,
            EVENT_OBJECT_LOCATIONCHANGE => WinEventKind::LocationChange,
            EVENT_OBJECT_DESTROY => WinEventKind::Destroy,
            _ => return,
        };
        let mut pid: u32 = 0;
        GetWindowThreadProcessId(hwnd, &mut pid);
        let ev = WinEvent {
            kind,
            hwnd: hwnd as usize as u64,
            pid,
        };
        let cell = EVENT_QUEUE.get_or_init(|| Mutex::new(Vec::new()));
        if let Ok(mut guard) = cell.lock() {
            if guard.len() < 256 {
                guard.push(ev);
            }
        }
    }

    pub struct ActiveWinEventHooks {
        hooks: Vec<HWINEVENTHOOK>,
    }

    impl ActiveWinEventHooks {
        pub fn install() -> Self {
            let flags = WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS;
            let specs = [
                (EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND),
                (EVENT_OBJECT_DESTROY, EVENT_OBJECT_DESTROY),
                (EVENT_OBJECT_LOCATIONCHANGE, EVENT_OBJECT_LOCATIONCHANGE),
            ];
            let mut hooks = Vec::with_capacity(specs.len());
            for (min_ev, max_ev) in specs {
                let h = unsafe {
                    SetWinEventHook(min_ev, max_ev, null_mut(), Some(win_event_proc), 0, 0, flags)
                };
                if !h.is_null() {
                    hooks.push(h);
                }
            }
            Self { hooks }
        }
    }

    impl Drop for ActiveWinEventHooks {
        fn drop(&mut self) {
            for h in self.hooks.drain(..) {
                unsafe {
                    let _ = UnhookWinEvent(h);
                }
            }
        }
    }
}

/// Helper to build a default `DpiScale` sanity fallback when no monitor matches.
#[allow(dead_code)]
pub(crate) fn _default_dpi() -> DpiScale {
    DpiScale::STANDARD
}
