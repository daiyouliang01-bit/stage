//! Non-activating floating Win32 chrome panels, 44pt symmetric drag/pin bottom rail with unified
//! `[⊞ | 1 | 2 | 3]` mode switcher, ambient quota & activity marquee bar with `[Explorer | Downloads]`
//! utility pill, 1-column clipboard shelf (`WM_CLIPBOARDUPDATE`), system tray (`Shell_NotifyIconW`),
//! global hotkeys (`RegisterHotKey`), and GDI+ double-buffered rendering.

use std::collections::{HashMap, VecDeque};

use macstage_core::feed::{compute_marquee_frame, MarqueeFrame, SystemNotificationItem};
use macstage_core::layout::{
    BackdropTransitionAction, BackdropTransitionContext, BottomRailPartition,
    MonotonicBackdropPolicy, PanelDiff, PanelFadeGuard, PanelFrameDiffCache, PanelVisualState,
    StageLayout, TopBarDensity, TopBarPartition,
};
use macstage_core::model::{Point, Rect, ThemeTone, ViewMode};
use macstage_core::ribbon::{ReorderResult, RibbonStrip, RibbonViewport};
use serde::{Deserialize, Serialize};

pub use crate::ui::theme::WinPalette;

/// Win32 extended styles guaranteeing Stage chrome panels NEVER steal keyboard focus from the
/// active external app (`WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_TOPMOST`).
pub const NON_ACTIVATING_PANEL_EX_STYLE: u32 = 0x0800_0000 | 0x0000_0080 | 0x0000_0008;

/// The shelf writes to the clipboard, but may only paste into the original foreground window.
pub fn may_paste_to_foreground(target: u64, foreground: u64, written: Option<u32>, current: u32) -> bool {
    target != 0 && target == foreground && current != 0 && written == Some(current)
}

/// Maximum number of non-pinned clipboard history entries retained in memory.
pub const MAX_SHELF_HISTORY: usize = 32;

/// Concealed/sensitive Windows clipboard format names (password managers & Windows Clipboard History
/// exclusion contract — mirrors macOS `org.nspasteboard.ConcealedType` protection).
pub const CONCEALED_CLIPBOARD_FORMATS: &[&str] = &[
    "ExcludeClipboardContentFromMonitorProcessing",
    "CanIncludeInClipboardHistory",
    "CanUploadToCloudClipboard",
    "Clipboard Viewer Ignore",
];

/// Floating chrome window roles in Perimeter Stage mode.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ChromePanelKind {
    Backdrop,
    TopBar,
    BottomRail,
    RightShelf,
    SpatialWall,
    NotificationPopover,
}

impl ChromePanelKind {
    pub const fn window_class(self) -> &'static str {
        match self {
            Self::Backdrop => "StageBackdropWnd",
            Self::TopBar => "StageTopBarWnd",
            Self::BottomRail => "StageBottomRailWnd",
            Self::RightShelf => "StageShelfWnd",
            Self::SpatialWall => "StageSpatialWnd",
            Self::NotificationPopover => "StageNotificationWnd",
        }
    }

    pub const fn is_non_activating(self) -> bool {
        !matches!(self, Self::SpatialWall)
    }
}

/// Global hotkey identifiers registered via Win32 `RegisterHotKey`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(i32)]
pub enum HotkeyId {
    SpatialMode = 101,
    Stage1Col = 102,
    Stage2Col = 103,
    Stage3Col = 104,
    CycleTheme = 105,
    ToggleShelf = 106,
    ScrollLeft = 107,
    ScrollRight = 108,
    ScrollFront = 109,
    NextMonitor = 110,
    RestoreWindows = 111,
    QuitStage = 112,
}

impl HotkeyId {
    pub const ALL: &'static [HotkeyId] = &[
        Self::SpatialMode,
        Self::Stage1Col,
        Self::Stage2Col,
        Self::Stage3Col,
        Self::CycleTheme,
        Self::ToggleShelf,
        Self::ScrollLeft,
        Self::ScrollRight,
        Self::ScrollFront,
        Self::NextMonitor,
        Self::RestoreWindows,
        Self::QuitStage,
    ];

    pub fn from_raw(id: i32) -> Option<Self> {
        Self::ALL.iter().copied().find(|&h| h as i32 == id)
    }

    /// Virtual-key code (`VK_*`) paired with `MOD_CONTROL | MOD_ALT | MOD_NOREPEAT`.
    pub const fn virtual_key(self) -> u32 {
        match self {
            Self::SpatialMode => b'1' as u32,
            Self::Stage1Col => b'2' as u32,
            Self::Stage2Col => b'3' as u32,
            Self::Stage3Col => b'4' as u32,
            Self::CycleTheme => b'D' as u32,
            Self::ToggleShelf => b'S' as u32,
            Self::ScrollLeft => 0x25,  // VK_LEFT
            Self::ScrollRight => 0x27, // VK_RIGHT
            Self::ScrollFront => 0x26, // VK_UP
            Self::NextMonitor => b'M' as u32,
            Self::RestoreWindows => b'R' as u32,
            Self::QuitStage => b'Q' as u32,
        }
    }

    pub const fn shortcut_label(self) -> &'static str {
        match self {
            Self::SpatialMode => "Ctrl+Alt+1",
            Self::Stage1Col => "Ctrl+Alt+2",
            Self::Stage2Col => "Ctrl+Alt+3",
            Self::Stage3Col => "Ctrl+Alt+4",
            Self::CycleTheme => "Ctrl+Alt+D",
            Self::ToggleShelf => "Ctrl+Alt+S",
            Self::ScrollLeft => "Ctrl+Alt+Left",
            Self::ScrollRight => "Ctrl+Alt+Right",
            Self::ScrollFront => "Ctrl+Alt+Up",
            Self::NextMonitor => "Ctrl+Alt+M",
            Self::RestoreWindows => "Ctrl+Alt+R",
            Self::QuitStage => "Ctrl+Alt+Q",
        }
    }
}

/// Unified 4-state mode switcher (`[⊞ | 1 | 2 | 3]`) anchored at the bottom-left of the `44pt`
/// bottom rail (always visible in BOTH Spatial and Stage modes, Round 4 parity):
/// - `Spatial` (`⊞`): switches to Spatial Card Wall while preserving `desired_columns` (`ribbon_max_columns`).
/// - `Stage(1 | 2 | 3)`: switches directly to 1-, 2-, or 3-column Stage mode (even from Spatial).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum UnifiedMode {
    Spatial,
    Stage(usize),
}

impl UnifiedMode {
    pub const ALL: [UnifiedMode; 4] = [
        Self::Spatial,
        Self::Stage(1),
        Self::Stage(2),
        Self::Stage(3),
    ];

    /// Projects `(view_mode, desired_columns)` onto the canonical 4-state switcher value.
    #[inline]
    pub fn from_state(view_mode: ViewMode, columns: usize) -> Self {
        match view_mode {
            ViewMode::Spatial => Self::Spatial,
            ViewMode::Stage => Self::Stage(columns.clamp(1, 3)),
        }
    }

    #[inline]
    pub const fn canonical(self) -> Self {
        match self {
            Self::Spatial => Self::Spatial,
            Self::Stage(c) => {
                if c <= 1 {
                    Self::Stage(1)
                } else if c == 2 {
                    Self::Stage(2)
                } else {
                    Self::Stage(3)
                }
            }
        }
    }

    #[inline]
    pub const fn label(self) -> &'static str {
        match self {
            Self::Spatial => "⊞",
            Self::Stage(1) => "1",
            Self::Stage(2) => "2",
            Self::Stage(3) => "3",
            Self::Stage(_) => "2",
        }
    }
}

/// Returns `true`: the `44pt` top bar is ALWAYS visible in BOTH Spatial and Stage modes (`BUG-110`).
#[inline]
pub const fn top_bar_visible_in_mode(_view_mode: ViewMode) -> bool {
    true
}

/// Returns `true`: the `44pt` bottom rail is ALWAYS visible in BOTH Spatial and Stage modes.
#[inline]
pub const fn bottom_rail_visible_in_mode(_view_mode: ViewMode) -> bool {
    true
}

/// Computes the Spatial Card Wall window rectangle positioned strictly between the always-visible
/// `44pt` top bar (`sp.min_y() == layout.top_bar.max_y()`) and `44pt` symmetric bottom rail
/// (`sp.max_y() == layout.ribbon_scroll_bar.min_y()`), keeping BOTH chrome bars completely
/// invariant in size & position when toggling `Spatial <-> 1/2/3` (`BUG-110`, `INV-059`).
#[inline]
pub fn spatial_window_rect(work_area: Rect, layout: &StageLayout) -> Rect {
    let wa = work_area.sanitized();
    let top_y = if layout.top_bar.height > 0.0 {
        layout.top_bar.max_y().clamp(wa.min_y(), wa.max_y())
    } else {
        wa.min_y()
    };
    let bottom_y = if layout.ribbon_scroll_bar.height > 0.0 {
        layout.ribbon_scroll_bar.min_y().clamp(top_y, wa.max_y())
    } else {
        wa.max_y()
    };
    Rect::new(wa.x, top_y, wa.width, (bottom_y - top_y).max(0.0))
}

/// High-level user action emitted by chrome panels, tray menu, spatial wall, or global hotkeys.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChromeAction {
    /// Unified 4-state bottom-rail switcher (`[⊞ | 1 | 2 | 3]`).
    SelectUnifiedMode(UnifiedMode),
    SetViewMode(ViewMode),
    SetColumns(usize),
    /// Open Windows File Explorer from the top bar utility pill.
    OpenExplorer,
    /// Open the user's Windows Downloads folder from the top bar utility pill.
    OpenDownloads,
    ToggleTheme,
    ToggleShelf,
    ToggleQuotaStrip,
    ToggleActivityMarquee,
    SelectEntity(String),
    TogglePinEntity(String),
    ReorderRibbon { from_id: String, to_index: isize },
    ScrollRibbon(isize),
    ScrollRibbonToFront,
    CycleMonitor,
    PasteShelfItem(String),
    TogglePinShelfItem(String),
    /// Return a single borrowed window back to its pre-stage bounds (`BUG-083` / context menu).
    ReturnEntity(String),
    /// Safely quit/close an external app window via `WM_CLOSE` (with own-PID guard & journal pop).
    QuitEntity(String),
    /// Reset persisted & learned window size capability for a single entity/app (`INV-047`).
    ResetCapability(String),
    /// Clear all persisted window size capabilities (`--reset-capabilities` / tray menu).
    ResetAllCapabilities,
    /// Open workspace settings/tray menu from the right-grouped top bar (`INV-046`).
    OpenSettingsMenu,
    /// Toggle the top-bar Notification Center popover (`BUG-116..118`, `INV-065`).
    ToggleNotificationCenter,
    /// Toggle notification Do-Not-Disturb silence mode (`INV-065`).
    ToggleNotificationDnd,
    /// Clear all in-memory notifications immediately (`INV-064`).
    ClearNotifications,
    /// Mark notification read and focus/activate its originating app in Stage (`INV-065`).
    ActivateNotificationSource(String),
    RestoreAllWindows,
    Quit,
}

/// Rendered column frame & active-focus accent ring painted onto the Stage backdrop behind
/// tiled windows, leveraging the `6pt` inter-column gutter so the focused tiled app stands out
/// effortlessly in 2/3-col mode (`INV-045`, `INV-050`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BackdropColumnFrame {
    pub entity_id: String,
    /// Column slot rectangle in Backdrop client physical pixels (relative to monitor work_area origin).
    pub slot_rect: Rect,
    /// Crisp focus accent ring expanding into the gutter (`<= floor(gutter / 2)`) without ever
    /// overlapping an adjacent column's accent ring or escaping the backdrop bounds.
    pub accent_ring_rect: Rect,
    /// Crisp top focus highlight strip along the active column's upper edge.
    pub top_accent_rect: Rect,
    pub is_active: bool,
    pub is_pinned: bool,
}

impl BackdropColumnFrame {
    /// Builds backdrop column frames and inter-column gutter divider rects in Backdrop client space.
    ///
    /// Guarantees:
    /// - Every `slot_rect`, `accent_ring_rect`, and `top_accent_rect` is strictly contained in
    ///   `[0, work_area.width] x [0, work_area.height]`.
    /// - Adjacent columns' `accent_ring_rect`s NEVER overlap even at fractional DPIs (`100%..300%`).
    pub fn build_frames(
        work_area: Rect,
        column_phys_rects: &[(String, Rect)],
        active_id: Option<&str>,
        pinned_ids: &[String],
        dpi_scale: f64,
    ) -> (Vec<Self>, Vec<Rect>) {
        if work_area.is_empty() || column_phys_rects.is_empty() {
            return (Vec::new(), Vec::new());
        }
        let scale = if dpi_scale.is_finite() && dpi_scale > 0.25 {
            dpi_scale
        } else {
            1.0
        };
        let bounds = Rect::new(0.0, 0.0, work_area.width.max(0.0), work_area.height.max(0.0));

        // Convert to backdrop-local client physical rects sorted left-to-right for gutter calculation.
        let mut locals: Vec<(String, Rect)> = column_phys_rects
            .iter()
            .map(|(eid, r)| {
                let local = Rect::new(
                    (r.x - work_area.x).clamp(0.0, bounds.width),
                    (r.y - work_area.y).clamp(0.0, bounds.height),
                    r.width.max(0.0),
                    r.height.max(0.0),
                );
                let clipped = bounds.intersection(local).unwrap_or(Rect::ZERO);
                (eid.clone(), clipped)
            })
            .filter(|(_, r)| !r.is_empty())
            .collect();
        locals.sort_by(|a, b| a.1.min_x().total_cmp(&b.1.min_x()));

        // Compute minimum physical gutter between adjacent columns so accent rings NEVER overlap.
        let mut min_gutter = f64::INFINITY;
        let mut dividers = Vec::new();
        let div_w = (1.0 * scale).round().clamp(1.0, 2.0);
        for pair in locals.windows(2) {
            let gap = (pair[1].1.min_x() - pair[0].1.max_x()).max(0.0);
            if gap < min_gutter {
                min_gutter = gap;
            }
            if gap >= 2.0 {
                let mid_x = (pair[0].1.max_x() + (gap - div_w) * 0.5).floor();
                let top_y = pair[0].1.min_y().min(pair[1].1.min_y());
                let bot_y = pair[0].1.max_y().max(pair[1].1.max_y());
                let inset_y = (8.0 * scale).round().min((bot_y - top_y) * 0.15);
                let div_h = (bot_y - top_y - inset_y * 2.0).max(0.0);
                if div_h > 0.0 {
                    if let Some(d) = bounds.intersection(Rect::new(mid_x, top_y + inset_y, div_w, div_h)) {
                        dividers.push(d);
                    }
                }
            }
        }

        let desired_outset = (2.0 * scale).round().max(1.0);
        let safe_outset_x = if min_gutter.is_finite() {
            desired_outset.min((min_gutter * 0.5).floor()).max(0.0)
        } else {
            0.0
        };
        let top_bar_h = (2.5 * scale).round().clamp(2.0, 5.0);

        let mut frames = Vec::with_capacity(locals.len());
        for (eid, slot_rect) in locals {
            let rx0 = (slot_rect.min_x() - safe_outset_x).max(bounds.min_x());
            let rx1 = (slot_rect.max_x() + safe_outset_x).min(bounds.max_x());
            let ry0 = slot_rect.min_y().max(bounds.min_y());
            let ry1 = slot_rect.max_y().min(bounds.max_y());
            let accent_ring_rect = Rect::new(rx0, ry0, (rx1 - rx0).max(0.0), (ry1 - ry0).max(0.0));
            let top_accent_rect = Rect::new(
                rx0,
                ry0,
                (rx1 - rx0).max(0.0),
                top_bar_h.min(accent_ring_rect.height),
            );
            let is_active = active_id == Some(eid.as_str());
            let is_pinned = pinned_ids.iter().any(|p| p == &eid);
            frames.push(BackdropColumnFrame {
                entity_id: eid,
                slot_rect,
                accent_ring_rect,
                top_accent_rect,
                is_active,
                is_pinned,
            });
        }

        (frames, dividers)
    }
}

/// Returns unified single top-bar height via `macstage_core::layout::StageLayout::effective_top_bar_height`
/// (ALWAYS `44pt` across all 4 Quota/Marquee toggle states; Quota + Activity Marquee share the
/// spacious center of the single `44pt` top bar, `#116`/`INV-044`).
#[inline]
pub fn effective_top_bar_height(show_quota_strip: bool, show_activity_marquee: bool) -> f64 {
    StageLayout::effective_top_bar_height(show_quota_strip, show_activity_marquee)
}

