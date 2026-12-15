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

#[derive(Debug, Default, PartialEq, Eq)]
pub struct RecoveryReport {
    pub restored: usize,
    pub gone: usize,
    pub pending: usize,
}

/// CLI and signal handlers use the same checked Win32 operations as ordinary returns.
pub fn restore_windows_from_disk(path: &Path) -> io::Result<RecoveryReport> {
    #[cfg(windows)]
    {
        use super::tiler::{RealWin32Ops, StageTiler};
        StageTiler::recover_with_ops(&mut RealWin32Ops, path)
    }
    #[cfg(not(windows))]
    {
        let _ = path;
        Err(io::Error::new(io::ErrorKind::Unsupported, "Win32 recovery requires Windows"))
    }
}

/// Never wait for a lock held by the interrupted thread in a panic hook.
pub fn trigger_emergency_restore() -> usize {
    let Some(path) = EMERGENCY_JOURNAL_PATH
        .get()
        .and_then(|m| m.try_lock().ok().map(|g| g.clone()))
    else {
        return 0;
    };
    restore_windows_from_disk(&path).map(|r| r.restored).unwrap_or(0)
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
        self.record_verified_borrow(
            entity_id, pid, bundle_id, hwnd, window_title, original_outer_rect,
            dpi_scale, was_maximized, was_minimized, None,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn record_verified_borrow(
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
        process_started_at: Option<u64>,
    ) -> io::Result<bool> {
        if hwnd == 0 || pid == 0 || !dpi_scale.is_finite() || dpi_scale <= 0.0 {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "invalid window identity or scale"));
        }
        if JournalEntry::is_win32_minimized_sentinel(original_outer_rect) {
            return Ok(false);
        }
        let entry = JournalEntry {
            entity_id: entity_id.into(),
            pid,
            process_started_at,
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
        if !entry.is_valid() { return Ok(false); }
        if let Some(previous) = self.get(&entry.entity_id) {
            if previous.pid != pid
                || previous.window_handle != Some(hwnd)
                || previous.process_started_at.is_some_and(|start| Some(start) != process_started_at)
                || !WindowJournal::should_allow_restore(previous.bundle_id.as_deref(), entry.bundle_id.as_deref())
            {
                return Err(io::Error::new(io::ErrorKind::InvalidInput, "borrow identity changed"));
            }
            if !self.path.is_file() {
                return Err(io::Error::new(io::ErrorKind::NotFound, "missing durable window journal"));
            }
            return Ok(self.inner.record_borrow(entry));
        }
        if self.by_handle(hwnd).is_some() {
            return Err(io::Error::new(io::ErrorKind::AlreadyExists, "window already borrowed"));
        }
        self.verify_snapshot()?;
        let mut next = self.inner.clone();
        let inserted = next.record_borrow(entry);
        next.save_atomic(&self.path)?;
        self.inner = next;
        Ok(inserted)
    }

    pub(crate) fn by_handle(&self, hwnd: RawHwnd) -> Option<&JournalEntry> {
        self.inner.entries().values().find(|e| e.window_handle == Some(hwnd))
    }

    // A failed startup read or a completed emergency restore must not be
    // overwritten by an instance carrying an empty or obsolete snapshot.
    pub(crate) fn verify_snapshot(&self) -> io::Result<()> {
        let disk = WindowJournal::load_from_disk(&self.path)?;
        if disk.entries() != self.inner.entries() {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "window journal changed on disk"));
        }
        Ok(())
    }

    pub(crate) fn return_candidate(&self, id: &str, generation: u64) -> Option<&JournalEntry> {
        self.inner.return_candidate(id, generation)
    }

    pub(crate) fn pending(&self) -> Vec<JournalEntry> {
        let mut entries: Vec<_> = self.inner.entries().values().cloned().collect();
        entries.sort_by(|a, b| a.entity_id.cmp(&b.entity_id));
        entries
    }

    // One atomic snapshot for the entire acknowledged subset.
    pub(crate) fn acknowledge(&mut self, ids: &[String], generation: u64) -> io::Result<()> {
        if ids.is_empty() && (!self.inner.is_empty() || !self.path.is_file()) {
            return Ok(());
        }
        self.verify_snapshot()?;
        let mut next = self.inner.clone();
        for id in ids { next.mark_returned_if_generation(id, generation); }
        next.save_atomic(&self.path)?;
        self.inner = next;
        Ok(())
    }

    pub(crate) fn remove_returned(&mut self, ids: &[String]) -> io::Result<()> {
        self.acknowledge(ids, self.current_generation())
    }

    pub fn mark_returned_if_generation(
        &mut self, entity_id: &str, expected_generation: u64,
    ) -> io::Result<Option<JournalEntry>> {
        let candidate = self.return_candidate(entity_id, expected_generation).cloned();
        if let Some(ref entry) = candidate {
            self.acknowledge(std::slice::from_ref(&entry.entity_id), expected_generation)?;
        }
        Ok(candidate)
    }

    /// Roll back only a newly recorded borrow for which no OS effect was applied.
    pub fn rollback_unmoved_borrow(&mut self, entity_id: &str, generation: u64) -> io::Result<bool> {
        Ok(self.mark_returned_if_generation(entity_id, generation)?.is_some())
    }
}
