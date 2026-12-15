//! Atomic 1/2/3-column zero-overlap Win32 window tiling engine,
//! universal stranger-app capability learning (`macstage_core::capability::CapabilityRegistry`),
//! adaptive slot centering with zero resize ping-pong oscillation, automatic column degradation,
//! UIPI (`ERROR_ACCESS_DENIED`) safe fallback with zero journal corruption, universal child-popup
//! safe-zone clamping, and `SetWinEventHook` Z-order & clamp guardian.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::time::{SystemTime, UNIX_EPOCH};

use macstage_core::capability::{
    clamp_role_rect, classify_foreground_activation_with_class, classify_window_role,
    fit_window_in_slot, is_untracked_same_pid_new_window, neighbor_prewarm_ids_for_viewport,
    ActivationCoalescer, AdoptionDecision, AdoptionGuard, CapabilityCacheKey, CapabilityRegistry,
    CapabilityStore, ForegroundActivationInput, ResizableHint, SlotReservationReason,
    SlotReservationStore, TilingWavePlanner, WindowCapabilities, WindowClass, WindowRole,
    WindowStateFlags,
};
use macstage_core::journal::JournalEntry;
use macstage_core::layout::{
    BackdropTransitionAction, BackdropTransitionContext, DwmBorderInsets, MinWidthLearner,
    MonotonicBackdropPolicy, StageLayout,
};
use macstage_core::model::{Rect, StageEntity};
use macstage_core::ribbon::{FittedViewport, RibbonStrip};
use serde::{Deserialize, Serialize};

use crate::engine::journal::{RecoveryReport, StageJournal};
use crate::platform::dpi::DpiScale;
use crate::platform::monitors::WinMonitor;
use crate::platform::windows::{
    classify_discovered_windows, DiscoveredWindow, RawHwnd, WindowStyleProbe,
};

fn fit_stage_columns(slot: Rect, minimums: &[f64]) -> Option<Vec<Rect>> {
    let floor = StageLayout::MIN_RIBBON_COLUMN_WIDTH;
    if let Some(equal) = StageLayout::fit_ribbon_columns_zero_overlap(slot, minimums, floor) {
        return Some(equal);
    }
    let gap = StageLayout::COLUMN_GAP;
    let available = slot.width - gap * minimums.len().saturating_sub(1) as f64;
    let minimums: Vec<_> = minimums.iter().map(|width| width.max(floor).ceil()).collect();
    if minimums.iter().sum::<f64>() > available {
        return None;
    }
    // Reserve space for the wider windows, then split the remaining width evenly.
    let mut descending = minimums.clone();
    descending.sort_by(|a, b| b.total_cmp(a));
    let mut remaining = available;
    let mut share = 0.0;
    for (index, minimum) in descending.into_iter().enumerate() {
        share = remaining / (minimums.len() - index) as f64;
        if minimum <= share { break; }
        remaining -= minimum;
    }
    let mut x = slot.x;
    let last = minimums.len().saturating_sub(1);
    Some(minimums.into_iter().enumerate().map(|(index, minimum)| {
        let width = if index == last { slot.max_x() - x } else { share.floor().max(minimum) };
        let column = Rect::new(x, slot.y, width, slot.height);
        x += width + gap;
        column
    }).collect())
}

/// Resolves the canonical persistent Windows capability cache path (`INV-047`):
/// 1) `STAGE_CAPABILITIES_PATH` env override if set and non-empty,
/// 2) `%LOCALAPPDATA%\Stage\capabilities.json` on Windows,
/// 3) `$XDG_STATE_HOME/stage/capabilities.json` or `$TMPDIR/stage-capabilities.json` on non-Windows.
pub fn default_capabilities_path() -> PathBuf {
    if let Ok(override_path) = std::env::var("STAGE_CAPABILITIES_PATH") {
        let trimmed = override_path.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed);
        }
    }
    if let Ok(local_app_data) = std::env::var("LOCALAPPDATA") {
        let trimmed = local_app_data.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed)
                .join("Stage")
                .join("capabilities.json");
        }
    }
    if let Ok(xdg_state) = std::env::var("XDG_STATE_HOME") {
        let trimmed = xdg_state.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed)
                .join("stage")
                .join("capabilities.json");
        }
    }
    std::env::temp_dir().join("stage-capabilities.json")
}

fn current_unix_secs() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

/// Explicit Z-order directive inside a single atomic `BeginDeferWindowPos` / `DeferWindowPos` /
/// `EndDeferWindowPos` batch (`BUG-128`, `INV-073`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DeferZOrder {
    /// Preserve existing Z-order (`SWP_NOZORDER`).
    Unchanged,
    /// Place at the top of the non-topmost Z-band (`HWND_TOP`, strictly beneath topmost Stage chrome).
    Top,
    /// Place strictly below `hwnd` (`hWndInsertAfter = hwnd`).
    After(RawHwnd),
    /// Safely order to the bottom of the non-topmost Z-band (`HWND_BOTTOM`, `OrderBackSafely`).
    Bottom,
}

/// Semantic role of one entry inside an atomic `BeginDeferWindowPos` batch (`INV-073`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DeferPosRole {
    TiledWindow,
    Backdrop,
    DisplacedSink,
    ChromePanel,
}

/// One atomic positioning & Z-order command inside a single `BeginDeferWindowPos` /
/// `DeferWindowPos` / `EndDeferWindowPos` batch (`BUG-128`, `INV-073`).
#[derive(Debug, Clone, PartialEq)]
pub struct DeferPosCommand {
    pub hwnd: RawHwnd,
    /// Legacy alias populated with `Some(h)` whenever `z_order == DeferZOrder::After(h)`.
    pub insert_after: Option<RawHwnd>,
    /// Explicit atomic Z-order target (`Top` / `After(hwnd)` / `Bottom` / `Unchanged`).
    pub z_order: DeferZOrder,
    /// Target outer `GetWindowRect` (already expanded by DWM invisible border insets).
    pub target_outer_rect: Rect,
    /// Target visible frame before DWM inset compensation (used for capability & min-width feedback).
    pub target_visible_rect: Rect,
    pub no_activate: bool,
    /// When `true`, passes `SWP_NOMOVE | SWP_NOSIZE` (pure atomic Z-order commit, 0 geometry churn).
    pub no_move_resize: bool,
    pub role: DeferPosRole,
}

impl DeferPosCommand {
    pub fn tiled(
        hwnd: RawHwnd,
        z_order: DeferZOrder,
        target_outer_rect: Rect,
        target_visible_rect: Rect,
        no_move_resize: bool,
    ) -> Self {
        Self {
            hwnd,
            insert_after: match z_order {
                DeferZOrder::After(h) if h != 0 => Some(h),
                _ => None,
            },
            z_order,
            target_outer_rect,
            target_visible_rect,
            no_activate: true,
            no_move_resize,
            role: DeferPosRole::TiledWindow,
        }
    }

    pub fn backdrop_z_only(backdrop_hwnd: RawHwnd, z_order: DeferZOrder) -> Self {
        Self {
            hwnd: backdrop_hwnd,
            insert_after: match z_order {
                DeferZOrder::After(h) if h != 0 => Some(h),
                _ => None,
            },
            z_order,
            target_outer_rect: Rect::ZERO,
            target_visible_rect: Rect::ZERO,
            no_activate: true,
            no_move_resize: true,
            role: DeferPosRole::Backdrop,
        }
    }

