//! Universal Windows top-level window discovery with Win32 style/ex-style probing,
//! UWP `ApplicationFrameWindow` child `Windows.UI.Core.CoreWindow` resolution, DWM cloaked
//! filtering, invisible shadow-border compensation, Win32/UWP/Electron/Chromium/Qt/Java/WPF/
//! WinForms/Terminal classification, and graceful UIPI elevated-process fallback.

use std::collections::{BTreeMap, HashMap};

use macstage_core::capability::{
    classify_window_class, classify_window_role, is_media_lightbox_title,
    is_system_overlay_window_class_name, is_transient_menu_window_class_name, pre_classify_window,
    PreClassifyInput, ResizableHint, WindowClass, WindowClassInput, WindowRole,
};
use macstage_core::layout::DwmBorderInsets;
use macstage_core::model::{AppWindowInfo, BundleId, Rect, RunningApp};
use serde::{Deserialize, Serialize};

use super::dpi::DpiScale;

/// Opaque Win32 `HWND` represented portably as `u64`.
pub type RawHwnd = u64;

/// Portable Win32 `GWL_STYLE` / `GWL_EXSTYLE` bit constants matching `WinUser.h`.
pub const STYLE_WS_POPUP: u32 = 0x8000_0000;
pub const STYLE_WS_CAPTION: u32 = 0x00C0_0000;
pub const STYLE_WS_SYSMENU: u32 = 0x0008_0000;
pub const STYLE_WS_THICKFRAME: u32 = 0x0004_0000;
pub const STYLE_WS_MINIMIZEBOX: u32 = 0x0002_0000;
pub const STYLE_WS_MAXIMIZEBOX: u32 = 0x0001_0000;

pub const EXSTYLE_WS_EX_DLGMODALFRAME: u32 = 0x0000_0001;
pub const EXSTYLE_WS_EX_TOPMOST: u32 = 0x0000_0008;
pub const EXSTYLE_WS_EX_TOOLWINDOW: u32 = 0x0000_0080;
pub const EXSTYLE_WS_EX_APPWINDOW: u32 = 0x0004_0000;
pub const EXSTYLE_WS_EX_NOACTIVATE: u32 = 0x0800_0000;

/// Portable Win32 `GWL_STYLE`, `GWL_EXSTYLE`, and `GetWindow(GW_OWNER)` probe snapshot.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct WindowStyleProbe {
    pub style: u32,
    pub ex_style: u32,
    pub owner_hwnd: Option<RawHwnd>,
    /// `WS_THICKFRAME` — sizing border.
    pub has_thick_frame: bool,
    /// `WS_MAXIMIZEBOX` — maximize button enabled.
    pub has_maximize_box: bool,
    /// `WS_POPUP` — pop-up style (dialogs, frameless Electron/CEF, splash screens).
    pub is_popup: bool,
    /// `WS_CAPTION` — title bar / caption present.
    pub has_caption: bool,
    /// `WS_EX_TOOLWINDOW`
    pub is_tool_window: bool,
    /// `WS_EX_APPWINDOW`
    pub is_app_window: bool,
    /// `WS_EX_TOPMOST`
    pub is_topmost: bool,
    /// `WS_EX_DLGMODALFRAME` — modal dialog border.
    pub is_dlg_modal_frame: bool,
    /// `WS_EX_NOACTIVATE` — non-activating floating overlay/IME/OSD.
    pub is_no_activate: bool,
}

impl Default for WindowStyleProbe {
    fn default() -> Self {
        Self::standard_resizable()
    }
}

impl WindowStyleProbe {
    /// Decodes raw Win32 `GWL_STYLE`, `GWL_EXSTYLE`, and `GW_OWNER` into structured flags.
    pub fn from_raw(style: u32, ex_style: u32, owner_hwnd: Option<RawHwnd>) -> Self {
        let owner = owner_hwnd.filter(|&h| h != 0);
        Self {
            style,
            ex_style,
            owner_hwnd: owner,
            has_thick_frame: (style & STYLE_WS_THICKFRAME) != 0,
            has_maximize_box: (style & STYLE_WS_MAXIMIZEBOX) != 0,
            is_popup: (style & STYLE_WS_POPUP) != 0,
            has_caption: (style & STYLE_WS_CAPTION) == STYLE_WS_CAPTION,
            is_tool_window: (ex_style & EXSTYLE_WS_EX_TOOLWINDOW) != 0,
            is_app_window: (ex_style & EXSTYLE_WS_EX_APPWINDOW) != 0,
            is_topmost: (ex_style & EXSTYLE_WS_EX_TOPMOST) != 0,
            is_dlg_modal_frame: (ex_style & EXSTYLE_WS_EX_DLGMODALFRAME) != 0,
            is_no_activate: (ex_style & EXSTYLE_WS_EX_NOACTIVATE) != 0,
        }
    }

    /// Standard resizable top-level desktop window (`WS_CAPTION | WS_THICKFRAME | WS_MAXIMIZEBOX`).
    pub fn standard_resizable() -> Self {
        Self::from_raw(
            STYLE_WS_CAPTION | STYLE_WS_THICKFRAME | STYLE_WS_MAXIMIZEBOX,
            EXSTYLE_WS_EX_APPWINDOW,
            None,
        )
    }

    /// Frameless resizable window (Electron / custom-chrome Chromium / borderless Qt/WPF).
    pub fn frameless_resizable() -> Self {
        Self::from_raw(
            STYLE_WS_POPUP | STYLE_WS_THICKFRAME | STYLE_WS_MAXIMIZEBOX,
            EXSTYLE_WS_EX_APPWINDOW,
            None,
        )
    }

    /// Fixed-size utility or settings window (caption present, no `WS_THICKFRAME` or `WS_MAXIMIZEBOX`).
    pub fn fixed_size_window() -> Self {
        Self::from_raw(STYLE_WS_CAPTION, EXSTYLE_WS_EX_APPWINDOW, None)
    }

    /// Owned modal dialog (`WS_POPUP | WS_CAPTION`, `WS_EX_DLGMODALFRAME`).
    pub fn modal_dialog(owner_hwnd: RawHwnd) -> Self {
        Self::from_raw(
            STYLE_WS_POPUP | STYLE_WS_CAPTION,
            EXSTYLE_WS_EX_DLGMODALFRAME,
            Some(owner_hwnd),
        )
    }

