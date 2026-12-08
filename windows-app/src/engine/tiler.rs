//! Atomic 1/2/3-column strict equal-width zero-overlap Win32 window tiling engine,
//! automatic min-width learning (`GetWindowRect` feedback -> `MinWidthLearner`),
//! popup safe-zone clamping, and `SetWinEventHook` Z-order & clamp guardian.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;

use macstage_core::journal::JournalEntry;
use macstage_core::layout::{DwmBorderInsets, MinWidthLearner, StageLayout};
use macstage_core::model::{Rect, StageEntity};
use macstage_core::ribbon::{FittedViewport, RibbonStrip};
use serde::{Deserialize, Serialize};

use crate::engine::journal::StageJournal;
use crate::platform::dpi::DpiScale;
use crate::platform::monitors::WinMonitor;
use crate::platform::windows::RawHwnd;

/// One atomic positioning command inside a `BeginDeferWindowPos` / `DeferWindowPos` / `EndDeferWindowPos` batch.
#[derive(Debug, Clone, PartialEq)]
pub struct DeferPosCommand {
    pub hwnd: RawHwnd,
    pub insert_after: Option<RawHwnd>,
    /// Target outer `GetWindowRect` (already expanded by DWM invisible border insets).
    pub target_outer_rect: Rect,
    /// Target visible frame before DWM inset compensation (used for min-width verification).
    pub target_visible_rect: Rect,
    pub no_activate: bool,
}

/// Result of a single window's placement inside a tiling batch.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TiledWindowPlan {
    pub entity_id: String,
    pub bundle_id: String,
    pub hwnd: RawHwnd,
    /// Logical column rectangle inside the monitor's local stage slot.
    pub logical_column_rect: Rect,
    /// Desired physical visible rectangle (after Per-Monitor V2 DPI scaling).
    pub physical_visible_rect: Rect,
    /// Compensated outer Win32 rectangle sent to `DeferWindowPos` (includes DWM shadow insets).
    pub physical_outer_rect: Rect,
    /// Measured visible rectangle read back from `GetWindowRect` minus DWM insets.
    pub actual_visible_rect: Rect,
    /// DWM shadow-border insets applied to this window.
    pub dwm_insets: DwmBorderInsets,
    /// True if the window was skipped because Windows denied access (e.g. elevated/admin app).
    pub skipped_elevated: bool,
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
}

/// Outcome of clamping a foreign/child popup window into the safe zone between top & bottom chrome bars.
#[derive(Debug, Clone, PartialEq)]
pub struct PopupClampOutcome {
    pub hwnd: RawHwnd,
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
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            BeginDeferWindowPos, DeferWindowPos, EndDeferWindowPos, HWND_TOP, SWP_NOACTIVATE,
            SWP_NOZORDER,
        };

        if commands.is_empty() {
            return Vec::new();
        }
        let mut hdwp = unsafe { BeginDeferWindowPos(commands.len() as i32) };
        if hdwp.is_null() {
            // Fallback to individual SetWindowPos if Win32 HDWP allocation fails.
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
                // `DeferWindowPos` failed (often because one window in the batch is elevated/UIPI);
                // gracefully fall back to per-window SetWindowPos so non-elevated windows still tile!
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
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            SetWindowPos, SWP_NOACTIVATE, SWP_NOZORDER,
        };
        if hwnd == 0 {
            return false;
        }
        let flags = SWP_NOZORDER | if no_activate { SWP_NOACTIVATE } else { 0 };
        unsafe {
            SetWindowPos(
                hwnd as usize as HWND,
                std::ptr::null_mut(),
                outer_rect.min_x().round() as i32,
                outer_rect.min_y().round() as i32,
                outer_rect.width.round().max(1.0) as i32,
                outer_rect.height.round().max(1.0) as i32,
                flags,
            ) != 0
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
}

/// Deterministic simulated Win32 window state for host unit/property tests & `--self-test`.
#[derive(Debug, Clone)]
pub struct MockWindowState {
    pub hwnd: RawHwnd,
    pub outer_rect: Rect,
    /// Windows 10/11 invisible drop-shadow insets (typically 7px left/right/bottom, 0px top).
    pub dwm_insets: DwmBorderInsets,
    /// Simulated `WM_GETMINMAXINFO` physical minimum width (0 = unconstrained).
    pub hard_min_visible_width_px: f64,
    pub hard_min_visible_height_px: f64,
    pub is_iconic: bool,
    pub is_zoomed: bool,
    /// Simulates UIPI / `ERROR_ACCESS_DENIED` on elevated admin windows.
    pub is_elevated: bool,
}

