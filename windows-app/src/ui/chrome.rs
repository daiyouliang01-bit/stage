//! Non-activating floating Win32 chrome panels, 40pt drag/pin bottom rail, ambient quota &
//! activity marquee bar, 1-column clipboard shelf (`WM_CLIPBOARDUPDATE`), system tray
//! (`Shell_NotifyIconW`), global hotkeys (`RegisterHotKey`), and GDI+ double-buffered rendering.

use std::collections::VecDeque;

use macstage_core::model::{Point, Rect, ThemeTone, ViewMode};
use macstage_core::ribbon::{ReorderResult, RibbonStrip, RibbonViewport};
use serde::{Deserialize, Serialize};

/// Win32 extended styles guaranteeing Stage chrome panels NEVER steal keyboard focus from the
/// active external app (`WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_TOPMOST`).
pub const NON_ACTIVATING_PANEL_EX_STYLE: u32 = 0x0800_0000 | 0x0000_0080 | 0x0000_0008;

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
}

impl ChromePanelKind {
    pub const fn window_class(self) -> &'static str {
        match self {
            Self::Backdrop => "StageBackdropWnd",
            Self::TopBar => "StageTopBarWnd",
            Self::BottomRail => "StageBottomRailWnd",
            Self::RightShelf => "StageShelfWnd",
            Self::SpatialWall => "StageSpatialWnd",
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

/// High-level user action emitted by chrome panels, tray menu, spatial wall, or global hotkeys.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChromeAction {
    SetViewMode(ViewMode),
    SetColumns(usize),
    ToggleTheme,
    ToggleShelf,
    SelectEntity(String),
    TogglePinEntity(String),
    ReorderRibbon { from_id: String, to_index: isize },
    ScrollRibbon(isize),
    ScrollRibbonToFront,
    CycleMonitor,
    PasteShelfItem(String),
    TogglePinShelfItem(String),
    RestoreAllWindows,
    Quit,
}

/// Top ambient bar quota + activity marquee state.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct MarqueeState {
    pub segments: Vec<String>,
    pub scroll_offset_px: f64,
    pub speed_px_per_sec: f64,
}

impl MarqueeState {
    pub fn new(speed_px_per_sec: f64) -> Self {
        Self {
            segments: Vec::new(),
            scroll_offset_px: 0.0,
            speed_px_per_sec: speed_px_per_sec.clamp(8.0, 240.0),
        }
    }

    pub fn set_segments(&mut self, segments: Vec<String>) {
        self.segments = segments;
        if self.segments.is_empty() {
            self.scroll_offset_px = 0.0;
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

    /// Advances marquee scroll smoothly with wraparound around `content_width_px`.
    pub fn advance(&mut self, dt_secs: f64, content_width_px: f64) {
        if !dt_secs.is_finite()
            || dt_secs <= 0.0
            || !content_width_px.is_finite()
            || content_width_px <= 1.0
        {
            return;
        }
        self.scroll_offset_px =
            (self.scroll_offset_px + self.speed_px_per_sec * dt_secs) % content_width_px;
    }
}

/// One rendered pill inside the 40pt bottom ribbon rail.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BottomRailItem {
    pub entity_id: String,
    pub label: String,
    pub rect: Rect,
    pub is_visible_in_stage: bool,
    pub is_pinned: bool,
    pub is_frozen: bool,
    pub is_active: bool,
    pub is_streaming: bool,
}

/// Drag-to-reorder & double-click warm-gold pin state machine for the 40pt bottom rail.
#[derive(Debug, Clone, Default)]
pub struct BottomRailState {
    pub items: Vec<BottomRailItem>,
    pub dragging_id: Option<String>,
    pub drag_origin_x: f64,
    pub drag_current_x: f64,
    pub drag_moved: bool,
    pub last_click_id: Option<String>,
    pub last_click_ms: u64,
}

impl BottomRailState {
    pub const DOUBLE_CLICK_MS: u64 = 380;
    pub const DRAG_THRESHOLD_PX: f64 = 6.0;