    /// Floating non-activating overlay/OSD/palette window.
    pub fn floating_overlay(owner_hwnd: Option<RawHwnd>) -> Self {
        Self::from_raw(
            STYLE_WS_POPUP,
            EXSTYLE_WS_EX_TOOLWINDOW | EXSTYLE_WS_EX_NOACTIVATE | EXSTYLE_WS_EX_TOPMOST,
            owner_hwnd,
        )
    }

    /// Transient Win32 menu / dropdown / tooltip popup (`WS_POPUP`, `WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE`).
    pub fn transient_menu() -> Self {
        Self::from_raw(
            STYLE_WS_POPUP,
            EXSTYLE_WS_EX_TOOLWINDOW | EXSTYLE_WS_EX_NOACTIVATE,
            None,
        )
    }

    /// Close-only secondary media lightbox / image-or-video preview sub-window
    /// (`WS_POPUP | WS_CAPTION | WS_SYSMENU`, no minimize/maximize/thickframe).
    pub fn media_lightbox(owner_hwnd: Option<RawHwnd>) -> Self {
        Self::from_raw(STYLE_WS_POPUP | STYLE_WS_CAPTION | STYLE_WS_SYSMENU, 0, owner_hwnd)
    }

    /// True if `WS_MINIMIZEBOX` is set.
    #[inline]
    pub fn has_minimize_box(&self) -> bool {
        (self.style & STYLE_WS_MINIMIZEBOX) != 0
    }

    /// True if `WS_SYSMENU` is set.
    #[inline]
    pub fn has_sys_menu(&self) -> bool {
        (self.style & STYLE_WS_SYSMENU) != 0
    }

    /// True if Win32 styles indicate a close-only secondary window (no minimize, maximize, or sizing border).
    #[inline]
    pub fn is_close_only_style(&self) -> bool {
        (self.has_caption || self.has_sys_menu())
            && !self.has_maximize_box
            && !self.has_minimize_box()
            && !self.has_thick_frame
    }

    /// True if Win32 window styles indicate the window can be resized by the window manager.
    #[inline]
    pub fn is_resizable_hint(&self) -> bool {
        self.has_thick_frame || self.has_maximize_box
    }

    /// True if Win32 styles mark this window as a dialog, utility palette, or floating popup.
    #[inline]
    pub fn is_dialog_or_floating_hint(&self) -> bool {
        self.is_dlg_modal_frame
            || self.is_no_activate
            || (self.is_tool_window && !self.is_app_window)
            || (self.is_popup && !self.has_thick_frame && !self.is_app_window)
    }

    #[inline]
    pub fn has_owner(&self) -> bool {
        self.owner_hwnd.is_some()
    }
}

/// Runtime architecture classification of a discovered Windows window.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum WindowRuntimeKind {
    Win32,
    Uwp,
    Electron,
    Chromium,
    Qt,
    Java,
    Wpf,
    WinForms,
    Terminal,
    Elevated,
    Unknown,
}

/// Snapshot of a top-level Windows window with Win32 style probes, UWP child CoreWindow
/// resolution, DWM bounds, and runtime metadata.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DiscoveredWindow {
    pub hwnd: RawHwnd,
    pub pid: u32,
    pub title: String,
    pub class_name: String,
    pub process_path: String,
    pub process_name: String,
    #[serde(default)]
    pub app_display_name: Option<String>,
    pub bundle_id: String,
    /// Outer window rect from `GetWindowRect` (includes Windows 10/11 invisible drop-shadow border).
    pub outer_rect: Rect,
    /// Visible window frame from `DwmGetWindowAttribute(DWMWA_EXTENDED_FRAME_BOUNDS)`.
    pub visible_rect: Rect,
    /// Invisible DWM shadow-border insets computed via `macstage_core::layout::DwmBorderInsets`.
    pub dwm_insets: DwmBorderInsets,
    /// True if `DWMWA_CLOAKED != 0` (e.g. UWP background shell or window on another Virtual Desktop).
    pub is_cloaked: bool,
    pub is_visible: bool,
    pub is_minimized: bool,
    pub is_maximized: bool,
    pub is_tool_window: bool,
    pub is_app_window: bool,
    pub is_topmost: bool,
    pub is_elevated: bool,
    pub has_owner: bool,
    /// Raw owner window handle from `GetWindow(GW_OWNER)` when owned.
    #[serde(default)]
    pub owner_hwnd: Option<RawHwnd>,
    /// Detailed Win32 `GWL_STYLE` / `GWL_EXSTYLE` / `GW_OWNER` capability probe.
    #[serde(default)]
    pub style_probe: WindowStyleProbe,
    /// For UWP `ApplicationFrameWindow`, true if a live `Windows.UI.Core.CoreWindow` child exists.
    #[serde(default = "default_true")]
    pub uwp_has_core_window: bool,
    /// Resolved real UWP child process ID when hosted inside `ApplicationFrameHost.exe`.
    #[serde(default)]
    pub uwp_child_pid: Option<u32>,
    pub runtime_kind: WindowRuntimeKind,
    pub dpi: DpiScale,
}

fn default_true() -> bool {
    true
}

impl DiscoveredWindow {
    /// Convenience constructor for deterministic simulation, `--self-test`, and tests.
    #[allow(clippy::too_many_arguments)]
    pub fn simulated(
        hwnd: RawHwnd,
        pid: u32,
        process_name: &str,
        title: &str,
        class_name: &str,
        visible_rect: Rect,
        dwm_insets: DwmBorderInsets,
        dpi: DpiScale,
        style_probe: WindowStyleProbe,
        is_elevated: bool,
    ) -> Self {
        let outer_rect = dwm_insets.compensate_target(visible_rect);
        let runtime_kind = classify_runtime_kind(class_name, process_name, is_elevated);
        let is_uwp = runtime_kind == WindowRuntimeKind::Uwp;
        Self {
            hwnd,
            pid,
            title: title.to_string(),
            class_name: class_name.to_string(),
            process_path: format!(r"C:\Apps\{}\{}.exe", process_name, process_name),
            process_name: process_name.to_string(),
            app_display_name: None,
            bundle_id: canonical_bundle_id(process_name, title),
            outer_rect,
            visible_rect,
            dwm_insets,
            is_cloaked: false,
            is_visible: true,
            is_minimized: false,
            is_maximized: false,
            is_tool_window: style_probe.is_tool_window,
            is_app_window: style_probe.is_app_window,
            is_topmost: style_probe.is_topmost,
            is_elevated,
            has_owner: style_probe.has_owner(),
            owner_hwnd: style_probe.owner_hwnd,
            style_probe,
            uwp_has_core_window: is_uwp,
            uwp_child_pid: None,
            runtime_kind,
            dpi,
        }
    }