impl MockWindowState {
    pub fn new(hwnd: RawHwnd, visible_rect: Rect, dwm_insets: DwmBorderInsets) -> Self {
        Self {
            hwnd,
            outer_rect: dwm_insets.compensate_target(visible_rect),
            dwm_insets,
            hard_min_visible_width_px: 0.0,
            hard_min_visible_height_px: 0.0,
            is_iconic: false,
            is_zoomed: false,
            is_elevated: false,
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
        let actual_vis_w = desired_visible
            .width
            .max(win.hard_min_visible_width_px)
            .max(1.0);
        let actual_vis_h = desired_visible
            .height
            .max(win.hard_min_visible_height_px)
            .max(1.0);
        let actual_visible = Rect::new(
            desired_visible.x,
            desired_visible.y,
            actual_vis_w,
            actual_vis_h,
        );
        win.outer_rect = win.dwm_insets.compensate_target(actual_visible);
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
}

/// Core Windows Stage tiling engine coordinating `macstage_core` layout/ribbon/min-width learning,
/// DWM shadow compensation, atomic `DeferWindowPos` batches, and crash-safe borrow-and-return journal.
pub struct StageTiler<O: Win32WindowOps> {
    pub ops: O,
    pub journal: StageJournal,
    pub min_widths: MinWidthLearner,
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
            active_tiled_hwnds: Vec::new(),
            active_tiled_entity_ids: Vec::new(),
            return_windows_on_leave: false,
        }
    }

    /// Computes and executes an atomic 1/2/3-column strict equal-width zero-overlap tiling batch.
    ///
    /// Automatically compensates Windows DWM invisible shadow borders, records original positions
    /// in the crash-safe journal before moving, reads back `GetWindowRect` to learn hard app
    /// minimum widths, and degrades column count automatically if an app refuses to shrink.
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
        let gen = self.journal.bump_generation();
        let logical_layout = monitor.compute_logical_stage_layout(has_right_drawer);
        let logical_slot = logical_layout.stage_slot;

        // First fit using already-learned min widths.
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
        let (mut plans, mut skipped_elevated) =
            self.execute_fitted_pass(monitor, &fitted, entities_by_id, &mut learned);

        // If feedback revealed a newly learned hard minimum width that broke column equal-width /
        // zero-overlap (e.g., an app refused to shrink below 520 DIPs in a 460 DIP 3-col slot),
        // re-fit automatically (degrading 3 -> 2 -> 1 columns) and re-apply atomically!
        let feedback_overflow = plans.iter().any(|p| {
            !p.skipped_elevated
                && p.actual_visible_rect.width > p.physical_visible_rect.width + 6.0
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
                let (p2, s2) =
                    self.execute_fitted_pass(monitor, &fitted, entities_by_id, &mut learned);
                plans = p2;
                skipped_elevated = s2;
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

        TileBatchResult {
            generation: gen,
            fitted,
            plans,
            learned_min_width_entities: learned,
            degraded_from_feedback,
            skipped_elevated_hwnds: skipped_elevated,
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
                learner.known_min_width(id, bundle)
            },
        )
    }

    fn execute_fitted_pass(
        &mut self,
        monitor: &WinMonitor,
        fitted: &FittedViewport,
        entities_by_id: &HashMap<String, StageEntity>,
        learned: &mut Vec<String>,
    ) -> (Vec<TiledWindowPlan>, Vec<RawHwnd>) {
        let mut commands = Vec::with_capacity(fitted.viewport.visible_ids.len());
        let mut meta = Vec::with_capacity(fitted.viewport.visible_ids.len());

        for (entity_id, &logical_col) in fitted
            .viewport
            .visible_ids
            .iter()
            .zip(fitted.rects.iter())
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
            let was_maximized = self.ops.is_zoomed(hwnd);

            // Borrow-once journal record persisted atomically before moving window.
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

            // Un-minimize / un-maximize before atomic DeferWindowPos so Win32 honors exact bounds.
            if self.ops.is_iconic(hwnd) || was_maximized {
                let _ = self.ops.restore_window(hwnd);
            }

            let physical_visible = monitor.logical_to_physical(logical_col);
            let physical_outer = dwm_insets.compensate_target(physical_visible);

            commands.push(DeferPosCommand {
                hwnd,
                insert_after: None,
                target_outer_rect: physical_outer,
                target_visible_rect: physical_visible,
                no_activate: true,
            });
            meta.push((
                entity.id.clone(),
                entity.bundle_id.clone(),
                hwnd,
                logical_col,
                physical_visible,
                physical_outer,
                dwm_insets,
            ));
        }

        let succeeded: HashSet<RawHwnd> = self
            .ops
            .apply_defer_window_pos_batch(&commands)
            .into_iter()
            .collect();

