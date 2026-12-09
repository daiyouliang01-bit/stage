//! Shared cross-platform domain engine for Stage (MacStage) on macOS and Windows.
//!
//! All domain modules are pure Rust, panic-free on arbitrary/adversarial input,
//! and completely free of OS-specific UI dependencies so they compile identically
//! on macOS (`aarch64-apple-darwin` / `x86_64-apple-darwin`), Linux, and Windows
//! (`x86_64-pc-windows-gnu` / `x86_64-pc-windows-msvc`).

pub mod capability;
pub mod feed;
pub mod ffi;
pub mod journal;
pub mod layout;
pub mod merger;
pub mod model;
pub mod pbt;
pub mod quota;
pub mod ribbon;
pub mod tail;