    /// True if this window's Win32 style flags allow resizing.
    #[inline]
    pub fn is_resizable_hint(&self) -> bool {
        self.style_probe.is_resizable_hint()
    }

    /// Converts Win32 `GWL_STYLE`/`GWL_EXSTYLE`/UIPI state into a `macstage_core::capability::ResizableHint`.
    pub fn to_resizable_hint(&self) -> ResizableHint {
        if self.is_elevated {
            ResizableHint::access_denied()
        } else if !self.style_probe.is_resizable_hint() {
            ResizableHint::fixed()
        } else {
            ResizableHint::resizable(true, true)
        }
    }

    /// Classifies this window universally (Main vs Sheet vs Popup vs Utility) via
    /// `macstage_core::capability::classify_window_role` (zero hardcoded app names).
    pub fn classify_role(&self, parent_rect: Option<Rect>) -> WindowRole {
        let has_owner = self.has_owner || self.owner_hwnd.is_some();
        let is_dialog_or_floating = self.style_probe.is_dialog_or_floating_hint()
            || (self.is_tool_window && !self.is_app_window);
        let is_sheet = self.style_probe.is_dlg_modal_frame && has_owner;
        let is_main_candidate = self.is_app_window
            || (!self.is_tool_window
                && !has_owner
                && !self.style_probe.is_dlg_modal_frame
                && !self.style_probe.is_no_activate);
        classify_window_role(
            is_main_candidate,
            has_owner,
            is_dialog_or_floating,
            is_sheet,
            self.visible_rect,
            parent_rect,
        )
    }

    /// True if this window is an owned popup/dialog/floating child window of another app.
    #[inline]
    pub fn is_popup_or_dialog(&self) -> bool {
        !matches!(self.classify_role(None), WindowRole::Main)
    }

    /// Classifies this window into the Round 5 5-class taxonomy (`BUG-111..115`, `INV-060`).
    #[inline]
    pub fn classify_window_class(
        &self,
        self_pid: u32,
        has_main_sibling: bool,
        parent_rect: Option<Rect>,
    ) -> WindowClass {
        classify_win32_window_class(self, self_pid, has_main_sibling, parent_rect)
    }
}

/// System/shell window classes that must never be tiled, adopted, or borrowed by Stage.
const IGNORED_WINDOW_CLASSES: &[&str] = &[
    "Progman",
    "WorkerW",
    "Shell_TrayWnd",
    "Shell_SecondaryTrayWnd",
    "NotifyIconOverflowWindow",
    "TopLevelWindowForOverflowXamlIsland",
    "Windows.UI.Core.CoreWindow",
    "Windows.UI.Input.InputSite.WindowClass",
    "Windows.UI.Notifications.Toast",
    "Shell_InputSwitchTopLevelWindow",
    "IME",
    "MSCTFIME UI",
    "TaskListThumbnailWnd",
    "TaskSwitcherWnd",
    "TaskSwitcherOverlayWnd",
    "MultitaskingViewFrame",
    "ForegroundStaging",
    "ApplicationManager_DesktopShellWindow",
    "XamlExplorerHostIslandWindow",
    "EdgeUiInputTopWndClass",
    "ApplicationFrameInputSinkWindow",
    "NotifyIconWindow",
    "Shell_Dim",
    "StageBackdropWnd",
    "StageTopBarWnd",
    "StageBottomRailWnd",
    "StageShelfWnd",
    "StageSpatialWnd",
    "StageNotificationWnd",
];

/// Win32 transient menu / browser dropdown / tooltip window classes filtered in O(1) (`BUG-111`, `BUG-113`).
const TRANSIENT_MENU_WINDOW_CLASSES: &[&str] = &[
    "#32768",
    "Chrome_WidgetWin_2",
    "tooltips_class32",
    "Tooltip",
    "SysShadow",
    "ComboLBox",
    "DropDown",
    "PopupHost",
    "Xaml_WindowedPopupClass",
    "Net UI Tool Window",
    "MozillaDropShadowWindowClass",
    "Qt5QWindowPopupDropShadowSaveBits",
    "Qt6QWindowPopupDropShadowSaveBits",
    "Qt5QWindowToolTipDropShadowSaveBits",
    "Qt6QWindowToolTipDropShadowSaveBits",
];

/// Windows system shell overlay executable stems (Start Menu, Search, IME/Emoji, Snipping)
/// that must never be adopted or tiled into Stage (`BUG-081` `.ignoreNonManageable`).
const IGNORED_SHELL_PROCESS_STEMS: &[&str] = &[
    "searchhost",
    "searchapp",
    "startmenuexperiencehost",
    "shellexperiencehost",
    "textinputhost",
    "lockapp",
    "screenclippinghost",
];

/// Classifies ANY unfamiliar Windows window's UI framework/runtime from Win32 class name,
/// executable name, and privilege elevation state.
pub fn classify_runtime_kind(
    class_name: &str,
    process_name: &str,
    is_elevated: bool,
) -> WindowRuntimeKind {
    if is_elevated {
        return WindowRuntimeKind::Elevated;
    }
    let lower_proc = process_name.trim().to_ascii_lowercase();
    let stem = lower_proc.strip_suffix(".exe").unwrap_or(&lower_proc);
    let lower_cls = class_name.to_ascii_lowercase();

    if class_name.eq_ignore_ascii_case("ApplicationFrameWindow")
        || stem == "applicationframehost"
    {
        return WindowRuntimeKind::Uwp;
    }
    if lower_cls == "cascadia_hosting_window_class"
        || lower_cls == "consolewindowclass"
        || lower_cls == "mintty"
        || lower_cls == "putty"
        || lower_cls == "virtualconsoleclass"
        || lower_cls.starts_with("org.wezfurlong.wezterm")
        || matches!(
            stem,
            "windowsterminal" | "wt" | "mintty" | "putty" | "alacritty" | "wezterm-gui" | "conemu64"
        )
    {
        return WindowRuntimeKind::Terminal;
    }
    if class_name.starts_with("Chrome_WidgetWin_") {
        let is_browser = matches!(
            stem,
            "chrome" | "msedge" | "brave" | "opera" | "vivaldi" | "arc" | "chromium"
        );
        return if is_browser {
            WindowRuntimeKind::Chromium
        } else {
            WindowRuntimeKind::Electron
        };
    }
    if lower_cls.starts_with("qt5qwindow")
        || lower_cls.starts_with("qt6qwindow")
        || (lower_cls.starts_with("qt") && lower_cls.contains("qwindow"))
        || lower_cls == "qwidget"
    {
        return WindowRuntimeKind::Qt;
    }
    if lower_cls.starts_with("sunawt")
        || lower_cls.starts_with("glasswndclass")
        || matches!(stem, "java" | "javaw")
    {
        return WindowRuntimeKind::Java;
    }
    if class_name.starts_with("HwndWrapper[") {
        return WindowRuntimeKind::Wpf;
    }
    if class_name.starts_with("WindowsForms10.") {
        return WindowRuntimeKind::WinForms;
    }
    if !class_name.is_empty() {
        WindowRuntimeKind::Win32
    } else {
        WindowRuntimeKind::Unknown
    }
}

