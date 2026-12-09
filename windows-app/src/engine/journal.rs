//! Crash-safe Windows borrow-and-return window restore journal (`%LOCALAPPDATA%\Stage\journal.json`).
//!
//! Delegates all state transitions (borrow-once preservation, generation-guarded return,
//! idempotent drain, and atomic temp+fsync+rename disk persistence) directly to
//! `macstage_core::journal::WindowJournal`, adding Windows lifecycle hooks:
//! - Graceful exit (`restore_all`)
//! - `WM_QUERYENDSESSION` logoff/shutdown emergency restore
//! - `SetConsoleCtrlHandler` (`CTRL_C_EVENT`, `CTRL_BREAK_EVENT`, `CTRL_CLOSE_EVENT`,
//!   `CTRL_LOGOFF_EVENT`, `CTRL_SHUTDOWN_EVENT`)
//! - `std::panic::set_hook` panic emergency restore.

use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

use macstage_core::journal::{JournalEntry, WindowJournal};
use macstage_core::model::Rect;

use crate::platform::windows::RawHwnd;

/// Global journal path used by panic / CTRL_C / `WM_QUERYENDSESSION` emergency restore handlers.
static EMERGENCY_JOURNAL_PATH: OnceLock<Mutex<PathBuf>> = OnceLock::new();

/// Resolves the canonical Windows journal path:
/// 1) `STAGE_JOURNAL_PATH` env override if set and non-empty,
/// 2) `%LOCALAPPDATA%\Stage\journal.json` on Windows,
/// 3) `$XDG_STATE_HOME/stage/journal.json` or `$TMPDIR/stage-journal.json` on non-Windows hosts.
pub fn default_journal_path() -> PathBuf {
    if let Ok(override_path) = std::env::var("STAGE_JOURNAL_PATH") {
        let trimmed = override_path.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed);
        }
    }
    if let Ok(local_app_data) = std::env::var("LOCALAPPDATA") {
        let trimmed = local_app_data.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed).join("Stage").join("journal.json");
        }
    }
    if let Ok(xdg_state) = std::env::var("XDG_STATE_HOME") {
        let trimmed = xdg_state.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed).join("stage").join("journal.json");
        }
    }
    std::env::temp_dir().join("stage-journal.json")
}

/// Registers the journal path for emergency restore hooks (`panic`, `CTRL_C`, `WM_QUERYENDSESSION`).
pub fn register_emergency_journal_path(path: PathBuf) {
    let cell = EMERGENCY_JOURNAL_PATH.get_or_init(|| Mutex::new(path.clone()));
    if let Ok(mut guard) = cell.lock() {
        *guard = path;
    }
}

/// Installs panic hook and (on Windows) `SetConsoleCtrlHandler` for CTRL_C / close / shutdown.
pub fn install_crash_and_signal_hooks(journal_path: PathBuf) {
    register_emergency_journal_path(journal_path);

    static HOOKS_INSTALLED: OnceLock<()> = OnceLock::new();
    HOOKS_INSTALLED.get_or_init(|| {
        let prev_hook = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            trigger_emergency_restore();
            prev_hook(info);
        }));

        #[cfg(windows)]
        unsafe {
            use windows_sys::Win32::Foundation::BOOL;
            use windows_sys::Win32::System::Console::{
                SetConsoleCtrlHandler, CTRL_BREAK_EVENT, CTRL_CLOSE_EVENT, CTRL_C_EVENT,
                CTRL_LOGOFF_EVENT, CTRL_SHUTDOWN_EVENT,
            };

            unsafe extern "system" fn ctrl_handler(ctrl_type: u32) -> BOOL {
                if matches!(
                    ctrl_type,
                    CTRL_C_EVENT
                        | CTRL_BREAK_EVENT
                        | CTRL_CLOSE_EVENT
                        | CTRL_LOGOFF_EVENT
                        | CTRL_SHUTDOWN_EVENT
                ) {
                    trigger_emergency_restore();
                }
                0 // Let default process termination proceed cleanly after restoring windows.
            }

            let _ = SetConsoleCtrlHandler(Some(ctrl_handler), 1);
        }
    });
}

