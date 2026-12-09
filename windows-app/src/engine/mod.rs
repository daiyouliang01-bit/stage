//! Windows tiling, WinEventHook guardian, and crash-safe borrow-and-return journal engines.

pub mod journal;
pub mod tiler;

pub use journal::{
    default_journal_path, install_crash_and_signal_hooks, trigger_emergency_restore, StageJournal,
};
pub use tiler::{
    default_capabilities_path, MockWin32Ops, MockWindowState, PopupClampOutcome, StageTiler,
    TileBatchResult, TiledWindowPlan, Win32WindowOps, WinEvent, WinEventAction, WinEventGuardian,
    WinEventKind,
};