/// Maps a Windows executable stem (e.g. `"Claude"`, `"WeChat"`, `"Code"`, or ANY unfamiliar
/// third-party executable) into a canonical non-colliding Stage `bundle_id`.
pub fn canonical_bundle_id(process_name: &str, window_title: &str) -> String {
    let lower = process_name.trim().to_ascii_lowercase();
    let stem = lower.strip_suffix(".exe").unwrap_or(&lower);
    match stem {
        "stage" | "stage-win" | "macstage" => BundleId::MAC_STAGE.to_string(),
        "antigravity" => BundleId::ANTIGRAVITY.to_string(),
        "claude" | "claude-desktop" => BundleId::CLAUDE.to_string(),
        "wechat" | "weixin" => BundleId::WECHAT.to_string(),
        "wxwork" | "wecom" => "com.tencent.WeWork".to_string(),
        "chrome" => BundleId::CHROME.to_string(),
        "flclash" => BundleId::FLCLASH.to_string(),
        "magpie" => BundleId::MAGPIE.to_string(),
        "omp" => BundleId::OMP_CLI.to_string(),
        "codex" => BundleId::CODEX_CLI.to_string(),
        "cursor" => "cursor".to_string(),
        "windsurf" => "com.codeium.windsurf".to_string(),
        "trae" | "traecn" => "trae".to_string(),
        "opencode" => "opencode".to_string(),
        "zcode" => "zcode".to_string(),
        "chatgpt" => "com.openai.chat".to_string(),
        "doubao" => "doubao".to_string(),
        "workbuddy" => "workbuddy".to_string(),
        "code" => "com.microsoft.VSCode".to_string(),
        "msedge" => "com.microsoft.Edge".to_string(),
        "windowsterminal" | "wt" => "com.microsoft.WindowsTerminal".to_string(),
        "explorer" => "com.microsoft.Explorer".to_string(),
        "applicationframehost" => {
            // UWP host process fallback when child CoreWindow process image is unavailable:
            // preserve clean ASCII slugs AND disambiguate non-ASCII / CJK titles via FNV-1a-64
            // so distinct UWP apps ("设置" vs "计算器") NEVER collide (`INV-041c`).
            let trimmed = window_title.trim();
            if trimmed.is_empty() {
                return "uwp.untitled".to_string();
            }
            let has_non_ascii = !trimmed.is_ascii();
            let slug: String = trimmed
                .to_ascii_lowercase()
                .chars()
                .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
                .collect();
            let slug = slug.trim_matches('-');
            if !has_non_ascii && !slug.is_empty() {
                format!("uwp.{}", slug)
            } else {
                let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
                for &b in trimmed.as_bytes() {
                    hash ^= b as u64;
                    hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
                }
                if slug.is_empty() {
                    format!("uwp.u-{:016x}", hash)
                } else {
                    format!("uwp.{}-{:016x}", slug, hash)
                }
            }
        }
        "" => "win32.unknown".to_string(),
        other => format!("win32.{}", other),
    }
}

/// Extracts the clean executable name stem from a full Win32 image path (`C:\...\Claude.exe` -> `Claude`).
pub fn process_stem_from_path(path: &str) -> String {
    let file = path
        .rsplit(|c| c == '\\' || c == '/')
        .next()
        .unwrap_or(path)
        .trim();
    if let Some(stripped) = file.strip_suffix(".exe").or_else(|| file.strip_suffix(".EXE")) {
        stripped.to_string()
    } else {
        file.to_string()
    }
}