/// Pure geometry partition for the right-grouped unified single `44pt` top bar (`INV-046`, `BUG-082`, Round 4):
/// - Left zone: compact brand + online count badge (`left_rect`, zero duplicate mode/column switcher!).
/// - Left-to-Center zone: expansive 4-state Quota Strip + Activity Marquee (`quota_rect`, `marquee_rect`)
///   backed directly by `macstage_core::layout::TopBarPartition`.
/// - Right Unified Group (`right_group_rect`): `[Actions (Quota/Feed toggles) + [Explorer | Downloads] + Theme/Settings]`
///   strictly non-overlapping and non-overflowing across `[660, 5120]pt` in BOTH Stage and Spatial modes!
#[derive(Debug, Clone, PartialEq)]
pub struct TopBarLayout {
    pub partition: TopBarPartition,
    pub bounds: Rect,
    pub left_rect: Rect,
    pub center_rect: Rect,
    pub quota_rect: Option<Rect>,
    pub marquee_rect: Option<Rect>,
    pub right_group_rect: Rect,
    pub utility_rect: Rect,
    pub explorer_button_rect: Rect,
    pub downloads_button_rect: Rect,
    pub quota_toggle_rect: Rect,
    pub feed_toggle_rect: Rect,
    pub notification_button_rect: Rect,
    pub theme_button_rect: Rect,
    pub settings_button_rect: Rect,
    pub utility_in_right_group: bool,
    pub is_compact: bool,
    pub density: TopBarDensity,
}

impl TopBarLayout {
    pub const HEIGHT: f64 = StageLayout::TOP_BAR_HEIGHT;

    pub(crate) fn split_horizontal(container: Rect, count: usize, gap: f64) -> Vec<Rect> {
        if count == 0 || container.width <= 0.0 || container.height <= 0.0 {
            return vec![Rect::new(container.x, container.y, 0.0, container.height); count];
        }
        let n = count as f64;
        let eff_gap = gap.min((container.width / (n * 2.0)).floor()).max(0.0);
        let total_gap = eff_gap * (n - 1.0);
        let item_w = ((container.width - total_gap).max(0.0) / n).floor();
        let mut out = Vec::with_capacity(count);
        for i in 0..count {
            let x = container.min_x() + (i as f64) * (item_w + eff_gap);
            let w = if i + 1 == count {
                (container.max_x() - x).max(0.0)
            } else {
                item_w.min((container.max_x() - x).max(0.0))
            };
            out.push(Rect::new(x, container.y, w, container.height));
        }
        out
    }

    /// Computes strictly contained, pairwise-disjoint zones inside a single `44pt` top bar
    /// using default Stage mode options.
    pub fn compute(
        bar_width: f64,
        bar_height: f64,
        show_quota_strip: bool,
        show_activity_marquee: bool,
    ) -> Self {
        Self::compute_with_options(
            bar_width,
            bar_height,
            show_quota_strip,
            show_activity_marquee,
            true,
            false,
            false,
        )
    }

    /// Full right-grouped single `44pt` top-bar partition backed by `macstage_core::layout::TopBarPartition`
    /// (`INV-046`, `BUG-082`, Round 4) for both Stage and Spatial modes across `[660, 5120]pt`.
    pub fn compute_with_options(
        bar_width: f64,
        bar_height: f64,
        show_quota_strip: bool,
        show_activity_marquee: bool,
        is_stage_mode: bool,
        has_multi_display: bool,
        quota_is_empty: bool,
    ) -> Self {
        let partition = TopBarPartition::compute_with_height(
            bar_width,
            bar_height,
            show_quota_strip,
            show_activity_marquee,
            is_stage_mode,
            has_multi_display,
            quota_is_empty,
        );

        let util_parts = Self::split_horizontal(partition.utility_rect, 2, 2.0);
        let explorer_button_rect = util_parts[0];
        let downloads_button_rect = util_parts[1];

        let (
            quota_toggle_rect,
            feed_toggle_rect,
            notification_button_rect,
            theme_button_rect,
            settings_button_rect,
        ) = if partition.contextual_actions_rect.width >= 36.0 {
            let act_parts = Self::split_horizontal(partition.contextual_actions_rect, 2, 4.0);
            let dock_parts = Self::split_horizontal(partition.workspace_dock_rect, 3, 4.0);
            (act_parts[0], act_parts[1], dock_parts[0], dock_parts[1], dock_parts[2])
        } else {
            // UltraCompact (< 740pt): fold all 5 compact workspace/action controls (including notification bell)
            // cleanly inside `workspace_dock_rect` right beside `[Explorer | Downloads]` with zero overflow!
            let dock_parts = Self::split_horizontal(partition.workspace_dock_rect, 5, 2.0);
            (dock_parts[0], dock_parts[1], dock_parts[2], dock_parts[3], dock_parts[4])
        };

        Self {
            partition,
            bounds: partition.bounds,
            left_rect: partition.left_info_rect,
            center_rect: partition.center_rect,
            quota_rect: partition.quota_rect,
            marquee_rect: partition.marquee_rect,
            right_group_rect: partition.right_group_rect,
            utility_rect: partition.utility_rect,
            explorer_button_rect,
            downloads_button_rect,
            quota_toggle_rect,
            feed_toggle_rect,
            notification_button_rect,
            theme_button_rect,
            settings_button_rect,
            utility_in_right_group: partition.utility_in_right_group,
            is_compact: partition.is_compact,
            density: partition.density,
        }
    }

    /// Static clickable control buttons hosted by the Top Bar (all grouped on the RIGHT;
    /// NEVER duplicates mode/column switching, which lives exclusively in the `44pt` bottom rail!).
    pub fn static_control_actions(&self) -> Vec<(Rect, ChromeAction)> {
        let mut actions = Vec::with_capacity(7);
        let mut push_non_empty = |r: Rect, act: ChromeAction| {
            if r.width >= 1.0 && r.height >= 1.0 {
                actions.push((r, act));
            }
        };
        push_non_empty(self.quota_toggle_rect, ChromeAction::ToggleQuotaStrip);
        push_non_empty(self.feed_toggle_rect, ChromeAction::ToggleActivityMarquee);
        push_non_empty(self.explorer_button_rect, ChromeAction::OpenExplorer);
        push_non_empty(self.downloads_button_rect, ChromeAction::OpenDownloads);
        push_non_empty(
            self.notification_button_rect,
            ChromeAction::ToggleNotificationCenter,
        );
        push_non_empty(self.theme_button_rect, ChromeAction::ToggleTheme);
        push_non_empty(self.settings_button_rect, ChromeAction::OpenSettingsMenu);
        actions
    }
}

/// Pure non-overlapping geometry for the top-right Notification Center popover / floating banner
/// anchored cleanly below the `44pt` top bar (`BUG-116..118`, `INV-065`).
#[derive(Debug, Clone, PartialEq)]
pub struct NotificationPopoverLayout {
    pub panel_rect: Rect,
    pub dnd_button_rect: Rect,
    pub clear_button_rect: Rect,
    pub item_rects: Vec<(String, Rect)>,
}

impl NotificationPopoverLayout {
    pub const POPOVER_WIDTH: f64 = 360.0;
    pub const MAX_POPOVER_HEIGHT: f64 = 380.0;
    pub const BANNER_WIDTH: f64 = 344.0;
    pub const BANNER_HEIGHT: f64 = 82.0;

    /// Computes a monitor-contained Notification Center popover rect positioned below `top_bar` on the right.
    pub fn compute_popover(
        work_area: Rect,
        top_bar: Rect,
        items: &[SystemNotificationItem],
    ) -> Self {
        let wa = work_area.sanitized();
        let w = Self::POPOVER_WIDTH.min((wa.width - 16.0).max(200.0)).min(wa.width);
        let row_h = 52.0;
        let header_h = 40.0;
        let visible_rows = items.len().clamp(1, 6);
        let desired_h = header_h + (visible_rows as f64) * row_h + 12.0;
        let avail_h = (wa.max_y() - top_bar.max_y() - 16.0).max(80.0);
        let h = desired_h.min(Self::MAX_POPOVER_HEIGHT).min(avail_h);
        let x = (wa.max_x() - w - 10.0).clamp(wa.min_x(), (wa.max_x() - w).max(wa.min_x()));
        let y = (top_bar.max_y() + 6.0).clamp(wa.min_y(), (wa.max_y() - h).max(wa.min_y()));
        let panel_rect = Rect::new(x, y, w, h);

        // Local coordinates inside `panel_rect` (`0..w`, `0..h`).
        let clear_w = 56.0;
        let dnd_w = 56.0;
        let clear_x = (w - clear_w - 10.0).max(10.0);
        let dnd_x = (clear_x - dnd_w - 6.0).max(10.0);
        let dnd_button_rect = Rect::new(dnd_x, 8.0, dnd_w, 24.0);
        let clear_button_rect = Rect::new(clear_x, 8.0, clear_w, 24.0);

        let mut item_rects = Vec::with_capacity(items.len().min(6));
        for (idx, it) in items.iter().take(6).enumerate() {
            let iy = header_h + (idx as f64) * row_h;
            if iy + row_h > h - 4.0 {
                break;
            }
            item_rects.push((
                it.id.clone(),
                Rect::new(10.0, iy, (w - 20.0).max(1.0), row_h - 6.0),
            ));
        }

        Self {
            panel_rect,
            dnd_button_rect,
            clear_button_rect,
            item_rects,
        }
    }

    /// Computes a non-blocking floating banner card rect directly beneath the `44pt` top bar on the right.
    pub fn compute_banner(work_area: Rect, top_bar: Rect) -> Rect {
        let wa = work_area.sanitized();
        let w = Self::BANNER_WIDTH.min((wa.width - 16.0).max(200.0)).min(wa.width);
        let h = Self::BANNER_HEIGHT.min((wa.max_y() - top_bar.max_y() - 12.0).max(48.0));
        let x = (wa.max_x() - w - 10.0).clamp(wa.min_x(), (wa.max_x() - w).max(wa.min_x()));
        let y = (top_bar.max_y() + 8.0).clamp(wa.min_y(), (wa.max_y() - h).max(wa.min_y()));
        Rect::new(x, y, w, h)
    }

    /// Hit-tests a local click `(pt)` inside the Notification Center popover.
    pub fn hit_test(&self, pt: Point) -> Option<ChromeAction> {
        if self.dnd_button_rect.contains_point(pt) {
            return Some(ChromeAction::ToggleNotificationDnd);
        }
        if self.clear_button_rect.contains_point(pt) {
            return Some(ChromeAction::ClearNotifications);
        }
        for (id, r) in &self.item_rects {
            if r.contains_point(pt) {
                return Some(ChromeAction::ActivateNotificationSource(id.clone()));
            }
        }
        None
    }
}

/// One clickable item inside the top ambient quota & universal stranger-app activity marquee.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MarqueeSegment {
    pub id: String,
    /// Optional target Stage entity ID for click-to-focus ANY stranger window.
    pub entity_id: Option<String>,
    pub text: String,
    pub is_urgent: bool,
    pub is_live: bool,
    /// Start X offset along the logical marquee strip (in px).
    pub start_x: f64,
    /// Estimated/measured chip width along the strip (in px).
    pub width_px: f64,
}

impl MarqueeSegment {
    pub fn estimate_width_px(text: &str) -> f64 {
        let mut units = 0.0f64;
        for ch in text.chars() {
            units += if ch.is_ascii() { 7.8 } else { 14.0 };
        }
        (units + 24.0).clamp(56.0, 520.0)
    }
}

/// Top ambient bar universal quota + multi-app activity marquee state.
///
/// Drives seamless 60fps double-buffered GDI+ wraparound scrolling via
/// `macstage_core::feed::compute_marquee_frame` with hover-pause and click-to-focus hit testing.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MarqueeState {
    pub segments: Vec<String>,
    pub items: Vec<MarqueeSegment>,
    pub scroll_offset_px: f64,
    pub elapsed_secs: f64,
    pub content_width_px: f64,
    pub gap_px: f64,
    pub speed_px_per_sec: f64,
    pub paused_on_hover: bool,
}

impl Default for MarqueeState {
    fn default() -> Self {
        Self::new(38.0)
    }
}

impl MarqueeState {
    pub const SEGMENT_GAP_PX: f64 = 18.0;
    pub const TRACK_WRAP_GAP_PX: f64 = 64.0;

    pub fn new(speed_px_per_sec: f64) -> Self {
        let safe_speed = if speed_px_per_sec.is_finite() {
            speed_px_per_sec.clamp(8.0, 240.0)
        } else {
            38.0
        };
        Self {
            segments: Vec::new(),
            items: Vec::new(),
            scroll_offset_px: 0.0,
            elapsed_secs: 0.0,
            content_width_px: 0.0,
            gap_px: Self::TRACK_WRAP_GAP_PX,
            speed_px_per_sec: safe_speed,
            paused_on_hover: false,
        }
    }

    /// Sets plain text segments (preserved for backward compatibility) and computes strip layout.
    pub fn set_segments(&mut self, segments: Vec<String>) {
        let rich = segments
            .into_iter()
            .enumerate()
            .map(|(i, text)| MarqueeSegment {
                id: format!("seg-{}", i),
                entity_id: None,
                text,
                is_urgent: false,
                is_live: false,
                start_x: 0.0,
                width_px: 0.0,
            })
            .collect();
        self.set_rich_segments(rich);
    }

    /// Sets clickable rich marquee segments (quota pills + universal stranger-app activity chips)
    /// and lays out monotonic non-overlapping strip coordinates.
    pub fn set_rich_segments(&mut self, mut items: Vec<MarqueeSegment>) {
        let mut cursor = 0.0f64;
        for (idx, item) in items.iter_mut().enumerate() {
            if idx > 0 {
                cursor += Self::SEGMENT_GAP_PX;
            }
            let w = if item.width_px.is_finite() && item.width_px >= 24.0 {
                item.width_px
            } else {
                MarqueeSegment::estimate_width_px(&item.text)
            };
            item.start_x = cursor;
            item.width_px = w;
            cursor += w;
        }
        self.segments = items.iter().map(|it| it.text.clone()).collect();
        self.items = items;
        self.content_width_px = cursor;
        if self.items.is_empty() {
            self.scroll_offset_px = 0.0;
            self.elapsed_secs = 0.0;
        }
    }

    /// Joins segments into a single ambient marquee ribbon string.
    pub fn ticker_text(&self) -> String {
        if self.segments.is_empty() {
            "Stage Ready · Ctrl+Alt+1 Spatial · Ctrl+Alt+2/3/4 Columns · Ctrl+Alt+D Theme"
                .to_string()
        } else {
            self.segments.join("   •   ")
        }
    }

    /// Advances marquee scroll smoothly with overflow-safe Euclidean wraparound around
    /// `content_width_px` (`INV-040b`: never produces NaN/Inf even on extreme `dt_secs`).
    pub fn advance(&mut self, dt_secs: f64, content_width_px: f64) {
        if self.paused_on_hover
            || !dt_secs.is_finite()
            || dt_secs <= 0.0
            || !content_width_px.is_finite()
            || content_width_px <= 1.0
        {
            return;
        }
        let speed = if self.speed_px_per_sec.is_finite() {
            self.speed_px_per_sec.clamp(8.0, 240.0)
        } else {
            self.speed_px_per_sec = 38.0;
            38.0
        };
        let period = content_width_px / speed;
        let dt_mod = if period.is_finite() && period > 0.0 {
            dt_secs.rem_euclid(period)
        } else {
            0.0
        };
        let cur = if self.scroll_offset_px.is_finite() {
            self.scroll_offset_px.rem_euclid(content_width_px)
        } else {
            0.0
        };
        let next = (cur + speed * dt_mod).rem_euclid(content_width_px);
        self.scroll_offset_px = if next.is_finite() { next } else { 0.0 };
        let next_elapsed = self.elapsed_secs + dt_secs.min(10.0);
        if next_elapsed.is_finite() {
            self.elapsed_secs = next_elapsed;
        }
    }

    /// Advances marquee clock and computes a seamless wraparound `MarqueeFrame` via
    /// `macstage_core::feed::compute_marquee_frame` across any screen width `[640, 10000]`.
    pub fn advance_viewport(&mut self, dt_secs: f64, viewport_width_px: f64) -> MarqueeFrame {
        if !self.paused_on_hover && dt_secs.is_finite() && dt_secs > 0.0 {
            self.elapsed_secs += dt_secs.min(0.25);
        }
        let frame = self.frame_for_viewport(viewport_width_px);
        self.scroll_offset_px = frame.primary_offset;
        frame
    }

    /// Computes the current seamless marquee frame for `viewport_width_px`.
    pub fn frame_for_viewport(&self, viewport_width_px: f64) -> MarqueeFrame {
        let track_w = if self.content_width_px > 1.0 {
            self.content_width_px
        } else {
            MarqueeSegment::estimate_width_px(&self.ticker_text())
        };
        compute_marquee_frame(
            viewport_width_px,
            track_w,
            self.gap_px,
            self.elapsed_secs,
            self.speed_px_per_sec,
        )
    }