/// Synchronously restores every borrowed window recorded on disk at the registered emergency
/// journal path and removes the journal file (idempotent).
pub fn trigger_emergency_restore() -> usize {
    let path = EMERGENCY_JOURNAL_PATH
        .get()
        .and_then(|m| m.lock().ok().map(|g| g.clone()))
        .unwrap_or_else(default_journal_path);

    let entries = match WindowJournal::recover_and_clear_file(&path) {
        Ok(e) => e,
        Err(_) => return 0,
    };

    #[cfg(windows)]
    {
        let mut restored = 0usize;
        for entry in &entries {
            if restore_win32_entry_direct(entry) {
                restored += 1;
            }
        }
        restored
    }

    #[cfg(not(windows))]
    {
        entries.len()
    }
}

/// Direct Win32 window restore used by emergency hooks & `--restore-windows` CLI mode.
#[cfg(windows)]
pub fn restore_win32_entry_direct(entry: &JournalEntry) -> bool {
    use windows_sys::Win32::Foundation::HWND;
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        IsWindow, SetWindowPos, ShowWindow, SWP_NOACTIVATE, SWP_NOZORDER, SW_MAXIMIZE,
        SW_RESTORE, SW_SHOWMINNOACTIVE,
    };

    let Some(raw_hwnd) = entry.window_handle else {
        return false;
    };
    if raw_hwnd == 0
        || !entry.is_valid()
        || JournalEntry::is_win32_minimized_sentinel(entry.bounds())
    {
        return false;
    }
    let hwnd = raw_hwnd as usize as HWND;
    unsafe {
        if IsWindow(hwnd) == 0 {
            return false;
        }
        ShowWindow(hwnd, SW_RESTORE);
        let ok = SetWindowPos(
            hwnd,
            std::ptr::null_mut(),
            entry.x.round() as i32,
            entry.y.round() as i32,
            entry.width.round().max(1.0) as i32,
            entry.height.round().max(1.0) as i32,
            SWP_NOZORDER | SWP_NOACTIVATE,
        ) != 0;
        if entry.was_maximized == Some(true) {
            ShowWindow(hwnd, SW_MAXIMIZE);
        } else if entry.was_minimized == Some(true) {
            ShowWindow(hwnd, SW_SHOWMINNOACTIVE);
        }
        ok
    }
}

/// Windows-side wrapper around `macstage_core::journal::WindowJournal` with bound file path.
#[derive(Debug, Clone)]
pub struct StageJournal {
    path: PathBuf,
    inner: WindowJournal,
}

impl StageJournal {
    /// Creates a journal bound to `path` (does not auto-recover existing file until `recover_pending`).
    pub fn new(path: PathBuf) -> Self {
        Self {
            path,
            inner: WindowJournal::new(),
        }
    }

