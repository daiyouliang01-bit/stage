//! Universal Windows top-level window discovery with DWM cloaked filtering,
//! invisible shadow-border compensation, UWP/Win32/Electron classification,
//! and graceful handling of elevated (administrator) processes.

use std::collections::BTreeMap;

use macstage_core::layout::{DwmBorderInsets, StageLayout};
use macstage_core::model::{AppWindowInfo, BundleId, Rect, RunningApp};
use serde::{Deserialize, Serialize};

use super::dpi::DpiScale;

/// Opaque Win32 `HWND` represented portably as `u64`.
pub type RawHwnd = u64;

/// Runtime architecture classification of a discovered Windows window.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum WindowRuntimeKind {
    Win32,
    Uwp,
    Electron,
    Elevated,
    Unknown,
}

/// Snapshot of a top-level Windows window with DWM bounds and runtime metadata.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DiscoveredWindow {
    pub hwnd: RawHwnd,
    pub pid: u32,
    pub title: String,
    pub class_name: String,
    pub process_path: String,
    pub process_name: String,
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
    pub runtime_kind: WindowRuntimeKind,
    pub dpi: DpiScale,
}

/// System/shell window classes that must never be tiled or borrowed by Stage.
const IGNORED_WINDOW_CLASSES: &[&str] = &[
    "Progman",
    "WorkerW",
    "Shell_TrayWnd",
    "Shell_SecondaryTrayWnd",
    "NotifyIconOverflowWindow",
    "TopLevelWindowForOverflowXamlIsland",
    "Windows.UI.Core.CoreWindow",
    "TaskListThumbnailWnd",
    "MultitaskingViewFrame",
    "ForegroundStaging",
    "ApplicationManager_DesktopShellWindow",
    "XamlExplorerHostIslandWindow",
    "EdgeUiInputTopWndClass",
    "StageBackdropWnd",
    "StageTopBarWnd",
    "StageBottomRailWnd",
    "StageShelfWnd",
    "StageSpatialWnd",
];

/// Classifies a window's runtime kind from Win32 class name, executable name, and access rights.
pub fn classify_runtime_kind(
    class_name: &str,
    process_name: &str,
    is_elevated: bool,
) -> WindowRuntimeKind {
    if is_elevated {
        return WindowRuntimeKind::Elevated;
    }
    if class_name == "ApplicationFrameWindow" || process_name.eq_ignore_ascii_case("ApplicationFrameHost") {
        return WindowRuntimeKind::Uwp;
    }
    if class_name.starts_with("Chrome_WidgetWin_") {
        let lower = process_name.to_ascii_lowercase();
        let is_browser = matches!(
            lower.as_str(),
            "chrome" | "msedge" | "brave" | "opera" | "vivaldi" | "arc" | "chromium"
        );
        if !is_browser {
            return WindowRuntimeKind::Electron;
        }
    }
    if !class_name.is_empty() {
        WindowRuntimeKind::Win32
    } else {
        WindowRuntimeKind::Unknown
    }
}