    /// Hit-tests a pointer click at `click_x` inside `[marquee_left_x, marquee_left_x + viewport_width_px]`
    /// against both primary and seamless wraparound marquee copies, returning the clicked stranger
    /// app's `entity_id` for immediate click-to-focus.
    pub fn hit_test_click(
        &self,
        click_x: f64,
        marquee_left_x: f64,
        viewport_width_px: f64,
    ) -> Option<String> {
        if self.items.is_empty()
            || !click_x.is_finite()
            || !marquee_left_x.is_finite()
            || !viewport_width_px.is_finite()
            || viewport_width_px <= 1.0
        {
            return None;
        }
        if click_x < marquee_left_x || click_x > marquee_left_x + viewport_width_px {
            return None;
        }
        let frame = self.frame_for_viewport(viewport_width_px);
        let copy_count = if frame.should_scroll {
            frame.repeat_count.max(2)
        } else {
            1
        };
        for copy_idx in 0..copy_count {
            let copy_origin = marquee_left_x
                + if copy_idx == 0 {
                    frame.primary_x
                } else if copy_idx == 1 {
                    frame.secondary_x
                } else {
                    frame.primary_x + (copy_idx as f64) * frame.cycle_width
                };
            let local_x = click_x - copy_origin;
            for seg in &self.items {
                if local_x >= seg.start_x && local_x <= seg.start_x + seg.width_px {
                    if let Some(ref eid) = seg.entity_id {
                        return Some(eid.clone());
                    }
                }
            }
        }
        None
    }
}

/// One rendered pill inside the `44pt` symmetric bottom ribbon rail.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BottomRailItem {
    pub entity_id: String,
    pub label: String,
    /// Optional matched universal quota badge (e.g. `"82%"`, `"64t/s"`).
    #[serde(default)]
    pub quota_badge: Option<String>,
    pub rect: Rect,
    pub is_visible_in_stage: bool,
    pub is_pinned: bool,
    pub is_frozen: bool,
    pub is_active: bool,
    pub is_streaming: bool,
}

/// Drag-to-reorder, double-click warm-gold pin, and bottom-left unified `[⊞ | 1 | 2 | 3]`
/// 4-state mode switcher state machine for the `44pt` bottom rail (always visible in BOTH
/// Spatial and Stage modes, backed directly by `macstage_core::layout::BottomRailPartition`!).
#[derive(Debug, Clone)]
pub struct BottomRailState {
    /// Latest Round 4 `BottomRailPartition` governing switcher & widened monotonic App track.
    pub partition: BottomRailPartition,
    /// Unified 4-state `[⊞ | 1 | 2 | 3]` mode switcher buttons anchored at bottom-left.
    pub mode_buttons: Vec<(UnifiedMode, Rect)>,
    /// Stage `1 | 2 | 3` subset of [`Self::mode_buttons`] for column inspection.
    pub column_buttons: Vec<(usize, Rect)>,
    pub items: Vec<BottomRailItem>,
    pub dragging_id: Option<String>,
    pub drag_origin_x: f64,
    pub drag_current_x: f64,
    pub drag_moved: bool,
    pub last_click_id: Option<String>,
    pub last_click_ms: u64,
}

impl Default for BottomRailState {
    fn default() -> Self {
        Self {
            partition: BottomRailPartition::compute(
                0.0,
                false,
                BottomRailPartition::DEFAULT_MAX_INLINE_DOCK_APPS,
                false,
                false,
            ),
            mode_buttons: Vec::new(),
            column_buttons: Vec::new(),
            items: Vec::new(),
            dragging_id: None,
            drag_origin_x: 0.0,
            drag_current_x: 0.0,
            drag_moved: false,
            last_click_id: None,
            last_click_ms: 0,
        }
    }
}

impl BottomRailState {
    pub const HEIGHT: f64 = StageLayout::RIBBON_SCROLL_BAR_HEIGHT;
    pub const DOUBLE_CLICK_MS: u64 = 380;
    pub const DRAG_THRESHOLD_PX: f64 = 6.0;

    /// Computes bottom-left unified `[⊞ | 1 | 2 | 3]` 4-state switcher rects and widened
    /// monotonic horizontal entity pill rects inside a `44pt` bottom rail client rect via
    /// `BottomRailPartition` (strictly contained & pairwise disjoint!).
    pub fn layout_pills(
        &mut self,
        rail_client: Rect,
        viewport: &RibbonViewport,
        labels: &std::collections::HashMap<String, String>,
        active_id: Option<&str>,
        streaming_ids: &std::collections::HashSet<String>,
    ) {
        self.mode_buttons.clear();
        self.column_buttons.clear();
        self.items.clear();
        let has_scroll_range = viewport.max_offset > 0;
        let has_return_front = viewport.offset > 0;
        let part = BottomRailPartition::compute_with_height(
            rail_client.width,
            rail_client.height,
            false,
            BottomRailPartition::DEFAULT_MAX_INLINE_DOCK_APPS,
            has_scroll_range,
            has_return_front,
        );
        self.partition = part;
        if rail_client.is_empty() {
            return;
        }

        // Offset `BottomRailPartition` rects by `rail_client` origin.
        let switcher_rect = Rect::new(
            rail_client.min_x() + part.switcher_rect.x,
            rail_client.min_y() + part.switcher_rect.y,
            part.switcher_rect.width,
            part.switcher_rect.height,
        );
        let app_track_rect = Rect::new(
            rail_client.min_x() + part.app_track_rect.x,
            rail_client.min_y() + part.app_track_rect.y,
            part.app_track_rect.width,
            part.app_track_rect.height,
        );

        // Unified 4-state `[⊞ | 1 | 2 | 3]` switcher strictly inside `switcher_rect`.
        let sw_parts = TopBarLayout::split_horizontal(switcher_rect, 4, 2.0);
        for (mode, r) in UnifiedMode::ALL.into_iter().zip(sw_parts.into_iter()) {
            self.mode_buttons.push((mode, r));
            if let UnifiedMode::Stage(cols) = mode {
                self.column_buttons.push((cols, r));
            }
        }

        if viewport.ordered_ids.is_empty() || app_track_rect.width < 24.0 {
            return;
        }
        let gap = 6.0;
        let pills_start_x = app_track_rect.min_x();
        let max_pills_right = app_track_rect.max_x();
        let max_pills_zone = app_track_rect.width;
        let pill_y = app_track_rect.min_y();
        let pill_h = app_track_rect.height.max(1.0);

        // Strict non-overflow width budget (`BUG-082`): fit all pills cleanly inside widened
        // `app_track_rect` at >= 56pt; otherwise slice a contiguous viewport window around active/visible
        // items so NO pill ever overflows `app_track_rect.max_x()`!
        let min_pill_w = 56.0_f64.min(max_pills_zone);
        let max_fit = (((max_pills_zone + gap) / (min_pill_w + gap)).floor() as usize).max(1);
        let n_total = viewport.ordered_ids.len();

        let visible_indices: Vec<usize> = if n_total <= max_fit {
            (0..n_total).collect()
        } else {
            let anchor_idx = active_id
                .and_then(|aid| viewport.ordered_ids.iter().position(|id| id == aid))
                .or_else(|| {
                    viewport
                        .visible_ids
                        .first()
                        .and_then(|vid| viewport.ordered_ids.iter().position(|id| id == vid))
                })
                .unwrap_or(0);
            let mut start = anchor_idx.saturating_sub(max_fit / 2);
            if start + max_fit > n_total {
                start = n_total.saturating_sub(max_fit);
            }
            (start..(start + max_fit).min(n_total)).collect()
        };

        let count = visible_indices.len();
        let avail_w = (max_pills_zone - gap * ((count.saturating_sub(1)) as f64)).max(0.0);
        let pill_w = if count == 0 {
            0.0
        } else {
            (avail_w / (count as f64)).floor().clamp(1.0, 184.0)
        };

        for (slot_i, orig_idx) in visible_indices.into_iter().enumerate() {
            let id = &viewport.ordered_ids[orig_idx];
            let x = pills_start_x + (slot_i as f64) * (pill_w + gap);
            let clamped_w = pill_w.min((max_pills_right - x).max(0.0));
            if clamped_w < 1.0 {
                break;
            }
            let is_pinned = orig_idx < viewport.pinned_count;
            let is_frozen = viewport.frozen_ids.iter().any(|f| f == id);
            let is_visible_in_stage = viewport.visible_ids.iter().any(|v| v == id);
            let label = labels.get(id).cloned().unwrap_or_else(|| id.clone());
            self.items.push(BottomRailItem {
                entity_id: id.clone(),
                label,
                quota_badge: None,
                rect: Rect::new(x, pill_y, clamped_w, pill_h),
                is_visible_in_stage,
                is_pinned,
                is_frozen,
                is_active: active_id == Some(id.as_str()),
                is_streaming: streaming_ids.contains(id),
            });
        }
    }

    pub fn hit_test_mode_button(&self, pt: Point) -> Option<UnifiedMode> {
        self.mode_buttons
            .iter()
            .find(|(_, r)| r.contains_point(pt))
            .map(|(mode, _)| *mode)
    }

    pub fn hit_test_column_button(&self, pt: Point) -> Option<usize> {
        self.column_buttons
            .iter()
            .find(|(_, r)| r.contains_point(pt))
            .map(|(cols, _)| *cols)
    }

    pub fn hit_test(&self, pt: Point) -> Option<&BottomRailItem> {
        self.items.iter().find(|it| it.rect.contains_point(pt))
    }

    /// Starts a potential click or drag gesture on mouse-down.
    pub fn on_pointer_down(&mut self, pt: Point) -> Option<String> {
        if self.hit_test_mode_button(pt).is_some() {
            self.dragging_id = None;
            self.drag_moved = false;
            return None;
        }
        let hit = self.hit_test(pt)?;
        let id = hit.entity_id.clone();
        self.dragging_id = Some(id.clone());
        self.drag_origin_x = pt.x;
        self.drag_current_x = pt.x;
        self.drag_moved = false;
        Some(id)
    }

    /// Tracks pointer drag movement.
    pub fn on_pointer_move(&mut self, pt: Point) -> bool {
        if self.dragging_id.is_none() {
            return false;
        }
        self.drag_current_x = pt.x;
        if (pt.x - self.drag_origin_x).abs() >= Self::DRAG_THRESHOLD_PX {
            self.drag_moved = true;
        }
        self.drag_moved
    }

    /// Finishes mouse-up: emits `SelectUnifiedMode([⊞|1|2|3])` on bottom-left switcher buttons,
    /// `ReorderRibbon` if dragged across slots, `TogglePinEntity` on double-click (warm-gold pin!),
    /// or `SelectEntity` on single click.
    pub fn on_pointer_up(&mut self, pt: Point, now_ms: u64) -> Option<ChromeAction> {
        let Some(from_id) = self.dragging_id.take() else {
            return self
                .hit_test_mode_button(pt)
                .map(ChromeAction::SelectUnifiedMode);
        };
        let was_drag = self.drag_moved;
        self.drag_moved = false;

        if was_drag && !self.items.is_empty() {
            // Find drop index by pill mid-X.
            let mut to_index = self.items.len().saturating_sub(1) as isize;
            for (idx, it) in self.items.iter().enumerate() {
                if pt.x < it.rect.mid_x() {
                    to_index = idx as isize;
                    break;
                }
            }
            self.last_click_id = None;
            return Some(ChromeAction::ReorderRibbon { from_id, to_index });
        }

        // Single click vs double click (warm-gold pin toggle).
        let is_double = self.last_click_id.as_deref() == Some(from_id.as_str())
            && now_ms.saturating_sub(self.last_click_ms) <= Self::DOUBLE_CLICK_MS;
        if is_double {
            self.last_click_id = None;
            self.last_click_ms = 0;
            Some(ChromeAction::TogglePinEntity(from_id))
        } else {
            self.last_click_id = Some(from_id.clone());
            self.last_click_ms = now_ms;
            Some(ChromeAction::SelectEntity(from_id))
        }
    }

    /// Applies a drag reorder cleanly through `macstage_core::ribbon::RibbonStrip::reorder`.
    pub fn apply_reorder(
        ordered_ids: &[String],
        pinned_ids: &[String],
        from_id: &str,
        to_index: isize,
    ) -> ReorderResult {
        RibbonStrip::reorder(ordered_ids, pinned_ids, from_id, to_index)
    }
}

/// Kind of entry stored in the 1-column clipboard shelf.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ShelfItemKind {
    Text,
    File,
    Image,
}

/// Single clipboard shelf item (pinned or transient history).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShelfItem {
    pub id: String,
    pub kind: ShelfItemKind,
    pub title: String,
    pub payload: String,
    pub is_pinned: bool,
    pub timestamp_label: String,
}

/// 1-column clipboard shelf model paired with Windows `WM_CLIPBOARDUPDATE`.
#[derive(Debug, Clone, Default)]
pub struct ClipboardShelf {
    items: VecDeque<ShelfItem>,
    next_seq: u64,
    last_sequence_number: u32,
    suppress_next_sequence: Option<u32>,
}

impl ClipboardShelf {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn items(&self) -> impl Iterator<Item = &ShelfItem> {
        self.items.iter()
    }

    pub fn len(&self) -> usize {
        self.items.len()
    }

    pub fn is_empty(&self) -> bool {
        self.items.is_empty()
    }

    /// Returns true if any active clipboard format name indicates concealed/password-manager data.
    pub fn is_concealed_format_list(format_names: &[String]) -> bool {
        format_names.iter().any(|name| {
            CONCEALED_CLIPBOARD_FORMATS
                .iter()
                .any(|&c| c.eq_ignore_ascii_case(name.trim()))
        })
    }

    /// Marks an internal write so Stage doesn't echo its own paste back into history.
    pub fn mark_internal_write(&mut self, seq_num: u32) {
        self.suppress_next_sequence = Some(seq_num);
        self.last_sequence_number = seq_num;
    }

    /// Records a newly observed clipboard text/file payload from `WM_CLIPBOARDUPDATE`.
    /// Deduplicates consecutive identical entries, skips concealed formats, and respects history cap.
    pub fn ingest_clipboard_update(
        &mut self,
        seq_num: u32,
        kind: ShelfItemKind,
        payload: String,
        format_names: &[String],
        timestamp_label: impl Into<String>,
    ) -> Option<String> {
        if seq_num != 0 && seq_num == self.last_sequence_number {
            return None;
        }
        self.last_sequence_number = seq_num;
        if self.suppress_next_sequence == Some(seq_num) {
            self.suppress_next_sequence = None;
            return None;
        }
        if Self::is_concealed_format_list(format_names) {
            return None;
        }
        let trimmed = payload.trim();
        if trimmed.is_empty() {
            return None;
        }
        // Promote existing identical entry to front rather than duplicating.
        if let Some(pos) = self
            .items
            .iter()
            .position(|it| it.kind == kind && it.payload == payload)
        {
            if let Some(existing) = self.items.remove(pos) {
                let id = existing.id.clone();
                self.items.push_front(existing);
                return Some(id);
            }
        }

        self.next_seq += 1;
        let id = format!("shelf-{}", self.next_seq);
        let first_line = trimmed.lines().next().unwrap_or(trimmed);
        let title = if first_line.chars().count() > 48 {
            let cut: String = first_line.chars().take(47).collect();
            format!("{}…", cut)
        } else {
            first_line.to_string()
        };

        self.items.push_front(ShelfItem {
            id: id.clone(),
            kind,
            title,
            payload,
            is_pinned: false,
            timestamp_label: timestamp_label.into(),
        });
        self.enforce_history_cap();
        Some(id)
    }

    pub fn toggle_pin(&mut self, id: &str) -> Option<bool> {
        let item = self.items.iter_mut().find(|it| it.id == id)?;
        item.is_pinned = !item.is_pinned;
        Some(item.is_pinned)
    }

    pub fn remove(&mut self, id: &str) -> bool {
        if let Some(pos) = self.items.iter().position(|it| it.id == id) {
            self.items.remove(pos);
            true
        } else {
            false
        }
    }

    pub fn clear_unpinned(&mut self) {
        self.items.retain(|it| it.is_pinned);
    }

    pub fn get(&self, id: &str) -> Option<&ShelfItem> {
        self.items.iter().find(|it| it.id == id)
    }

    fn enforce_history_cap(&mut self) {
        let mut unpinned = 0usize;
        self.items.retain(|it| {
            if it.is_pinned {
                true
            } else {
                unpinned += 1;
                unpinned <= MAX_SHELF_HISTORY
            }
        });
    }
}

/// Snapshot of state rendered by the Win32 chrome panels on each paint pass.
#[derive(Debug, Clone)]
pub struct ChromeRenderSnapshot {
    pub theme: ThemeTone,
    pub view_mode: ViewMode,
    pub columns: usize,
    /// Configurable toggle: show Universal Quota Strip in the center of the single `44pt` top bar (`true` by default).
    pub show_quota_strip: bool,
    /// Configurable toggle: show Universal Activity Marquee in the center of the single `44pt` top bar (`true` by default).
    pub show_activity_marquee: bool,
    pub quota_items: Vec<MarqueeSegment>,
    pub activity_items: Vec<MarqueeSegment>,
    pub marquee_text: String,
    pub marquee_offset_px: f64,
    pub marquee_items: Vec<MarqueeSegment>,
    pub marquee_elapsed_secs: f64,
    pub marquee_speed_px_per_sec: f64,
    pub marquee_content_width_px: f64,
    pub marquee_gap_px: f64,
    pub marquee_paused: bool,
    pub monitor_label: String,
    pub online_count: usize,
    pub backdrop_columns: Vec<BackdropColumnFrame>,
    pub gutter_dividers: Vec<Rect>,
    pub rail_mode_buttons: Vec<(UnifiedMode, Rect)>,
    pub rail_column_buttons: Vec<(usize, Rect)>,
    pub rail_items: Vec<BottomRailItem>,
    pub shelf_items: Vec<ShelfItem>,
    pub shelf_open: bool,
    pub notifications_open: bool,
    pub notification_dnd: bool,
    pub unread_notification_count: usize,
    pub notification_items: Vec<SystemNotificationItem>,
    pub active_notification_banner: Option<SystemNotificationItem>,
}