/// O(1) Win32 5-class smart window classifier unifying `macstage_core::capability::{pre_classify_window, classify_window_class}`
/// (`BUG-111..115`, `INV-060`, `INV-062`).
///
/// Guarantees:
/// - O(1) filters Win32 system overlays/notifications/IME/Stage chrome -> `SystemOverlayOrNotification`.
/// - O(1) filters transient Win32 menus (`#32768`, `Chrome_WidgetWin_2`, `DropDown`, tooltips),
///   untitled `WS_POPUP`, `WS_EX_TOOLWINDOW`/`WS_EX_NOACTIVATE` overlays -> `TransientMenuOrPopover`.
/// - Accurately separates secondary same-process image/video previews (media title/extension or
///   close-only sub-window without minimize/maximize) & owned dialogs -> `MediaLightbox`.
/// - Classifies manageable primary windows into `AdaptiveMain` vs `FixedConstraintMain`.
pub fn classify_win32_window_class(
    w: &DiscoveredWindow,
    self_pid: u32,
    has_main_sibling: bool,
    parent_rect: Option<Rect>,
) -> WindowClass {
    if w.hwnd == 0 || w.pid == 0 || (self_pid != 0 && w.pid == self_pid) || !w.is_visible || w.is_cloaked {
        return WindowClass::SystemOverlayOrNotification;
    }
    if IGNORED_WINDOW_CLASSES
        .iter()
        .any(|&cls| cls.eq_ignore_ascii_case(&w.class_name))
        || is_system_overlay_window_class_name(&w.class_name)
    {
        return WindowClass::SystemOverlayOrNotification;
    }
    let proc_lower = w.process_name.trim().to_ascii_lowercase();
    let proc_stem = proc_lower.strip_suffix(".exe").unwrap_or(&proc_lower);
    if IGNORED_SHELL_PROCESS_STEMS.contains(&proc_stem) {
        return WindowClass::SystemOverlayOrNotification;
    }
    if w.class_name.eq_ignore_ascii_case("ApplicationFrameWindow") && !w.uwp_has_core_window {
        return WindowClass::SystemOverlayOrNotification;
    }

    if TRANSIENT_MENU_WINDOW_CLASSES
        .iter()
        .any(|&cls| cls.eq_ignore_ascii_case(&w.class_name))
        || is_transient_menu_window_class_name(&w.class_name)
    {
        return WindowClass::TransientMenuOrPopover;
    }

    let is_tool = (w.is_tool_window || w.style_probe.is_tool_window) && !w.is_app_window;
    let is_no_act = w.style_probe.is_no_activate && !w.is_app_window;
    if is_tool || is_no_act {
        return WindowClass::TransientMenuOrPopover;
    }

    let title_empty = w.title.trim().is_empty();
    if title_empty {
        return WindowClass::TransientMenuOrPopover;
    }

    let has_owner = w.has_owner || w.owner_hwnd.is_some();
    let is_dialog_or_floating = w.style_probe.is_dialog_or_floating_hint() || is_tool;
    let is_modal = w.style_probe.is_dlg_modal_frame;

    // Minimized windows report Win32 iconic sentinel bounds `(-32000, -32000)`.
    if w.is_minimized {
        if (has_owner || is_modal) && !w.is_app_window {
            return WindowClass::MediaLightbox;
        }
        if has_main_sibling
            && (is_media_lightbox_title(&w.title) || w.style_probe.is_close_only_style())
        {
            return WindowClass::MediaLightbox;
        }
        return if w.is_resizable_hint() {
            WindowClass::AdaptiveMain
        } else {
            WindowClass::FixedConstraintMain
        };
    }

    let logical = w.dpi.physical_to_logical_rect(w.visible_rect);
    let logical_parent = parent_rect.map(|pr| w.dpi.physical_to_logical_rect(pr));
    let pre = PreClassifyInput {
        is_own_app: self_pid != 0 && w.pid == self_pid,
        is_regular_app: true,
        is_on_screen: w.is_visible,
        layer: 0,
        alpha: 1.0,
        sharing_state: 1,
        rect: logical,
        title: w.title.clone(),
        bundle_id: w.bundle_id.clone(),
        owner_name: w.process_name.clone(),
        has_main_sibling,
        is_quicklook_or_pip: false,
        window_class_name: w.class_name.clone(),
        is_tool_or_no_activate: is_tool || is_no_act,
        is_cloaked: w.is_cloaked,
    };

    if let Some(fast) = pre_classify_window(&pre) {
        return fast;
    }

    // Secondary close-only same-process window (no minimize/maximize/thickframe) -> MediaLightbox.
    if has_main_sibling
        && w.style_probe.is_close_only_style()
        && (has_owner || !w.is_app_window || w.style_probe.is_popup)
    {
        return WindowClass::MediaLightbox;
    }

    let is_standard = w.is_app_window && !has_owner && !is_dialog_or_floating && !is_modal;
    let has_close_button = w.style_probe.has_caption || w.style_probe.has_sys_menu();
    let class_input = WindowClassInput {
        pre,
        role: "AXWindow".to_string(),
        subrole: if is_standard {
            "AXStandardWindow".to_string()
        } else {
            String::new()
        },
        is_modal,
        is_sheet: is_modal && has_owner,
        is_main: is_standard && !has_main_sibling,
        has_owner: has_owner && !w.is_app_window,
        is_dialog_or_floating: is_dialog_or_floating && !w.is_app_window,
        is_utility_palette: is_tool || is_no_act,
        is_native_fullscreen: false,
        has_close_button,
        has_zoom_button: w.style_probe.has_maximize_box,
        has_minimize_button: w.style_probe.has_minimize_box(),
        has_fullscreen_button: w.style_probe.has_maximize_box,
        size_settable: Some(w.style_probe.is_resizable_hint()),
        parent_rect: logical_parent,
        learned_caps: None,
    };
    classify_window_class(&class_input)
}

/// Classifies a full Win32 window snapshot into the 5-class taxonomy, automatically resolving
/// per-PID primary sibling presence so secondary image/video previews & transient menus are
/// accurately separated from main workspace windows (`BUG-111..115`).
pub fn classify_discovered_windows(
    windows: &[DiscoveredWindow],
    self_pid: u32,
) -> HashMap<RawHwnd, WindowClass> {
    let mut primary_by_pid: HashMap<(u32, &str), (RawHwnd, f64, Rect)> = HashMap::new();
    for w in windows {
        let single_class = classify_win32_window_class(w, self_pid, false, None);
        if !single_class.is_tileable_main() || is_media_lightbox_title(&w.title) {
            continue;
        }
        let area = if w.is_minimized {
            1.0
        } else {
            let l = w.dpi.physical_to_logical_rect(w.visible_rect);
            (l.width * l.height).max(1.0)
        };
        let replace = match primary_by_pid.get(&(w.pid, w.bundle_id.as_str())) {
            None => true,
            Some((_, best_area, _)) => area > *best_area,
        };
        if replace {
            primary_by_pid.insert((w.pid, w.bundle_id.as_str()), (w.hwnd, area, w.visible_rect));
        }
    }

    let rect_by_hwnd: HashMap<RawHwnd, Rect> =
        windows.iter().map(|w| (w.hwnd, w.visible_rect)).collect();

    let mut out = HashMap::with_capacity(windows.len());
    for w in windows {
        let primary = primary_by_pid.get(&(w.pid, w.bundle_id.as_str()));
        let has_main_sibling = primary.map(|(p_hwnd, _, _)| *p_hwnd != w.hwnd).unwrap_or(false);
        let parent_rect = w
            .owner_hwnd
            .and_then(|oh| rect_by_hwnd.get(&oh).copied())
            .or_else(|| {
                if has_main_sibling {
                    primary.map(|(_, _, pr)| *pr)
                } else {
                    None
                }
            });
        let class = classify_win32_window_class(w, self_pid, has_main_sibling, parent_rect);
        out.insert(w.hwnd, class);
    }
    out
}