    /// Computes horizontal pill rects inside a 40pt bottom rail client rect.
    pub fn layout_pills(
        &mut self,
        rail_client: Rect,
        viewport: &RibbonViewport,
        labels: &std::collections::HashMap<String, String>,
        active_id: Option<&str>,
        streaming_ids: &std::collections::HashSet<String>,
    ) {
        self.items.clear();
        if viewport.ordered_ids.is_empty() || rail_client.is_empty() {
            return;
        }
        let pad_x = 12.0;
        let pad_y = 5.0;
        let gap = 6.0;
        let n = viewport.ordered_ids.len();
        let avail_w = (rail_client.width - pad_x * 2.0 - gap * ((n.saturating_sub(1)) as f64))
            .max(60.0);
        let pill_w = (avail_w / (n as f64)).floor().clamp(64.0, 172.0);
        let pill_h = (rail_client.height - pad_y * 2.0).max(20.0);

        for (idx, id) in viewport.ordered_ids.iter().enumerate() {
            let x = rail_client.min_x() + pad_x + (idx as f64) * (pill_w + gap);
            let y = rail_client.min_y() + pad_y;
            let is_pinned = idx < viewport.pinned_count;
            let is_frozen = viewport.frozen_ids.iter().any(|f| f == id);
            let is_visible_in_stage = viewport.visible_ids.iter().any(|v| v == id);
            let label = labels.get(id).cloned().unwrap_or_else(|| id.clone());
            self.items.push(BottomRailItem {
                entity_id: id.clone(),
                label,
                rect: Rect::new(x, y, pill_w, pill_h),
                is_visible_in_stage,
                is_pinned,
                is_frozen,
                is_active: active_id == Some(id.as_str()),
                is_streaming: streaming_ids.contains(id),
            });
        }
    }

    pub fn hit_test(&self, pt: Point) -> Option<&BottomRailItem> {
        self.items.iter().find(|it| it.rect.contains_point(pt))
    }