/// One diff-filtered Win32 chrome panel update emitted by [`ChromePanelSyncPlanner`] (`BUG-123`, `INV-067`).
///
/// Only panels whose visual/geometry/visibility/theme state actually changed appear in the plan
/// (`prev == next => 0 SetWindowPos / 0 ShowWindow / 0 DwmSetWindowAttribute`).
#[derive(Debug, Clone, PartialEq)]
pub struct ChromePanelCommand {
    pub kind: ChromePanelKind,
    pub diff: PanelDiff,
    pub state: PanelVisualState,
    /// When `true`, emit `SWP_NOZORDER` so chrome sync never clobbers `StageTiler`'s atomic
    /// backdrop Z-order anchor (`INV-066`, `INV-073`).
    pub preserve_z_order: bool,
    pub rounded_corners: bool,
    pub is_dark: bool,
}

/// Pure, cross-platform zero-flicker Win32 chrome panel sync planner combining
/// `PanelFrameDiffCache`, generation-guarded `PanelFadeGuard`, and `MonotonicBackdropPolicy`
/// (`BUG-119`, `BUG-123`, `INV-066`, `INV-067`).
#[derive(Debug, Clone, Default)]
pub struct ChromePanelSyncPlanner {
    pub diff_cache: PanelFrameDiffCache,
    fade_guards: HashMap<ChromePanelKind, PanelFadeGuard>,
    pub last_backdrop_policy_action: Option<BackdropTransitionAction>,
    pub total_skipped_panels: u64,
    pub total_emitted_commands: u64,
}

impl ChromePanelSyncPlanner {
    pub fn new() -> Self {
        Self {
            diff_cache: PanelFrameDiffCache::new(),
            fade_guards: HashMap::new(),
            last_backdrop_policy_action: None,
            total_skipped_panels: 0,
            total_emitted_commands: 0,
        }
    }

    pub const fn panel_key(kind: ChromePanelKind) -> &'static str {
        match kind {
            ChromePanelKind::Backdrop => "backdrop",
            ChromePanelKind::TopBar => "top_bar",
            ChromePanelKind::BottomRail => "bottom_rail",
            ChromePanelKind::RightShelf => "right_shelf",
            ChromePanelKind::SpatialWall => "spatial_wall",
            ChromePanelKind::NotificationPopover => "notification_popover",
        }
    }

    /// Starts a generation-guarded fade-out for `kind` (`BUG-123`, `INV-067`).
    pub fn begin_fade_out(&mut self, kind: ChromePanelKind) -> u64 {
        self.fade_guards.entry(kind).or_default().begin_fade_out()
    }

    /// Marks `kind` as shown, advancing `show_gen` and invalidating every older fade-out token.
    pub fn begin_show(&mut self, kind: ChromePanelKind) -> u64 {
        self.fade_guards.entry(kind).or_default().begin_show()
    }

    /// Authorizes hiding `kind` ONLY when `fade_gen >= show_gen` and no newer show occurred (`INV-067`).
    pub fn commit_fade_out(&mut self, kind: ChromePanelKind, fade_gen: u64) -> bool {
        self.fade_guards
            .entry(kind)
            .or_default()
            .commit_fade_out(fade_gen)
    }

    pub fn fade_guard(&self, kind: ChromePanelKind) -> PanelFadeGuard {
        self.fade_guards.get(&kind).copied().unwrap_or_default()
    }

    /// Plans the exact minimal set of Win32 panel mutations for a perimeter chrome sync.
    ///
    /// Guarantees (`INV-066`, `INV-067`, `INV-059`):
    /// - When `prev == next` for a panel, emits **0** commands (`total_skipped_panels` increments).
    /// - Top bar (`44pt`) and Bottom rail (`44pt`) remain `is_visible = true` in BOTH Spatial and Stage modes.
    /// - Backdrop NEVER hoists ahead of tiled targets (`preserve_z_order = true` when anchored by `StageTiler`).
    #[allow(clippy::too_many_arguments)]
    pub fn plan_perimeter_sync(
        &mut self,
        work_area: Rect,
        layout: &StageLayout,
        stage_active: bool,
        has_tiled_anchor: bool,
        shelf_open: bool,
        is_dark: bool,
        notification_rect: Option<Rect>,
    ) -> Vec<ChromePanelCommand> {
        let bg_tag = if is_dark { 1u64 } else { 2u64 };

        // Consult MonotonicBackdropPolicy so chrome sync never hoists backdrop ahead of targets.
        let bd_action = MonotonicBackdropPolicy::decide(&BackdropTransitionContext {
            stage_active,
            has_surviving_targets: has_tiled_anchor,
            has_pending_adopted_targets: false,
            targets_raised: has_tiled_anchor,
            lowest_visible_anchor_wid: has_tiled_anchor.then_some(1),
            current_anchor_wid: has_tiled_anchor.then_some(1),
            backdrop_currently_visible: stage_active,
            backdrop_above_any_target: false,
            has_foreign_above_backdrop: false,
        });
        self.last_backdrop_policy_action = Some(bd_action);

        let sp_rect = spatial_window_rect(work_area, layout);
        let shelf_visible = stage_active && shelf_open && layout.shows_right_drawer;
        let notif_visible = notification_rect.is_some();
        let notif_frame = notification_rect.unwrap_or(Rect::ZERO);

        // Panel level encoding: -1 = HWND_BOTTOM / below tiled, 0 = HWND_NOTOPMOST, 1 = HWND_TOPMOST.
        let desired: [(ChromePanelKind, PanelVisualState, bool, bool); 6] = [
            (
                ChromePanelKind::Backdrop,
                PanelVisualState {
                    frame: work_area,
                    level: -1,
                    alpha: 238.0 / 255.0,
                    ignores_mouse_events: false,
                    is_visible: stage_active,
                    background_tag: bg_tag,
                },
                // When StageTiler holds a tiled anchor, preserve its atomic Z-order (`SWP_NOZORDER`)!
                stage_active && has_tiled_anchor,
                false,
            ),
            (
                ChromePanelKind::TopBar,
                PanelVisualState {
                    frame: layout.top_bar,
                    level: 1,
                    alpha: 246.0 / 255.0,
                    ignores_mouse_events: false,
                    is_visible: top_bar_visible_in_mode(if stage_active {
                        ViewMode::Stage
                    } else {
                        ViewMode::Spatial
                    }),
                    background_tag: bg_tag,
                },
                false,
                false,
            ),
            (
                ChromePanelKind::BottomRail,
                PanelVisualState {
                    frame: layout.ribbon_scroll_bar,
                    level: 1,
                    alpha: 246.0 / 255.0,
                    ignores_mouse_events: false,
                    is_visible: bottom_rail_visible_in_mode(if stage_active {
                        ViewMode::Stage
                    } else {
                        ViewMode::Spatial
                    }),
                    background_tag: bg_tag,
                },
                false,
                false,
            ),
            (
                ChromePanelKind::RightShelf,
                PanelVisualState {
                    frame: layout.right_drawer,
                    level: 1,
                    alpha: 246.0 / 255.0,
                    ignores_mouse_events: false,
                    is_visible: shelf_visible,
                    background_tag: bg_tag,
                },
                false,
                false,
            ),
            (
                ChromePanelKind::SpatialWall,
                PanelVisualState {
                    frame: sp_rect,
                    level: 0,
                    alpha: 1.0,
                    ignores_mouse_events: false,
                    is_visible: !stage_active,
                    background_tag: bg_tag,
                },
                false,
                true,
            ),
            (
                ChromePanelKind::NotificationPopover,
                PanelVisualState {
                    frame: notif_frame,
                    level: 1,
                    alpha: 246.0 / 255.0,
                    ignores_mouse_events: false,
                    is_visible: notif_visible,
                    background_tag: bg_tag,
                },
                false,
                true,
            ),
        ];

        let mut out = Vec::new();
        for (kind, state, preserve_z_order, rounded_corners) in desired {
            let key = Self::panel_key(kind);
            let diff = self.diff_cache.diff_and_commit(key, state);
            if !diff.needs_update() {
                self.total_skipped_panels = self.total_skipped_panels.saturating_add(1);
                continue;
            }
            if state.is_visible {
                let _ = self.begin_show(kind);
            } else {
                let token = self.begin_fade_out(kind);
                let _ = self.commit_fade_out(kind, token);
            }
            self.total_emitted_commands = self.total_emitted_commands.saturating_add(1);
            out.push(ChromePanelCommand {
                kind,
                diff,
                state: state.sanitized(),
                preserve_z_order,
                rounded_corners,
                is_dark,
            });
        }
        out
    }

    pub fn reset(&mut self) {
        self.diff_cache.clear();
        // Reset each fade guard in place WITHOUT clearing the map so `next_seq` never rewinds
        // and stale fade callbacks cannot ABA-collide with post-reset panels (`BUG-123`, `INV-067`).
        for guard in self.fade_guards.values_mut() {
            guard.reset();
        }
        self.last_backdrop_policy_action = None;
    }
}

// ============================================================================
// Native Win32 Implementation (Non-Activating Panels, Tray, Hotkeys, GDI+)
// ============================================================================

#[cfg(windows)]
pub mod win32 {
    use std::ffi::OsStr;
    use std::mem::{size_of, zeroed};
    use std::os::windows::ffi::OsStrExt;
    use std::ptr::{null, null_mut};
    use std::sync::{Mutex, OnceLock};