/// Pure manageability predicate deciding whether a discovered Windows window belongs on Stage.
///
/// Enforces:
/// - Excludes Stage's own PID, invisible windows, `DWMWA_CLOAKED` (other Virtual Desktops / suspended UWP),
/// - Excludes ghost UWP `ApplicationFrameWindow` shells that have no active `Windows.UI.Core.CoreWindow` child,
/// - Excludes Win32 transient menus/popups (`#32768`, `Chrome_WidgetWin_2`, `WS_POPUP` untitled, tooltips),
/// - Excludes pure `WS_EX_TOOLWINDOW` / `WS_EX_NOACTIVATE` overlays unless explicitly `WS_EX_APPWINDOW`,
/// - Excludes owned transient dialogs / modal sheets / media lightboxes (`has_owner && !is_app_window`),
/// - Excludes Windows shell / taskbar / system notification / Stage chrome classes,
/// - Excludes tiny transient tooltips/bubbles smaller than `StageLayout::MIN_MANAGEABLE_WINDOW_*` in logical DIPs.
pub fn should_manage_window(w: &DiscoveredWindow, self_pid: u32) -> bool {
    classify_win32_window_class(w, self_pid, false, None).is_tileable_main()
}

/// Groups manageable Windows main windows (`AdaptiveMain` & `FixedConstraintMain` ONLY — never
/// transient menus, system overlays, or secondary media lightboxes!) into cross-platform
/// `macstage_core::model::RunningApp` entries suitable for `macstage_core::merger::EntityMerger`.
pub fn windows_to_running_apps(
    windows: &[DiscoveredWindow],
    self_pid: u32,
    foreground_hwnd: Option<RawHwnd>,
) -> Vec<RunningApp> {
    let classes = classify_discovered_windows(windows, self_pid);
    // Group by (bundle_id, pid) deterministically so multi-window apps expose all primary windows.
    let mut grouped: BTreeMap<(String, u32), Vec<&DiscoveredWindow>> = BTreeMap::new();
    for w in windows {
        if classes
            .get(&w.hwnd)
            .copied()
            .map(WindowClass::creates_stage_entity)
            .unwrap_or(false)
        {
            grouped
                .entry((w.bundle_id.clone(), w.pid))
                .or_default()
                .push(w);
        }
    }

    let mut apps = Vec::with_capacity(grouped.len());
    for ((bundle_id, pid), group) in grouped {
        let first = group[0];
        let is_active = foreground_hwnd
            .map(|fg| group.iter().any(|w| w.hwnd == fg))
            .unwrap_or(false);
        let app_windows: Vec<AppWindowInfo> = group
            .iter()
            .map(|w| AppWindowInfo {
                window_id: w.hwnd,
                title: w.title.clone(),
                bounds: w.visible_rect,
            })
            .collect();
        let display_name = if let Some(name) = &first.app_display_name {
            name.clone()
        } else if !first.process_name.is_empty()
            && !first
                .process_name
                .eq_ignore_ascii_case("ApplicationFrameHost")
        {
            first.process_name.clone()
        } else {
            first.title.clone()
        };
        let bundle_path = bundle_id.strip_prefix("webapp.")
            .map(|id| format!("shell:AppsFolder\\{id}")).unwrap_or_else(|| first.process_path.clone());
        apps.push(RunningApp {
            pid,
            name: display_name,
            bundle_id,
            app_path: bundle_path,
            is_active,
            window_count: app_windows.len(),
            primary_window_id: Some(first.hwnd),
            window_title: first.title.clone(),
            bounds: Some(first.visible_rect),
            windows: Some(app_windows),
        });
    }
    apps
}

/// Chromium installs a window-specific shell identity for standalone web apps.
#[cfg(windows)]
unsafe fn web_app_identity(hwnd: windows::Win32::Foundation::HWND, title: &str) -> Option<(String, String)> {
    use windows::core::HSTRING;
    use windows::Win32::Storage::EnhancedStorage::PKEY_AppUserModel_ID;
    use windows::Win32::System::Com::CoTaskMemFree;
    use windows::Win32::UI::Shell::{
        IShellItem, SHCreateItemFromParsingName, SIGDN_NORMALDISPLAY,
        PropertiesSystem::{IPropertyStore, SHGetPropertyStoreForWindow},
    };
    let store: IPropertyStore = SHGetPropertyStoreForWindow(hwnd).ok()?;
    let id = store.GetValue(&PKEY_AppUserModel_ID).ok()?.to_string();
    let key = id.to_ascii_lowercase();
    if !key.split('.').any(|part| part.starts_with("_crx_") && part.len() > 5) {
        return None;
    }
    if title.is_empty() {
        // Ownership checks only need the app ID, not the Shell display name.
        return Some((format!("webapp.{key}"), String::new()));
    }
    let path = HSTRING::from(format!("shell:AppsFolder\\{id}"));
    let item: Option<IShellItem> = SHCreateItemFromParsingName(&path, None).ok();
    let label = item.and_then(|item| item.GetDisplayName(SIGDN_NORMALDISPLAY).ok()).and_then(|value| {
        let name = value.to_string().ok();
        CoTaskMemFree(Some(value.0.cast()));
        name
    }).filter(|name| !name.is_empty()).unwrap_or_else(|| title.to_owned());
    Some((format!("webapp.{key}"), label))
}

#[cfg(windows)]
mod owner {
    use windows_sys::Win32::Foundation::{BOOL, HWND, LPARAM};
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        EnumChildWindows, GetClassNameW, GetWindowThreadProcessId,
    };

    struct UwpChildCtx {
        host_pid: u32,
        has_core_window: bool,
        child_pid: Option<u32>,
    }

    unsafe extern "system" fn uwp_child_callback(child: HWND, lparam: LPARAM) -> BOOL {
        let ctx = &mut *(lparam as *mut UwpChildCtx);
        let mut cbuf = [0u16; 128];
        let clen = GetClassNameW(child, cbuf.as_mut_ptr(), cbuf.len() as i32);
        if clen > 0 {
            let cls = String::from_utf16_lossy(&cbuf[..clen as usize]);
            if cls.eq_ignore_ascii_case("Windows.UI.Core.CoreWindow") {
                ctx.has_core_window = true;
                let mut cpid: u32 = 0;
                GetWindowThreadProcessId(child, &mut cpid);
                if cpid != 0 && cpid != ctx.host_pid {
                    ctx.child_pid = Some(cpid);
                    return 0; // Found live CoreWindow with real UWP PID; stop scan.
                }
            }
        }
        1
    }

    pub(super) unsafe fn probe_uwp_core_window(frame_hwnd: HWND, host_pid: u32) -> (bool, Option<u32>) {
        let mut ctx = UwpChildCtx {
            host_pid,
            has_core_window: false,
            child_pid: None,
        };
        EnumChildWindows(
            frame_hwnd,
            Some(uwp_child_callback),
            &mut ctx as *mut UwpChildCtx as LPARAM,
        );
        (ctx.has_core_window, ctx.child_pid)
    }
}