    pub fn displaced_sink(hwnd: RawHwnd, anchor_hwnd: RawHwnd) -> Self {
        let z_order = if anchor_hwnd != 0 {
            DeferZOrder::After(anchor_hwnd)
        } else {
            DeferZOrder::Bottom
        };
        Self {
            hwnd,
            insert_after: (anchor_hwnd != 0).then_some(anchor_hwnd),
            z_order,
            target_outer_rect: Rect::ZERO,
            target_visible_rect: Rect::ZERO,
            no_activate: true,
            no_move_resize: true,
            role: DeferPosRole::DisplacedSink,
        }
    }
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
    /// Previously tiled windows deterministically sunk behind `backdrop_hwnd` (`BUG-083`).
    pub displaced_sunk_hwnds: Vec<RawHwnd>,
    /// Adjacent off-viewport ribbon neighbors whose Win32 style & DWM insets were pre-warmed.
    pub prewarmed_neighbor_ids: Vec<String>,
    /// Entities that achieved a 1-shot warm hit from persistent `CapabilityStore` (`INV-047`).
    pub warm_hit_entities: Vec<String>,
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

/// Outcome of handling a window under the Round 5 5-class strategy (`BUG-111..115`, `INV-060..061`).
#[derive(Debug, Clone, PartialEq)]
pub struct LightboxClampOutcome {
    pub hwnd: RawHwnd,
    pub window_class: WindowClass,
    pub moved: bool,
    pub resized: bool,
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
    /// Newly launched or externally activated manageable app became frontmost on Stage display ->
    /// auto-adopt into Stage slot, fit cleanly, and sink displaced windows (`BUG-081`, `INV-051`).
    AdoptExternalWindow {
        hwnd: RawHwnd,
        pid: u32,
        entity_id: Option<String>,
    },
    /// Foreign or child popup overlapped top/bottom chrome -> clamp back into safe zone.
    ClampPopup { hwnd: RawHwnd },
    /// A tiled window closed -> remove from active set and request re-tile.
    PruneDestroyed { hwnd: RawHwnd },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WindowOwner {
    Verified(u64),
    Gone,
    Unknown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RestoreOutcome {
    Restored,
    Gone,
    Retry,
}

/// Pure Win32 window-operation abstraction enabling BOTH zero-overhead native Win32 calls AND
/// deterministic cross-platform simulation/property tests on macOS/Linux/Windows.
pub trait Win32WindowOps {
    fn is_window(&self, hwnd: RawHwnd) -> bool;
    fn window_shown(&self, hwnd: RawHwnd) -> bool { self.is_window(hwnd) }
    /// A denied owner lookup must not be confused with destruction.
    fn window_owner(&self, hwnd: RawHwnd, _pid: u32, _bundle: Option<&str>) -> WindowOwner {
        if self.is_window(hwnd) { WindowOwner::Unknown } else { WindowOwner::Gone }
    }
    fn is_iconic(&self, hwnd: RawHwnd) -> bool;
    fn is_zoomed(&self, hwnd: RawHwnd) -> bool;
    fn is_moving_or_resizing(&self, _hwnd: RawHwnd) -> bool {
        false
    }
    /// Returns true if `DWMWA_CLOAKED != 0` (e.g. another Virtual Desktop or suspended UWP).
    fn is_cloaked(&self, _hwnd: RawHwnd) -> bool {
        false
    }
    fn get_window_rect(&self, hwnd: RawHwnd) -> Option<Rect>;
    fn get_dwm_extended_frame_bounds(&self, hwnd: RawHwnd) -> Option<Rect>;
    /// Queries the normal (non-minimized, non-maximized) window bounds via `GetWindowPlacement`
    /// so iconic windows reporting `(-32000, -32000)` never corrupt `journal.json` (`INV-048`).
    fn get_normal_window_rect(&self, hwnd: RawHwnd) -> Option<Rect> {
        self.get_window_rect(hwnd)
            .filter(|r| r.is_finite() && r.x > -16_000.0 && r.y > -16_000.0)
    }
    fn restore_window(&mut self, hwnd: RawHwnd) -> bool;
    fn restore_window_for_tiling(&mut self, hwnd: RawHwnd) -> bool {
        self.restore_window(hwnd)
    }
    fn maximize_window(&mut self, hwnd: RawHwnd) -> bool;
    /// 清除 Stage 给该窗口加的边缘裁剪（只认 Stage 自己留在窗口上的标记）。
    /// 窗口没有被 Stage 裁剪，或已成功清除时返回 true。
    fn release_edge_clip(&mut self, _hwnd: RawHwnd) -> bool {
        true
    }
    /// Re-minimizes a window without stealing focus (`SW_SHOWMINNOACTIVE`) on Borrow-and-Return.
    fn minimize_window(&mut self, _hwnd: RawHwnd) -> bool {
        false
    }
    /// Atomically moves/resizes all windows in `commands` via `BeginDeferWindowPos` /
    /// `DeferWindowPos` / `EndDeferWindowPos`. Returns the list of HWNDs that succeeded.
    fn apply_defer_window_pos_batch(&mut self, commands: &[DeferPosCommand]) -> Vec<RawHwnd>;
    fn set_window_rect_single(&mut self, hwnd: RawHwnd, outer_rect: Rect, no_activate: bool) -> bool;
    fn set_foreground(&mut self, hwnd: RawHwnd) -> bool;
    fn covered_tile(&self, _bg: RawHwnd, _tiles: &[RawHwnd]) -> Option<RawHwnd> { None }
    fn bring_backdrop_behind(&mut self, backdrop_hwnd: RawHwnd, lowest_tiled_hwnd: RawHwnd) -> bool;
    /// Deterministically sinks a displaced tiled window strictly behind `backdrop_hwnd` so it
    /// never peeks behind the active app or bleeds through the 6pt inter-column gutter (`BUG-083`).
    fn sink_window_behind_backdrop(&mut self, _hwnd: RawHwnd, _backdrop_hwnd: RawHwnd) -> bool {
        false
    }
    /// Probes Win32 `GWL_STYLE` / `GWL_EXSTYLE` / `GW_OWNER` for universal stranger-app capability & role checks.
    fn probe_style(&self, _hwnd: RawHwnd) -> Option<WindowStyleProbe> {
        None
    }
    /// Safely closes an external window via `WM_CLOSE` (with own-PID protection).
    fn close_window(&mut self, _hwnd: RawHwnd) -> bool {
        false
    }
    /// Opens Windows File Explorer (`explorer.exe`).
    fn open_explorer(&mut self) -> bool {
        false
    }
    /// Opens the user's Windows Downloads folder (`explorer.exe shell:Downloads`).
    fn open_downloads(&mut self) -> bool {
        false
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
    fn window_owner(&self, hwnd: RawHwnd, pid: u32, bundle: Option<&str>) -> WindowOwner {
        use crate::platform::windows::current_window_owner;
        if !self.is_window(hwnd) { return WindowOwner::Gone; }
        let Some((actual_pid, started, actual_bundle)) = current_window_owner(hwnd) else {
            return WindowOwner::Unknown;
        };
        if pid != actual_pid {
            WindowOwner::Gone
        } else if !macstage_core::journal::WindowJournal::should_allow_restore(bundle, Some(&actual_bundle)) {
            WindowOwner::Unknown
        } else {
            WindowOwner::Verified(started)
        }
    }

    fn is_window(&self, hwnd: RawHwnd) -> bool {
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::UI::WindowsAndMessaging::IsWindow;
        hwnd != 0 && unsafe { IsWindow(hwnd as usize as HWND) != 0 }
    }

    fn window_shown(&self, hwnd: RawHwnd) -> bool {
        use windows_sys::Win32::UI::WindowsAndMessaging::IsWindowVisible;
        unsafe { IsWindowVisible(hwnd as usize as _) != 0 }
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

    fn is_moving_or_resizing(&self, hwnd: RawHwnd) -> bool {
        use std::mem::{size_of, zeroed};
        use std::ptr::null_mut;
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::UI::Input::KeyboardAndMouse::{GetAsyncKeyState, VK_LBUTTON, VK_RBUTTON};
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            GetGUIThreadInfo, GetWindowThreadProcessId, GUITHREADINFO, GUI_INMOVESIZE,
        };

        unsafe {
            // Some custom title bars implement dragging without a system move/size loop.
            // GetCapture only reports this thread's capture. A drag owned by
            // Stage's rail cannot be a custom title-bar drag in a borrowed app.
            let local_capture = windows_sys::Win32::UI::Input::KeyboardAndMouse::GetCapture();
            if (local_capture.is_null() && GetAsyncKeyState(i32::from(VK_LBUTTON)) < 0)
                || GetAsyncKeyState(i32::from(VK_RBUTTON)) < 0
            {
                return true;
            }
            let hwnd = hwnd as usize as HWND;
            let thread = GetWindowThreadProcessId(hwnd, null_mut());
            let mut info: GUITHREADINFO = zeroed();
            info.cbSize = size_of::<GUITHREADINFO>() as u32;
            thread != 0 && GetGUIThreadInfo(thread, &mut info) != 0
                && info.flags & GUI_INMOVESIZE != 0 && info.hwndMoveSize == hwnd
        }
    }

    fn is_cloaked(&self, hwnd: RawHwnd) -> bool {
        use std::ffi::c_void;
        use std::mem::size_of;
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::Graphics::Dwm::{DwmGetWindowAttribute, DWMWA_CLOAKED};
        if hwnd == 0 {
            return false;
        }
        let mut cloaked: u32 = 0;
        let hr = unsafe {
            DwmGetWindowAttribute(
                hwnd as usize as HWND,
                DWMWA_CLOAKED as u32,
                &mut cloaked as *mut u32 as *mut c_void,
                size_of::<u32>() as u32,
            )
        };
        hr >= 0 && cloaked != 0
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

    fn get_normal_window_rect(&self, hwnd: RawHwnd) -> Option<Rect> {
        use std::mem::{size_of, zeroed};
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::Graphics::Gdi::{
            GetMonitorInfoW, MonitorFromWindow, MONITORINFO, MONITOR_DEFAULTTONEAREST,
        };
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            GetWindowLongPtrW, GetWindowPlacement, GWL_EXSTYLE, WINDOWPLACEMENT, WS_EX_TOOLWINDOW,
        };
        if hwnd == 0 {
            return None;
        }
        let hwnd = hwnd as usize as HWND;
        let mut wp: WINDOWPLACEMENT = unsafe { zeroed() };
        wp.length = size_of::<WINDOWPLACEMENT>() as u32;
        if unsafe { GetWindowPlacement(hwnd, &mut wp) } == 0 {
            return None;
        }
        let mut rect = Self::to_rect(wp.rcNormalPosition);
        let is_tool_window = unsafe { GetWindowLongPtrW(hwnd, GWL_EXSTYLE) as u32 }
            & WS_EX_TOOLWINDOW
            != 0;
        if !is_tool_window {
            // WINDOWPLACEMENT reports workspace coordinates for ordinary top-level windows.
            // The journal and SetWindowPos use physical screen coordinates.
            let monitor = unsafe { MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST) };
            let mut info: MONITORINFO = unsafe { zeroed() };
            info.cbSize = size_of::<MONITORINFO>() as u32;
            if monitor.is_null() || unsafe { GetMonitorInfoW(monitor, &mut info) } == 0 {
                return None;
            }
            rect.x += f64::from(info.rcWork.left) - f64::from(info.rcMonitor.left);
            rect.y += f64::from(info.rcWork.top) - f64::from(info.rcMonitor.top);
        }
        (rect.is_finite()
            && rect.width > 0.0
            && rect.height > 0.0
            && !JournalEntry::is_win32_minimized_sentinel(rect))
        .then_some(rect)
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

    fn release_edge_clip(&mut self, hwnd: RawHwnd) -> bool {
        crate::platform::windows::release_edge_clip(hwnd)
    }

    fn restore_window_for_tiling(&mut self, hwnd: RawHwnd) -> bool {
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::UI::WindowsAndMessaging::{ShowWindow, SW_SHOWNOACTIVATE};
        if !self.is_window(hwnd) {
            return false;
        }
        unsafe { ShowWindow(hwnd as usize as HWND, SW_SHOWNOACTIVATE) };
        !self.is_iconic(hwnd) && !self.is_zoomed(hwnd)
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

    fn minimize_window(&mut self, hwnd: RawHwnd) -> bool {
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::UI::WindowsAndMessaging::{ShowWindow, SW_SHOWMINNOACTIVE};
        if hwnd == 0 {
            return false;
        }
        unsafe {
            ShowWindow(hwnd as usize as HWND, SW_SHOWMINNOACTIVE);
        }
        true
    }

    fn apply_defer_window_pos_batch(&mut self, commands: &[DeferPosCommand]) -> Vec<RawHwnd> {
        use windows_sys::Win32::Foundation::{GetLastError, SetLastError, ERROR_ACCESS_DENIED, HWND};
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            BeginDeferWindowPos, DeferWindowPos, EndDeferWindowPos, SetWindowPos, HWND_BOTTOM,
            HWND_TOP, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SWP_NOZORDER,
        };

        if commands.is_empty() {
            return Vec::new();
        }

        let resolve_z = |cmd: &DeferPosCommand, z_override: Option<DeferZOrder>| -> (HWND, u32) {
            let mut flags = if cmd.no_activate { SWP_NOACTIVATE } else { 0 };
            if cmd.no_move_resize {
                flags |= SWP_NOMOVE | SWP_NOSIZE;
            }
            let eff_z = z_override.unwrap_or(cmd.z_order);
            let insert_after = match eff_z {
                DeferZOrder::Top => HWND_TOP,
                DeferZOrder::Bottom => HWND_BOTTOM,
                DeferZOrder::After(h) if h != 0 => h as usize as HWND,
                _ => match cmd.insert_after {
                    Some(h) if h != 0 && z_override.is_none() => h as usize as HWND,
                    _ => {
                        flags |= SWP_NOZORDER;
                        HWND_TOP
                    }
                },
            };
            (insert_after, flags)
        };

        let apply_single_fallback = |cmds: &[DeferPosCommand]| -> Vec<RawHwnd> {
            let mut succeeded = Vec::with_capacity(cmds.len());
            let mut ok_set = HashSet::with_capacity(cmds.len());
            let mut last_ok_tiled: Option<RawHwnd> = None;
            let mut backdrop_ok: Option<RawHwnd> = None;
            let had_tiled = cmds.iter().any(|c| c.role == DeferPosRole::TiledWindow);

            for cmd in cmds {
                if cmd.hwnd == 0 {
                    continue;
                }
                let z_override = match cmd.role {
                    DeferPosRole::TiledWindow => match cmd.z_order {
                        DeferZOrder::After(prev) if !ok_set.contains(&prev) => {
                            Some(last_ok_tiled.map(DeferZOrder::After).unwrap_or(DeferZOrder::Top))
                        }
                        _ => None,
                    },
                    DeferPosRole::Backdrop => {
                        if let Some(anchor) = last_ok_tiled {
                            Some(DeferZOrder::After(anchor))
                        } else if had_tiled {
                            // All tiled windows in the batch failed UIPI: NEVER hoist backdrop!
                            Some(DeferZOrder::Bottom)
                        } else {
                            None
                        }
                    }
                    DeferPosRole::DisplacedSink => match cmd.z_order {
                        DeferZOrder::After(prev) if !ok_set.contains(&prev) => {
                            Some(backdrop_ok.map(DeferZOrder::After).unwrap_or(DeferZOrder::Bottom))
                        }
                        _ => None,
                    },
                    DeferPosRole::ChromePanel => None,
                };
                let (insert_after, flags) = resolve_z(cmd, z_override);
                let (x, y, w, h) = if cmd.no_move_resize {
                    (0, 0, 0, 0)
                } else {
                    (
                        cmd.target_outer_rect.min_x().round() as i32,
                        cmd.target_outer_rect.min_y().round() as i32,
                        cmd.target_outer_rect.width.round().max(1.0) as i32,
                        cmd.target_outer_rect.height.round().max(1.0) as i32,
                    )
                };
                let ok = unsafe {
                    SetLastError(0);
                    let res = SetWindowPos(
                        cmd.hwnd as usize as HWND,
                        insert_after,
                        x,
                        y,
                        w,
                        h,
                        flags,
                    ) != 0;
                    if !res && GetLastError() == ERROR_ACCESS_DENIED {
                        false
                    } else {
                        res
                    }
                };
                if ok {
                    ok_set.insert(cmd.hwnd);
                    succeeded.push(cmd.hwnd);
                    match cmd.role {
                        DeferPosRole::TiledWindow => last_ok_tiled = Some(cmd.hwnd),
                        DeferPosRole::Backdrop => backdrop_ok = Some(cmd.hwnd),
                        DeferPosRole::DisplacedSink | DeferPosRole::ChromePanel => {}
                    }
                }
            }
            succeeded
        };

        unsafe { SetLastError(0) };
        let mut hdwp = unsafe { BeginDeferWindowPos(commands.len() as i32) };
        if hdwp.is_null() {
            return apply_single_fallback(commands);
        }

        let mut queued = Vec::with_capacity(commands.len());
        for cmd in commands {
            if cmd.hwnd == 0 {
                continue;
            }
            let (insert_after, flags) = resolve_z(cmd, None);
            let (x, y, w, h) = if cmd.no_move_resize {
                (0, 0, 0, 0)
            } else {
                (
                    cmd.target_outer_rect.min_x().round() as i32,
                    cmd.target_outer_rect.min_y().round() as i32,
                    cmd.target_outer_rect.width.round().max(1.0) as i32,
                    cmd.target_outer_rect.height.round().max(1.0) as i32,
                )
            };
            // A translation must not trigger application layout/resize handling.
            let flags = if !cmd.no_move_resize && self.get_window_rect(cmd.hwnd)
                .is_some_and(|r| r.width == w as f64 && r.height == h as f64) {
                flags | SWP_NOSIZE
            } else { flags };
            let next = unsafe {
                SetLastError(0);
                DeferWindowPos(
                    hdwp,
                    cmd.hwnd as usize as HWND,
                    insert_after,
                    x,
                    y,
                    w,
                    h,
                    flags,
                )
            };
            if next.is_null() {
                // `DeferWindowPos` failed (often because one window is elevated/UIPI);
                // gracefully fall back to per-window SetWindowPos preserving monotonic Z-order
                // so non-elevated siblings still tile and UIPI entries roll back cleanly (`INV-041b`)!
                return apply_single_fallback(commands);
            }
            hdwp = next;
            queued.push(cmd.hwnd);
        }

        unsafe { SetLastError(0) };
        if unsafe { EndDeferWindowPos(hdwp) } != 0 {
            queued
        } else {
            apply_single_fallback(commands)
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

    fn covered_tile(&self, bg: RawHwnd, tiles: &[RawHwnd]) -> Option<RawHwnd> {
        use windows_sys::Win32::Foundation::{HWND, POINT};
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            GetWindow, IsIconic, IsWindowVisible, WindowFromPoint, GW_HWNDNEXT,
        };
        // An accepted DeferWindowPos batch does not guarantee that other apps
        // kept their relative order. Only repair an actual hit on our own backdrop.
        let bg = bg as usize as HWND;
        if bg.is_null() || unsafe { IsWindowVisible(bg) } == 0 { return None; }
        let covered = |&id: &RawHwnd| {
            let h = id as usize as HWND;
            let Some(rect) = self.get_window_rect(id) else { return false; };
            let point = POINT { x: rect.mid_x() as i32, y: rect.mid_y() as i32 };
            unsafe { IsWindowVisible(h) != 0 && IsIconic(h) == 0 && WindowFromPoint(point) == bg }
        };
        let mut hits = tiles.iter().filter(|id| covered(id));
        let first = *hits.next()?;
        if hits.next().is_none() { return Some(first); }
        // Left-to-right pane order need not match the native stacking order.
        let mut cursor = bg;
        let mut lowest = None;
        for _ in 0..256 {
            cursor = unsafe { GetWindow(cursor, GW_HWNDNEXT) };
            if cursor.is_null() { break; }
            let id = cursor as usize as RawHwnd;
            if tiles.contains(&id) && covered(&id) { lowest = Some(id); }
        }
        lowest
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

    fn sink_window_behind_backdrop(&mut self, hwnd: RawHwnd, backdrop_hwnd: RawHwnd) -> bool {
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            IsWindow, SetWindowPos, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE,
        };
        if hwnd == 0 || backdrop_hwnd == 0 || hwnd == backdrop_hwnd {
            return false;
        }
        let h = hwnd as usize as HWND;
        unsafe {
            if IsWindow(h) == 0 {
                return false;
            }
            SetWindowPos(
                h,
                backdrop_hwnd as usize as HWND,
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

    fn close_window(&mut self, hwnd: RawHwnd) -> bool {
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::System::Threading::GetCurrentProcessId;
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            GetWindowThreadProcessId, IsWindow, PostMessageW, WM_CLOSE,
        };
        if hwnd == 0 {
            return false;
        }
        let h = hwnd as usize as HWND;
        unsafe {
            if IsWindow(h) == 0 {
                return false;
            }
            let mut pid: u32 = 0;
            let _ = GetWindowThreadProcessId(h, &mut pid);
            if pid == 0 || pid == GetCurrentProcessId() {
                return false;
            }
            PostMessageW(h, WM_CLOSE, 0, 0) != 0
        }
    }

    fn open_explorer(&mut self) -> bool {
        std::process::Command::new("explorer.exe").spawn().is_ok()
    }

    fn open_downloads(&mut self) -> bool {
        std::process::Command::new("explorer.exe")
            .arg("shell:Downloads")
            .spawn()
            .is_ok()
    }
}

/// Deterministic simulated Win32 window state supporting EVERY stranger-app constraint
/// (fixed-size, min/max clamped, aspect-locked video player, character-grid terminal,
/// UIPI elevated admin window, owned child dialog/popup) for host tests, `--self-test`, & `--bench`.
#[derive(Debug, Clone)]
pub struct MockWindowState {
    pub hwnd: RawHwnd,
    pub outer_rect: Rect,
    /// Saved normal (un-minimized / un-maximized) outer rect for `GetWindowPlacement` simulation
    /// when `is_iconic == true` and `outer_rect` holds Win32's `(-32000, -32000)` iconic sentinel.
    pub normal_outer_rect: Option<Rect>,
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
    /// Simulates `DWMWA_CLOAKED != 0` (window hidden on another Windows Virtual Desktop).
    pub is_cloaked: bool,
    /// Simulates UIPI / `ERROR_ACCESS_DENIED` on elevated admin windows.
    pub is_elevated: bool,
    /// Total number of Win32 move/resize operations actually executed on this mock window.
    pub move_count: usize,
}

impl MockWindowState {
    pub fn new(hwnd: RawHwnd, visible_rect: Rect, dwm_insets: DwmBorderInsets) -> Self {
        let outer_rect = dwm_insets.compensate_target(visible_rect);
        Self {
            hwnd,
            outer_rect,
            normal_outer_rect: Some(outer_rect),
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
            is_cloaked: false,
            is_elevated: false,
            move_count: 0,
        }
    }

    pub fn visible_rect(&self) -> Rect {
        self.dwm_insets.visible_from_outer(self.outer_rect)
    }

    /// Creates a simulated minimized (`IsIconic`) Win32 window whose `GetWindowRect` reports the
    /// synthetic `(-32000, -32000, 160, 28)` iconic sentinel while `GetWindowPlacement` preserves
    /// its real `normal_visible_rect` (`INV-048`).
    pub fn new_minimized(
        hwnd: RawHwnd,
        normal_visible_rect: Rect,
        dwm_insets: DwmBorderInsets,
    ) -> Self {
        let normal_outer = dwm_insets.compensate_target(normal_visible_rect);
        let mut st = Self::new(hwnd, normal_visible_rect, dwm_insets);
        st.normal_outer_rect = Some(normal_outer);
        st.outer_rect = Rect::new(-32_000.0, -32_000.0, 160.0, 28.0);
        st.is_iconic = true;
        st
    }
}

/// Cross-platform deterministic Win32 backend recording every atomic `DeferWindowPos` batch
/// and tracking exact front-to-back Z-order (`index 0 = frontmost`, `INV-073`).
#[derive(Debug, Default)]
pub struct MockWin32Ops {
    pub windows: HashMap<RawHwnd, MockWindowState>,
    /// Simulated front-to-back Win32 Z-order stack (index `0` = topmost in non-topmost band).
    pub z_order: Vec<RawHwnd>,
    pub batch_count: usize,
    pub last_batch: Vec<DeferPosCommand>,
    pub foreground_hwnd: Option<RawHwnd>,
    pub backdrop_z_syncs: usize,
    /// Number of legacy separate `bring_backdrop_behind` / `sink_window_behind_backdrop` calls
    /// (MUST stay `0` during atomic Stage tiling batches, `BUG-128`, `INV-073`).
    pub separate_z_calls: usize,
    pub sunk_behind_backdrop: Vec<(RawHwnd, RawHwnd)>,
    pub sunk_hwnds: HashSet<RawHwnd>,
    pub restore_calls: usize,
    pub minimize_calls: usize,
    pub style_probe_calls: usize,
    pub closed_hwnds: Vec<RawHwnd>,
    /// Simulate an accepted WM_CLOSE while the target still displays a save prompt.
    pub defer_close: bool,
    pub close_requests: Vec<RawHwnd>,
    /// Explicit PID and creation time for handle-reuse/restart tests.
    pub owners: HashMap<RawHwnd, (u32, u64)>,
    pub owner_unavailable: HashSet<RawHwnd>,
    pub explorer_opens: usize,
    pub downloads_opens: usize,
    /// 模拟 Stage 留在窗口上的边缘裁剪标记（异常退出后依然存在）。
    pub edge_clipped: HashSet<RawHwnd>,
    /// 模拟清除裁剪失败的窗口。
    pub edge_clip_release_fails: HashSet<RawHwnd>,
}

impl MockWin32Ops {
    pub fn insert(&mut self, win: MockWindowState) {
        let hwnd = win.hwnd;
        self.windows.insert(hwnd, win);
        if !self.z_order.contains(&hwnd) {
            self.z_order.push(hwnd);
        }
    }

    /// Returns front-to-back Z-order index (smaller = closer to viewer / higher Z).
    pub fn z_index(&self, hwnd: RawHwnd) -> Option<usize> {
        self.z_order.iter().position(|&h| h == hwnd)
    }

    /// Returns `true` iff `a` is strictly in front of `b` (`z(a) > z(b)`).
    pub fn is_above(&self, a: RawHwnd, b: RawHwnd) -> bool {
        match (self.z_index(a), self.z_index(b)) {
            (Some(ia), Some(ib)) => ia < ib,
            _ => false,
        }
    }

    fn place_in_z_order(&mut self, hwnd: RawHwnd, z: DeferZOrder) {
        if hwnd == 0 {
            return;
        }
        if z == DeferZOrder::Unchanged {
            if !self.z_order.contains(&hwnd) {
                self.z_order.push(hwnd);
            }
            return;
        }
        self.z_order.retain(|&h| h != hwnd);
        match z {
            DeferZOrder::Top => self.z_order.insert(0, hwnd),
            DeferZOrder::Bottom => self.z_order.push(hwnd),
            DeferZOrder::After(anchor) => {
                if let Some(pos) = self.z_order.iter().position(|&h| h == anchor) {
                    self.z_order.insert(pos + 1, hwnd);
                } else {
                    self.z_order.push(hwnd);
                }
            }
            DeferZOrder::Unchanged => {}
        }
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
    fn window_owner(&self, hwnd: RawHwnd, pid: u32, _bundle: Option<&str>) -> WindowOwner {
        if !self.is_window(hwnd) { return WindowOwner::Gone; }
        if self.owner_unavailable.contains(&hwnd) { return WindowOwner::Unknown; }
        match self.owners.get(&hwnd) {
            Some(&(actual, _)) if pid != actual => WindowOwner::Gone,
            Some(&(_, start)) => WindowOwner::Verified(start),
            None => WindowOwner::Verified(1),
        }
    }

    fn is_window(&self, hwnd: RawHwnd) -> bool {
        self.windows.contains_key(&hwnd)
    }

    fn is_iconic(&self, hwnd: RawHwnd) -> bool {
        self.windows.get(&hwnd).map(|w| w.is_iconic).unwrap_or(false)
    }

    fn is_zoomed(&self, hwnd: RawHwnd) -> bool {
        self.windows.get(&hwnd).map(|w| w.is_zoomed).unwrap_or(false)
    }

    fn is_cloaked(&self, hwnd: RawHwnd) -> bool {
        self.windows.get(&hwnd).map(|w| w.is_cloaked).unwrap_or(false)
    }

    fn release_edge_clip(&mut self, hwnd: RawHwnd) -> bool {
        if self.edge_clip_release_fails.contains(&hwnd) {
            return false;
        }
        self.edge_clipped.remove(&hwnd);
        true
    }

    fn get_window_rect(&self, hwnd: RawHwnd) -> Option<Rect> {
        self.windows.get(&hwnd).map(|w| w.outer_rect)
    }

    fn get_dwm_extended_frame_bounds(&self, hwnd: RawHwnd) -> Option<Rect> {
        self.windows.get(&hwnd).map(MockWindowState::visible_rect)
    }

    fn get_normal_window_rect(&self, hwnd: RawHwnd) -> Option<Rect> {
        let w = self.windows.get(&hwnd)?;
        if let Some(nr) = w.normal_outer_rect {
            if nr.is_finite() && nr.width > 0.0 && nr.height > 0.0 && nr.x > -16_000.0 && nr.y > -16_000.0 {
                return Some(nr);
            }
        }
        if w.outer_rect.is_finite() && w.outer_rect.x > -16_000.0 && w.outer_rect.y > -16_000.0 {
            Some(w.outer_rect)
        } else {
            None
        }
    }

    fn restore_window(&mut self, hwnd: RawHwnd) -> bool {
        if let Some(w) = self.windows.get_mut(&hwnd) {
            if w.is_elevated {
                return false;
            }
            if w.is_iconic && (w.outer_rect.x <= -16_000.0 || w.outer_rect.y <= -16_000.0) {
                if let Some(nr) = w.normal_outer_rect {
                    w.outer_rect = nr;
                }
            }
            w.is_iconic = false;
            w.is_zoomed = false;
            self.restore_calls += 1;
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

    fn minimize_window(&mut self, hwnd: RawHwnd) -> bool {
        if let Some(w) = self.windows.get_mut(&hwnd) {
            if w.is_elevated {
                return false;
            }
            w.is_iconic = true;
            w.is_zoomed = false;
            self.minimize_calls += 1;
            true
        } else {
            false
        }
    }

    fn apply_defer_window_pos_batch(&mut self, commands: &[DeferPosCommand]) -> Vec<RawHwnd> {
        self.batch_count += 1;
        self.last_batch = commands.to_vec();
        let mut ok = Vec::with_capacity(commands.len());
        let mut ok_set = HashSet::with_capacity(commands.len());
        let mut last_ok_tiled: Option<RawHwnd> = None;
        let mut backdrop_ok: Option<RawHwnd> = None;
        let had_tiled = commands.iter().any(|c| c.role == DeferPosRole::TiledWindow);

        for cmd in commands {
            if cmd.hwnd == 0 {
                continue;
            }
            match cmd.role {
                DeferPosRole::TiledWindow => {
                    let applied = if let Some(w) = self.windows.get_mut(&cmd.hwnd) {
                        if w.is_elevated {
                            false
                        } else if cmd.no_move_resize {
                            true
                        } else {
                            Self::apply_rect_to_mock(w, cmd.target_outer_rect)
                        }
                    } else {
                        false
                    };
                    if applied {
                        let eff_z = match cmd.z_order {
                            DeferZOrder::After(prev) if !ok_set.contains(&prev) => {
                                last_ok_tiled.map(DeferZOrder::After).unwrap_or(DeferZOrder::Top)
                            }
                            other => other,
                        };
                        self.place_in_z_order(cmd.hwnd, eff_z);
                        self.sunk_hwnds.remove(&cmd.hwnd);
                        ok_set.insert(cmd.hwnd);
                        ok.push(cmd.hwnd);
                        last_ok_tiled = Some(cmd.hwnd);
                    }
                }
                DeferPosRole::Backdrop => {
                    let eff_z = if let Some(anchor) = last_ok_tiled {
                        match cmd.z_order {
                            DeferZOrder::After(prev) if ok_set.contains(&prev) => {
                                DeferZOrder::After(prev)
                            }
                            DeferZOrder::Bottom => DeferZOrder::Bottom,
                            _ => DeferZOrder::After(anchor),
                        }
                    } else if had_tiled {
                        DeferZOrder::Bottom
                    } else {
                        cmd.z_order
                    };
                    self.place_in_z_order(cmd.hwnd, eff_z);
                    self.backdrop_z_syncs += 1;
                    backdrop_ok = Some(cmd.hwnd);
                    ok_set.insert(cmd.hwnd);
                    ok.push(cmd.hwnd);
                }
                DeferPosRole::DisplacedSink => {
                    let can_sink = self
                        .windows
                        .get(&cmd.hwnd)
                        .map(|w| !w.is_elevated)
                        .unwrap_or(false);
                    if can_sink {
                        let eff_z = match cmd.z_order {
                            DeferZOrder::After(prev) if ok_set.contains(&prev) => {
                                DeferZOrder::After(prev)
                            }
                            _ => backdrop_ok
                                .map(DeferZOrder::After)
                                .unwrap_or(DeferZOrder::Bottom),
                        };
                        self.place_in_z_order(cmd.hwnd, eff_z);
                        if let Some(bg) = backdrop_ok.or(cmd.insert_after) {
                            self.sunk_behind_backdrop.push((cmd.hwnd, bg));
                        }
                        self.sunk_hwnds.insert(cmd.hwnd);
                        ok_set.insert(cmd.hwnd);
                        ok.push(cmd.hwnd);
                    }
                }
                DeferPosRole::ChromePanel => {
                    self.place_in_z_order(cmd.hwnd, cmd.z_order);
                    ok_set.insert(cmd.hwnd);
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
            self.sunk_hwnds.remove(&hwnd);
            self.place_in_z_order(hwnd, DeferZOrder::Top);
            true
        } else {
            false
        }
    }

    fn covered_tile(&self, bg: RawHwnd, tiles: &[RawHwnd]) -> Option<RawHwnd> {
        self.z_order.iter().rev().copied().find(|h| tiles.contains(h) && self.is_above(bg, *h))
    }

    fn bring_backdrop_behind(&mut self, backdrop_hwnd: RawHwnd, lowest_tiled_hwnd: RawHwnd) -> bool {
        self.separate_z_calls += 1;
        self.backdrop_z_syncs += 1;
        self.place_in_z_order(backdrop_hwnd, DeferZOrder::After(lowest_tiled_hwnd));
        true
    }

    fn sink_window_behind_backdrop(&mut self, hwnd: RawHwnd, backdrop_hwnd: RawHwnd) -> bool {
        self.separate_z_calls += 1;
        if hwnd == 0 || backdrop_hwnd == 0 || hwnd == backdrop_hwnd {
            return false;
        }
        if let Some(w) = self.windows.get(&hwnd) {
            if w.is_elevated {
                return false;
            }
            self.place_in_z_order(hwnd, DeferZOrder::After(backdrop_hwnd));
            self.sunk_behind_backdrop.push((hwnd, backdrop_hwnd));
            self.sunk_hwnds.insert(hwnd);
            true
        } else {
            false
        }
    }

    fn probe_style(&self, hwnd: RawHwnd) -> Option<WindowStyleProbe> {
        self.windows.get(&hwnd).map(|w| w.style_probe)
    }

    fn close_window(&mut self, hwnd: RawHwnd) -> bool {
        if hwnd == 0 {
            return false;
        }
        if let Some(w) = self.windows.get(&hwnd) {
            if w.is_elevated {
                return false;
            }
            self.close_requests.push(hwnd);
            if self.defer_close {
                return true;
            }
            self.windows.remove(&hwnd);
            self.closed_hwnds.push(hwnd);
            self.sunk_hwnds.remove(&hwnd);
            if self.foreground_hwnd == Some(hwnd) {
                self.foreground_hwnd = None;
            }
            true
        } else {
            false
        }
    }

    fn open_explorer(&mut self) -> bool {
        self.explorer_opens += 1;
        true
    }

    fn open_downloads(&mut self) -> bool {
        self.downloads_opens += 1;
        true
    }
}

/// Core Windows Stage tiling engine coordinating `macstage_core` layout/ribbon/capability/
/// persistent `CapabilityStore`, min-width learning, adaptive centering, DWM shadow compensation,
/// atomic `DeferWindowPos` batches, predictive neighbor pre-warm, displaced-window Z-order
/// sinking, UIPI boundary isolation, and crash-safe borrow-and-return journal.
pub struct StageTiler<O: Win32WindowOps> {
    pub ops: O,
    pub journal: StageJournal,
    pub min_widths: MinWidthLearner,
    pub capabilities: CapabilityRegistry,
    /// Persistent cross-launch capability store (`%LOCALAPPDATA%\Stage\capabilities.json`, `INV-047`).
    pub capability_store: CapabilityStore,
    pub capabilities_path: PathBuf,
    pub active_scale_milli: Option<u32>,
    pub style_hints: HashMap<RawHwnd, WindowStyleProbe>,
    /// Round 5 5-class smart window classification cache per HWND (`BUG-111..115`, `INV-060`).
    pub window_classes: HashMap<RawHwnd, WindowClass>,
    /// Predictively pre-probed DWM invisible border insets for adjacent ribbon neighbors.
    pub prewarmed_dwm_insets: HashMap<RawHwnd, DwmBorderInsets>,
    pub prewarmed_neighbor_ids: Vec<String>,
    pub uipi_blocked_hwnds: HashSet<RawHwnd>,
    /// Tracks the last logical column slot in which a converged window settled to guarantee
    /// zero resize ping-pong oscillation across repeated refresh/poll passes.
    // Last slot and actual window bounds in that slot, both in monitor logical coordinates.
    last_settled_slot: HashMap<RawHwnd, (Rect, Rect)>,
    /// Bounded slot reservations protecting cold-launch / splash->main / Ctrl+N windows (`BUG-121`, `INV-069`).
    pub slot_reservations: SlotReservationStore,
    /// Last monotonically anchored `(backdrop_hwnd, lowest_tiled_hwnd)` pair (`BUG-119/120`, `INV-066`).
    pub last_backdrop_anchor: Option<(RawHwnd, RawHwnd)>,
    /// Last atomically committed front-to-back tiled HWND Z-order (`INV-073`).
    pub last_tiled_z_order: Vec<RawHwnd>,
    pub backdrop_visible: bool,
    /// Last decision returned by [`MonotonicBackdropPolicy::decide`] (`INV-066`).
    pub last_backdrop_action: BackdropTransitionAction,
    /// Snapshot of the last atomic `BeginDeferWindowPos` command plan for diagnostics/verification (`INV-073`).
    pub last_atomic_batch_plan: Vec<DeferPosCommand>,
    pub active_tiled_hwnds: Vec<RawHwnd>,
    // One-shot fractional viewport, including both partially visible edge panes.
    pub(crate) pan_layout: Option<FittedViewport>,
    pub moving_strip: bool,
    pending_capability_save: bool,
    pub active_tiled_entity_ids: Vec<String>,
    pub return_windows_on_leave: bool,
}

impl<O: Win32WindowOps> StageTiler<O> {
    pub fn new(ops: O, journal_path: PathBuf) -> Self {
        let caps_path = journal_path.with_extension("capabilities.json");
        Self::with_capabilities_path(ops, journal_path, caps_path)
    }

    pub fn with_capabilities_path(
        ops: O,
        journal_path: PathBuf,
        capabilities_path: PathBuf,
    ) -> Self {
        let now = current_unix_secs();
        let capability_store =
            CapabilityStore::load_from_disk(&capabilities_path, now).unwrap_or_default();
        Self {
            ops,
            journal: StageJournal::new(journal_path),
            min_widths: MinWidthLearner::new(),
            capabilities: CapabilityRegistry::new(),
            capability_store,
            capabilities_path,
            active_scale_milli: None,
            style_hints: HashMap::new(),
            window_classes: HashMap::new(),
            prewarmed_dwm_insets: HashMap::new(),
            prewarmed_neighbor_ids: Vec::new(),
            uipi_blocked_hwnds: HashSet::new(),
            last_settled_slot: HashMap::new(),
            slot_reservations: SlotReservationStore::new(),
            last_backdrop_anchor: None,
            last_tiled_z_order: Vec::new(),
            backdrop_visible: false,
            last_backdrop_action: BackdropTransitionAction::KeepCurrent,
            last_atomic_batch_plan: Vec::new(),
            active_tiled_hwnds: Vec::new(),
            pan_layout: None,
            moving_strip: false,
            pending_capability_save: false,
            active_tiled_entity_ids: Vec::new(),
            return_windows_on_leave: false,
        }
    }

    /// Reserves a Stage column slot while a cold-launching, splash->main, or same-PID `Ctrl+N`
    /// window materializes (`BUG-121`, `INV-069`).
    #[allow(clippy::too_many_arguments)]
    pub fn reserve_slot(
        &mut self,
        key: &str,
        bundle_id: &str,
        pid: u32,
        slot_index: usize,
        reason: SlotReservationReason,
        now_secs: f64,
        ttl_override: Option<f64>,
    ) -> bool {
        self.slot_reservations
            .reserve(key, bundle_id, pid, slot_index, reason, now_secs, ttl_override)
    }

    /// After Windows has processed the batch, move only our background if it
    /// intercepted a tile. Never activate, resize or raise an app on a timer.
    pub fn uncover_tiles(&mut self, bg: RawHwnd) -> bool {
        if !self.backdrop_visible || self.active_tiled_hwnds.is_empty() { return false; }
        let Some(anchor) = self.ops.covered_tile(bg, &self.active_tiled_hwnds) else { return false; };
        if !self.ops.bring_backdrop_behind(bg, anchor) { return false; }
        self.last_backdrop_anchor = Some((bg, anchor));
        true
    }

    /// Atomically syncs foreground tiled window Z-order + backdrop anchoring in ONE single
    /// `BeginDeferWindowPos` / `DeferWindowPos` / `EndDeferWindowPos` batch via
    /// [`MonotonicBackdropPolicy`] (`INV-066`, `INV-073`), emitting 0 calls when already clean!
    pub fn sync_z_order_atomic(&mut self, foreground_hwnd: RawHwnd, backdrop_hwnd: RawHwnd) -> bool {
        if backdrop_hwnd == 0 || self.active_tiled_hwnds.is_empty() {
            return false;
        }
        let mut ordered: Vec<RawHwnd> = Vec::with_capacity(self.active_tiled_hwnds.len());
        if foreground_hwnd != 0
            && self.active_tiled_hwnds.contains(&foreground_hwnd)
            && !self.uipi_blocked_hwnds.contains(&foreground_hwnd)
            && self.live_borrow(foreground_hwnd)
        {
            ordered.push(foreground_hwnd);
        }
        for &h in &self.active_tiled_hwnds {
            if h != 0
                && !ordered.contains(&h)
                && !self.uipi_blocked_hwnds.contains(&h)
                && self.live_borrow(h)
            {
                ordered.push(h);
            }
        }
        let lowest_anchor = ordered.last().copied();
        let current_anchor = self
            .last_backdrop_anchor
            .filter(|&(b, _)| b == backdrop_hwnd)
            .map(|(_, a)| a);
        let order_changed = self.last_tiled_z_order != ordered;
        let action = MonotonicBackdropPolicy::decide(&BackdropTransitionContext {
            stage_active: true,
            has_surviving_targets: !ordered.is_empty(),
            has_pending_adopted_targets: !self.slot_reservations.is_empty(),
            targets_raised: true,
            lowest_visible_anchor_wid: lowest_anchor,
            current_anchor_wid: current_anchor,
            backdrop_currently_visible: self.backdrop_visible,
            backdrop_above_any_target: self.ops.covered_tile(backdrop_hwnd, &ordered).is_some(),
            has_foreign_above_backdrop: order_changed,
        });
        self.last_backdrop_action = action;

        let mut batch = Vec::with_capacity(ordered.len() + 1);
        match action {
            BackdropTransitionAction::KeepCurrent => {
                if !order_changed {
                    return false;
                }
            }
            BackdropTransitionAction::AnchorBelowWindow(anchor_wid) => {
                for (i, &h) in ordered.iter().enumerate() {
                    let z = if i == 0 {
                        DeferZOrder::Top
                    } else {
                        DeferZOrder::After(ordered[i - 1])
                    };
                    batch.push(DeferPosCommand::tiled(h, z, Rect::ZERO, Rect::ZERO, true));
                }
                batch.push(DeferPosCommand::backdrop_z_only(
                    backdrop_hwnd,
                    DeferZOrder::After(anchor_wid),
                ));
            }
            BackdropTransitionAction::OrderBackSafely => {
                batch.push(DeferPosCommand::backdrop_z_only(
                    backdrop_hwnd,
                    DeferZOrder::Bottom,
                ));
            }
            BackdropTransitionAction::DeferUntilTargetsRaised => return false,
        }
        if batch.is_empty() {
            return false;
        }
        self.last_atomic_batch_plan = batch.clone();
        let ok: HashSet<RawHwnd> = self
            .ops
            .apply_defer_window_pos_batch(&batch)
            .into_iter()
            .collect();
        let ok_tiled: Vec<RawHwnd> = ordered.into_iter().filter(|h| ok.contains(h)).collect();
        if let Some(&new_low) = ok_tiled.last() {
            self.last_backdrop_anchor = Some((backdrop_hwnd, new_low));
            self.last_tiled_z_order = ok_tiled;
            self.backdrop_visible = true;
            true
        } else {
            self.last_backdrop_anchor = None;
            self.last_tiled_z_order.clear();
            false
        }
    }

    /// Switches active display scale bucket cleanly without erasing other DPI buckets (`INV-047`).
    pub fn sync_scale_bucket(&mut self, scale_milli: u32) {
        if self.active_scale_milli != Some(scale_milli) {
            self.capabilities.clear();
            self.last_settled_slot.clear();
            self.active_scale_milli = Some(scale_milli);
        }
    }

    /// Resets persisted & in-memory learned size capabilities for a single entity/bundle (`INV-047`).
    pub fn reset_capability(&mut self, entity_id: &str, bundle_id: Option<&str>) -> usize {
        self.capabilities.remove(entity_id);
        self.min_widths.clear_session();
        if let Some(b) = bundle_id.filter(|s| !s.is_empty()) {
            self.min_widths.verified_by_bundle_id.remove(b);
        }
        self.last_settled_slot.clear();
        let mut removed = self.capability_store.reset_key(entity_id);
        if let Some(b) = bundle_id.filter(|s| !s.is_empty()) {
            removed += self.capability_store.reset_key(b);
        }
        let _ = self.capability_store.save_atomic(&self.capabilities_path);
        removed
    }

    /// Clears ALL persisted & in-memory learned capabilities (`--reset-capabilities` / tray menu).
    pub fn reset_all_capabilities(&mut self) -> usize {
        let removed = self.capability_store.len();
        self.capabilities.clear();
        self.min_widths = MinWidthLearner::new();
        self.last_settled_slot.clear();
        self.capability_store.clear();
        let _ = std::fs::remove_file(&self.capabilities_path);
        removed
    }

    /// Borrow a real window into a centered Space Wall preview without entering Stage mode.
    pub fn show_spatial_peek(&mut self, entity: &StageEntity, monitor: &WinMonitor, area: Rect) -> bool {
        let Some(hwnd) = entity.window_id else { return false };
        if !self.ops.is_window(hwnd) || self.ops.is_cloaked(hwnd)
            || self.uipi_blocked_hwnds.contains(&hwnd) || area.is_empty()
            || self.journal.get(&entity.id).is_some_and(|entry| entry.window_handle != Some(hwnd))
        {
            return false;
        }
        let minimized = self.ops.is_iconic(hwnd);
        let maximized = self.ops.is_zoomed(hwnd);
        let original = if minimized || maximized {
            self.ops.get_normal_window_rect(hwnd)
        } else {
            self.ops.get_window_rect(hwnd)
        };
        let Some(original) = original.filter(|rect| !rect.is_empty()
            && !JournalEntry::is_win32_minimized_sentinel(*rect)) else { return false };
        let generation = self.journal.bump_generation();
        let Some(borrowed) = self.borrow_before_move(
            entity, hwnd, original, monitor.dpi.factor(), maximized, minimized,
        ) else { return false; };
        if !self.can_target(entity) { return false; }
        if (minimized || maximized) && !self.ops.restore_window_for_tiling(hwnd) {
            if borrowed {
                let _ = self.journal.rollback_unmoved_borrow(&entity.id, generation);
            }
            return false;
        }
        let outer = self.ops.get_window_rect(hwnd).unwrap_or(original);
        let current = self.ops.get_dwm_extended_frame_bounds(hwnd).unwrap_or(outer);
        let insets = DwmBorderInsets::from_outer_and_visible(outer, current);
        let scale = monitor.dpi.factor();
        let width = (area.width * 0.78).min(1500.0 * scale);
        let height = (area.height * 0.86).min(1000.0 * scale);
        let target = Rect::new(
            area.x + (area.width - width) * 0.5,
            area.y + (area.height - height) * 0.5, width, height,
        );
        if !self.ops.set_window_rect_single(hwnd, insets.compensate_target(target), true) {
            if minimized || maximized {
                let _ = self.return_single_window(&entity.id, generation);
            } else if borrowed {
                let _ = self.journal.rollback_unmoved_borrow(&entity.id, generation);
            }
            return false;
        }
        self.last_settled_slot.remove(&hwnd);
        let _ = self.ops.set_foreground(hwnd);
        true
    }

    /// Prepares a minimized (`IsIconic`) or maximized (`IsZoomed`) stranger window for immediate
    /// focus in Stage mode, capturing its true normal pre-stage rect and recording
    /// `was_minimized` / `was_maximized` in `StageJournal` BEFORE `ShowWindow(SW_RESTORE)` (`INV-048`).
    pub fn prepare_window_for_focus(
        &mut self,
        entity: &StageEntity,
        monitor: Option<&WinMonitor>,
    ) -> bool {
        let Some(hwnd) = entity.window_id else {
            return false;
        };
        if !self.can_target(entity)
            || self.uipi_blocked_hwnds.contains(&hwnd)
            || self.ops.is_cloaked(hwnd)
        {
            return false;
        }
        let was_iconic = self.ops.is_iconic(hwnd);
        let was_maximized = self.ops.is_zoomed(hwnd);
        let normal = if was_iconic || was_maximized {
            self.ops.get_normal_window_rect(hwnd)
        } else {
            self.ops.get_window_rect(hwnd)
        };
        let Some(normal) = normal else { return false; };
        let scale = monitor.map(|m| m.dpi.factor()).unwrap_or(1.0);
        // A focus request can precede the next layout pass. Invalidate older returns now.
        self.journal.bump_generation();
        let Some(inserted) = self.borrow_before_move(entity, hwnd, normal, scale, was_maximized, was_iconic)
        else { return false; };
        if !self.can_target(entity) { return false; }
        if !was_iconic && !was_maximized {
            return true;
        }
        if !self.ops.restore_window_for_tiling(hwnd) {
            if inserted {
                let generation = self.journal.current_generation();
                let _ = self.journal.rollback_unmoved_borrow(&entity.id, generation);
            }
            self.uipi_blocked_hwnds.insert(hwnd);
            return false;
        }
        true
    }

    /// A display ID alone is never authority to touch a different native window.
    pub fn can_target(&self, entity: &StageEntity) -> bool {
        let Some(hwnd) = entity.window_id.filter(|&h| h != 0) else { return false; };
        if entity.pid == 0 || self.journal.by_handle(hwnd).is_some_and(|e| e.entity_id != entity.id) {
            return false;
        }
        let WindowOwner::Verified(start) = self.ops.window_owner(hwnd, entity.pid, Some(&entity.bundle_id))
        else { return false; };
        self.journal.get(&entity.id).is_none_or(|e| {
            e.window_handle == Some(hwnd) && e.pid == entity.pid
                && e.process_started_at.is_none_or(|old| old == start)
                && macstage_core::journal::WindowJournal::should_allow_restore(
                    e.bundle_id.as_deref(), Some(&entity.bundle_id),
                )
        })
    }

    // None rejects the operation. Some(false) reuses a previously saved original.
    fn borrow_before_move(
        &mut self, entity: &StageEntity, hwnd: RawHwnd, original: Rect, scale: f64,
        maximized: bool, minimized: bool,
    ) -> Option<bool> {
        let WindowOwner::Verified(start) = self.ops.window_owner(hwnd, entity.pid, Some(&entity.bundle_id))
        else { return None; };
        if !original.is_finite() || original.width <= 0. || original.height <= 0.
            || JournalEntry::is_win32_minimized_sentinel(original)
        {
            return None;
        }
        let inserted = self.journal.record_verified_borrow(
            entity.id.clone(), entity.pid, Some(entity.bundle_id.clone()), hwnd,
            entity.window_title.clone(), original, scale, maximized, minimized, Some(start),
        ).ok()?;
        let entry = self.journal.get(&entity.id)?;
        (entry.window_handle == Some(hwnd) && entry.pid == entity.pid).then_some(inserted)
    }

    fn lookup_warm_capabilities(
        &mut self,
        entity_id: &str,
        bundle_id: &str,
        scale_milli: u32,
        now: f64,
    ) -> (WindowCapabilities, bool) {
        if let Some(caps) = self.capability_store.touch_warm(entity_id, scale_milli, now) {
            return (caps, true);
        }
        if !bundle_id.is_empty()
            && bundle_id != "uwp.untitled"
            && bundle_id != "win32.unknown"
        {
            if let Some(caps) = self.capability_store.touch_warm(bundle_id, scale_milli, now) {
                return (caps, true);
            }
        }
        (self.capabilities.get_or_default(entity_id), false)
    }

    fn record_capability_in_store(
        &mut self,
        entity_id: &str,
        bundle_id: &str,
        scale_milli: u32,
        caps: &WindowCapabilities,
        now: f64,
    ) -> bool {
        if caps.access_denied || !caps.is_persistently_valid() {
            return false;
        }
        let prev = self.capability_store.get_warm(entity_id, scale_milli, now);
        let changed = prev.as_ref() != Some(caps);
        let confidence = if caps.converged { 1.0 } else { 0.6 };
        let mut stored = self
            .capability_store
            .put(entity_id, scale_milli, caps.clone(), now, confidence);
        if !bundle_id.is_empty()
            && bundle_id != "uwp.untitled"
            && bundle_id != "win32.unknown"
        {
            let b_stored = self
                .capability_store
                .put(bundle_id, scale_milli, caps.clone(), now, confidence);
            stored = stored || b_stored;
        }
        changed && stored
    }

    /// Predictively pre-probes `GWL_STYLE` and DWM shadow insets of adjacent off-viewport ribbon
    /// neighbors (`offset + visible_cols` and `offset - 1`) for instant zero-stall scroll switches.
    pub fn prewarm_neighbors(
        &mut self,
        fitted: &FittedViewport,
        monitor: &WinMonitor,
        entities_by_id: &HashMap<String, StageEntity>,
        now: f64,
    ) -> Vec<String> {
        let scale_milli = CapabilityCacheKey::scale_to_milli(monitor.dpi.factor());
        let neighbors = neighbor_prewarm_ids_for_viewport(&fitted.viewport);
        let mut warmed = Vec::with_capacity(neighbors.len());
        for eid in neighbors {
            let Some(entity) = entities_by_id.get(&eid) else {
                continue;
            };
            let Some(hwnd) = entity.window_id else {
                continue;
            };
            if !self.ops.is_window(hwnd)
                || self.uipi_blocked_hwnds.contains(&hwnd)
                || self.ops.is_cloaked(hwnd)
            {
                continue;
            }
            if !self.style_hints.contains_key(&hwnd) {
                if let Some(probe) = self.ops.probe_style(hwnd) {
                    self.style_hints.insert(hwnd, probe);
                }
            }
            if let (Some(outer), Some(vis)) = (
                self.ops.get_window_rect(hwnd),
                self.ops.get_dwm_extended_frame_bounds(hwnd),
            ) {
                if !JournalEntry::is_win32_minimized_sentinel(outer) {
                    let insets = DwmBorderInsets::from_outer_and_visible(outer, vis);
                    self.prewarmed_dwm_insets.insert(hwnd, insets);
                }
            }
            let _ = self
                .capability_store
                .touch_warm(&eid, scale_milli, now)
                .or_else(|| {
                    self.capability_store
                        .touch_warm(&entity.bundle_id, scale_milli, now)
                });
            warmed.push(eid);
        }
        self.prewarmed_neighbor_ids = warmed.clone();
        warmed
    }

    /// Updates cached Win32 style probes, 5-class window classifications, and UIPI elevation hints
    /// from freshly discovered windows.
    pub fn update_discovered_styles(&mut self, discovered: &[DiscoveredWindow]) {
        self.update_discovered_windows(discovered, 0);
    }

    /// Updates cached Win32 style probes, 5-class window classifications (using `self_pid`), and
    /// UIPI elevation hints from freshly discovered windows (`BUG-111..115`).
    pub fn update_discovered_windows(
        &mut self,
        discovered: &[DiscoveredWindow],
        self_pid: u32,
    ) -> HashMap<RawHwnd, WindowClass> {
        let classes = classify_discovered_windows(discovered, self_pid);
        for w in discovered {
            self.style_hints.insert(w.hwnd, w.style_probe);
            if let Some(&cls) = classes.get(&w.hwnd) {
                self.window_classes.insert(w.hwnd, cls);
            }
            if w.is_elevated {
                self.uipi_blocked_hwnds.insert(w.hwnd);
            }
        }
        classes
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
        let now = current_unix_secs();
        let scale_milli = CapabilityCacheKey::scale_to_milli(monitor.dpi.factor());
        self.sync_scale_bucket(scale_milli);

        let prev_tiled_entity_ids = self.active_tiled_entity_ids.clone();
        let prev_tiled_hwnds = self.active_tiled_hwnds.clone();

        let logical_layout =
            monitor.compute_logical_stage_layout_with_top_bar(has_right_drawer, top_bar_height);
        let logical_slot = logical_layout.stage_slot;

        // First fit using already-learned min widths + scale-bucketed persisted capability bounds.
        let panning = self.pan_layout.is_some();
        let mut fitted = self.pan_layout.take().unwrap_or_else(|| self.fit_viewport_with_learner(
            all_ordered_ids,
            pinned_ids,
            desired_cap,
            current_cap,
            offset,
            anchor_id,
            logical_slot,
            scale_milli,
            now,
            entities_by_id,
        ));

        let mut learned = Vec::new();
        let mut warm_hits = Vec::new();
        let mut degraded_from_feedback = false;
        let (mut plans, mut skipped_elevated, mut skipped_settled, mut displaced_sunk_hwnds) =
            self.execute_fitted_pass(
                gen,
                monitor,
                scale_milli,
                now,
                &fitted,
                entities_by_id,
                backdrop_hwnd,
                &prev_tiled_entity_ids,
                &prev_tiled_hwnds,
                &mut learned,
                &mut warm_hits,
            );

        // If feedback revealed a newly learned hard minimum/fixed width that overflowed its column
        // slot (breaking >= 6pt visual gutter / zero-overlap in 3-col or 2-col), re-fit
        // automatically (degrading 3 -> 2 -> 1) and re-apply in ONE single atomic Z-order batch!
        let feedback_overflow = plans.iter().any(|p| {
            if p.skipped_elevated {
                return false;
            }
            let phys_col_w = monitor.logical_to_physical(p.logical_column_rect).width;
            p.actual_visible_rect.width > phys_col_w + 6.0
        });
        if !panning && feedback_overflow && fitted.viewport.visible_ids.len() > 1 {
            let mut combined_prev_eids = prev_tiled_entity_ids.clone();
            for id in &fitted.viewport.visible_ids {
                if !combined_prev_eids.contains(id) {
                    combined_prev_eids.push(id.clone());
                }
            }
            let mut combined_prev_hwnds = prev_tiled_hwnds.clone();
            for p in &plans {
                if !p.skipped_elevated && !combined_prev_hwnds.contains(&p.hwnd) {
                    combined_prev_hwnds.push(p.hwnd);
                }
            }
            let refitted = self.fit_viewport_with_learner(
                all_ordered_ids,
                pinned_ids,
                desired_cap,
                Some(fitted.viewport.cap),
                fitted.viewport.offset,
                anchor_id,
                logical_slot,
                scale_milli,
                now,
                entities_by_id,
            );
            if refitted.viewport.cap < fitted.viewport.cap || refitted.rects != fitted.rects {
                fitted = refitted;
                degraded_from_feedback = true;
                let (p2, s2, st2, sunk2) = self.execute_fitted_pass(
                    gen,
                    monitor,
                    scale_milli,
                    now,
                    &fitted,
                    entities_by_id,
                    backdrop_hwnd,
                    &combined_prev_eids,
                    &combined_prev_hwnds,
                    &mut learned,
                    &mut warm_hits,
                );
                plans = p2;
                skipped_elevated = s2;
                skipped_settled = st2;
                for h in sunk2 {
                    if !displaced_sunk_hwnds.contains(&h) {
                        displaced_sunk_hwnds.push(h);
                    }
                }
            }
        }

        // Return windows on leave if configured (`BUG-083`); displaced Z-order sinking has ALREADY
        // been committed atomically inside `execute_fitted_pass`'s single `BeginDeferWindowPos` batch!
        let displaced_entities = TilingWavePlanner::displaced_entity_ids(
            &prev_tiled_entity_ids,
            &fitted.viewport.visible_ids,
        );
        if self.return_windows_on_leave {
            for left_id in &displaced_entities {
                self.return_single_window(left_id, gen.saturating_sub(1));
            }
        }

        self.active_tiled_entity_ids = plans.iter()
            .filter(|p| !p.skipped_elevated)
            .map(|p| p.entity_id.clone())
            .collect();
        self.active_tiled_hwnds = plans
            .iter()
            .filter(|p| !p.skipped_elevated)
            .map(|p| p.hwnd)
            .collect();

        // Predictive neighbor pre-warm for instant next-scroll switches (`BUG-091`).
        let prewarmed_neighbor_ids = self.prewarm_neighbors(&fitted, monitor, entities_by_id, now);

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
            displaced_sunk_hwnds,
            prewarmed_neighbor_ids,
            warm_hit_entities: warm_hits,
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
        scale_milli: u32,
        now: f64,
        entities_by_id: &HashMap<String, StageEntity>,
    ) -> FittedViewport {
        let learner = &self.min_widths;
        let caps_reg = &self.capabilities;
        let cap_store = &self.capability_store;
        RibbonStrip::fit_viewport_with_columns(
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
                let persisted_min = cap_store
                    .get_warm(id, scale_milli, now)
                    .or_else(|| {
                        if bundle.is_empty() {
                            None
                        } else {
                            cap_store.get_warm(bundle, scale_milli, now)
                        }
                    })
                    .map(|c| c.effective_min_width())
                    .unwrap_or(0.0);
                mw.max(cap_min).max(persisted_min)
            },
            fit_stage_columns,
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

    #[allow(clippy::too_many_arguments)]
    fn execute_fitted_pass(
        &mut self,
        generation: u64,
        monitor: &WinMonitor,
        scale_milli: u32,
        now: f64,
        fitted: &FittedViewport,
        entities_by_id: &HashMap<String, StageEntity>,
        backdrop_hwnd: Option<RawHwnd>,
        prev_tiled_entity_ids: &[String],
        prev_tiled_hwnds: &[RawHwnd],
        learned: &mut Vec<String>,
        warm_hits: &mut Vec<String>,
    ) -> (Vec<TiledWindowPlan>, Vec<RawHwnd>, Vec<RawHwnd>, Vec<RawHwnd>) {
        // Pre-skip known UIPI-blocked/cloaked windows and rollback any newly recorded borrow entry
        // if `apply_defer_window_pos_batch` fails with `ERROR_ACCESS_DENIED` (`INV-041b`).
        // All tiled geometry + MonotonicBackdropPolicy anchor + displaced-window sinks execute
        // in ONE single atomic `BeginDeferWindowPos / DeferWindowPos / EndDeferWindowPos` batch (`INV-073`).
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
        let mut moving_by_hwnd: HashMap<RawHwnd, (Rect, Rect)> = HashMap::with_capacity(slot_count);
        let mut live_target_hwnds: Vec<RawHwnd> = Vec::with_capacity(slot_count);
        let mut pending = Vec::with_capacity(slot_count);
        let mut plans_slots: Vec<Option<TiledWindowPlan>> = vec![None; slot_count];
        let mut skipped_elevated = Vec::new();
        let mut skipped_settled = Vec::new();
        let mut store_dirty = false;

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
            if !self.ops.window_shown(hwnd) || self.ops.is_cloaked(hwnd) {
                continue;
            }

            let mut outer_before = self.ops.get_window_rect(hwnd).unwrap_or(Rect::ZERO);
            let mut visible_before = self
                .ops
                .get_dwm_extended_frame_bounds(hwnd)
                .unwrap_or(outer_before);
            let mut dwm_insets = self
                .prewarmed_dwm_insets
                .get(&hwnd)
                .copied()
                .filter(|_| JournalEntry::is_win32_minimized_sentinel(outer_before))
                .unwrap_or_else(|| DwmBorderInsets::from_outer_and_visible(outer_before, visible_before));
            let mut current_logical = monitor.physical_to_logical(visible_before);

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

            let was_maximized = self.ops.is_zoomed(hwnd);
            let was_iconic = self.ops.is_iconic(hwnd);

            // Capture pre-stage normal bounds BEFORE restoring iconic/maximized windows so Win32's
            // synthetic `(-32000, -32000, 160, 28)` iconic rect NEVER corrupts `journal.json` (`INV-048`)!
            let original = if was_iconic || was_maximized {
                let Some(normal) = self.ops.get_normal_window_rect(hwnd) else { continue; };
                normal
            } else { outer_before };
            let Some(inserted) = self.borrow_before_move(
                entity, hwnd, original, monitor.dpi.factor(), was_maximized, was_iconic,
            ) else { continue; };
            if was_iconic || was_maximized {
                if !self.can_target(entity) { continue; }
                if !self.ops.restore_window_for_tiling(hwnd) {
                    self.handle_uipi_move_failure(
                        entity_id,
                        hwnd,
                        logical_col,
                        current_logical,
                        inserted,
                        generation,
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
                let post_outer = self.ops.get_window_rect(hwnd).unwrap_or(outer_before);
                let post_visible = self
                    .ops
                    .get_dwm_extended_frame_bounds(hwnd)
                    .unwrap_or(post_outer);
                outer_before = post_outer;
                visible_before = post_visible;
                dwm_insets = DwmBorderInsets::from_outer_and_visible(outer_before, visible_before);
                current_logical = monitor.physical_to_logical(visible_before);
            }

            let hint = self.resizable_hint_for(hwnd);
            let (mut caps_snapshot, mut was_warm_hit) =
                self.lookup_warm_capabilities(entity_id, &entity.bundle_id, scale_milli, now);
            // BUG-101 self-heal: if a replacement main window contradicts stale cached login/splash
            // bounds (`fixed_w/h`, `min_w/h`, `max_w/h`, `aspect_ratio`, or `access_denied`), reset
            // cleanly so the new main window fits full-slot while preserving genuine fixed/min apps.
            let reconciled = caps_snapshot
                .reconciled_with_live_window_size(current_logical.width, current_logical.height);
            if reconciled != caps_snapshot {
                caps_snapshot = reconciled;
                was_warm_hit = false;
                self.capabilities.remove(entity_id);
                self.capability_store.reset_key_for_scale(entity_id, scale_milli);
                if !entity.bundle_id.is_empty() {
                    self.capability_store
                        .reset_key_for_scale(&entity.bundle_id, scale_milli);
                }
                store_dirty = true;
            }
            if was_warm_hit && !warm_hits.iter().any(|x| x == entity_id) {
                warm_hits.push(entity_id.clone());
            }

            // If cold cache AND Win32 styles declare a fixed-size window up front, seed immediately
            // so Pass 1 centers it directly without wasted resize!
            if !was_warm_hit
                && self.capabilities.get(entity_id).is_none()
                && hint.resizable_w == Some(false)
                && hint.resizable_h == Some(false)
                && current_logical.width > 1.0
                && current_logical.height > 1.0
            {
                self.capabilities
                    .observe(entity_id, logical_col, current_logical, hint);
                caps_snapshot = self.capabilities.get_or_default(entity_id);
            }

            let logical_fitted = fit_window_in_slot(logical_col, &caps_snapshot);
            let physical_visible = monitor.logical_to_physical(logical_fitted);
            let physical_outer = dwm_insets.compensate_target(physical_visible);

            // Zero-Waste `DeferWindowPos` & anti-ping-pong check:
            // Skip Win32 geometry writes if already within `settle_tolerance` of its fitted target
            // (0ms Win32 no-op!) and wasn't freshly un-minimized/un-maximized.
            let already_settled_in_slot = !was_maximized
                && !was_iconic
                && (caps_snapshot.is_settled_for(current_logical, logical_fitted)
                    || (caps_snapshot.converged
                        && self
                            .last_settled_slot
                            .get(&hwnd)
                            .map(|&(prev_slot, prev_window)| {
                                Self::rects_close(prev_slot, logical_col, 1.5)
                                    && Self::rects_close(prev_window, current_logical, 1.5)
                            })
                            .unwrap_or(false)
                        && current_logical.min_x() >= logical_col.min_x() - 2.0
                        && current_logical.min_y() >= logical_col.min_y() - 2.0
                        && current_logical.max_x() <= logical_col.max_x() + 2.0
                        && current_logical.max_y() <= logical_col.max_y() + 2.0));

            if !live_target_hwnds.contains(&hwnd) {
                live_target_hwnds.push(hwnd);
            }

            if already_settled_in_slot {
                self.last_settled_slot.insert(hwnd, (logical_col, current_logical));
                let _ = self.slot_reservations.complete_and_release(entity_id);
                let _ = self.slot_reservations.release_by_window_id(hwnd);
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

            // A successful SW_RESTORE already changed window state even if the
            // subsequent move fails. Its original must remain recoverable.
            let newly_borrowed = inserted && !was_iconic && !was_maximized;
            moving_by_hwnd.insert(hwnd, (physical_outer, physical_visible));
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

        // Compute displaced windows BEFORE submitting so tiled placement + MonotonicBackdropPolicy
        // anchor + displaced-window sinking execute in ONE single atomic `BeginDeferWindowPos` batch
        // (`BUG-128`, `INV-066`, `INV-073`: zero 1-2 frame Win32 seam-bleed gap!).
        let displaced_entities = TilingWavePlanner::displaced_entity_ids(
            prev_tiled_entity_ids,
            &fitted.viewport.visible_ids,
        );
        let target_hwnd_set: HashSet<RawHwnd> = live_target_hwnds.iter().copied().collect();
        let mut displaced_candidates: Vec<RawHwnd> = Vec::new();
        let mut disp_seen: HashSet<RawHwnd> = HashSet::new();
        if let Some(bg) = backdrop_hwnd.filter(|&b| b != 0) {
            for &old_hwnd in prev_tiled_hwnds {
                if old_hwnd != 0
                    && old_hwnd != bg
                    && !target_hwnd_set.contains(&old_hwnd)
                    && !self.uipi_blocked_hwnds.contains(&old_hwnd)
                    && self.live_borrow(old_hwnd)
                    && disp_seen.insert(old_hwnd)
                {
                    displaced_candidates.push(old_hwnd);
                }
            }
            for disp_eid in &displaced_entities {
                if let Some(h) = entities_by_id.get(disp_eid).and_then(|e| e.window_id) {
                    if h != 0
                        && h != bg
                        && !target_hwnd_set.contains(&h)
                        && !self.uipi_blocked_hwnds.contains(&h)
                        && self.live_borrow(h)
                        && disp_seen.insert(h)
                    {
                        displaced_candidates.push(h);
                    }
                }
            }
        }

        let mut commands: Vec<DeferPosCommand> =
            Vec::with_capacity(live_target_hwnds.len() + displaced_candidates.len() + 1);
        let mut planned_anchor: Option<RawHwnd> = None;

        if let Some(bg) = backdrop_hwnd.filter(|&b| b != 0) {
            let lowest_anchor = live_target_hwnds.last().copied();
            let current_anchor = self
                .last_backdrop_anchor
                .filter(|&(b, _)| b == bg)
                .map(|(_, a)| a);
            let z_set_changed = self.last_tiled_z_order != live_target_hwnds;
            let has_pending_res = self.slot_reservations.has_any_active(now);
            let action = MonotonicBackdropPolicy::decide(&BackdropTransitionContext {
                stage_active: true,
                has_surviving_targets: !live_target_hwnds.is_empty(),
                has_pending_adopted_targets: has_pending_res,
                targets_raised: true,
                lowest_visible_anchor_wid: lowest_anchor,
                current_anchor_wid: current_anchor,
                backdrop_currently_visible: self.backdrop_visible,
                backdrop_above_any_target: self.ops.covered_tile(bg, &live_target_hwnds).is_some(),
                has_foreign_above_backdrop: !displaced_candidates.is_empty()
                    || !moving_by_hwnd.is_empty()
                    || z_set_changed,
            });
            self.last_backdrop_action = action;

            match action {
                BackdropTransitionAction::KeepCurrent => {
                    // Steady-state settled with zero displaced windows -> 0 Win32 calls!
                    for &h in &live_target_hwnds {
                        if let Some(&(phys_out, phys_vis)) = moving_by_hwnd.get(&h) {
                            commands.push(DeferPosCommand::tiled(
                                h,
                                DeferZOrder::Unchanged,
                                phys_out,
                                phys_vis,
                                false,
                            ));
                        }
                    }
                }
                BackdropTransitionAction::AnchorBelowWindow(anchor_wid) => {
                    planned_anchor = Some(anchor_wid);
                    // Single atomic front-to-back chain:
                    //   T_0 (Top) -> T_1 (After T_0) -> ... -> T_{k-1} -> Backdrop (After anchor) -> D_0 (After Backdrop) -> ...
                    for (idx, &h) in live_target_hwnds.iter().enumerate() {
                        let z = if idx == 0 {
                            DeferZOrder::Top
                        } else {
                            DeferZOrder::After(live_target_hwnds[idx - 1])
                        };
                        if let Some(&(phys_out, phys_vis)) = moving_by_hwnd.get(&h) {
                            commands.push(DeferPosCommand::tiled(h, z, phys_out, phys_vis, false));
                        } else {
                            // Already-settled tiled window: pure Z-order lock (`SWP_NOMOVE | SWP_NOSIZE`),
                            // 0 geometry churn!
                            commands.push(DeferPosCommand::tiled(h, z, Rect::ZERO, Rect::ZERO, true));
                        }
                    }
                    commands.push(DeferPosCommand::backdrop_z_only(
                        bg,
                        DeferZOrder::After(anchor_wid),
                    ));
                    let mut prev_sink = bg;
                    for &disp_h in &displaced_candidates {
                        commands.push(DeferPosCommand::displaced_sink(disp_h, prev_sink));
                        prev_sink = disp_h;
                    }
                }
                BackdropTransitionAction::OrderBackSafely => {
                    commands.push(DeferPosCommand::backdrop_z_only(bg, DeferZOrder::Bottom));
                }
                BackdropTransitionAction::DeferUntilTargetsRaised => {
                    // Wait until reserved target windows materialize — never hoist backdrop!
                }
            }
        } else {
            for &h in &live_target_hwnds {
                if let Some(&(phys_out, phys_vis)) = moving_by_hwnd.get(&h) {
                    commands.push(DeferPosCommand::tiled(
                        h,
                        DeferZOrder::Unchanged,
                        phys_out,
                        phys_vis,
                        false,
                    ));
                }
            }
        }

        commands.retain(|cmd| cmd.role == DeferPosRole::Backdrop || self.live_borrow(cmd.hwnd));
        let succeeded: HashSet<RawHwnd> = if commands.is_empty() {
            HashSet::new()
        } else {
            self.last_atomic_batch_plan = commands.clone();
            self.ops
                .apply_defer_window_pos_batch(&commands)
                .into_iter()
                .collect()
        };

        let mut displaced_sunk_hwnds: Vec<RawHwnd> = displaced_candidates
            .iter()
            .copied()
            .filter(|h| succeeded.contains(h))
            .collect();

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

            // Confirmed tiled -> release any matching cold-launch / splash->main / Ctrl+N slot reservation!
            let _ = self.slot_reservations.complete_and_release(&item.entity_id);
            let _ = self.slot_reservations.release_by_window_id(item.hwnd);

            // Post-tile feedback loop: read back actual GetWindowRect / DWM extended bounds
            // and feed into persistent `CapabilityStore` + `CapabilityRegistry` + `MinWidthLearner`!
            let actual_outer = self.ops.get_window_rect(item.hwnd).unwrap_or(item.phys_out);
            let actual_visible = self
                .ops
                .get_dwm_extended_frame_bounds(item.hwnd)
                .unwrap_or_else(|| item.insets.visible_from_outer(actual_outer));
            let actual_logical = monitor.physical_to_logical(actual_visible);

            let prev_stored = self
                .capability_store
                .get_warm(&item.entity_id, scale_milli, now);
            self.capabilities.observe(
                &item.entity_id,
                item.logical_fitted,
                actual_logical,
                item.hint,
            );
            let (_, mut updated_caps) = self.capability_store.observe_and_store(
                &item.entity_id,
                scale_milli,
                item.logical_fitted,
                actual_logical,
                item.hint,
                now,
            );
            if updated_caps.is_settled_for(actual_logical, item.logical_fitted) {
                updated_caps.converged = true;
            }
            let _ = self.record_capability_in_store(
                &item.entity_id,
                &item.bundle_id,
                scale_milli,
                &updated_caps,
                now,
            );
            if !updated_caps.access_denied
                && updated_caps.is_persistently_valid()
                && (prev_stored.as_ref() != Some(&updated_caps) || !self.capabilities_path.exists())
            {
                store_dirty = true;
            }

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
            // pixels while preserving its exact observed physical width/height (using `.floor()`
            // so centered windows never bleed 0.5px into the 6pt inter-column gutter!).
            let recentered_logical = fit_window_in_slot(item.logical_col, &updated_caps);
            let phys_col = monitor.logical_to_physical(item.logical_col);
            let fits_inside_col = actual_visible.width <= phys_col.width + 2.0
                && actual_visible.height <= phys_col.height + 2.0;
            let ideal_phys_x = phys_col.min_x()
                + ((phys_col.width - actual_visible.width) * 0.5)
                    .max(0.0)
                    .floor();
            let ideal_phys_y = phys_col.min_y()
                + ((phys_col.height - actual_visible.height) * 0.5)
                    .max(0.0)
                    .floor();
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
                recenter_cmds.push(DeferPosCommand::tiled(
                    item.hwnd,
                    DeferZOrder::Unchanged,
                    target_phys_out,
                    target_phys_vis,
                    false,
                ));
                recenter_indices.push((
                    item.slot_idx,
                    item.entity_id.clone(),
                    item.bundle_id.clone(),
                    item.insets,
                    item.hint,
                    target_logical,
                    target_phys_vis,
                    item.logical_col,
                ));
            } else if fits_inside_col {
                self.last_settled_slot
                    .insert(item.hwnd, (item.logical_col, actual_logical));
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

        // Update tracked monotonic backdrop anchor state after confirming which targets succeeded
        // (handles UIPI failure of the planned anchor without leaving backdrop misaligned!).
        if let Some(bg) = backdrop_hwnd.filter(|&b| b != 0) {
            let final_ok_tiled: Vec<RawHwnd> = plans_slots
                .iter()
                .flatten()
                .filter(|p| !p.skipped_elevated)
                .map(|p| p.hwnd)
                .collect();
            match (planned_anchor, final_ok_tiled.last().copied()) {
                (Some(planned), Some(actual_low)) if planned != actual_low => {
                    // The originally planned lowest anchor failed UIPI -> re-anchor atomically below
                    // the actual lowest surviving tiled window and re-sink displaced windows.
                    let mut fix_cmds = Vec::with_capacity(displaced_candidates.len() + 1);
                    fix_cmds.push(DeferPosCommand::backdrop_z_only(
                        bg,
                        DeferZOrder::After(actual_low),
                    ));
                    let mut prev_sink = bg;
                    for &disp_h in &displaced_candidates {
                        fix_cmds.push(DeferPosCommand::displaced_sink(disp_h, prev_sink));
                        prev_sink = disp_h;
                    }
                    let fix_ok: HashSet<RawHwnd> = self
                        .ops
                        .apply_defer_window_pos_batch(&fix_cmds)
                        .into_iter()
                        .collect();
                    displaced_sunk_hwnds = displaced_candidates
                        .iter()
                        .copied()
                        .filter(|h| fix_ok.contains(h))
                        .collect();
                    self.last_backdrop_anchor = Some((bg, actual_low));
                    self.last_tiled_z_order = final_ok_tiled;
                    self.backdrop_visible = true;
                }
                (Some(_), Some(actual_low)) => {
                    self.last_backdrop_anchor = Some((bg, actual_low));
                    self.last_tiled_z_order = final_ok_tiled;
                    self.backdrop_visible = true;
                }
                (Some(_), None) => {
                    // All tiled candidates failed UIPI -> order backdrop safely to back (`INV-066`).
                    let fix_cmds = [DeferPosCommand::backdrop_z_only(bg, DeferZOrder::Bottom)];
                    let _ = self.ops.apply_defer_window_pos_batch(&fix_cmds);
                    self.last_backdrop_anchor = None;
                    self.last_tiled_z_order.clear();
                    self.backdrop_visible = false;
                }
                (None, Some(_)) => {
                    // Steady-state KeepCurrent: keep existing anchor untouched.
                }
                (None, None) => {
                    self.last_backdrop_anchor = None;
                    self.last_tiled_z_order.clear();
                    self.backdrop_visible = false;
                }
            }
        }

        // Execute atomic centering batch if any unfamiliar window snapped smaller than its slot.
        if !recenter_cmds.is_empty() {
            recenter_cmds.retain(|cmd| self.live_borrow(cmd.hwnd));
            let centered_ok: HashSet<RawHwnd> = self
                .ops
                .apply_defer_window_pos_batch(&recenter_cmds)
                .into_iter()
                .collect();
            for (
                slot_idx,
                entity_id,
                bundle_id,
                insets,
                hint,
                target_logical,
                target_phys_vis,
                logical_col,
            ) in recenter_indices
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
                    let prev_stored = self
                        .capability_store
                        .get_warm(&entity_id, scale_milli, now);
                    self.capabilities
                        .observe(&entity_id, target_logical, actual_logical, hint);
                    let (_, mut updated_caps) = self.capability_store.observe_and_store(
                        &entity_id,
                        scale_milli,
                        target_logical,
                        actual_logical,
                        hint,
                        now,
                    );
                    if updated_caps.is_settled_for(actual_logical, target_logical) {
                        updated_caps.converged = true;
                    }
                    let _ = self.record_capability_in_store(
                        &entity_id,
                        &bundle_id,
                        scale_milli,
                        &updated_caps,
                        now,
                    );
                    if !updated_caps.access_denied
                        && updated_caps.is_persistently_valid()
                        && (prev_stored.as_ref() != Some(&updated_caps)
                            || !self.capabilities_path.exists())
                    {
                        store_dirty = true;
                    }
                    plan.logical_fitted_rect = target_logical;
                    plan.physical_visible_rect = target_phys_vis;
                    plan.physical_outer_rect = insets.compensate_target(target_phys_vis);
                    plan.actual_visible_rect = actual_visible;
                    plan.converged = updated_caps.converged
                        || updated_caps.is_settled_for(actual_logical, target_logical);
                    self.last_settled_slot.insert(hwnd, (logical_col, actual_logical));
                }
            }
        }

        // Do not block live motion on the optional capabilities cache. The
        // recovery journal is still persisted before every new borrow.
        self.pending_capability_save |= store_dirty;
        if !self.moving_strip && self.pending_capability_save
            && self.capability_store.save_atomic(&self.capabilities_path).is_ok() {
            self.pending_capability_save = false;
        }

        let plans: Vec<TiledWindowPlan> = plans_slots.into_iter().flatten().collect();
        (plans, skipped_elevated, skipped_settled, displaced_sunk_hwnds)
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

        // Round 5 5-class dispatch when the HWND has a known classification:
        // - TransientMenuOrPopover / SystemOverlayOrNotification -> NEVER touch (0 Win32 calls!).
        // - MediaLightbox -> preserve natural size; gently 2D-clamp / proportional-downscale via `clamp_media_lightbox_rect`.
        if let Some(&win_class) = self.window_classes.get(&hwnd) {
            if win_class.is_ignored() {
                return Some(PopupClampOutcome {
                    hwnd,
                    role: WindowRole::Utility,
                    moved: false,
                    before_visible: visible,
                    after_visible: visible,
                });
            }
            if win_class.is_media_lightbox() {
                let clamped_visible = StageLayout::clamp_media_lightbox_rect(visible, safe_rect);
                let needs_move = (clamped_visible.x - visible.x).abs() > 1.0
                    || (clamped_visible.y - visible.y).abs() > 1.0
                    || (clamped_visible.width - visible.width).abs() > 1.0
                    || (clamped_visible.height - visible.height).abs() > 1.0;
                let moved = if needs_move {
                    let target_outer = insets.compensate_target(clamped_visible);
                    if self.ops.set_window_rect_single(hwnd, target_outer, true) {
                        true
                    } else {
                        self.uipi_blocked_hwnds.insert(hwnd);
                        false
                    }
                } else {
                    false
                };
                return Some(PopupClampOutcome {
                    hwnd,
                    role: WindowRole::Popup,
                    moved,
                    before_visible: visible,
                    after_visible: if moved { clamped_visible } else { visible },
                });
            }
        }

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

    /// Round 5 5-class scheduling entry point for non-tiled / auxiliary windows (`BUG-111..115`):
    /// - `TransientMenuOrPopover` / `SystemOverlayOrNotification` -> completely untouched (`None`, 0 Win32 calls).
    /// - `MediaLightbox` -> NEVER occupies a main column; stays untouched if already inside `safe_rect`,
    ///   pure 2D translation if `<= safe_rect`, proportional downscale (`< 1`) only if strictly larger.
    /// - `AdaptiveMain` / `FixedConstraintMain` -> returns `None` here (handled by 1/2/3-col tiling).
    pub fn clamp_media_lightbox_into_safe_zone(
        &mut self,
        hwnd: RawHwnd,
        window_class: WindowClass,
        monitor: &WinMonitor,
        has_right_drawer: bool,
        top_bar_height: f64,
    ) -> Option<LightboxClampOutcome> {
        if !window_class.is_media_lightbox()
            || !self.ops.is_window(hwnd)
            || self.uipi_blocked_hwnds.contains(&hwnd)
        {
            return None;
        }
        let outer = self.ops.get_window_rect(hwnd)?;
        let visible = self
            .ops
            .get_dwm_extended_frame_bounds(hwnd)
            .unwrap_or(outer);
        let insets = DwmBorderInsets::from_outer_and_visible(outer, visible);
        let phys_layout =
            monitor.compute_physical_stage_layout_with_top_bar(has_right_drawer, top_bar_height);
        let safe_rect = phys_layout.stage_slot;
        let clamped = StageLayout::clamp_media_lightbox_rect(visible, safe_rect);

        let moved_xy = (clamped.x - visible.x).abs() > 0.5 || (clamped.y - visible.y).abs() > 0.5;
        let resized = (clamped.width - visible.width).abs() > 0.5
            || (clamped.height - visible.height).abs() > 0.5;
        let moved = if moved_xy || resized {
            let target_outer = insets.compensate_target(clamped);
            if self.ops.set_window_rect_single(hwnd, target_outer, true) {
                true
            } else {
                self.uipi_blocked_hwnds.insert(hwnd);
                false
            }
        } else {
            false
        };

        Some(LightboxClampOutcome {
            hwnd,
            window_class,
            moved,
            resized: moved && resized,
            before_visible: visible,
            after_visible: if moved { clamped } else { visible },
        })
    }

    fn owner_for(ops: &O, entry: &JournalEntry) -> WindowOwner {
        let Some(hwnd) = entry.window_handle else { return WindowOwner::Unknown; };
        if hwnd == 0 || entry.pid == 0 { return WindowOwner::Unknown; }
        if !ops.is_window(hwnd) { return WindowOwner::Gone; }
        match ops.window_owner(hwnd, entry.pid, entry.bundle_id.as_deref()) {
            WindowOwner::Verified(start) if entry.process_started_at.is_some_and(|s| s != start) => {
                WindowOwner::Gone
            }
            state => state,
        }
    }

    pub(crate) fn live_borrow(&self, hwnd: RawHwnd) -> bool {
        self.journal.by_handle(hwnd).is_some_and(|e| {
            matches!(Self::owner_for(&self.ops, e), WindowOwner::Verified(_))
        })
    }

    pub(crate) fn forget_tiled_window(&mut self, entity_id: &str, hwnd: RawHwnd) {
        self.last_tiled_z_order.retain(|&h| h != hwnd);
        self.active_tiled_hwnds.retain(|&h| h != hwnd);
        self.active_tiled_entity_ids.retain(|id| id != entity_id);
        self.last_settled_slot.remove(&hwnd);
        self.uipi_blocked_hwnds.remove(&hwnd);
        self.prewarmed_dwm_insets.remove(&hwnd);
    }

    /// Discovery may temporarily omit live windows. Require native evidence of
    /// destruction or replacement, even after an accepted WM_CLOSE.
    pub fn reconcile_destroyed(&mut self) {
        let gone: Vec<_> = self.journal.pending().into_iter()
            .filter(|e| Self::owner_for(&self.ops, e) == WindowOwner::Gone)
            .collect();
        let ids: Vec<_> = gone.iter().map(|e| e.entity_id.clone()).collect();
        if self.journal.acknowledge(&ids, self.journal.current_generation()).is_ok() {
            for e in gone {
                if let Some(hwnd) = e.window_handle { self.forget_tiled_window(&e.entity_id, hwnd); }
            }
        }
    }

    /// Returns a single borrowed window only after matching its generation and physical owner.
    pub fn return_single_window(&mut self, entity_id: &str, expected_generation: u64) -> bool {
        let Some(entry) = self.journal.return_candidate(entity_id, expected_generation).cloned() else {
            return false;
        };
        if self.journal.verify_snapshot().is_err() { return false; }
        let outcome = Self::apply_journal_entry_restore(&mut self.ops, &entry);
        if outcome == RestoreOutcome::Retry
            || !matches!(self.journal.mark_returned_if_generation(entity_id, expected_generation), Ok(Some(_)))
        {
            return false;
        }
        if let Some(hwnd) = entry.window_handle { self.forget_tiled_window(entity_id, hwnd); }
        outcome == RestoreOutcome::Restored
    }

    /// A successful PostMessageW only queues a request. Return true only on
    /// observed destruction so the caller retains the card if the user cancels.
    pub fn quit_entity_window(
        &mut self,
        entity_id: &str,
        pid: u32,
        self_pid: u32,
        hwnd: RawHwnd,
    ) -> bool {
        if pid == 0 || pid == self_pid || hwnd == 0 { return false; }
        let entry = self.journal.get(entity_id);
        if entry.is_some_and(|e| e.window_handle != Some(hwnd) || e.pid != pid)
            || self.journal.by_handle(hwnd).is_some_and(|e| e.entity_id != entity_id)
        {
            return false;
        }
        let owner = entry.map(|e| Self::owner_for(&self.ops, e))
            .unwrap_or_else(|| self.ops.window_owner(hwnd, pid, None));
        if !matches!(owner, WindowOwner::Verified(_)) { return false; }
        if !self.ops.close_window(hwnd) || self.ops.is_window(hwnd) {
            return false;
        }
        self.reconcile_destroyed();
        self.forget_tiled_window(entity_id, hwnd);
        true
    }

    /// Applied by the normal, crash, CLI and emergency paths. Nothing is removed
    /// until the batch's successful subset is atomically committed.
    fn restore_pending(ops: &mut O, journal: &mut StageJournal) -> std::io::Result<RecoveryReport> {
        journal.verify_snapshot()?;
        let generation = journal.current_generation();
        let mut acknowledged = Vec::new();
        let mut report = RecoveryReport::default();
        for entry in journal.pending() {
            match Self::apply_journal_entry_restore(ops, &entry) {
                RestoreOutcome::Restored => report.restored += 1,
                RestoreOutcome::Gone => report.gone += 1,
                RestoreOutcome::Retry => {
                    report.pending += 1;
                    continue;
                }
            }
            acknowledged.push(entry.entity_id);
        }
        journal.acknowledge(&acknowledged, generation)?;
        Ok(report)
    }

    pub fn recover_with_ops(ops: &mut O, path: &std::path::Path) -> std::io::Result<RecoveryReport> {
        let mut journal = StageJournal::open_or_new(path.to_owned())?;
        Self::restore_pending(ops, &mut journal)
    }

    pub fn restore_all_borrowed(&mut self) -> usize {
        let count = Self::restore_pending(&mut self.ops, &mut self.journal)
            .map(|report| report.restored).unwrap_or(0);
        self.active_tiled_hwnds.clear();
        self.active_tiled_entity_ids.clear();
        self.last_settled_slot.clear();
        self.last_backdrop_anchor = None;
        self.last_tiled_z_order.clear();
        self.backdrop_visible = false;
        self.slot_reservations.clear();
        count
    }

    pub fn try_recover_crashed_session(&mut self) -> std::io::Result<RecoveryReport> {
        if self.journal.is_empty() {
            self.journal = StageJournal::open_or_new(self.journal.path().to_owned())?;
        }
        self.last_settled_slot.clear();
        Self::restore_pending(&mut self.ops, &mut self.journal)
    }

    pub fn recover_crashed_session(&mut self) -> usize {
        self.try_recover_crashed_session().map(|report| report.restored).unwrap_or(0)
    }

    fn apply_journal_entry_restore(ops: &mut O, entry: &JournalEntry) -> RestoreOutcome {
        let owner = Self::owner_for(ops, entry);
        match owner {
            WindowOwner::Gone => return RestoreOutcome::Gone,
            WindowOwner::Unknown => return RestoreOutcome::Retry,
            WindowOwner::Verified(_) => {}
        }
        let Some(hwnd) = entry.window_handle else { return RestoreOutcome::Retry; };
        if !ops.window_shown(hwnd) { return RestoreOutcome::Gone; }
        if !entry.is_valid() || JournalEntry::is_win32_minimized_sentinel(entry.bounds())
            || ops.is_cloaked(hwnd)
            || ((ops.is_iconic(hwnd) || ops.is_zoomed(hwnd)) && !ops.restore_window_for_tiling(hwnd))
            || Self::owner_for(ops, entry) != owner
            // Stage 异常退出时裁剪不会随析构还原，恢复时必须一并清除。
            || !ops.release_edge_clip(hwnd)
            || !ops.set_window_rect_single(hwnd, entry.bounds(), true)
            || Self::owner_for(ops, entry) != owner
        {
            return RestoreOutcome::Retry;
        }
        let geometry_ok = ops.get_window_rect(hwnd)
            .is_some_and(|actual| Self::rects_close(actual, entry.bounds(), 0.5));
        // Restore the original show state even when the application clamped its size.
        let state_ok = if entry.was_maximized == Some(true) {
            ops.maximize_window(hwnd) && ops.is_zoomed(hwnd)
        } else if entry.was_minimized == Some(true) {
            ops.minimize_window(hwnd) && ops.is_iconic(hwnd)
        } else {
            !ops.is_iconic(hwnd) && !ops.is_zoomed(hwnd)
        };
        if geometry_ok && state_ok && Self::owner_for(ops, entry) == owner {
            RestoreOutcome::Restored
        } else {
            RestoreOutcome::Retry
        }
    }
}

/// Pure-Rust Z-order, universal popup clamp & external-launch auto-adoption guardian fed by
/// Win32 `SetWinEventHook` (`EVENT_SYSTEM_FOREGROUND`, `EVENT_OBJECT_LOCATIONCHANGE`,
/// `EVENT_OBJECT_DESTROY`) and `macstage_core::capability::AdoptionGuard` (`BUG-081`, `INV-051`).
#[derive(Debug, Default)]
pub struct WinEventGuardian {
    pub self_pid: u32,
    pub stage_active: bool,
    pub tiled_hwnds: HashSet<RawHwnd>,
    pub chrome_hwnds: HashSet<RawHwnd>,
    pub entity_by_hwnd: HashMap<RawHwnd, String>,
    pub visible_tiled_entity_ids: Vec<String>,
    pub visible_tiled_pids: Vec<u32>,
    /// Round 5 5-class smart window classification cache per HWND (`BUG-111..115`).
    pub window_classes: HashMap<RawHwnd, WindowClass>,
    pub adoption_guard: AdoptionGuard,
    /// Round 6 burst-storm coalescer bounding rapid `EVENT_SYSTEM_FOREGROUND` spikes (`BUG-124`, `INV-068`).
    pub activation_coalescer: ActivationCoalescer<WinEvent>,
    /// Round 6 bounded slot reservation mirror protecting cold-launch / `Ctrl+N` windows (`BUG-121`, `INV-069`).
    pub slot_reservations: SlotReservationStore,
    pub last_foreground: Option<RawHwnd>,
}

impl WinEventGuardian {
    pub fn new(self_pid: u32) -> Self {
        Self {
            self_pid,
            stage_active: false,
            tiled_hwnds: HashSet::new(),
            chrome_hwnds: HashSet::new(),
            entity_by_hwnd: HashMap::new(),
            visible_tiled_entity_ids: Vec::new(),
            visible_tiled_pids: Vec::new(),
            window_classes: HashMap::new(),
            adoption_guard: AdoptionGuard::new(),
            activation_coalescer: ActivationCoalescer::with_window_secs(0.040),
            slot_reservations: SlotReservationStore::new(),
            last_foreground: None,
        }
    }

    /// Coalesced entry point for high-frequency `EVENT_SYSTEM_FOREGROUND` bursts (`BUG-124`, `INV-068`).
    ///
    /// - `Destroy` and `LocationChange` bypass foreground coalescing so closed windows and OOB popups
    ///   are handled immediately.
    /// - Rapid `Foreground` bursts within `activation_coalescer.window_secs()` coalesce to `<= 1`
    ///   evaluation while retaining the latest event for [`Self::poll_coalesced_foreground`].
    #[allow(clippy::too_many_arguments)]
    pub fn process_event_coalesced(
        &mut self,
        event: WinEvent,
        window_rect: Option<Rect>,
        stage_bounds: Option<Rect>,
        safe_rect: Option<Rect>,
        style_probe: Option<WindowStyleProbe>,
        parent_rect: Option<Rect>,
        is_manageable_regular_window: bool,
        now_secs: f64,
    ) -> WinEventAction {
        if event.kind == WinEventKind::Foreground {
            if event.hwnd == 0
                || event.pid == self.self_pid
                || self.chrome_hwnds.contains(&event.hwnd)
            {
                return WinEventAction::None;
            }
            if self.activation_coalescer.submit(event, now_secs).is_none() {
                return WinEventAction::None;
            }
        }
        self.process_event_with_adoption(
            event,
            window_rect,
            stage_bounds,
            safe_rect,
            style_probe,
            parent_rect,
            is_manageable_regular_window,
            now_secs,
        )
    }

    /// Polls any pending coalesced `Foreground` event once the coalescing window elapses (`INV-068`).
    pub fn poll_coalesced_foreground(&mut self, now_secs: f64) -> Option<WinEvent> {
        self.activation_coalescer.poll_ready(now_secs)
    }

    /// Updates cached 5-class smart classifications for live Win32 windows (`BUG-111..115`).
    pub fn update_window_classes(&mut self, classes: HashMap<RawHwnd, WindowClass>) {
        self.window_classes = classes;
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

    /// Synchronizes Stage's live entity/PID map into the guardian so `EVENT_SYSTEM_FOREGROUND`
    /// evaluates `AdoptionDecision` with zero OS polling (`BUG-081`, `INV-051`).
    pub fn update_adoption_context(
        &mut self,
        entity_by_hwnd: HashMap<RawHwnd, String>,
        visible_tiled_entity_ids: Vec<String>,
        visible_tiled_pids: Vec<u32>,
    ) {
        self.entity_by_hwnd = entity_by_hwnd;
        self.visible_tiled_entity_ids = visible_tiled_entity_ids;
        self.visible_tiled_pids = visible_tiled_pids;
    }

    /// Opens the programmatic Stage-switch grace window so Stage's own `SetForegroundWindow` /
    /// `DeferWindowPos` calls NEVER recursively trigger external-app adoption (`INV-051`).
    pub fn mark_programmatic_switch(&mut self, now_secs: f64) {
        self.adoption_guard.mark_programmatic_switch(now_secs);
    }

    /// Processes a WinEvent using the full Round 3 `AdoptionDecision` + `AdoptionGuard` state
    /// machine (`BUG-081`, `INV-051`):
    /// - Already-tiled visible app -> `SyncZOrder` (0ms highlight, zero re-tile).
    /// - Newly opened / externally activated manageable main app on Stage display ->
    ///   `AdoptExternalWindow` (immediately auto-adopt into Stage slot & sink displaced windows!).
    /// - Owned child dialog/sheet popup of tiled app -> `ClampPopup` into safe zone.
    /// - Stage own UI / Start menu / IME / other display / programmatic grace -> `None`.
    #[allow(clippy::too_many_arguments)]
    pub fn process_event_with_adoption(
        &mut self,
        event: WinEvent,
        window_rect: Option<Rect>,
        stage_bounds: Option<Rect>,
        safe_rect: Option<Rect>,
        style_probe: Option<WindowStyleProbe>,
        parent_rect: Option<Rect>,
        is_manageable_regular_window: bool,
        now_secs: f64,
    ) -> WinEventAction {
        if event.hwnd == 0 || event.pid == self.self_pid || self.chrome_hwnds.contains(&event.hwnd)
        {
            return WinEventAction::None;
        }
        if let Some(&win_class) = self.window_classes.get(&event.hwnd) {
            if win_class.is_ignored() {
                return WinEventAction::None;
            }
            if win_class.is_media_lightbox() && event.kind != WinEventKind::Destroy {
                if !self.stage_active {
                    return WinEventAction::None;
                }
                let hosted_by_tiled = event.pid != 0 && self.visible_tiled_pids.contains(&event.pid);
                return if hosted_by_tiled
                    && Self::needs_popup_clamp(window_rect, stage_bounds, safe_rect)
                {
                    WinEventAction::ClampPopup { hwnd: event.hwnd }
                } else {
                    WinEventAction::None
                };
            }
        }
        if event.kind != WinEventKind::Foreground {
            return self.process_event_with_role(
                event,
                window_rect,
                stage_bounds,
                safe_rect,
                style_probe,
                parent_rect,
            );
        }

        self.last_foreground = Some(event.hwnd);
        if !self.stage_active {
            return WinEventAction::None;
        }
        if self.tiled_hwnds.contains(&event.hwnd) {
            return WinEventAction::SyncZOrder {
                foreground_hwnd: event.hwnd,
            };
        }

        let is_on_stage_display = StageLayout::is_foreign_window_in_stage(window_rect, stage_bounds);
        let is_utility_palette = style_probe
            .map(|p| (p.is_tool_window && !p.is_app_window) || (p.is_no_activate && !p.is_app_window))
            .unwrap_or(false);
        let role = match (style_probe, window_rect) {
            (Some(p), Some(win)) => {
                let has_owner = p.has_owner();
                let is_dialog_or_floating = p.is_dialog_or_floating_hint();
                let is_sheet = p.is_dlg_modal_frame && has_owner;
                let is_main_candidate = p.is_app_window && !has_owner && !is_dialog_or_floating;
                classify_window_role(
                    is_main_candidate,
                    has_owner,
                    is_dialog_or_floating,
                    is_sheet,
                    win,
                    parent_rect,
                )
            }
            (None, Some(win)) if is_manageable_regular_window => {
                classify_window_role(true, false, false, false, win, parent_rect)
            }
            _ => WindowRole::Utility,
        };

        let known_eid = self.entity_by_hwnd.get(&event.hwnd).cloned();
        let visible_tiled_wids: Vec<u64> = self.tiled_hwnds.iter().copied().collect();
        let inferred_class = self
            .window_classes
            .get(&event.hwnd)
            .copied()
            .unwrap_or_else(|| match role {
                WindowRole::Main => WindowClass::AdaptiveMain,
                WindowRole::Popup | WindowRole::Sheet => WindowClass::MediaLightbox,
                WindowRole::Utility => WindowClass::TransientMenuOrPopover,
            });
        // BUG-121 / INV-069: Same-PID new main window (`Ctrl+N`) not in `tiled_hwnds` MUST use a
        // fresh window-keyed identity (`win-hwnd-<id>`) and NEVER alias an already-tiled sibling!
        let is_same_pid_new = is_untracked_same_pid_new_window(
            event.hwnd,
            event.pid,
            &visible_tiled_wids,
            &self.visible_tiled_pids,
            inferred_class,
        );
        let guard_eid = if is_same_pid_new
            && known_eid
                .as_deref()
                .is_some_and(|k| self.visible_tiled_entity_ids.iter().any(|v| v == k))
        {
            Some(format!("win-hwnd-{}", event.hwnd))
        } else {
            known_eid
                .clone()
                .or_else(|| Some(format!("win-hwnd-{}", event.hwnd)))
        };
        if is_same_pid_new {
            let _ = self.slot_reservations.reserve(
                guard_eid.as_deref().unwrap_or(""),
                "",
                event.pid,
                0,
                SlotReservationReason::NewWindowSamePid,
                now_secs,
                None,
            );
        }

        let input = ForegroundActivationInput {
            stage_active: self.stage_active,
            is_own_stage_app: event.pid == self.self_pid || self.chrome_hwnds.contains(&event.hwnd),
            is_accessory_or_overlay: is_utility_palette,
            is_on_stage_display,
            within_programmatic_grace: false,
            is_manageable_regular_window,
            window_role: role,
            state_flags: WindowStateFlags {
                is_utility_palette,
                ..WindowStateFlags::default()
            },
            entity_id: guard_eid,
            window_id: event.hwnd,
            visible_tiled_entity_ids: self.visible_tiled_entity_ids.clone(),
            visible_tiled_pids: self.visible_tiled_pids.clone(),
            foreground_pid: event.pid,
        };

        match self.adoption_guard.evaluate(input, now_secs) {
            AdoptionDecision::AlreadyTiledVisible { .. } => WinEventAction::SyncZOrder {
                foreground_hwnd: event.hwnd,
            },
            AdoptionDecision::AdoptNewOrExternalApp { .. } => WinEventAction::AdoptExternalWindow {
                hwnd: event.hwnd,
                pid: event.pid,
                entity_id: known_eid,
            },
            AdoptionDecision::ClampTransientPopup { window_id } => {
                if Self::needs_popup_clamp(window_rect, stage_bounds, safe_rect) {
                    WinEventAction::ClampPopup { hwnd: window_id }
                } else {
                    WinEventAction::None
                }
            }
            AdoptionDecision::IgnoreNonManageable => WinEventAction::None,
        }
    }

    /// Round 5 explicit 5-class WinEvent evaluator (`BUG-111..115`, `INV-060`):
    /// - `TransientMenuOrPopover` / `SystemOverlayOrNotification` -> ALWAYS `WinEventAction::None`.
    /// - `MediaLightbox` -> NEVER auto-adopts; clamps gently ONLY when hosted by a tiled PID AND out of `safe_rect`.
    /// - `AdaptiveMain` / `FixedConstraintMain` -> syncs Z-order if visible, or auto-adopts cleanly.
    pub fn process_event_with_class(
        &mut self,
        event: WinEvent,
        window_class: WindowClass,
        window_rect: Option<Rect>,
        stage_bounds: Option<Rect>,
        safe_rect: Option<Rect>,
        now_secs: f64,
    ) -> WinEventAction {
        if event.hwnd == 0 || event.pid == self.self_pid || self.chrome_hwnds.contains(&event.hwnd)
        {
            return WinEventAction::None;
        }
        if event.kind == WinEventKind::Destroy {
            return if self.tiled_hwnds.remove(&event.hwnd) {
                WinEventAction::PruneDestroyed { hwnd: event.hwnd }
            } else {
                WinEventAction::None
            };
        }
        if window_class.is_ignored() || !self.stage_active {
            return WinEventAction::None;
        }
        if self.tiled_hwnds.contains(&event.hwnd) {
            return if event.kind == WinEventKind::Foreground {
                WinEventAction::SyncZOrder {
                    foreground_hwnd: event.hwnd,
                }
            } else {
                WinEventAction::None
            };
        }
        if window_class.is_media_lightbox() {
            let hosted = event.pid != 0 && self.visible_tiled_pids.contains(&event.pid);
            return if hosted && Self::needs_popup_clamp(window_rect, stage_bounds, safe_rect) {
                WinEventAction::ClampPopup { hwnd: event.hwnd }
            } else {
                WinEventAction::None
            };
        }
        if event.kind != WinEventKind::Foreground {
            return WinEventAction::None;
        }
        self.last_foreground = Some(event.hwnd);
        let is_on_stage_display = StageLayout::is_foreign_window_in_stage(window_rect, stage_bounds);
        let known_eid = self.entity_by_hwnd.get(&event.hwnd).cloned();
        let visible_tiled_wids: Vec<u64> = self.tiled_hwnds.iter().copied().collect();
        // BUG-121 / INV-069: Same-PID new main window (`Ctrl+N`) not in `tiled_hwnds` MUST use a
        // fresh window-keyed identity (`win-hwnd-<id>`) and NEVER alias an already-tiled sibling!
        let is_same_pid_new = is_untracked_same_pid_new_window(
            event.hwnd,
            event.pid,
            &visible_tiled_wids,
            &self.visible_tiled_pids,
            window_class,
        );
        let guard_eid = if is_same_pid_new
            && known_eid
                .as_deref()
                .is_some_and(|k| self.visible_tiled_entity_ids.iter().any(|v| v == k))
        {
            Some(format!("win-hwnd-{}", event.hwnd))
        } else {
            known_eid
                .clone()
                .or_else(|| Some(format!("win-hwnd-{}", event.hwnd)))
        };
        if is_same_pid_new {
            let _ = self.slot_reservations.reserve(
                guard_eid.as_deref().unwrap_or(""),
                "",
                event.pid,
                0,
                SlotReservationReason::NewWindowSamePid,
                now_secs,
                None,
            );
        }
        let input = ForegroundActivationInput {
            stage_active: self.stage_active,
            is_own_stage_app: false,
            is_accessory_or_overlay: false,
            is_on_stage_display,
            within_programmatic_grace: self.adoption_guard.is_within_programmatic_grace(now_secs),
            is_manageable_regular_window: window_class.can_auto_adopt(),
            window_role: window_class.legacy_role(),
            state_flags: WindowStateFlags::default(),
            entity_id: guard_eid,
            window_id: event.hwnd,
            visible_tiled_entity_ids: self.visible_tiled_entity_ids.clone(),
            visible_tiled_pids: self.visible_tiled_pids.clone(),
            foreground_pid: event.pid,
        };
        let decision = classify_foreground_activation_with_class(&input, window_class);
        match decision {
            AdoptionDecision::AlreadyTiledVisible { .. } => WinEventAction::SyncZOrder {
                foreground_hwnd: event.hwnd,
            },
            AdoptionDecision::AdoptNewOrExternalApp { .. } => {
                match self.adoption_guard.evaluate(input, now_secs) {
                    AdoptionDecision::AdoptNewOrExternalApp { .. } => {
                        WinEventAction::AdoptExternalWindow {
                            hwnd: event.hwnd,
                            pid: event.pid,
                            entity_id: known_eid,
                        }
                    }
                    AdoptionDecision::AlreadyTiledVisible { .. } => WinEventAction::SyncZOrder {
                        foreground_hwnd: event.hwnd,
                    },
                    _ => WinEventAction::None,
                }
            }
            AdoptionDecision::ClampTransientPopup { window_id } => {
                if Self::needs_popup_clamp(window_rect, stage_bounds, safe_rect) {
                    WinEventAction::ClampPopup { hwnd: window_id }
                } else {
                    WinEventAction::None
                }
            }
            AdoptionDecision::IgnoreNonManageable => WinEventAction::None,
        }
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
        if let Some(&win_class) = self.window_classes.get(&event.hwnd) {
            if win_class.is_ignored() {
                return WinEventAction::None;
            }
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
        EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_MOVESIZEEND, OBJID_WINDOW, WINEVENT_OUTOFCONTEXT, WINEVENT_SKIPOWNPROCESS,
    };

    use super::{WinEvent, WinEventKind};

    static EVENT_QUEUE: OnceLock<Mutex<Vec<WinEvent>>> = OnceLock::new();
    static RESIZED: Mutex<Vec<u64>> = Mutex::new(Vec::new());

    pub fn completed_moves() -> Vec<u64> {
        RESIZED.lock().map(|mut q| std::mem::take(&mut *q)).unwrap_or_default()
    }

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
        if event == EVENT_SYSTEM_MOVESIZEEND {
            if let Ok(mut q) = RESIZED.lock() {
                if q.len() < 64 { q.push(hwnd as usize as u64); }
            }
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
                (EVENT_SYSTEM_MOVESIZEEND, EVENT_SYSTEM_MOVESIZEEND),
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