    use macstage_core::feed::compute_marquee_frame;
    use macstage_core::layout::StageLayout;
    use macstage_core::model::{Point, Rect};
    use windows_sys::Win32::Foundation::{HWND, LPARAM, LRESULT, RECT, SIZE, WPARAM};
    use windows_sys::Win32::Graphics::Dwm::{
        DwmSetWindowAttribute, DWMWA_USE_IMMERSIVE_DARK_MODE, DWMWA_WINDOW_CORNER_PREFERENCE,
    };
    use windows_sys::Win32::Graphics::Gdi::{
        BeginPaint, BitBlt, CreateCompatibleBitmap, CreateCompatibleDC, CreateFontW, CreatePen,
        CreateSolidBrush, DeleteDC, DeleteObject, DrawTextW, EndPaint, FillRect,
        GetTextExtentPoint32W, IntersectClipRect, InvalidateRect, RestoreDC, RoundRect, SaveDC,
        SelectObject, SetBkMode, SetTextColor, CLEARTYPE_QUALITY, CLIP_DEFAULT_PRECIS,
        DEFAULT_CHARSET, DEFAULT_PITCH, DT_CENTER, DT_END_ELLIPSIS, DT_LEFT, DT_SINGLELINE,
        DT_VCENTER, FF_SWISS, FW_MEDIUM, FW_SEMIBOLD, HDC, OUT_DEFAULT_PRECIS, PAINTSTRUCT,
        PS_SOLID, SRCCOPY, TRANSPARENT,
    };
    use windows_sys::Win32::Graphics::GdiPlus::{
        GdipCreateFromHDC, GdipCreateSolidFill, GdipDeleteBrush, GdipDeleteGraphics,
        GdipFillRectangle, GdipSetSmoothingMode, GdiplusShutdown, GdiplusStartup,
        GdiplusStartupInput, GpBrush, GpGraphics, GpSolidFill, SmoothingModeAntiAlias,
    };
    use windows_sys::Win32::System::DataExchange::{
        AddClipboardFormatListener, CloseClipboard, EmptyClipboard, EnumClipboardFormats,
        GetClipboardData, GetClipboardFormatNameW, GetClipboardSequenceNumber,
        IsClipboardFormatAvailable, OpenClipboard, RemoveClipboardFormatListener, SetClipboardData,
    };
    use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows_sys::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
    use windows_sys::Win32::System::Ole::CF_UNICODETEXT;
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
        RegisterHotKey, SendInput, UnregisterHotKey, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT,
        KEYEVENTF_KEYUP, MOD_ALT, MOD_CONTROL, MOD_NOREPEAT, VK_CONTROL,
    };
    use windows_sys::Win32::UI::Shell::{
        Shell_NotifyIconW, NIF_ICON, NIF_MESSAGE, NIF_TIP, NIM_ADD, NIM_DELETE, NOTIFYICONDATAW,
    };
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        AppendMenuW, BeginDeferWindowPos, CreatePopupMenu, CreateWindowExW, DefWindowProcW,
        DeferWindowPos, DestroyMenu, DestroyWindow, DispatchMessageW, EndDeferWindowPos,
        GetClientRect, GetCursorPos, GetMessageW, LoadCursorW, LoadIconW, PostMessageW,
        PostQuitMessage, RegisterClassExW, SetForegroundWindow, SetLayeredWindowAttributes,
        SetTimer, SetWindowPos, ShowWindow, TrackPopupMenu, TranslateMessage, CREATESTRUCTW,
        CW_USEDEFAULT, GWL_USERDATA, HWND_BOTTOM, HWND_NOTOPMOST, HWND_TOPMOST, IDC_ARROW,
        IDI_APPLICATION, LWA_ALPHA, MA_NOACTIVATE, MF_SEPARATOR, MF_STRING, MSG, SWP_HIDEWINDOW,
        SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SWP_NOZORDER, SWP_SHOWWINDOW, SW_HIDE,
        TPM_BOTTOMALIGN, TPM_LEFTALIGN, WM_APP, WM_CLIPBOARDUPDATE, WM_CLOSE, WM_COMMAND,
        WM_CREATE, WM_DESTROY, WM_ERASEBKGND, WM_HOTKEY, WM_LBUTTONDBLCLK, WM_LBUTTONDOWN,
        WM_LBUTTONUP, WM_MOUSEACTIVATE, WM_MOUSEMOVE, WM_PAINT, WM_QUERYENDSESSION, WM_RBUTTONUP,
        WM_TIMER, WNDCLASSEXW, WS_CLIPCHILDREN, WS_CLIPSIBLINGS, WS_EX_APPWINDOW, WS_EX_LAYERED,
        WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_OVERLAPPEDWINDOW, WS_POPUP,
    };

    use super::{
        ChromeAction, ChromePanelCommand, ChromePanelKind, ChromePanelSyncPlanner,
        ChromeRenderSnapshot, HotkeyId, UnifiedMode, NON_ACTIVATING_PANEL_EX_STYLE,
    };
    use crate::ui::theme::WinPalette;

    pub const WM_STAGE_TRAY: u32 = WM_APP + 42;
    pub const TIMER_MARQUEE_ID: usize = 1;
    pub const TIMER_POLL_ID: usize = 2;
    pub const TIMER_SMOKE_EXIT_ID: usize = 3;

    const MENU_SPATIAL: usize = 2001;
    const MENU_COL1: usize = 2002;
    const MENU_COL2: usize = 2003;
    const MENU_COL3: usize = 2004;
    const MENU_THEME: usize = 2005;
    const MENU_SHELF: usize = 2006;
    const MENU_RESTORE: usize = 2007;
    const MENU_QUIT: usize = 2008;
    const MENU_TOGGLE_QUOTA: usize = 2009;
    const MENU_TOGGLE_MARQUEE: usize = 2010;
    const MENU_RESET_ALL_CAPS: usize = 2011;
    const MENU_TOGGLE_NOTIF_CENTER: usize = 2012;
    const MENU_TOGGLE_NOTIF_DND: usize = 2013;
    const MENU_CLEAR_NOTIFS: usize = 2014;
    const MENU_PILL_PIN: usize = 2101;
    const MENU_PILL_RETURN: usize = 2102;
    const MENU_PILL_RESET_CAP: usize = 2103;
    const MENU_PILL_QUIT: usize = 2104;

    static RENDER_STATE: OnceLock<Mutex<ChromeRenderSnapshot>> = OnceLock::new();
    static PENDING_ACTIONS: OnceLock<Mutex<Vec<ChromeAction>>> = OnceLock::new();
    static TOP_BAR_HIT_CHIPS: OnceLock<Mutex<Vec<(Rect, ChromeAction)>>> = OnceLock::new();
    static NOTIF_HIT_CHIPS: OnceLock<Mutex<Vec<(Rect, ChromeAction)>>> = OnceLock::new();
    static CONTEXT_MENU_ENTITY: OnceLock<Mutex<Option<String>>> = OnceLock::new();

    fn set_context_menu_entity(entity_id: Option<String>) {
        let cell = CONTEXT_MENU_ENTITY.get_or_init(|| Mutex::new(None));
        if let Ok(mut guard) = cell.lock() {
            *guard = entity_id;
        }
    }

    fn take_context_menu_entity() -> Option<String> {
        let cell = CONTEXT_MENU_ENTITY.get()?;
        cell.lock().ok()?.clone()
    }

    fn update_top_bar_hit_chips(chips: Vec<(Rect, ChromeAction)>) {
        let cell = TOP_BAR_HIT_CHIPS.get_or_init(|| Mutex::new(Vec::new()));
        if let Ok(mut guard) = cell.lock() {
            *guard = chips;
        }
    }

    fn hit_test_top_bar_action(pt: Point) -> Option<ChromeAction> {
        let cell = TOP_BAR_HIT_CHIPS.get()?;
        let guard = cell.lock().ok()?;
        guard
            .iter()
            .find(|(r, _)| r.contains_point(pt))
            .map(|(_, act)| act.clone())
    }

    fn update_notif_hit_chips(chips: Vec<(Rect, ChromeAction)>) {
        let cell = NOTIF_HIT_CHIPS.get_or_init(|| Mutex::new(Vec::new()));
        if let Ok(mut guard) = cell.lock() {
            *guard = chips;
        }
    }

    fn hit_test_notif_action(pt: Point) -> Option<ChromeAction> {
        let cell = NOTIF_HIT_CHIPS.get()?;
        let guard = cell.lock().ok()?;
        guard
            .iter()
            .find(|(r, _)| r.contains_point(pt))
            .map(|(_, act)| act.clone())
    }

    pub fn update_render_snapshot(snapshot: ChromeRenderSnapshot) {
        let cell = RENDER_STATE.get_or_init(|| Mutex::new(snapshot.clone()));
        if let Ok(mut guard) = cell.lock() {
            *guard = snapshot;
        }
    }

    pub fn drain_pending_actions() -> Vec<ChromeAction> {
        let cell = PENDING_ACTIONS.get_or_init(|| Mutex::new(Vec::new()));
        if let Ok(mut guard) = cell.lock() {
            std::mem::take(&mut *guard)
        } else {
            Vec::new()
        }
    }

    fn push_action(action: ChromeAction) {
        let cell = PENDING_ACTIONS.get_or_init(|| Mutex::new(Vec::new()));
        if let Ok(mut guard) = cell.lock() {
            guard.push(action);
        }
    }

    pub fn to_wide(s: &str) -> Vec<u16> {
        OsStr::new(s).encode_wide().chain(Some(0)).collect()
    }

    /// RAII guard for GDI+ subsystem initialization (`GdiplusStartup` / `GdiplusShutdown`).
    pub struct GdiPlusGuard {
        token: usize,
    }

    impl GdiPlusGuard {
        pub fn init() -> Option<Self> {
            let mut token: usize = 0;
            let input = GdiplusStartupInput {
                GdiplusVersion: 1,
                DebugEventCallback: 0,
                SuppressBackgroundThread: 0,
                SuppressExternalCodecs: 0,
            };
            let status = unsafe { GdiplusStartup(&mut token, &input, null_mut()) };
            if status == 0 && token != 0 {
                Some(Self { token })
            } else {
                None
            }
        }
    }

    impl Drop for GdiPlusGuard {
        fn drop(&mut self) {
            if self.token != 0 {
                unsafe {
                    GdiplusShutdown(self.token);
                }
            }
        }
    }

    /// Native Win32 Chrome Window Host owning Backdrop, TopBar, BottomRail, Shelf, Spatial Wall,
    /// System Tray icon, Global Hotkeys, and Clipboard listener.
    pub struct Win32ChromeHost {
        _gdiplus: Option<GdiPlusGuard>,
        pub backdrop_hwnd: HWND,
        pub top_bar_hwnd: HWND,
        pub bottom_rail_hwnd: HWND,
        pub shelf_hwnd: HWND,
        pub spatial_hwnd: HWND,
        pub notification_hwnd: HWND,
        tray_added: bool,
        clipboard_listening: bool,
        hotkeys_registered: Vec<HotkeyId>,
        /// Zero-flicker diff cache + generation fade guard eliminating redundant `SetWindowPos` (`INV-067`).
        sync_planner: Mutex<ChromePanelSyncPlanner>,
    }

    impl Win32ChromeHost {
        pub fn create(initial_layout: &StageLayout, initial_snapshot: ChromeRenderSnapshot) -> Option<Self> {
            update_render_snapshot(initial_snapshot);
            let gdiplus = GdiPlusGuard::init();
            let hinstance = unsafe { GetModuleHandleW(null()) };

            for kind in [
                ChromePanelKind::Backdrop,
                ChromePanelKind::TopBar,
                ChromePanelKind::BottomRail,
                ChromePanelKind::RightShelf,
                ChromePanelKind::SpatialWall,
                ChromePanelKind::NotificationPopover,
            ] {
                register_panel_class(hinstance, kind);
            }

            let backdrop_hwnd = create_panel(
                hinstance,
                ChromePanelKind::Backdrop,
                "Stage Backdrop",
                WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_LAYERED,
                WS_POPUP | WS_CLIPSIBLINGS,
                initial_layout.stage_slot,
            );
            if !backdrop_hwnd.is_null() {
                unsafe {
                    SetLayeredWindowAttributes(backdrop_hwnd, 0, 238, LWA_ALPHA);
                }
            }

            let panel_ex = NON_ACTIVATING_PANEL_EX_STYLE | WS_EX_LAYERED;
            let top_bar_hwnd = create_panel(
                hinstance,
                ChromePanelKind::TopBar,
                "Stage Ambient Bar",
                panel_ex,
                WS_POPUP | WS_CLIPSIBLINGS | WS_CLIPCHILDREN,
                initial_layout.top_bar,
            );
            let bottom_rail_hwnd = create_panel(
                hinstance,
                ChromePanelKind::BottomRail,
                "Stage Ribbon Rail",
                panel_ex,
                WS_POPUP | WS_CLIPSIBLINGS | WS_CLIPCHILDREN,
                initial_layout.ribbon_scroll_bar,
            );
            let shelf_hwnd = create_panel(
                hinstance,
                ChromePanelKind::RightShelf,
                "Stage Clipboard Shelf",
                panel_ex,
                WS_POPUP | WS_CLIPSIBLINGS | WS_CLIPCHILDREN,
                initial_layout.right_drawer,
            );
            let spatial_hwnd = create_panel(
                hinstance,
                ChromePanelKind::SpatialWall,
                "Stage — Spatial Card Wall",
                WS_EX_APPWINDOW,
                WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN,
                Rect::new(
                    CW_USEDEFAULT as f64,
                    CW_USEDEFAULT as f64,
                    1280.0,
                    820.0,
                ),
            );

            let notification_hwnd = create_panel(
                hinstance,
                ChromePanelKind::NotificationPopover,
                "Stage Notifications",
                panel_ex,
                WS_POPUP | WS_CLIPSIBLINGS | WS_CLIPCHILDREN,
                Rect::new(0.0, 48.0, 360.0, 220.0),
            );

            for hwnd in [top_bar_hwnd, bottom_rail_hwnd, shelf_hwnd, notification_hwnd] {
                if !hwnd.is_null() {
                    unsafe {
                        SetLayeredWindowAttributes(hwnd, 0, 246, LWA_ALPHA);
                        // Zero-edge-gap flush perimeter panels (`DWMWCP_DONOTROUND = 1`), rounded popover.
                        apply_dwm_chrome_style(hwnd, true, hwnd == notification_hwnd);
                    }
                }
            }
            if !spatial_hwnd.is_null() {
                unsafe {
                    apply_dwm_chrome_style(spatial_hwnd, true, true);
                }
            }

            let mut host = Self {
                _gdiplus: gdiplus,
                backdrop_hwnd,
                top_bar_hwnd,
                bottom_rail_hwnd,
                shelf_hwnd,
                spatial_hwnd,
                notification_hwnd,
                tray_added: false,
                clipboard_listening: false,
                hotkeys_registered: Vec::new(),
                sync_planner: Mutex::new(ChromePanelSyncPlanner::new()),
            };
            host.install_tray_icon();
            host.register_hotkeys();
            host.start_clipboard_listener();
            if !host.top_bar_hwnd.is_null() {
                unsafe {
                    // 60fps smooth double-buffered GDI+ marquee pulse (~16ms) + 1s poll timer.
                    SetTimer(host.top_bar_hwnd, TIMER_MARQUEE_ID, 16, None);
                    SetTimer(host.top_bar_hwnd, TIMER_POLL_ID, 1000, None);
                }
            }
            Some(host)
        }

        /// Schedules a deterministic smoke-test auto-exit timer (`--smoke-exit-ms`).
        pub fn schedule_smoke_exit(&self, duration_ms: u32) {
            if !self.top_bar_hwnd.is_null() {
                unsafe {
                    SetTimer(
                        self.top_bar_hwnd,
                        TIMER_SMOKE_EXIT_ID,
                        duration_ms.max(100),
                        None,
                    );
                }
            }
        }

        /// Requests an immediate redraw of the TopBar for 60fps marquee frames.
        pub fn invalidate_top_bar(&self) {
            if !self.top_bar_hwnd.is_null() {
                unsafe {
                    InvalidateRect(self.top_bar_hwnd, null(), 0);
                }
            }
        }

        fn install_tray_icon(&mut self) {
            if self.top_bar_hwnd.is_null() {
                return;
            }
            let mut nid: NOTIFYICONDATAW = unsafe { zeroed() };
            nid.cbSize = size_of::<NOTIFYICONDATAW>() as u32;
            nid.hWnd = self.top_bar_hwnd;
            nid.uID = 1;
            nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
            nid.uCallbackMessage = WM_STAGE_TRAY;
            nid.hIcon = unsafe { LoadIconW(null_mut(), IDI_APPLICATION) };
            let tip = to_wide("Stage — Desktop Stage & Spatial Wall");
            let n = tip.len().min(nid.szTip.len());
            nid.szTip[..n].copy_from_slice(&tip[..n]);
            unsafe {
                if Shell_NotifyIconW(NIM_ADD, &nid) != 0 {
                    self.tray_added = true;
                }
            }
        }

        fn register_hotkeys(&mut self) {
            if self.top_bar_hwnd.is_null() {
                return;
            }
            let mods = MOD_CONTROL | MOD_ALT | MOD_NOREPEAT;
            for &hk in HotkeyId::ALL {
                let ok = unsafe {
                    RegisterHotKey(self.top_bar_hwnd, hk as i32, mods, hk.virtual_key())
                };
                if ok != 0 {
                    self.hotkeys_registered.push(hk);
                }
            }
        }

        fn start_clipboard_listener(&mut self) {
            if self.top_bar_hwnd.is_null() {
                return;
            }
            unsafe {
                if AddClipboardFormatListener(self.top_bar_hwnd) != 0 {
                    self.clipboard_listening = true;
                }
            }
        }

        fn hwnd_for_panel(&self, kind: ChromePanelKind) -> HWND {
            match kind {
                ChromePanelKind::Backdrop => self.backdrop_hwnd,
                ChromePanelKind::TopBar => self.top_bar_hwnd,
                ChromePanelKind::BottomRail => self.bottom_rail_hwnd,
                ChromePanelKind::RightShelf => self.shelf_hwnd,
                ChromePanelKind::SpatialWall => self.spatial_hwnd,
                ChromePanelKind::NotificationPopover => self.notification_hwnd,
            }
        }

        /// Positions all changed perimeter chrome panels in ONE atomic `BeginDeferWindowPos` batch,
        /// gated by `PanelFrameDiffCache` + `MonotonicBackdropPolicy` so steady-state frames emit
        /// **0** redundant `SetWindowPos` / `ShowWindow` / `DwmSetWindowAttribute` calls (`INV-066`, `INV-067`)!
        pub fn sync_perimeter_layout(
            &self,
            work_area: Rect,
            layout: &StageLayout,
            stage_active: bool,
            has_tiled_anchor: bool,
            shelf_open: bool,
            is_dark: bool,
        ) {
            let notif_rect = if self.notification_hwnd.is_null() {
                None
            } else {
                let notif_state = RENDER_STATE.get().and_then(|c| {
                    c.lock().ok().map(|s| {
                        (
                            s.notifications_open,
                            s.notification_items.clone(),
                            s.active_notification_banner.is_some(),
                        )
                    })
                });
                match notif_state {
                    Some((true, items, _)) => Some(
                        super::NotificationPopoverLayout::compute_popover(
                            work_area,
                            layout.top_bar,
                            &items,
                        )
                        .panel_rect,
                    ),
                    Some((false, _, true)) => {
                        Some(super::NotificationPopoverLayout::compute_banner(
                            work_area,
                            layout.top_bar,
                        ))
                    }
                    _ => None,
                }
            };

            let commands: Vec<ChromePanelCommand> = match self.sync_planner.lock() {
                Ok(mut planner) => planner.plan_perimeter_sync(
                    work_area,
                    layout,
                    stage_active,
                    has_tiled_anchor,
                    shelf_open,
                    is_dark,
                    notif_rect,
                ),
                Err(_) => Vec::new(),
            };

            unsafe {
                // Batch all changed window geometry/Z-level/visibility transitions in ONE HDWP commit!
                let pos_cmds: Vec<(HWND, &ChromePanelCommand)> = commands
                    .iter()
                    .filter(|c| c.diff.needs_window_pos())
                    .filter_map(|c| {
                        let hwnd = self.hwnd_for_panel(c.kind);
                        (!hwnd.is_null()).then_some((hwnd, c))
                    })
                    .collect();

                if !pos_cmds.is_empty() {
                    apply_chrome_panel_batch(&pos_cmds);
                }

                // Only update DWM theme attributes when `background_changed` (or initial reveal),
                // and repaint changed panels cleanly.
                for cmd in &commands {
                    let hwnd = self.hwnd_for_panel(cmd.kind);
                    if hwnd.is_null() {
                        continue;
                    }
                    if cmd.kind != ChromePanelKind::Backdrop && cmd.diff.background_changed {
                        apply_dwm_chrome_style(hwnd, cmd.is_dark, cmd.rounded_corners);
                    }
                    if cmd.state.is_visible {
                        InvalidateRect(hwnd, null(), 0);
                    }
                }
                // Keep active visible chrome repainted for dynamic pill/badge/active-ring updates.
                for hwnd in [
                    self.top_bar_hwnd,
                    self.bottom_rail_hwnd,
                    if stage_active {
                        self.backdrop_hwnd
                    } else {
                        self.spatial_hwnd
                    },
                ] {
                    if !hwnd.is_null() {
                        InvalidateRect(hwnd, null(), 0);
                    }
                }
            }
        }

        /// Runs the native Win32 message loop, calling `on_tick` on each timer/action pulse.
        /// Return `false` from `on_tick` to terminate the message loop cleanly.
        pub fn run_event_loop<F>(&self, mut on_tick: F)
        where
            F: FnMut(&[ChromeAction], bool) -> bool,
        {
            let mut msg: MSG = unsafe { zeroed() };
            unsafe {
                while GetMessageW(&mut msg, null_mut(), 0, 0) > 0 {
                    let is_clipboard = msg.message == WM_CLIPBOARDUPDATE;
                    let is_marquee_tick =
                        msg.message == WM_TIMER && msg.wParam == TIMER_MARQUEE_ID;
                    let is_smoke_exit =
                        msg.message == WM_TIMER && msg.wParam == TIMER_SMOKE_EXIT_ID;
                    TranslateMessage(&msg);
                    DispatchMessageW(&msg);
                    if is_smoke_exit {
                        PostQuitMessage(0);
                        break;
                    }
                    let actions = drain_pending_actions();
                    if !actions.is_empty() || is_clipboard || msg.message == WM_TIMER {
                        if !on_tick(&actions, is_clipboard) {
                            PostQuitMessage(0);
                            break;
                        }
                        if is_marquee_tick {
                            self.invalidate_top_bar();
                        }
                    }
                }
            }
        }
    }

    impl Drop for Win32ChromeHost {
        fn drop(&mut self) {
            unsafe {
                if self.clipboard_listening && !self.top_bar_hwnd.is_null() {
                    RemoveClipboardFormatListener(self.top_bar_hwnd);
                }
                for hk in self.hotkeys_registered.drain(..) {
                    if !self.top_bar_hwnd.is_null() {
                        UnregisterHotKey(self.top_bar_hwnd, hk as i32);
                    }
                }
                if self.tray_added && !self.top_bar_hwnd.is_null() {
                    let mut nid: NOTIFYICONDATAW = zeroed();
                    nid.cbSize = size_of::<NOTIFYICONDATAW>() as u32;
                    nid.hWnd = self.top_bar_hwnd;
                    nid.uID = 1;
                    Shell_NotifyIconW(NIM_DELETE, &nid);
                }
                for hwnd in [
                    self.backdrop_hwnd,
                    self.top_bar_hwnd,
                    self.bottom_rail_hwnd,
                    self.shelf_hwnd,
                    self.spatial_hwnd,
                    self.notification_hwnd,
                ] {
                    if !hwnd.is_null() {
                        DestroyWindow(hwnd);
                    }
                }
            }
        }
    }

    /// Reads current Windows clipboard text + format names for `ClipboardShelf::ingest_clipboard_update`.
    pub fn read_system_clipboard_text() -> Option<(u32, String, Vec<String>)> {
        unsafe {
            let seq = GetClipboardSequenceNumber();
            if OpenClipboard(null_mut()) == 0 {
                return None;
            }
            let mut formats = Vec::new();
            let mut fmt = EnumClipboardFormats(0);
            while fmt != 0 {
                let mut buf = [0u16; 128];
                let len = GetClipboardFormatNameW(fmt, buf.as_mut_ptr(), buf.len() as i32);
                if len > 0 {
                    formats.push(String::from_utf16_lossy(&buf[..len as usize]));
                }
                fmt = EnumClipboardFormats(fmt);
            }

            let mut text = String::new();
            if IsClipboardFormatAvailable(CF_UNICODETEXT as u32) != 0 {
                let handle = GetClipboardData(CF_UNICODETEXT as u32);
                if !handle.is_null() {
                    let ptr = GlobalLock(handle) as *const u16;
                    if !ptr.is_null() {
                        let mut len = 0usize;
                        while *ptr.add(len) != 0 && len < 65_536 {
                            len += 1;
                        }
                        text = String::from_utf16_lossy(std::slice::from_raw_parts(ptr, len));
                        GlobalUnlock(handle);
                    }
                }
            }
            CloseClipboard();
            Some((seq, text, formats))
        }
    }

    /// Returns the revision to suppress a shelf echo, independently of key dispatch.
    pub fn write_clipboard_and_paste(
        owner: HWND, text: &str, target: u64, still_current: impl Fn() -> bool,
    ) -> Option<(u32, bool)> {
        use windows_sys::Win32::Foundation::GlobalFree;
        use windows_sys::Win32::UI::WindowsAndMessaging::GetForegroundWindow;
        if owner.is_null() || text.is_empty() || text.contains('\0') || target == 0 {
            return None;
        }
        let wide = to_wide(text);
        let bytes = wide.len().checked_mul(size_of::<u16>())?;
        unsafe {
            if GetForegroundWindow() as usize as u64 != target || !still_current() { return None; }
            let hmem = GlobalAlloc(GMEM_MOVEABLE, bytes);
            if hmem.is_null() { return None; }
            let dst = GlobalLock(hmem) as *mut u16;
            if dst.is_null() {
                GlobalFree(hmem);
                return None;
            }
            std::ptr::copy_nonoverlapping(wide.as_ptr(), dst, wide.len());
            GlobalUnlock(hmem);
            if OpenClipboard(owner) == 0 {
                GlobalFree(hmem);
                return None;
            }
            if GetForegroundWindow() as usize as u64 != target || EmptyClipboard() == 0
                || SetClipboardData(CF_UNICODETEXT as u32, hmem).is_null()
            {
                CloseClipboard();
                GlobalFree(hmem);
                return None;
            }
            // Ownership of hmem has passed to Windows. Capture the revision before releasing the lock.
            let seq = GetClipboardSequenceNumber();
            let ready = CloseClipboard() != 0 && still_current()
                && super::may_paste_to_foreground(
                    target, GetForegroundWindow() as usize as u64, Some(seq), GetClipboardSequenceNumber(),
                );
            let dispatched = if ready {
                let mk_key = |vk: u16, up: bool| INPUT {
                    r#type: INPUT_KEYBOARD,
                    Anonymous: INPUT_0 {
                        ki: KEYBDINPUT {
                            wVk: vk,
                            wScan: 0,
                            dwFlags: if up { KEYEVENTF_KEYUP } else { 0 },
                            time: 0,
                            dwExtraInfo: 0,
                        },
                    },
                };
                let inputs = [
                    mk_key(VK_CONTROL, false),
                    mk_key(b'V' as u16, false),
                    mk_key(b'V' as u16, true),
                    mk_key(VK_CONTROL, true),
                ];
                SendInput(
                    inputs.len() as u32,
                    inputs.as_ptr(),
                    size_of::<INPUT>() as i32,
                ) == inputs.len() as u32
            } else {
                false
            };
            Some((seq, dispatched))
        }
    }

    unsafe fn apply_dwm_chrome_style(hwnd: HWND, is_dark: bool, rounded: bool) {
        let dark: i32 = if is_dark { 1 } else { 0 };
        let _ = DwmSetWindowAttribute(
            hwnd,
            DWMWA_USE_IMMERSIVE_DARK_MODE as u32,
            &dark as *const i32 as *const _,
            size_of::<i32>() as u32,
        );
        // DWMWCP_DONOTROUND = 1 (flush edge-to-edge Stage panels with 0 corner gap),
        // DWMWCP_ROUND = 2 (Spatial Card Wall window).
        let corner: i32 = if rounded { 2 } else { 1 };
        let _ = DwmSetWindowAttribute(
            hwnd,
            DWMWA_WINDOW_CORNER_PREFERENCE as u32,
            &corner as *const i32 as *const _,
            size_of::<i32>() as u32,
        );
    }

    unsafe fn apply_chrome_panel_batch(cmds: &[(HWND, &ChromePanelCommand)]) {
        let mut hdwp = BeginDeferWindowPos(cmds.len() as i32);
        let mut fallback = hdwp.is_null();

        if !fallback {
            for &(hwnd, cmd) in cmds {
                let (insert_after, x, y, w, h, flags) = chrome_cmd_win32_params(cmd);
                let next = DeferWindowPos(hdwp, hwnd, insert_after, x, y, w, h, flags);
                if next.is_null() {
                    fallback = true;
                    break;
                }
                hdwp = next;
            }
            if !fallback && EndDeferWindowPos(hdwp) == 0 {
                fallback = true;
            }
        }

        if fallback {
            for &(hwnd, cmd) in cmds {
                if !cmd.state.is_visible {
                    ShowWindow(hwnd, SW_HIDE);
                    continue;
                }
                let (insert_after, x, y, w, h, flags) = chrome_cmd_win32_params(cmd);
                SetWindowPos(hwnd, insert_after, x, y, w, h, flags);
            }
        }
    }

    fn chrome_cmd_win32_params(cmd: &ChromePanelCommand) -> (HWND, i32, i32, i32, i32, u32) {
        let mut flags = SWP_NOACTIVATE;
        if !cmd.state.is_visible {
            flags |= SWP_HIDEWINDOW | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER;
            return (HWND_BOTTOM, 0, 0, 0, 0, flags);
        }
        flags |= SWP_SHOWWINDOW;
        let insert_after = if cmd.preserve_z_order {
            flags |= SWP_NOZORDER;
            HWND_BOTTOM
        } else if cmd.state.level > 0 {
            HWND_TOPMOST
        } else if cmd.state.level < 0 {
            HWND_BOTTOM
        } else {
            HWND_NOTOPMOST
        };
        if !cmd.diff.frame_changed && !cmd.diff.visibility_changed {
            flags |= SWP_NOMOVE | SWP_NOSIZE;
            return (insert_after, 0, 0, 0, 0, flags);
        }
        let r = cmd.state.frame;
        (
            insert_after,
            r.min_x().round() as i32,
            r.min_y().round() as i32,
            r.width.round().max(1.0) as i32,
            r.height.round().max(1.0) as i32,
            flags,
        )
    }

    fn register_panel_class(hinstance: *mut core::ffi::c_void, kind: ChromePanelKind) {
        let class_name = to_wide(kind.window_class());
        unsafe {
            let mut wc: WNDCLASSEXW = zeroed();
            wc.cbSize = size_of::<WNDCLASSEXW>() as u32;
            wc.style = 0x0008; // CS_DBLCLKS for warm-gold double-click pin!
            wc.lpfnWndProc = Some(panel_wnd_proc);
            wc.hInstance = hinstance;
            wc.hCursor = LoadCursorW(null_mut(), IDC_ARROW);
            wc.lpszClassName = class_name.as_ptr();
            RegisterClassExW(&wc);
        }
    }

    fn create_panel(
        hinstance: *mut core::ffi::c_void,
        kind: ChromePanelKind,
        title: &str,
        ex_style: u32,
        style: u32,
        rect: Rect,
    ) -> HWND {
        let class_w = to_wide(kind.window_class());
        let title_w = to_wide(title);
        unsafe {
            CreateWindowExW(
                ex_style,
                class_w.as_ptr(),
                title_w.as_ptr(),
                style,
                rect.min_x().round() as i32,
                rect.min_y().round() as i32,
                rect.width.round().max(100.0) as i32,
                rect.height.round().max(32.0) as i32,
                null_mut(),
                null_mut(),
                hinstance,
                (kind as usize) as *const _,
            )
        }
    }

    unsafe extern "system" fn panel_wnd_proc(
        hwnd: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        match msg {
            WM_CREATE => {
                let cs = &*(lparam as *const CREATESTRUCTW);
                windows_sys::Win32::UI::WindowsAndMessaging::SetWindowLongPtrW(
                    hwnd,
                    GWL_USERDATA,
                    cs.lpCreateParams as isize,
                );
                0
            }
            WM_MOUSEACTIVATE => {
                let kind_raw = windows_sys::Win32::UI::WindowsAndMessaging::GetWindowLongPtrW(
                    hwnd,
                    GWL_USERDATA,
                );
                if kind_raw != ChromePanelKind::SpatialWall as isize {
                    return MA_NOACTIVATE as LRESULT;
                }
                DefWindowProcW(hwnd, msg, wparam, lparam)
            }
            WM_ERASEBKGND => 1,
            WM_PAINT => {
                let kind_raw = windows_sys::Win32::UI::WindowsAndMessaging::GetWindowLongPtrW(
                    hwnd,
                    GWL_USERDATA,
                );
                paint_panel(hwnd, kind_raw);
                0
            }
            WM_HOTKEY => {
                if let Some(hk) = HotkeyId::from_raw(wparam as i32) {
                    let action = match hk {
                        HotkeyId::SpatialMode => {
                            ChromeAction::SelectUnifiedMode(UnifiedMode::Spatial)
                        }
                        HotkeyId::Stage1Col => {
                            ChromeAction::SelectUnifiedMode(UnifiedMode::Stage(1))
                        }
                        HotkeyId::Stage2Col => {
                            ChromeAction::SelectUnifiedMode(UnifiedMode::Stage(2))
                        }
                        HotkeyId::Stage3Col => {
                            ChromeAction::SelectUnifiedMode(UnifiedMode::Stage(3))
                        }
                        HotkeyId::CycleTheme => ChromeAction::ToggleTheme,
                        HotkeyId::ToggleShelf => ChromeAction::ToggleShelf,
                        HotkeyId::ScrollLeft => ChromeAction::ScrollRibbon(-1),
                        HotkeyId::ScrollRight => ChromeAction::ScrollRibbon(1),
                        HotkeyId::ScrollFront => ChromeAction::ScrollRibbonToFront,
                        HotkeyId::NextMonitor => ChromeAction::CycleMonitor,
                        HotkeyId::RestoreWindows => ChromeAction::RestoreAllWindows,
                        HotkeyId::QuitStage => ChromeAction::Quit,
                    };
                    push_action(action);
                }
                0
            }
            WM_STAGE_TRAY => {
                if (lparam as u32) == WM_RBUTTONUP {
                    show_tray_context_menu(hwnd);
                } else if (lparam as u32) == WM_LBUTTONDBLCLK {
                    push_action(ChromeAction::SetViewMode(
                        macstage_core::model::ViewMode::Spatial,
                    ));
                }
                0
            }
            WM_COMMAND => {
                match wparam & 0xFFFF {
                    MENU_SPATIAL => {
                        push_action(ChromeAction::SelectUnifiedMode(UnifiedMode::Spatial))
                    }
                    MENU_COL1 => {
                        push_action(ChromeAction::SelectUnifiedMode(UnifiedMode::Stage(1)))
                    }
                    MENU_COL2 => {
                        push_action(ChromeAction::SelectUnifiedMode(UnifiedMode::Stage(2)))
                    }
                    MENU_COL3 => {
                        push_action(ChromeAction::SelectUnifiedMode(UnifiedMode::Stage(3)))
                    }
                    MENU_THEME => push_action(ChromeAction::ToggleTheme),
                    MENU_SHELF => push_action(ChromeAction::ToggleShelf),
                    MENU_TOGGLE_QUOTA => push_action(ChromeAction::ToggleQuotaStrip),
                    MENU_TOGGLE_MARQUEE => push_action(ChromeAction::ToggleActivityMarquee),
                    MENU_RESET_ALL_CAPS => push_action(ChromeAction::ResetAllCapabilities),
                    MENU_TOGGLE_NOTIF_CENTER => push_action(ChromeAction::ToggleNotificationCenter),
                    MENU_TOGGLE_NOTIF_DND => push_action(ChromeAction::ToggleNotificationDnd),
                    MENU_CLEAR_NOTIFS => push_action(ChromeAction::ClearNotifications),
                    MENU_PILL_PIN => {
                        if let Some(eid) = take_context_menu_entity() {
                            push_action(ChromeAction::TogglePinEntity(eid));
                        }
                    }
                    MENU_PILL_RETURN => {
                        if let Some(eid) = take_context_menu_entity() {
                            push_action(ChromeAction::ReturnEntity(eid));
                        }
                    }
                    MENU_PILL_QUIT => {
                        if let Some(eid) = take_context_menu_entity() {
                            push_action(ChromeAction::QuitEntity(eid));
                        }
                    }
                    MENU_PILL_RESET_CAP => {
                        if let Some(eid) = take_context_menu_entity() {
                            push_action(ChromeAction::ResetCapability(eid));
                        }
                    }
                    MENU_RESTORE => push_action(ChromeAction::RestoreAllWindows),
                    MENU_QUIT => {
                        push_action(ChromeAction::Quit);
                        PostQuitMessage(0);
                    }
                    _ => {}
                }
                0
            }
            WM_LBUTTONDOWN | WM_LBUTTONUP | WM_MOUSEMOVE | WM_LBUTTONDBLCLK => {
                let kind_raw = windows_sys::Win32::UI::WindowsAndMessaging::GetWindowLongPtrW(
                    hwnd,
                    GWL_USERDATA,
                );
                let x = (lparam & 0xFFFF) as i16 as f64;
                let y = ((lparam >> 16) & 0xFFFF) as i16 as f64;
                if kind_raw == ChromePanelKind::TopBar as isize
                    || kind_raw == ChromePanelKind::SpatialWall as isize
                {
                    if msg == WM_LBUTTONUP {
                        if let Some(act) = hit_test_top_bar_action(Point::new(x, y)) {
                            if matches!(act, ChromeAction::OpenSettingsMenu) {
                                show_tray_context_menu(hwnd);
                            } else {
                                push_action(act);
                            }
                        }
                    }
                } else if kind_raw == ChromePanelKind::NotificationPopover as isize {
                    if msg == WM_LBUTTONUP {
                        if let Some(act) = hit_test_notif_action(Point::new(x, y)) {
                            push_action(act);
                        }
                    }
                } else if kind_raw == ChromePanelKind::BottomRail as isize {
                    if let Some(cell) = RENDER_STATE.get() {
                        if let Ok(snap) = cell.lock() {
                            let pt = Point::new(x, y);
                            if msg == WM_LBUTTONUP {
                                if let Some(&(mode, _)) = snap
                                    .rail_mode_buttons
                                    .iter()
                                    .find(|(_, r)| r.contains_point(pt))
                                {
                                    push_action(ChromeAction::SelectUnifiedMode(mode));
                                    return 0;
                                }
                            }
                            if let Some(hit) = snap
                                .rail_items
                                .iter()
                                .find(|it| it.rect.contains_point(pt))
                            {
                                if msg == WM_LBUTTONDBLCLK {
                                    push_action(ChromeAction::TogglePinEntity(
                                        hit.entity_id.clone(),
                                    ));
                                } else if msg == WM_LBUTTONUP {
                                    push_action(ChromeAction::SelectEntity(hit.entity_id.clone()));
                                }
                            }
                        }
                    }
                }
                0
            }
            WM_RBUTTONUP => {
                let kind_raw = windows_sys::Win32::UI::WindowsAndMessaging::GetWindowLongPtrW(
                    hwnd,
                    GWL_USERDATA,
                );
                if kind_raw == ChromePanelKind::BottomRail as isize {
                    let x = (lparam & 0xFFFF) as i16 as f64;
                    let y = ((lparam >> 16) & 0xFFFF) as i16 as f64;
                    let hit_entity = RENDER_STATE.get().and_then(|cell| {
                        let snap = cell.lock().ok()?;
                        snap.rail_items
                            .iter()
                            .find(|it| it.rect.contains_point(Point::new(x, y)))
                            .map(|it| (it.entity_id.clone(), it.is_pinned))
                    });
                    if let Some((eid, is_pinned)) = hit_entity {
                        set_context_menu_entity(Some(eid));
                        show_pill_context_menu(hwnd, is_pinned);
                    }
                }
                0
            }
            WM_QUERYENDSESSION => {
                // Windows logoff/shutdown: restore all borrowed windows synchronously before approving.
                crate::engine::journal::trigger_emergency_restore();
                1
            }
            WM_CLOSE => {
                push_action(ChromeAction::Quit);
                PostQuitMessage(0);
                0
            }
            WM_DESTROY => {
                PostQuitMessage(0);
                0
            }
            _ => DefWindowProcW(hwnd, msg, wparam, lparam),
        }
    }

    unsafe fn show_tray_context_menu(hwnd: HWND) {
        let menu = CreatePopupMenu();
        if menu.is_null() {
            return;
        }
        let add = |id: usize, label: &str| {
            let w = to_wide(label);
            AppendMenuW(menu, MF_STRING, id, w.as_ptr());
        };
        add(MENU_SPATIAL, "Spatial Card Wall (Ctrl+Alt+1)");
        add(MENU_COL1, "Stage: 1-Column Focus (Ctrl+Alt+2)");
        add(MENU_COL2, "Stage: 2-Column Side-by-Side (Ctrl+Alt+3)");
        add(MENU_COL3, "Stage: 3-Column Ribbon (Ctrl+Alt+4)");
        AppendMenuW(menu, MF_SEPARATOR, 0, null());
        add(MENU_THEME, "Toggle Dusk / Dawn Theme (Ctrl+Alt+D)");
        add(MENU_SHELF, "Toggle Clipboard Shelf (Ctrl+Alt+S)");
        add(MENU_TOGGLE_QUOTA, "Toggle Quota Strip (Top Bar)");
        add(MENU_TOGGLE_MARQUEE, "Toggle Activity Marquee (Top Bar)");
        add(MENU_TOGGLE_NOTIF_CENTER, "Toggle Notification Center");
        add(MENU_TOGGLE_NOTIF_DND, "Toggle Notification Do-Not-Disturb");
        add(MENU_CLEAR_NOTIFS, "Clear Notifications");
        add(MENU_RESET_ALL_CAPS, "Reset Learned Window Size Cache");
        add(MENU_RESTORE, "Restore All Borrowed Windows (Ctrl+Alt+R)");
        AppendMenuW(menu, MF_SEPARATOR, 0, null());
        add(MENU_QUIT, "Quit Stage (Ctrl+Alt+Q)");

        let mut pt = windows_sys::Win32::Foundation::POINT { x: 0, y: 0 };
        GetCursorPos(&mut pt);
        SetForegroundWindow(hwnd);
        TrackPopupMenu(menu, TPM_LEFTALIGN | TPM_BOTTOMALIGN, pt.x, pt.y, 0, hwnd, null());
        PostMessageW(hwnd, 0, 0, 0);
        DestroyMenu(menu);
    }

    unsafe fn show_pill_context_menu(hwnd: HWND, is_pinned: bool) {
        let menu = CreatePopupMenu();
        if menu.is_null() {
            return;
        }
        let add = |id: usize, label: &str| {
            let w = to_wide(label);
            AppendMenuW(menu, MF_STRING, id, w.as_ptr());
        };
        add(
            MENU_PILL_PIN,
            if is_pinned {
                "Unpin Window from Ribbon"
            } else {
                "Pin Window to Ribbon (Warm Gold)"
            },
        );
        add(MENU_PILL_RETURN, "Return Window to Original Position");
        add(MENU_PILL_QUIT, "Quit App (Close Window)");
        AppendMenuW(menu, MF_SEPARATOR, 0, null());
        add(MENU_PILL_RESET_CAP, "Reset Learned Window Size Cache");

        let mut pt = windows_sys::Win32::Foundation::POINT { x: 0, y: 0 };
        GetCursorPos(&mut pt);
        SetForegroundWindow(hwnd);
        TrackPopupMenu(menu, TPM_LEFTALIGN | TPM_BOTTOMALIGN, pt.x, pt.y, 0, hwnd, null());
        PostMessageW(hwnd, 0, 0, 0);
        DestroyMenu(menu);
    }

    unsafe fn paint_panel(hwnd: HWND, kind_raw: isize) {
        let mut ps: PAINTSTRUCT = zeroed();
        let hdc = BeginPaint(hwnd, &mut ps);
        if hdc.is_null() {
            return;
        }
        let mut rc: RECT = zeroed();
        GetClientRect(hwnd, &mut rc);
        let w = (rc.right - rc.left).max(1);
        let h = (rc.bottom - rc.top).max(1);

        // Double-buffered offscreen DC to eliminate flicker.
        let mem_dc = CreateCompatibleDC(hdc);
        let mem_bmp = CreateCompatibleBitmap(hdc, w, h);
        let old_bmp = SelectObject(mem_dc, mem_bmp);

        let snap = RENDER_STATE.get().and_then(|c| c.lock().ok().map(|g| g.clone()));
        let palette = snap
            .as_ref()
            .map(|s| WinPalette::for_tone(s.theme))
            .unwrap_or_else(|| WinPalette::for_tone(macstage_core::model::ThemeTone::Dusk));

        let bg_color = if kind_raw == ChromePanelKind::Backdrop as isize {
            palette.canvas_bottom
        } else {
            palette.panel_bg
        };

        // Try GDI+ anti-aliased fill first; seamlessly fall back to GDI solid fill.
        let mut gfx: *mut GpGraphics = null_mut();
        if GdipCreateFromHDC(mem_dc, &mut gfx) == 0 && !gfx.is_null() {
            let _ = GdipSetSmoothingMode(gfx, SmoothingModeAntiAlias);
            let mut brush: *mut GpSolidFill = null_mut();
            if GdipCreateSolidFill(bg_color.to_argb(), &mut brush) == 0 && !brush.is_null() {
                let _ = GdipFillRectangle(gfx, brush as *mut GpBrush, 0.0, 0.0, w as f32, h as f32);
                let _ = GdipDeleteBrush(brush as *mut GpBrush);
            }
            let _ = GdipDeleteGraphics(gfx);
        } else {
            let br = CreateSolidBrush(bg_color.to_colorref());
            FillRect(mem_dc, &rc, br);
            DeleteObject(br);
        }

        if let Some(ref s) = snap {
            draw_panel_contents(mem_dc, &rc, kind_raw, s, &palette);
        }

        BitBlt(hdc, 0, 0, w, h, mem_dc, 0, 0, SRCCOPY);
        SelectObject(mem_dc, old_bmp);
        DeleteObject(mem_bmp);
        DeleteDC(mem_dc);
        EndPaint(hwnd, &ps);
    }

    unsafe fn draw_top_bar_contents(
        hdc: HDC,
        rc: &RECT,
        snap: &ChromeRenderSnapshot,
        palette: &WinPalette,
    ) {
        let mut hit_chips: Vec<(Rect, ChromeAction)> = Vec::new();
        let bar_w = (rc.right - rc.left).max(1) as f64;
        let bar_h = (rc.bottom - rc.top).max(1) as f64;
        let is_stage_mode = snap.view_mode == macstage_core::model::ViewMode::Stage;
        let layout = super::TopBarLayout::compute_with_options(
            bar_w,
            bar_h,
            snap.show_quota_strip,
            snap.show_activity_marquee,
            is_stage_mode,
            false,
            snap.quota_items.is_empty(),
        );

        // Right-Grouped Unified single 44pt top bar (`INV-046`, `BUG-082`):
        // - Left: compact brand + online count (NO clock, NO duplicate 1/2/3 column switcher!).
        // - Left-to-Center: expansive 4-state Quota Strip + Activity Marquee with zero overlap.
        // - Right Unified Group: [Actions (Quota/Feed) + [Spatial | Stage] + Theme / Settings].
        let header = if layout.is_compact {
            format!("STAGE · {}", snap.online_count)
        } else {
            format!("STAGE · {} online", snap.online_count)
        };
        let mut left_rc = RECT {
            left: layout.left_rect.min_x().round() as i32,
            top: layout.left_rect.min_y().round() as i32,
            right: layout.left_rect.max_x().round() as i32,
            bottom: layout.left_rect.max_y().round() as i32,
        };
        SetTextColor(hdc, palette.accent.to_colorref());
        let w_header = to_wide(&header);
        DrawTextW(
            hdc,
            w_header.as_ptr(),
            -1,
            &mut left_rc,
            DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS,
        );

        let draw_toggle = |rect: Rect,
                           active: bool,
                           label: &str,
                           act: ChromeAction,
                           hits: &mut Vec<(Rect, ChromeAction)>| {
            if rect.width < 1.0 || rect.height < 1.0 {
                return;
            }
            let left = rect.min_x().round() as i32;
            let top = rect.min_y().round() as i32;
            let right = rect.max_x().round() as i32;
            let bottom = rect.max_y().round() as i32;
            let border = if active {
                palette.accent
            } else {
                palette.rim_border
            };
            let fill = if active {
                palette.card_elevated_bg
            } else {
                palette.card_bg
            };
            let pen = CreatePen(PS_SOLID, 1, border.to_colorref());
            let br = CreateSolidBrush(fill.to_colorref());
            let old_pen = SelectObject(hdc, pen);
            let old_br = SelectObject(hdc, br);
            RoundRect(hdc, left, top, right, bottom, 8, 8);
            SelectObject(hdc, old_pen);
            SelectObject(hdc, old_br);
            DeleteObject(pen);
            DeleteObject(br);
            let pad = if (right - left) < 44 { 3 } else { 6 };
            let mut tr = RECT {
                left: left + pad,
                top,
                right: (right - pad).max(left + pad),
                bottom,
            };
            SetTextColor(
                hdc,
                if active {
                    palette.text_primary.to_colorref()
                } else {
                    palette.text_muted.to_colorref()
                },
            );
            let w_lbl = to_wide(label);
            DrawTextW(
                hdc,
                w_lbl.as_ptr(),
                -1,
                &mut tr,
                DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS,
            );
            hits.push((rect, act));
        };
        let q_label = if layout.quota_toggle_rect.width < 52.0 {
            "Q"
        } else if snap.show_quota_strip {
            "Quota"
        } else {
            "Quota ×"
        };
        let f_label = if layout.feed_toggle_rect.width < 52.0 {
            "F"
        } else if snap.show_activity_marquee {
            "Feed"
        } else {
            "Feed ×"
        };
        let ex_label = if layout.explorer_button_rect.width < 46.0 {
            "📁"
        } else {
            "Files"
        };
        let dl_label = if layout.downloads_button_rect.width < 46.0 {
            "⬇"
        } else {
            "DL"
        };
        let notif_label = if snap.notification_dnd {
            "🔕".to_string()
        } else if snap.unread_notification_count > 0 {
            let count_str = if snap.unread_notification_count > 99 {
                "99+".to_string()
            } else {
                snap.unread_notification_count.to_string()
            };
            if layout.notification_button_rect.width < 40.0 {
                count_str
            } else {
                format!("🔔 {}", count_str)
            }
        } else {
            "🔔".to_string()
        };
        let th_label = if layout.theme_button_rect.width < 56.0 {
            if palette.is_dark { "☾" } else { "☀" }
        } else {
            snap.theme.title()
        };
        let cfg_label = if layout.settings_button_rect.width < 68.0 {
            "⚙"
        } else {
            "⚙ Menu"
        };

        draw_toggle(
            layout.quota_toggle_rect,
            snap.show_quota_strip,
            q_label,
            ChromeAction::ToggleQuotaStrip,
            &mut hit_chips,
        );
        draw_toggle(
            layout.feed_toggle_rect,
            snap.show_activity_marquee,
            f_label,
            ChromeAction::ToggleActivityMarquee,
            &mut hit_chips,
        );
        draw_toggle(
            layout.explorer_button_rect,
            false,
            ex_label,
            ChromeAction::OpenExplorer,
            &mut hit_chips,
        );
        draw_toggle(
            layout.downloads_button_rect,
            false,
            dl_label,
            ChromeAction::OpenDownloads,
            &mut hit_chips,
        );
        draw_toggle(
            layout.notification_button_rect,
            snap.notifications_open || snap.unread_notification_count > 0,
            &notif_label,
            ChromeAction::ToggleNotificationCenter,
            &mut hit_chips,
        );
        draw_toggle(
            layout.theme_button_rect,
            false,
            th_label,
            ChromeAction::ToggleTheme,
            &mut hit_chips,
        );
        draw_toggle(
            layout.settings_button_rect,
            false,
            cfg_label,
            ChromeAction::OpenSettingsMenu,
            &mut hit_chips,
        );

        // Center zone of the unified single 44pt top bar:
        // (true,true) -> Quota + Marquee side-by-side (zero overlap)
        // (true,false) -> Quota fills center
        // (false,true) -> Marquee fills center
        // (false,false) -> clean empty spacer
        if let Some(q_rect) = layout.quota_rect {
            let q_left = q_rect.min_x().round() as i32;
            let q_right = q_rect.max_x().round() as i32;
            let strip_top = q_rect.min_y().round() as i32;
            let strip_bottom = q_rect.max_y().round() as i32;
            let saved = SaveDC(hdc);
            IntersectClipRect(hdc, q_left, strip_top, q_right, strip_bottom);
            let mut x = q_left;
            for seg in &snap.quota_items {
                let w_txt = to_wide(&seg.text);
                let mut sz = SIZE { cx: 0, cy: 0 };
                let text_len = w_txt.len().saturating_sub(1) as i32;
                let chip_w = if text_len > 0
                    && GetTextExtentPoint32W(hdc, w_txt.as_ptr(), text_len, &mut sz) != 0
                {
                    (sz.cx + 20).max(52)
                } else {
                    seg.width_px.round() as i32
                };
                if x > q_right {
                    break;
                }
                let x1 = (x + chip_w).min(q_right);
                let border_c = if seg.is_urgent {
                    palette.urgent_amber
                } else if seg.is_live {
                    palette.live_green
                } else {
                    palette.accent
                };
                let pen = CreatePen(PS_SOLID, 1, border_c.to_colorref());
                let br = CreateSolidBrush(palette.card_elevated_bg.to_colorref());
                let old_pen = SelectObject(hdc, pen);
                let old_br = SelectObject(hdc, br);
                RoundRect(hdc, x, strip_top + 1, x1, strip_bottom - 1, 8, 8);
                SelectObject(hdc, old_pen);
                SelectObject(hdc, old_br);
                DeleteObject(pen);
                DeleteObject(br);
                let mut tr = RECT {
                    left: x + 8,
                    top: strip_top + 1,
                    right: (x1 - 8).max(x + 8),
                    bottom: strip_bottom - 1,
                };
                SetTextColor(
                    hdc,
                    if seg.is_urgent {
                        palette.urgent_amber.to_colorref()
                    } else {
                        palette.text_primary.to_colorref()
                    },
                );
                DrawTextW(
                    hdc,
                    w_txt.as_ptr(),
                    -1,
                    &mut tr,
                    DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS,
                );
                if let Some(ref eid) = seg.entity_id {
                    hit_chips.push((
                        Rect::new(
                            x as f64,
                            strip_top as f64,
                            (x1 - x).max(1) as f64,
                            (strip_bottom - strip_top) as f64,
                        ),
                        ChromeAction::SelectEntity(eid.clone()),
                    ));
                }
                x = x1 + 8;
            }
            RestoreDC(hdc, saved);
        }

        if let Some(m_rect) = layout.marquee_rect {
            let m_left = m_rect.min_x().round() as i32;
            let m_right = m_rect.max_x().round() as i32;
            let strip_top = m_rect.min_y().round() as i32;
            let strip_bottom = m_rect.max_y().round() as i32;
            let viewport_w = (m_right - m_left).max(1) as f64;
            let saved = SaveDC(hdc);
            IntersectClipRect(hdc, m_left, strip_top, m_right, strip_bottom);

            let feed_items = if !snap.activity_items.is_empty() {
                &snap.activity_items
            } else {
                &snap.marquee_items
            };
            if feed_items.is_empty() {
                let mut marquee_rc = RECT {
                    left: m_left,
                    top: strip_top,
                    right: m_right,
                    bottom: strip_bottom,
                };
                SetTextColor(hdc, palette.text_secondary.to_colorref());
                let w_marquee = to_wide(&snap.marquee_text);
                DrawTextW(
                    hdc,
                    w_marquee.as_ptr(),
                    -1,
                    &mut marquee_rc,
                    DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS,
                );
            } else {
                let mut chip_metrics: Vec<(f64, f64, &super::MarqueeSegment)> =
                    Vec::with_capacity(feed_items.len());
                let mut cursor_x = 0.0f64;
                for (i, seg) in feed_items.iter().enumerate() {
                    if i > 0 {
                        cursor_x += super::MarqueeState::SEGMENT_GAP_PX;
                    }
                    let w_txt = to_wide(&seg.text);
                    let mut sz = SIZE { cx: 0, cy: 0 };
                    let text_len = w_txt.len().saturating_sub(1) as i32;
                    let measured = if text_len > 0
                        && GetTextExtentPoint32W(hdc, w_txt.as_ptr(), text_len, &mut sz) != 0
                    {
                        (sz.cx as f64 + 22.0).max(52.0)
                    } else {
                        seg.width_px.max(52.0)
                    };
                    chip_metrics.push((cursor_x, measured, seg));
                    cursor_x += measured;
                }

                let frame = compute_marquee_frame(
                    viewport_w,
                    cursor_x.max(1.0),
                    snap.marquee_gap_px,
                    snap.marquee_elapsed_secs,
                    snap.marquee_speed_px_per_sec,
                );
                let copies = if frame.should_scroll {
                    frame.repeat_count.max(2)
                } else {
                    1
                };
                for copy_idx in 0..copies {
                    let origin_x = (m_left as f64)
                        + if copy_idx == 0 {
                            frame.primary_x
                        } else if copy_idx == 1 {
                            frame.secondary_x
                        } else {
                            frame.primary_x + (copy_idx as f64) * frame.cycle_width
                        };
                    for &(rel_x, chip_w, seg) in &chip_metrics {
                        let x0 = (origin_x + rel_x).round() as i32;
                        let x1 = (origin_x + rel_x + chip_w).round() as i32;
                        if x1 < m_left || x0 > m_right {
                            continue;
                        }
                        let border_c = if seg.is_urgent {
                            palette.urgent_amber
                        } else if seg.is_live {
                            palette.live_green
                        } else {
                            palette.rim_border
                        };
                        let fill_c = if seg.is_urgent || seg.is_live {
                            palette.card_elevated_bg
                        } else {
                            palette.card_bg
                        };
                        let pen = CreatePen(PS_SOLID, 1, border_c.to_colorref());
                        let br = CreateSolidBrush(fill_c.to_colorref());
                        let old_pen = SelectObject(hdc, pen);
                        let old_br = SelectObject(hdc, br);
                        RoundRect(hdc, x0, strip_top + 1, x1, strip_bottom - 1, 8, 8);
                        SelectObject(hdc, old_pen);
                        SelectObject(hdc, old_br);
                        DeleteObject(pen);
                        DeleteObject(br);

                        let mut tr = RECT {
                            left: x0 + 10,
                            top: strip_top + 1,
                            right: x1 - 10,
                            bottom: strip_bottom - 1,
                        };
                        SetTextColor(
                            hdc,
                            if seg.is_urgent {
                                palette.urgent_amber.to_colorref()
                            } else {
                                palette.text_primary.to_colorref()
                            },
                        );
                        let w_seg = to_wide(&seg.text);
                        DrawTextW(
                            hdc,
                            w_seg.as_ptr(),
                            -1,
                            &mut tr,
                            DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS,
                        );
                        if let Some(ref eid) = seg.entity_id {
                            hit_chips.push((
                                Rect::new(
                                    x0 as f64,
                                    strip_top as f64,
                                    (x1 - x0).max(1) as f64,
                                    (strip_bottom - strip_top) as f64,
                                ),
                                ChromeAction::SelectEntity(eid.clone()),
                            ));
                        }
                    }
                }
            }
            RestoreDC(hdc, saved);
        }

        // BUG-100: Keep top-bar bottom seam clean and neutral (zero colored lines hugging app edges).
        if is_stage_mode {
            let seam_rc = RECT {
                left: rc.left,
                top: (rc.bottom - 1).max(rc.top),
                right: rc.right,
                bottom: rc.bottom,
            };
            let br = CreateSolidBrush(palette.rim_border.to_colorref());
            FillRect(hdc, &seam_rc, br);
            DeleteObject(br);
        }
        update_top_bar_hit_chips(hit_chips);
    }


    unsafe fn draw_backdrop_contents(
        hdc: HDC,
        snap: &ChromeRenderSnapshot,
        palette: &WinPalette,
    ) {
        // 1. Borderless subtle recessed column surfaces behind each tiled slot (zero colored app-edge lines, `BUG-100`).
        for col in &snap.backdrop_columns {
            let sr = col.slot_rect;
            let fill = if col.is_active {
                palette.panel_bg
            } else {
                palette.canvas_top
            };
            let slot_rc = RECT {
                left: sr.min_x().round() as i32,
                top: sr.min_y().round() as i32,
                right: sr.max_x().round() as i32,
                bottom: sr.max_y().round() as i32,
            };
            let br = CreateSolidBrush(fill.to_colorref());
            FillRect(hdc, &slot_rc, br);
            DeleteObject(br);
        }

        // 2. Subtle neutral vertical gutter dividers centered in each 6pt inter-column visual gutter (inset away from corners).
        if !snap.gutter_dividers.is_empty() {
            let div_br = CreateSolidBrush(palette.rim_border.to_colorref());
            for d in &snap.gutter_dividers {
                let dr = RECT {
                    left: d.min_x().round() as i32,
                    top: d.min_y().round() as i32,
                    right: d.max_x().round().max(d.min_x().round() + 1.0) as i32,
                    bottom: d.max_y().round() as i32,
                };
                FillRect(hdc, &dr, div_br);
            }
            DeleteObject(div_br);
        }
    }

    unsafe fn draw_panel_contents(
        hdc: HDC,
        rc: &RECT,
        kind_raw: isize,
        snap: &ChromeRenderSnapshot,
        palette: &WinPalette,
    ) {
        let font_name = to_wide("Segoe UI");
        let font = CreateFontW(
            -14,
            0,
            0,
            0,
            FW_SEMIBOLD as i32,
            0,
            0,
            0,
            DEFAULT_CHARSET as u32,
            OUT_DEFAULT_PRECIS as u32,
            CLIP_DEFAULT_PRECIS as u32,
            CLEARTYPE_QUALITY as u32,
            (DEFAULT_PITCH | FF_SWISS) as u32,
            font_name.as_ptr(),
        );
        let old_font = SelectObject(hdc, font);
        SetBkMode(hdc, TRANSPARENT as i32);

        if kind_raw == ChromePanelKind::Backdrop as isize {
            draw_backdrop_contents(hdc, snap, palette);
        } else if kind_raw == ChromePanelKind::TopBar as isize {
            draw_top_bar_contents(hdc, rc, snap, palette);
        } else if kind_raw == ChromePanelKind::SpatialWall as isize {
            let top_rc = RECT {
                left: rc.left,
                top: rc.top,
                right: rc.right,
                bottom: (rc.top + super::TopBarLayout::HEIGHT.round() as i32).min(rc.bottom),
            };
            let bg_br = CreateSolidBrush(palette.panel_bg.to_colorref());
            FillRect(hdc, &top_rc, bg_br);
            DeleteObject(bg_br);
            draw_top_bar_contents(hdc, &top_rc, snap, palette);
        } else if kind_raw == ChromePanelKind::BottomRail as isize {
            // Bottom-left unified 4-state `[⊞ | 1 | 2 | 3]` mode switcher (only location in chrome!)
            let active_mode = UnifiedMode::from_state(snap.view_mode, snap.columns);
            for &(mode, r) in &snap.rail_mode_buttons {
                let is_sel = active_mode == mode;
                let border_color = if is_sel {
                    palette.accent
                } else {
                    palette.rim_border
                };
                let fill = if is_sel {
                    palette.accent
                } else {
                    palette.card_bg
                };
                let pen = CreatePen(PS_SOLID, 1, border_color.to_colorref());
                let br = CreateSolidBrush(fill.to_colorref());
                let old_pen = SelectObject(hdc, pen);
                let old_br = SelectObject(hdc, br);
                RoundRect(
                    hdc,
                    r.min_x().round() as i32,
                    r.min_y().round() as i32,
                    r.max_x().round() as i32,
                    r.max_y().round() as i32,
                    8,
                    8,
                );
                SelectObject(hdc, old_pen);
                SelectObject(hdc, old_br);
                DeleteObject(pen);
                DeleteObject(br);

                let mut tr = RECT {
                    left: r.min_x().round() as i32,
                    top: r.min_y().round() as i32,
                    right: r.max_x().round() as i32,
                    bottom: r.max_y().round() as i32,
                };
                SetTextColor(
                    hdc,
                    if is_sel {
                        palette.on_accent.to_colorref()
                    } else {
                        palette.text_secondary.to_colorref()
                    },
                );
                let w_lbl = to_wide(mode.label());
                DrawTextW(
                    hdc,
                    w_lbl.as_ptr(),
                    -1,
                    &mut tr,
                    DT_CENTER | DT_VCENTER | DT_SINGLELINE,
                );
            }
            for item in &snap.rail_items {
                let border_color = if item.is_pinned {
                    palette.ribbon_pin_tint
                } else if item.is_active || item.is_visible_in_stage {
                    palette.ribbon_select_tint
                } else {
                    palette.rim_border
                };
                let fill = if item.is_pinned || item.is_visible_in_stage {
                    palette.card_elevated_bg
                } else {
                    palette.card_bg
                };
                let pen = CreatePen(PS_SOLID, if item.is_pinned { 2 } else { 1 }, border_color.to_colorref());
                let br = CreateSolidBrush(fill.to_colorref());
                let old_pen = SelectObject(hdc, pen);
                let old_br = SelectObject(hdc, br);
                RoundRect(
                    hdc,
                    item.rect.min_x().round() as i32,
                    item.rect.min_y().round() as i32,
                    item.rect.max_x().round() as i32,
                    item.rect.max_y().round() as i32,
                    10,
                    10,
                );
                SelectObject(hdc, old_pen);
                SelectObject(hdc, old_br);
                DeleteObject(pen);
                DeleteObject(br);

                let prefix = if item.is_pinned { "★ " } else { "" };
                let label = match item.quota_badge.as_deref() {
                    Some(badge) if !badge.is_empty() => format!("{}{} · {}", prefix, item.label, badge),
                    _ => format!("{}{}", prefix, item.label),
                };
                let mut tr = RECT {
                    left: item.rect.min_x().round() as i32 + 8,
                    top: item.rect.min_y().round() as i32,
                    right: item.rect.max_x().round() as i32 - 8,
                    bottom: item.rect.max_y().round() as i32,
                };
                SetTextColor(
                    hdc,
                    if item.is_pinned {
                        palette.ribbon_pin_tint.to_colorref()
                    } else {
                        palette.text_primary.to_colorref()
                    },
                );
                let w_lbl = to_wide(&label);
                DrawTextW(
                    hdc,
                    w_lbl.as_ptr(),
                    -1,
                    &mut tr,
                    DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS,
                );
            }
        } else if kind_raw == ChromePanelKind::RightShelf as isize {
            let title_w = to_wide("Clipboard Shelf");
            let mut tr = RECT {
                left: 14,
                top: 12,
                right: rc.right - 14,
                bottom: 38,
            };
            SetTextColor(hdc, palette.accent.to_colorref());
            DrawTextW(hdc, title_w.as_ptr(), -1, &mut tr, DT_LEFT | DT_VCENTER | DT_SINGLELINE);

            let small_font = CreateFontW(
                -13,
                0,
                0,
                0,
                FW_MEDIUM as i32,
                0,
                0,
                0,
                DEFAULT_CHARSET as u32,
                OUT_DEFAULT_PRECIS as u32,
                CLIP_DEFAULT_PRECIS as u32,
                CLEARTYPE_QUALITY as u32,
                (DEFAULT_PITCH | FF_SWISS) as u32,
                font_name.as_ptr(),
            );
            SelectObject(hdc, small_font);
            SetTextColor(hdc, palette.text_primary.to_colorref());
            let mut y = 46;
            for item in snap.shelf_items.iter().take(14) {
                let mut ir = RECT {
                    left: 14,
                    top: y,
                    right: rc.right - 14,
                    bottom: y + 32,
                };
                let text = format!(
                    "{}[{}] {}",
                    if item.is_pinned { "★ " } else { "" },
                    item.timestamp_label,
                    item.title
                );
                let w_txt = to_wide(&text);
                DrawTextW(
                    hdc,
                    w_txt.as_ptr(),
                    -1,
                    &mut ir,
                    DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS,
                );
                y += 36;
            }
            SelectObject(hdc, font);
            DeleteObject(small_font);
        } else if kind_raw == ChromePanelKind::NotificationPopover as isize {
            let mut hits: Vec<(Rect, ChromeAction)> = Vec::new();
            let pw = (rc.right - rc.left).max(1) as f64;
            let ph = (rc.bottom - rc.top).max(1) as f64;
            if snap.notifications_open {
                let pop = super::NotificationPopoverLayout::compute_popover(
                    Rect::new(0.0, 0.0, pw + 20.0, ph + 64.0),
                    Rect::new(0.0, 0.0, pw + 20.0, 44.0),
                    &snap.notification_items,
                );
                let header = format!(
                    "Notifications ({}){}",
                    snap.unread_notification_count,
                    if snap.notification_dnd { " · DND" } else { "" }
                );
                let mut hrc = RECT {
                    left: 12,
                    top: 8,
                    right: (pop.dnd_button_rect.min_x().round() as i32 - 6).max(12),
                    bottom: 34,
                };
                SetTextColor(hdc, palette.accent.to_colorref());
                let w_hdr = to_wide(&header);
                DrawTextW(hdc, w_hdr.as_ptr(), -1, &mut hrc, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS);

                for (btn_rect, label, act) in [
                    (
                        pop.dnd_button_rect,
                        if snap.notification_dnd { "DND On" } else { "DND" },
                        ChromeAction::ToggleNotificationDnd,
                    ),
                    (pop.clear_button_rect, "Clear", ChromeAction::ClearNotifications),
                ] {
                    let mut tr = RECT {
                        left: btn_rect.min_x().round() as i32,
                        top: btn_rect.min_y().round() as i32,
                        right: btn_rect.max_x().round() as i32,
                        bottom: btn_rect.max_y().round() as i32,
                    };
                    let pen = CreatePen(PS_SOLID, 1, palette.rim_border.to_colorref());
                    let br = CreateSolidBrush(palette.card_elevated_bg.to_colorref());
                    let old_p = SelectObject(hdc, pen);
                    let old_b = SelectObject(hdc, br);
                    RoundRect(hdc, tr.left, tr.top, tr.right, tr.bottom, 6, 6);
                    SelectObject(hdc, old_p);
                    SelectObject(hdc, old_b);
                    DeleteObject(pen);
                    DeleteObject(br);
                    SetTextColor(hdc, palette.text_primary.to_colorref());
                    let w_lbl = to_wide(label);
                    DrawTextW(hdc, w_lbl.as_ptr(), -1, &mut tr, DT_CENTER | DT_VCENTER | DT_SINGLELINE);
                    hits.push((btn_rect, act));
                }

                if snap.notification_items.is_empty() {
                    let mut empty_rc = RECT {
                        left: 12,
                        top: 46,
                        right: rc.right - 12,
                        bottom: 84,
                    };
                    SetTextColor(hdc, palette.text_muted.to_colorref());
                    let w_empty = to_wide("No notifications");
                    DrawTextW(hdc, w_empty.as_ptr(), -1, &mut empty_rc, DT_LEFT | DT_VCENTER | DT_SINGLELINE);
                } else {
                    for ((item_id, r), item) in pop.item_rects.iter().zip(snap.notification_items.iter()) {
                        let pen = CreatePen(
                            PS_SOLID,
                            1,
                            if item.is_read {
                                palette.rim_border.to_colorref()
                            } else {
                                palette.accent.to_colorref()
                            },
                        );
                        let br = CreateSolidBrush(palette.card_bg.to_colorref());
                        let old_p = SelectObject(hdc, pen);
                        let old_b = SelectObject(hdc, br);
                        RoundRect(
                            hdc,
                            r.min_x().round() as i32,
                            r.min_y().round() as i32,
                            r.max_x().round() as i32,
                            r.max_y().round() as i32,
                            8,
                            8,
                        );
                        SelectObject(hdc, old_p);
                        SelectObject(hdc, old_b);
                        DeleteObject(pen);
                        DeleteObject(br);

                        let line = if item.body.is_empty() {
                            format!("{} · {}", item.app_name, item.title)
                        } else {
                            format!("{} · {} — {}", item.app_name, item.title, item.body)
                        };
                        let mut tr = RECT {
                            left: r.min_x().round() as i32 + 8,
                            top: r.min_y().round() as i32 + 4,
                            right: r.max_x().round() as i32 - 8,
                            bottom: r.max_y().round() as i32 - 4,
                        };
                        SetTextColor(hdc, palette.text_primary.to_colorref());
                        let w_line = to_wide(&line);
                        DrawTextW(hdc, w_line.as_ptr(), -1, &mut tr, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS);
                        hits.push((*r, ChromeAction::ActivateNotificationSource(item_id.clone())));
                    }
                }
            } else if let Some(ref banner) = snap.active_notification_banner {
                let card = Rect::new(4.0, 4.0, (pw - 8.0).max(1.0), (ph - 8.0).max(1.0));
                let text = format!("{} · {} — {}", banner.app_name, banner.title, banner.body);
                let mut tr = RECT {
                    left: 12,
                    top: 10,
                    right: rc.right - 12,
                    bottom: rc.bottom - 10,
                };
                SetTextColor(hdc, palette.text_primary.to_colorref());
                let w_txt = to_wide(&text);
                DrawTextW(hdc, w_txt.as_ptr(), -1, &mut tr, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS);
                hits.push((card, ChromeAction::ActivateNotificationSource(banner.id.clone())));
            }
            update_notif_hit_chips(hits);
        }

        SelectObject(hdc, old_font);
        DeleteObject(font);
    }
}