    /// Loads any persisted crash-recovery entries from `path` into memory without deleting yet.
    pub fn open_or_new(path: PathBuf) -> io::Result<Self> {
        let inner = WindowJournal::load_from_disk(&path)?;
        Ok(Self { path, inner })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn len(&self) -> usize {
        self.inner.len()
    }

    pub fn is_empty(&self) -> bool {
        self.inner.is_empty()
    }

    pub fn current_generation(&self) -> u64 {
        self.inner.current_generation()
    }

    pub fn bump_generation(&mut self) -> u64 {
        self.inner.bump_generation()
    }

    pub fn get(&self, entity_id: &str) -> Option<&JournalEntry> {
        self.inner.get(entity_id)
    }

    pub fn contains(&self, entity_id: &str) -> bool {
        self.inner.contains(entity_id)
    }

    /// Records a Windows window's original pre-stage outer bounds, DPI scale, and maximized flag.
    /// Preserves the original pre-stage bounds if already borrowed (borrow-once invariant).
    #[allow(clippy::too_many_arguments)]
    pub fn record_borrow_window(
        &mut self,
        entity_id: impl Into<String>,
        pid: u32,
        bundle_id: Option<String>,
        hwnd: RawHwnd,
        window_title: impl Into<String>,
        original_outer_rect: Rect,
        dpi_scale: f64,
        was_maximized: bool,
    ) -> io::Result<bool> {
        self.record_borrow_window_with_state(
            entity_id,
            pid,
            bundle_id,
            hwnd,
            window_title,
            original_outer_rect,
            dpi_scale,
            was_maximized,
            false,
        )
    }

    /// Records a Windows window's original pre-stage normal outer bounds, DPI scale, maximized,
    /// and minimized (`IsIconic`) flags (`INV-048`).
    ///
    /// Rejects Win32's synthetic `(-32000, -32000)` minimized sentinel coordinates so exit restore
    /// NEVER banishes a borrowed window off-screen.
    #[allow(clippy::too_many_arguments)]
    pub fn record_borrow_window_with_state(
        &mut self,
        entity_id: impl Into<String>,
        pid: u32,
        bundle_id: Option<String>,
        hwnd: RawHwnd,
        window_title: impl Into<String>,
        original_outer_rect: Rect,
        dpi_scale: f64,
        was_maximized: bool,
        was_minimized: bool,
    ) -> io::Result<bool> {
        if JournalEntry::is_win32_minimized_sentinel(original_outer_rect) {
            return Ok(false);
        }
        let entry = JournalEntry {
            entity_id: entity_id.into(),
            pid,
            bundle_id,
            window_handle: Some(hwnd),
            window_title: window_title.into(),
            x: original_outer_rect.x,
            y: original_outer_rect.y,
            width: original_outer_rect.width,
            height: original_outer_rect.height,
            dpi_scale: Some(dpi_scale),
            was_maximized: Some(was_maximized),
            was_minimized: Some(was_minimized),
        };
        let inserted = self.inner.record_borrow(entry);
        if inserted {
            self.inner.save_atomic(&self.path)?;
        }
        Ok(inserted)
    }

    /// Generation-guarded return: removes and persists ONLY if no newer generation re-borrowed the window.
    pub fn mark_returned_if_generation(
        &mut self,
        entity_id: &str,
        expected_generation: u64,
    ) -> io::Result<Option<JournalEntry>> {
        let removed = self
            .inner
            .mark_returned_if_generation(entity_id, expected_generation);
        if removed.is_some() {
            self.inner.save_atomic(&self.path)?;
        }
        Ok(removed)
    }

    /// Cleanly pops a single borrowed entry when the user explicitly closes/quits an app window
    /// (`ChromeAction::QuitEntity`) so Stage never tries to restore a closed HWND.
    pub fn pop_for_quit(&mut self, entity_id: &str) -> io::Result<Option<JournalEntry>> {
        let removed = self.inner.mark_returned(entity_id);
        if removed.is_some() {
            self.inner.save_atomic(&self.path)?;
        }
        Ok(removed)
    }

    /// Unconditionally drains all entries for restoration and clears the on-disk journal file.
    pub fn take_all_and_clear(&mut self) -> io::Result<Vec<JournalEntry>> {
        let entries = self.inner.take_all_for_restore();
        self.inner.save_atomic(&self.path)?;
        Ok(entries)
    }

    /// Rolls back a freshly recorded borrow entry when the immediately following Win32 move
    /// fails (e.g., UIPI `ERROR_ACCESS_DENIED` on an elevated window) so `journal.json`
    /// never retains unmoved windows.
    pub fn rollback_unmoved_borrow(&mut self, entity_id: &str, generation: u64) -> io::Result<bool> {
        let removed = self
            .inner
            .mark_returned_if_generation(entity_id, generation);
        if removed.is_some() {
            self.inner.save_atomic(&self.path)?;
            Ok(true)
        } else {
            Ok(false)
        }
    }

    /// Recovers leftover entries from a previous crash on disk and clears the journal file.
    pub fn recover_from_disk(path: &Path) -> io::Result<Vec<JournalEntry>> {
        WindowJournal::recover_and_clear_file(path)
    }
}
