//! Stage Windows UI layer: Dusk/Dawn Liquid Glass WCAG palette, non-activating floating Win32 panels
//! (ambient marquee top bar with `[Explorer | Downloads]`, 44pt symmetric drag-to-reorder &
//! double-click warm-gold pin bottom rail with unified `[⊞ | 1 | 2 | 3]` switcher, 1-column clipboard
//! shelf, system tray, global hotkeys), and DWM Spatial Card Wall.

pub mod chrome;
#[cfg(windows)]
mod pane_transition;
pub mod spatial;
pub mod theme;

pub use chrome::{
    bottom_rail_visible_in_mode, effective_top_bar_height, spatial_window_rect,
    top_bar_visible_in_mode, BackdropColumnFrame, BottomRailItem, BottomRailState, ChromeAction,
    ChromePanelCommand, ChromePanelKind, ChromePanelSyncPlanner, ChromeRenderSnapshot,
    ClipboardShelf, HotkeyId, MarqueeSegment, MarqueeState, ShelfItem, ShelfItemKind, TopBarLayout,
    UnifiedMode, NON_ACTIVATING_PANEL_EX_STYLE,
};
pub use spatial::{
    compute_spatial_grid, compute_thumbnail_projection, hit_test_card, DwmThumbnailBackend,
    DwmThumbnailManager, SpatialCardLayout, SpatialGridConfig, ThumbnailProjection,
};
pub use theme::{Rgba, WinPalette};
