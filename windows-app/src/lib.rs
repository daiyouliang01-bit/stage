//! Stage (MacStage) Native Windows 10/11 Client (`stage-win`).
//!
//! Consumes `macstage-core` (`core/`) for all pure domain engines (layout, ribbon, focus rail,
//! entity merger, quota, feed, borrow-and-return journal) and implements the native Win32/DWM
//! platform, tiling, non-activating floating chrome, clipboard shelf, and spatial wall layers.

pub mod app;
pub mod engine;
pub mod platform;
pub mod selftest;
pub mod ui;
