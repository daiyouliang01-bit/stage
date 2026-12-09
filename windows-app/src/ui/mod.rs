//! Stage Windows UI layer: Dusk/Dawn theme palette, non-activating floating Win32 panels
//! (ambient marquee top bar, 40pt drag-to-reorder & double-click warm-gold pin bottom rail,
//! 1-column clipboard shelf, system tray, global hotkeys), and DWM Spatial Card Wall.

pub mod chrome;
pub mod spatial;
pub mod theme;

pub use chrome::{
    effective_top_bar_height, BackdropColumnFrame, BottomRailItem, BottomRailState, ChromeAction,
    ChromePanelKind, ChromeRenderSnapshot, ClipboardShelf, HotkeyId, MarqueeSegment, MarqueeState,
    ShelfItem, ShelfItemKind, TopBarLayout, NON_ACTIVATING_PANEL_EX_STYLE,
};
pub use spatial::{
    compute_spatial_grid, compute_thumbnail_projection, hit_test_card, DwmThumbnailBackend,
    DwmThumbnailManager, SpatialCardLayout, SpatialGridConfig, ThumbnailProjection,
};
pub use theme::{Rgba, WinPalette};