#[cfg(windows)]
use owner::probe_uwp_core_window;

/// Stage 给外部窗口加边缘裁剪时留在窗口上的属性。属性跟随窗口存在，
/// Stage 被强制结束后，恢复流程仍能据此找到并清除裁剪。
#[cfg(windows)]
pub const EDGE_CLIP_PROP: windows_sys::core::PCWSTR = windows_sys::w!("Stage.EdgeClip");

/// 只清除带 Stage 标记的裁剪。Stage 只裁剪原本没有窗口区域的窗口，
/// 所以把区域设回空就是原样。
#[cfg(windows)]
pub fn release_edge_clip(hwnd: RawHwnd) -> bool {
    use windows_sys::Win32::Foundation::HWND;
    use windows_sys::Win32::Graphics::Gdi::SetWindowRgn;
    use windows_sys::Win32::UI::WindowsAndMessaging::{GetPropW, RemovePropW};
    let handle = hwnd as usize as HWND;
    unsafe {
        if GetPropW(handle, EDGE_CLIP_PROP).is_null() {
            return true;
        }
        if SetWindowRgn(handle, std::ptr::null_mut(), 1) == 0 {
            return false;
        }
        RemovePropW(handle, EDGE_CLIP_PROP);
    }
    true
}

/// Reuse discovery's effective UWP child identity. A missing child or a denied
/// process query is inconclusive and cannot authorize a change to a live HWND.
#[cfg(windows)]
pub(crate) fn current_window_owner(hwnd: RawHwnd) -> Option<(u32, u64, String)> {
    use std::mem::zeroed;
    use windows_sys::Win32::Foundation::{CloseHandle, FILETIME, HWND};
    use windows_sys::Win32::System::Threading::{
        GetCurrentProcessId, GetProcessTimes, OpenProcess, QueryFullProcessImageNameW,
        PROCESS_QUERY_LIMITED_INFORMATION,
    };
    use windows_sys::Win32::UI::WindowsAndMessaging::{GetClassNameW, GetWindowThreadProcessId};

    let handle = hwnd as usize as HWND;
    let mut host_pid = 0;
    let mut class = [0u16; 128];
    unsafe {
        if GetWindowThreadProcessId(handle, &mut host_pid) == 0
            || host_pid == 0 || host_pid == GetCurrentProcessId()
        {
            return None;
        }
        let n = GetClassNameW(handle, class.as_mut_ptr(), class.len() as i32);
        if n <= 0 { return None; }
        let uwp = String::from_utf16_lossy(&class[..n as usize])
            .eq_ignore_ascii_case("ApplicationFrameWindow");
        let pid = if uwp { probe_uwp_core_window(handle, host_pid).1? } else { host_pid };
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if process.is_null() { return None; }
        let mut created: FILETIME = zeroed();
        let mut exited = zeroed();
        let mut kernel = zeroed();
        let mut user = zeroed();
        let mut image = [0u16; 1024];
        let mut len = image.len() as u32;
        let ok = GetProcessTimes(process, &mut created, &mut exited, &mut kernel, &mut user) != 0
            && QueryFullProcessImageNameW(process, 0, image.as_mut_ptr(), &mut len) != 0;
        CloseHandle(process);
        let mut current = 0;
        if !ok || len == 0 || GetWindowThreadProcessId(handle, &mut current) == 0 || current != host_pid {
            return None;
        }
        let started = ((created.dwHighDateTime as u64) << 32) | created.dwLowDateTime as u64;
        let name = process_stem_from_path(&String::from_utf16_lossy(&image[..len as usize]));
        let bundle = if String::from_utf16_lossy(&class[..n as usize]) == "Chrome_WidgetWin_1" {
            use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED};
            let initialized = CoInitializeEx(None, COINIT_APARTMENTTHREADED).is_ok();
            let app = web_app_identity(windows::Win32::Foundation::HWND(handle), "");
            if initialized { CoUninitialize(); }
            app.map(|v| v.0)
        } else { None };
        Some((pid, started, bundle.unwrap_or_else(|| discovered_bundle_id(&name, "", uwp))))
    }
}

#[cfg(windows)]
fn discovered_bundle_id(name: &str, title: &str, uwp: bool) -> String {
    let base = canonical_bundle_id(name, title);
    if uwp && !name.is_empty() && !name.eq_ignore_ascii_case("ApplicationFrameHost") {
        if let Some(stem) = base.strip_prefix("win32.") {
            return format!("uwp.{}", stem);
        }
    }
    base
}