        let mut plans = Vec::with_capacity(meta.len());
        let mut skipped_elevated = Vec::new();
        for (entity_id, bundle_id, hwnd, logical_col, phys_vis, phys_out, insets) in meta {
            if !succeeded.contains(&hwnd) {
                skipped_elevated.push(hwnd);
                plans.push(TiledWindowPlan {
                    entity_id,
                    bundle_id,
                    hwnd,
                    logical_column_rect: logical_col,
                    physical_visible_rect: phys_vis,
                    physical_outer_rect: phys_out,
                    actual_visible_rect: Rect::ZERO,
                    dwm_insets: insets,
                    skipped_elevated: true,
                });
                continue;
            }

            // Feedback loop: read back actual GetWindowRect -> visible width -> MinWidthLearner!
            let actual_outer = self.ops.get_window_rect(hwnd).unwrap_or(phys_out);
            let actual_visible = self
                .ops
                .get_dwm_extended_frame_bounds(hwnd)
                .unwrap_or_else(|| insets.visible_from_outer(actual_outer));
            let actual_logical_w = monitor.dpi.physical_to_logical_px(actual_visible.width.round() as i32);

            if actual_logical_w > logical_col.width + 4.0 {
                if self
                    .min_widths
                    .record_verified(&entity_id, &bundle_id, actual_logical_w.ceil(), true)
                {
                    learned.push(entity_id.clone());
                }
            } else {
                self.min_widths
                    .heal_if_narrower(&entity_id, &bundle_id, actual_logical_w);
            }

            plans.push(TiledWindowPlan {
                entity_id,
                bundle_id,
                hwnd,
                logical_column_rect: logical_col,
                physical_visible_rect: phys_vis,
                physical_outer_rect: phys_out,
                actual_visible_rect: actual_visible,
                dwm_insets: insets,
                skipped_elevated: false,
            });
        }
        (plans, skipped_elevated)
    }

    /// Clamps a popup/dialog window into the safe zone between top ambient bar and bottom 40pt rail
    /// using `macstage_core::layout::StageLayout::clamp_popup_rect` + DWM inset compensation.
    pub fn clamp_popup_into_safe_zone(
        &mut self,
        hwnd: RawHwnd,
        monitor: &WinMonitor,
        has_right_drawer: bool,
    ) -> Option<PopupClampOutcome> {
        if !self.ops.is_window(hwnd) {
            return None;
        }
        let outer = self.ops.get_window_rect(hwnd)?;
        let visible = self
            .ops
            .get_dwm_extended_frame_bounds(hwnd)
            .unwrap_or(outer);
        let insets = DwmBorderInsets::from_outer_and_visible(outer, visible);

        let phys_layout = monitor.compute_physical_stage_layout(has_right_drawer);
        let safe_rect = phys_layout.stage_slot;
        let clamped_visible =
            StageLayout::clamp_popup_rect(visible, safe_rect, monitor.work_area);

        let moved = (clamped_visible.x - visible.x).abs() > 1.0
            || (clamped_visible.y - visible.y).abs() > 1.0
            || (clamped_visible.width - visible.width).abs() > 1.0
            || (clamped_visible.height - visible.height).abs() > 1.0;

        if moved {
            let target_outer = insets.compensate_target(clamped_visible);
            let _ = self.ops.set_window_rect_single(hwnd, target_outer, true);
        }

        Some(PopupClampOutcome {
            hwnd,
            moved,
            before_visible: visible,
            after_visible: clamped_visible,
        })
    }

    /// Returns a single borrowed window to its pre-stage coordinates if not re-borrowed by a newer generation.
    pub fn return_single_window(&mut self, entity_id: &str, expected_generation: u64) -> bool {
        let Some(entry) = self.journal.get(entity_id).cloned() else {
            return false;
        };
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

/// Pure-Rust Z-order & popup clamp guardian fed by Win32 `SetWinEventHook`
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

    /// Processes a single WinEvent and returns the corrective Z-order / clamp / prune action.
    pub fn process_event(
        &mut self,
        event: WinEvent,
        window_rect: Option<Rect>,
        stage_bounds: Option<Rect>,
        safe_rect: Option<Rect>,
    ) -> WinEventAction {
        if event.hwnd == 0 || event.pid == self.self_pid || self.chrome_hwnds.contains(&event.hwnd)
        {
            return WinEventAction::None;
        }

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
                if Self::needs_popup_clamp(window_rect, stage_bounds, safe_rect) {
                    return WinEventAction::ClampPopup { hwnd: event.hwnd };
                }
                WinEventAction::None
            }
            WinEventKind::LocationChange => {
                if !self.stage_active || self.tiled_hwnds.contains(&event.hwnd) {
                    return WinEventAction::None;
                }
                if Self::needs_popup_clamp(window_rect, stage_bounds, safe_rect) {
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
        // Only clamp if the popup actually infringes on the top bar / bottom rail / safe-zone edge.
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