    /// Starts a potential click or drag gesture on mouse-down.
    pub fn on_pointer_down(&mut self, pt: Point) -> Option<String> {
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

    /// Finishes mouse-up: emits `ReorderRibbon` if dragged across slots, `TogglePinEntity` on
    /// double-click (warm-gold pin!), or `SelectEntity` on single click.
    pub fn on_pointer_up(&mut self, pt: Point, now_ms: u64) -> Option<ChromeAction> {
        let from_id = self.dragging_id.take()?;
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
    pub marquee_text: String,
    pub marquee_offset_px: f64,
    pub monitor_label: String,
    pub rail_items: Vec<BottomRailItem>,
    pub shelf_items: Vec<ShelfItem>,
    pub shelf_open: bool,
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

    use macstage_core::layout::StageLayout;
    use macstage_core::model::{Point, Rect};
    use windows_sys::Win32::Foundation::{HWND, LPARAM, LRESULT, RECT, WPARAM};
    use windows_sys::Win32::Graphics::Dwm::{
        DwmSetWindowAttribute, DWMWA_USE_IMMERSIVE_DARK_MODE, DWMWA_WINDOW_CORNER_PREFERENCE,
    };
    use windows_sys::Win32::Graphics::Gdi::{
        BeginPaint, BitBlt, CreateCompatibleBitmap, CreateCompatibleDC, CreateFontW, CreatePen,
        CreateSolidBrush, DeleteDC, DeleteObject, DrawTextW, EndPaint, FillRect, InvalidateRect,
        RoundRect, SelectObject, SetBkMode, SetTextColor, CLEARTYPE_QUALITY, CLIP_DEFAULT_PRECIS,
        DEFAULT_CHARSET, DEFAULT_PITCH, DT_END_ELLIPSIS, DT_LEFT, DT_SINGLELINE, DT_VCENTER,
        FF_SWISS, FW_MEDIUM, FW_SEMIBOLD, HDC, OUT_DEFAULT_PRECIS, PAINTSTRUCT, PS_SOLID, SRCCOPY,
        TRANSPARENT,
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
        AppendMenuW, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyMenu, DestroyWindow,
        DispatchMessageW, GetClientRect, GetCursorPos, GetMessageW, LoadCursorW, LoadIconW,
        PostMessageW, PostQuitMessage, RegisterClassExW, SetForegroundWindow,
        SetLayeredWindowAttributes, SetTimer, SetWindowPos, ShowWindow, TrackPopupMenu,
        TranslateMessage, CREATESTRUCTW, CW_USEDEFAULT, GWL_USERDATA, HWND_BOTTOM, HWND_NOTOPMOST,
        HWND_TOPMOST, IDC_ARROW, IDI_APPLICATION, LWA_ALPHA, MA_NOACTIVATE, MF_SEPARATOR,
        MF_STRING, MSG, SWP_NOACTIVATE, SWP_SHOWWINDOW, SW_HIDE,
        SW_SHOWNOACTIVATE, TPM_BOTTOMALIGN, TPM_LEFTALIGN, WM_APP, WM_CLIPBOARDUPDATE, WM_CLOSE,
        WM_COMMAND, WM_CREATE, WM_DESTROY, WM_ERASEBKGND, WM_HOTKEY, WM_LBUTTONDBLCLK,
        WM_LBUTTONDOWN, WM_LBUTTONUP, WM_MOUSEACTIVATE, WM_MOUSEMOVE, WM_PAINT, WM_QUERYENDSESSION,
        WM_RBUTTONUP, WM_TIMER, WNDCLASSEXW, WS_CLIPCHILDREN, WS_CLIPSIBLINGS, WS_EX_APPWINDOW,
        WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_OVERLAPPEDWINDOW,
        WS_POPUP,
    };

    use super::{
        ChromeAction, ChromePanelKind, ChromeRenderSnapshot, HotkeyId,
        NON_ACTIVATING_PANEL_EX_STYLE,
    };
    use crate::ui::theme::WinPalette;

    pub const WM_STAGE_TRAY: u32 = WM_APP + 42;
    pub const TIMER_MARQUEE_ID: usize = 1;
    pub const TIMER_POLL_ID: usize = 2;

    const MENU_SPATIAL: usize = 2001;
    const MENU_COL1: usize = 2002;
    const MENU_COL2: usize = 2003;
    const MENU_COL3: usize = 2004;
    const MENU_THEME: usize = 2005;
    const MENU_SHELF: usize = 2006;
    const MENU_RESTORE: usize = 2007;
    const MENU_QUIT: usize = 2008;

    static RENDER_STATE: OnceLock<Mutex<ChromeRenderSnapshot>> = OnceLock::new();
    static PENDING_ACTIONS: OnceLock<Mutex<Vec<ChromeAction>>> = OnceLock::new();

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
        tray_added: bool,
        clipboard_listening: bool,
        hotkeys_registered: Vec<HotkeyId>,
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

            for hwnd in [top_bar_hwnd, bottom_rail_hwnd, shelf_hwnd] {
                if !hwnd.is_null() {
                    unsafe {
                        SetLayeredWindowAttributes(hwnd, 0, 246, LWA_ALPHA);
                        apply_dwm_chrome_style(hwnd, true);
                    }
                }
            }
            if !spatial_hwnd.is_null() {
                unsafe {
                    apply_dwm_chrome_style(spatial_hwnd, true);
                }
            }

            let mut host = Self {
                _gdiplus: gdiplus,
                backdrop_hwnd,
                top_bar_hwnd,
                bottom_rail_hwnd,
                shelf_hwnd,
                spatial_hwnd,
                tray_added: false,
                clipboard_listening: false,
                hotkeys_registered: Vec::new(),
            };
            host.install_tray_icon();
            host.register_hotkeys();
            host.start_clipboard_listener();
            if !host.top_bar_hwnd.is_null() {
                unsafe {
                    SetTimer(host.top_bar_hwnd, TIMER_MARQUEE_ID, 33, None);
                    SetTimer(host.top_bar_hwnd, TIMER_POLL_ID, 1000, None);
                }
            }
            Some(host)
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

        /// Positions all perimeter chrome panels atomically around the active stage monitor work area.
        pub fn sync_perimeter_layout(
            &self,
            work_area: Rect,
            layout: &StageLayout,
            stage_active: bool,
            shelf_open: bool,
            is_dark: bool,
        ) {
            unsafe {
                if stage_active {
                    position_window(self.backdrop_hwnd, work_area, HWND_BOTTOM, true);
                    position_window(self.top_bar_hwnd, layout.top_bar, HWND_TOPMOST, true);
                    position_window(
                        self.bottom_rail_hwnd,
                        layout.ribbon_scroll_bar,
                        HWND_TOPMOST,
                        true,
                    );
                    if shelf_open && layout.shows_right_drawer {
                        position_window(self.shelf_hwnd, layout.right_drawer, HWND_TOPMOST, true);
                    } else if !self.shelf_hwnd.is_null() {
                        ShowWindow(self.shelf_hwnd, SW_HIDE);
                    }
                    if !self.spatial_hwnd.is_null() {
                        ShowWindow(self.spatial_hwnd, SW_HIDE);
                    }
                } else {
                    for hwnd in [
                        self.backdrop_hwnd,
                        self.top_bar_hwnd,
                        self.bottom_rail_hwnd,
                        self.shelf_hwnd,
                    ] {
                        if !hwnd.is_null() {
                            ShowWindow(hwnd, SW_HIDE);
                        }
                    }
                    if !self.spatial_hwnd.is_null() {
                        position_window(self.spatial_hwnd, work_area, HWND_NOTOPMOST, true);
                    }
                }

                for hwnd in [
                    self.top_bar_hwnd,
                    self.bottom_rail_hwnd,
                    self.shelf_hwnd,
                    self.spatial_hwnd,
                ] {
                    if !hwnd.is_null() {
                        apply_dwm_chrome_style(hwnd, is_dark);
                        InvalidateRect(hwnd, null(), 0);
                    }
                }
                if !self.backdrop_hwnd.is_null() {
                    InvalidateRect(self.backdrop_hwnd, null(), 0);
                }
            }
        }

        /// Runs the native Win32 message loop, calling `on_tick` on each timer/action pulse.
        pub fn run_event_loop<F>(&self, mut on_tick: F)
        where
            F: FnMut(&[ChromeAction], bool),
        {
            let mut msg: MSG = unsafe { zeroed() };
            unsafe {
                while GetMessageW(&mut msg, null_mut(), 0, 0) > 0 {
                    let is_clipboard = msg.message == WM_CLIPBOARDUPDATE;
                    TranslateMessage(&msg);
                    DispatchMessageW(&msg);
                    let actions = drain_pending_actions();
                    if !actions.is_empty() || is_clipboard || msg.message == WM_TIMER {
                        on_tick(&actions, is_clipboard);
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

    /// Writes text to Windows clipboard and optionally synthesizes `Ctrl+V` via `SendInput`.
    pub fn write_clipboard_and_paste(text: &str, send_ctrl_v: bool) -> Option<u32> {
        let wide = to_wide(text);
        let bytes = wide.len() * size_of::<u16>();
        unsafe {
            if OpenClipboard(null_mut()) == 0 {
                return None;
            }
            EmptyClipboard();
            let hmem = GlobalAlloc(GMEM_MOVEABLE, bytes);
            if hmem.is_null() {
                CloseClipboard();
                return None;
            }
            let dst = GlobalLock(hmem) as *mut u16;
            if !dst.is_null() {
                std::ptr::copy_nonoverlapping(wide.as_ptr(), dst, wide.len());
                GlobalUnlock(hmem);
            }
            SetClipboardData(CF_UNICODETEXT as u32, hmem);
            CloseClipboard();
            let seq = GetClipboardSequenceNumber();

            if send_ctrl_v {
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
                );
            }
            Some(seq)
        }
    }

    unsafe fn apply_dwm_chrome_style(hwnd: HWND, is_dark: bool) {
        let dark: i32 = if is_dark { 1 } else { 0 };
        let _ = DwmSetWindowAttribute(
            hwnd,
            DWMWA_USE_IMMERSIVE_DARK_MODE as u32,
            &dark as *const i32 as *const _,
            size_of::<i32>() as u32,
        );
        // DWMWCP_ROUND = 2 (Windows 11 native rounded corners)
        let corner: i32 = 2;
        let _ = DwmSetWindowAttribute(
            hwnd,
            DWMWA_WINDOW_CORNER_PREFERENCE as u32,
            &corner as *const i32 as *const _,
            size_of::<i32>() as u32,
        );
    }

    unsafe fn position_window(hwnd: HWND, rect: Rect, insert_after: HWND, show: bool) {
        if hwnd.is_null() {
            return;
        }
        let flags = SWP_NOACTIVATE | if show { SWP_SHOWWINDOW } else { 0 };
        SetWindowPos(
            hwnd,
            insert_after,
            rect.min_x().round() as i32,
            rect.min_y().round() as i32,
            rect.width.round().max(1.0) as i32,
            rect.height.round().max(1.0) as i32,
            flags,
        );
        if show {
            ShowWindow(hwnd, SW_SHOWNOACTIVATE);
        }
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
                            ChromeAction::SetViewMode(macstage_core::model::ViewMode::Spatial)
                        }
                        HotkeyId::Stage1Col => ChromeAction::SetColumns(1),
                        HotkeyId::Stage2Col => ChromeAction::SetColumns(2),
                        HotkeyId::Stage3Col => ChromeAction::SetColumns(3),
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
                    MENU_SPATIAL => push_action(ChromeAction::SetViewMode(
                        macstage_core::model::ViewMode::Spatial,
                    )),
                    MENU_COL1 => push_action(ChromeAction::SetColumns(1)),
                    MENU_COL2 => push_action(ChromeAction::SetColumns(2)),
                    MENU_COL3 => push_action(ChromeAction::SetColumns(3)),
                    MENU_THEME => push_action(ChromeAction::ToggleTheme),
                    MENU_SHELF => push_action(ChromeAction::ToggleShelf),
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
                if kind_raw == ChromePanelKind::BottomRail as isize {
                    if let Some(cell) = RENDER_STATE.get() {
                        if let Ok(snap) = cell.lock() {
                            if let Some(hit) = snap
                                .rail_items
                                .iter()
                                .find(|it| it.rect.contains_point(Point::new(x, y)))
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

        if kind_raw == ChromePanelKind::TopBar as isize {
            let header = format!(
                "STAGE  ·  {}  ·  {}  ·  {} Col",
                snap.monitor_label,
                snap.theme.title(),
                snap.columns
            );
            let mut top_rc = RECT {
                left: 16,
                top: 10,
                right: rc.right - 16,
                bottom: 42,
            };
            SetTextColor(hdc, palette.accent.to_colorref());
            let w_header = to_wide(&header);
            DrawTextW(
                hdc,
                w_header.as_ptr(),
                -1,
                &mut top_rc,
                DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS,
            );

            let mut marquee_rc = RECT {
                left: 16 - (snap.marquee_offset_px.round() as i32 % 480),
                top: 48,
                right: rc.right - 16,
                bottom: rc.bottom - 10,
            };
            SetTextColor(hdc, palette.text_primary.to_colorref());
            let w_marquee = to_wide(&snap.marquee_text);
            DrawTextW(
                hdc,
                w_marquee.as_ptr(),
                -1,
                &mut marquee_rc,
                DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS,
            );
        } else if kind_raw == ChromePanelKind::BottomRail as isize {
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
                let label = format!("{}{}", prefix, item.label);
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
        }

        SelectObject(hdc, old_font);
        DeleteObject(font);
    }
}