/// Enumerates all top-level Windows windows via `EnumWindows`, probing `GWL_STYLE`,
/// `GWL_EXSTYLE`, `GW_OWNER`, `DWMWA_CLOAKED`, `DWMWA_EXTENDED_FRAME_BOUNDS`, UWP
/// `ApplicationFrameWindow` child `Windows.UI.Core.CoreWindow` PIDs, and
/// `QueryFullProcessImageNameW` (with graceful UIPI elevated fallback).
pub fn enumerate_windows(self_pid: u32) -> Vec<DiscoveredWindow> {
    #[cfg(windows)]
    {
        use std::ffi::c_void;
        use std::mem::{size_of, zeroed};
        use windows_sys::Win32::Foundation::{CloseHandle, BOOL, HWND, LPARAM, RECT};
        use windows_sys::Win32::Graphics::Dwm::{
            DwmGetWindowAttribute, DWMWA_CLOAKED, DWMWA_EXTENDED_FRAME_BOUNDS,
        };
        use windows_sys::Win32::System::Threading::{
            OpenProcess, QueryFullProcessImageNameW, PROCESS_QUERY_LIMITED_INFORMATION,
        };
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            EnumWindows, GetClassNameW, GetWindow, GetWindowLongPtrW,
            GetWindowRect, GetWindowTextLengthW, GetWindowTextW, GetWindowThreadProcessId,
            IsIconic, IsWindowVisible, IsZoomed, GWL_EXSTYLE, GWL_STYLE, GW_OWNER,
        };

        use super::dpi::dpi_for_window;

        struct EnumCtx {
            self_pid: u32,
            out: Vec<DiscoveredWindow>,
        }

        unsafe fn rect_from_win32(r: RECT) -> Rect {
            Rect::new(
                r.left as f64,
                r.top as f64,
                (r.right - r.left).max(0) as f64,
                (r.bottom - r.top).max(0) as f64,
            )
        }

        unsafe fn query_process_image(pid: u32) -> (String, bool) {
            let handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
            if handle.is_null() {
                // ERROR_ACCESS_DENIED (5) or protected/elevated process: degrade gracefully.
                return (String::new(), true);
            }
            let mut buf = [0u16; 1024];
            let mut len = buf.len() as u32;
            let ok = QueryFullProcessImageNameW(handle, 0, buf.as_mut_ptr(), &mut len);
            CloseHandle(handle);
            if ok != 0 && len > 0 {
                (String::from_utf16_lossy(&buf[..len as usize]), false)
            } else {
                (String::new(), false)
            }
        }

        unsafe extern "system" fn callback(hwnd: HWND, lparam: LPARAM) -> BOOL {
            let ctx = &mut *(lparam as *mut EnumCtx);
            let is_visible = IsWindowVisible(hwnd) != 0;
            if !is_visible {
                return 1;
            }

            let mut pid: u32 = 0;
            GetWindowThreadProcessId(hwnd, &mut pid);
            if pid == 0 || pid == ctx.self_pid {
                return 1;
            }

            let title_len = GetWindowTextLengthW(hwnd);
            if title_len <= 0 {
                return 1;
            }
            let mut title_buf = vec![0u16; (title_len as usize) + 1];
            let read_len = GetWindowTextW(hwnd, title_buf.as_mut_ptr(), title_buf.len() as i32);
            let title = if read_len > 0 {
                String::from_utf16_lossy(&title_buf[..read_len as usize])
            } else {
                String::new()
            };

            let mut class_buf = [0u16; 256];
            let class_len = GetClassNameW(hwnd, class_buf.as_mut_ptr(), class_buf.len() as i32);
            let class_name = if class_len > 0 {
                String::from_utf16_lossy(&class_buf[..class_len as usize])
            } else {
                String::new()
            };

            let mut cloaked: u32 = 0;
            let hr_cloak = DwmGetWindowAttribute(
                hwnd,
                DWMWA_CLOAKED as u32,
                &mut cloaked as *mut u32 as *mut c_void,
                size_of::<u32>() as u32,
            );
            let is_cloaked = hr_cloak >= 0 && cloaked != 0;

            let mut raw_outer: RECT = zeroed();
            if GetWindowRect(hwnd, &mut raw_outer) == 0 {
                return 1;
            }
            let outer_rect = rect_from_win32(raw_outer);

            let mut raw_ext: RECT = raw_outer;
            let hr_ext = DwmGetWindowAttribute(
                hwnd,
                DWMWA_EXTENDED_FRAME_BOUNDS as u32,
                &mut raw_ext as *mut RECT as *mut c_void,
                size_of::<RECT>() as u32,
            );
            let visible_rect = if hr_ext >= 0 {
                rect_from_win32(raw_ext)
            } else {
                outer_rect
            };
            let dwm_insets = DwmBorderInsets::from_outer_and_visible(outer_rect, visible_rect);

            let style = GetWindowLongPtrW(hwnd, GWL_STYLE) as u32;
            let ex_style = GetWindowLongPtrW(hwnd, GWL_EXSTYLE) as u32;
            let owner_raw = GetWindow(hwnd, GW_OWNER);
            let owner_hwnd = if owner_raw.is_null() {
                None
            } else {
                Some(owner_raw as usize as u64)
            };
            let style_probe = WindowStyleProbe::from_raw(style, ex_style, owner_hwnd);

            let is_minimized = IsIconic(hwnd) != 0;
            let is_maximized = IsZoomed(hwnd) != 0;

            let is_uwp_frame = class_name.eq_ignore_ascii_case("ApplicationFrameWindow");
            let (uwp_has_core_window, uwp_child_pid) = if is_uwp_frame {
                probe_uwp_core_window(hwnd, pid)
            } else {
                (true, None)
            };
            let effective_pid = uwp_child_pid.unwrap_or(pid);

            let (process_path, is_elevated) = query_process_image(effective_pid);
            let process_name = if process_path.is_empty() {
                if is_elevated {
                    "ElevatedApp".to_string()
                } else {
                    String::new()
                }
            } else {
                process_stem_from_path(&process_path)
            };
            let bundle_id = discovered_bundle_id(&process_name, &title, is_uwp_frame);
            let web_app = if class_name == "Chrome_WidgetWin_1" {
                web_app_identity(windows::Win32::Foundation::HWND(hwnd), &title)
            } else { None };
            let (bundle_id, app_display_name) = web_app.map_or((bundle_id, None), |(id, name)| (id, Some(name)));
            let runtime_kind = if is_uwp_frame && !is_elevated {
                WindowRuntimeKind::Uwp
            } else {
                classify_runtime_kind(&class_name, &process_name, is_elevated)
            };
            let hwnd_u64 = hwnd as usize as u64;
            let dpi = dpi_for_window(hwnd_u64);

            ctx.out.push(DiscoveredWindow {
                hwnd: hwnd_u64,
                pid: effective_pid,
                title,
                class_name,
                process_path,
                process_name,
                app_display_name,
                bundle_id,
                outer_rect,
                visible_rect,
                dwm_insets,
                is_cloaked,
                is_visible,
                is_minimized,
                is_maximized,
                is_tool_window: style_probe.is_tool_window,
                is_app_window: style_probe.is_app_window,
                is_topmost: style_probe.is_topmost,
                is_elevated,
                has_owner: style_probe.has_owner(),
                owner_hwnd,
                style_probe,
                uwp_has_core_window,
                uwp_child_pid,
                runtime_kind,
                dpi,
            });
            1
        }

        let mut ctx = EnumCtx {
            self_pid,
            out: Vec::new(),
        };
        unsafe {
            use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED};
            let initialized = CoInitializeEx(None, COINIT_APARTMENTTHREADED).is_ok();
            EnumWindows(Some(callback), &mut ctx as *mut EnumCtx as LPARAM);
            if initialized { CoUninitialize(); }
        }
        ctx.out
    }

    #[cfg(not(windows))]
    {
        let _ = self_pid;
        Vec::new()
    }
}