/// Maps a Windows executable stem (e.g. `"Claude"`, `"WeChat"`, `"Code"`) into a canonical
/// cross-platform Stage `bundle_id` so `config/agents.json` & `macstage_core` rules match uniformly.
pub fn canonical_bundle_id(process_name: &str, window_title: &str) -> String {
    let lower = process_name.trim().to_ascii_lowercase();
    let stem = lower.strip_suffix(".exe").unwrap_or(&lower);
    match stem {
        "stage" | "stage-win" | "macstage" => BundleId::MAC_STAGE.to_string(),
        "antigravity" => BundleId::ANTIGRAVITY.to_string(),
        "claude" | "claude-desktop" => BundleId::CLAUDE.to_string(),
        "wechat" | "weixin" => BundleId::WECHAT.to_string(),
        "chrome" => BundleId::CHROME.to_string(),
        "flclash" => BundleId::FLCLASH.to_string(),
        "magpie" => BundleId::MAGPIE.to_string(),
        "omp" => BundleId::OMP_CLI.to_string(),
        "codex" => BundleId::CODEX_CLI.to_string(),
        "cursor" => "cursor".to_string(),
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
            // UWP host process: derive stable key from app title so distinct UWP apps don't collide.
            let slug: String = window_title
                .to_ascii_lowercase()
                .chars()
                .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
                .collect();
            let slug = slug.trim_matches('-');
            if slug.is_empty() {
                "uwp.app".to_string()
            } else {
                format!("uwp.{}", slug)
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

/// Pure manageability predicate deciding whether a discovered Windows window belongs on Stage.
///
/// Enforces:
/// - Excludes Stage's own PID, invisible windows, `DWMWA_CLOAKED` (other Virtual Desktops / suspended UWP),
/// - Excludes pure `WS_EX_TOOLWINDOW` popups unless explicitly marked `WS_EX_APPWINDOW`,
/// - Excludes owned transient dialogs (`has_owner && !is_app_window`),
/// - Excludes Windows shell / taskbar / Stage chrome classes,
/// - Excludes tiny transient tooltips/bubbles smaller than `StageLayout::MIN_MANAGEABLE_WINDOW_*` in logical DIPs.
pub fn should_manage_window(w: &DiscoveredWindow, self_pid: u32) -> bool {
    if w.hwnd == 0 || w.pid == 0 || w.pid == self_pid {
        return false;
    }
    if !w.is_visible || w.is_cloaked {
        return false;
    }
    if w.title.trim().is_empty() {
        return false;
    }
    if IGNORED_WINDOW_CLASSES
        .iter()
        .any(|&cls| cls.eq_ignore_ascii_case(&w.class_name))
    {
        return false;
    }
    if w.is_tool_window && !w.is_app_window {
        return false;
    }
    if w.has_owner && !w.is_app_window {
        return false;
    }
    // Minimized windows report off-screen iconic bounds (-32000, -32000); still manageable if they
    // have a title and aren't cloaked/tool windows.
    if w.is_minimized {
        return true;
    }
    let logical = w.dpi.physical_to_logical_rect(w.visible_rect);
    logical.width >= StageLayout::MIN_MANAGEABLE_WINDOW_WIDTH
        && logical.height >= StageLayout::MIN_MANAGEABLE_WINDOW_HEIGHT
}

/// Groups manageable Windows windows into cross-platform `macstage_core::model::RunningApp`
/// entries suitable for `macstage_core::merger::EntityMerger`.
pub fn windows_to_running_apps(
    windows: &[DiscoveredWindow],
    self_pid: u32,
    foreground_hwnd: Option<RawHwnd>,
) -> Vec<RunningApp> {
    // Group by (bundle_id, pid) deterministically so multi-window apps expose all windows.
    let mut grouped: BTreeMap<(String, u32), Vec<&DiscoveredWindow>> = BTreeMap::new();
    for w in windows {
        if should_manage_window(w, self_pid) {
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
        let display_name = if !first.process_name.is_empty()
            && !first
                .process_name
                .eq_ignore_ascii_case("ApplicationFrameHost")
        {
            first.process_name.clone()
        } else {
            first.title.clone()
        };
        apps.push(RunningApp {
            pid,
            name: display_name,
            bundle_id,
            app_path: first.process_path.clone(),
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

/// Enumerates all top-level Windows windows via `EnumWindows`, checking `DWMWA_CLOAKED`,
/// `DWMWA_EXTENDED_FRAME_BOUNDS`, and `QueryFullProcessImageNameW` (with graceful elevated fallback).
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
            EnumWindows, GetClassNameW, GetWindow, GetWindowLongPtrW, GetWindowRect,
            GetWindowTextLengthW, GetWindowTextW, GetWindowThreadProcessId, IsIconic,
            IsWindowVisible, IsZoomed, GWL_EXSTYLE, GW_OWNER, WS_EX_APPWINDOW, WS_EX_TOOLWINDOW,
            WS_EX_TOPMOST,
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

            let ex_style = GetWindowLongPtrW(hwnd, GWL_EXSTYLE) as u32;
            let is_tool_window = (ex_style & WS_EX_TOOLWINDOW) != 0;
            let is_app_window = (ex_style & WS_EX_APPWINDOW) != 0;
            let is_topmost = (ex_style & WS_EX_TOPMOST) != 0;
            let has_owner = !GetWindow(hwnd, GW_OWNER).is_null();
            let is_minimized = IsIconic(hwnd) != 0;
            let is_maximized = IsZoomed(hwnd) != 0;

            let (process_path, is_elevated) = query_process_image(pid);
            let process_name = if process_path.is_empty() {
                if is_elevated {
                    "ElevatedApp".to_string()
                } else {
                    String::new()
                }
            } else {
                process_stem_from_path(&process_path)
            };
            let bundle_id = canonical_bundle_id(&process_name, &title);
            let runtime_kind = classify_runtime_kind(&class_name, &process_name, is_elevated);
            let hwnd_u64 = hwnd as usize as u64;
            let dpi = dpi_for_window(hwnd_u64);

            ctx.out.push(DiscoveredWindow {
                hwnd: hwnd_u64,
                pid,
                title,
                class_name,
                process_path,
                process_name,
                bundle_id,
                outer_rect,
                visible_rect,
                dwm_insets,
                is_cloaked,
                is_visible,
                is_minimized,
                is_maximized,
                is_tool_window,
                is_app_window,
                is_topmost,
                is_elevated,
                has_owner,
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
            EnumWindows(Some(callback), &mut ctx as *mut EnumCtx as LPARAM);
        }
        ctx.out
    }

    #[cfg(not(windows))]
    {
        let _ = self_pid;
        Vec::new()
    }
}
