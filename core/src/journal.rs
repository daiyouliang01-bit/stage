//! Crash-safe atomic borrow-and-return window state journal (ADR-0006).
//!
//! Invariants enforced:
//! - Borrow-once preservation: re-tiling an already-borrowed window NEVER overwrites its original
//!   pre-stage bounds.
//! - Generation-guarded return: async restore completion ONLY clears a journal entry if no newer
//!   tiling generation re-borrowed that window (fixes ADR-0006 cleanup race).
//! - Idempotent restore: restoring twice is a no-op.
//! - Atomic disk persistence: writes to a sibling temporary file, fsyncs, and atomically replaces
//!   the journal path; deletes the journal file once empty.

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{self, Write};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};

use serde::{Deserialize, Serialize};

use crate::model::Rect;

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct JournalEntry {
    pub entity_id: String,
    pub pid: u32,
    /// Windows process creation FILETIME. Legacy records may predate this field.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub process_started_at: Option<u64>,
    #[serde(default)]
    pub bundle_id: Option<String>,
    /// Platform window identifier (`CGWindowID` on macOS, `HWND as u64` on Windows).
    #[serde(default)]
    pub window_handle: Option<u64>,
    pub window_title: String,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    /// Optional DPI scale captured at borrow time for Windows Per-Monitor V2 restoration.
    #[serde(default)]
    pub dpi_scale: Option<f64>,
    /// Optional maximized state flag for Windows Win32 restoration.
    #[serde(default)]
    pub was_maximized: Option<bool>,
    /// Optional minimized state flag (`IsIconic` on Windows / `AXMinimized` on macOS) for `INV-048`.
    #[serde(default)]
    pub was_minimized: Option<bool>,
}

impl JournalEntry {
    /// Returns `true` if `rect` is Win32's synthetic minimized sentinel (`(-32000, -32000)`),
    /// which must never be recorded as a window's normal restore bounds (`INV-048`).
    #[inline]
    pub fn is_win32_minimized_sentinel(rect: Rect) -> bool {
        rect.is_finite() && rect.x <= -30_000.0 && rect.y <= -30_000.0
    }

    pub fn is_valid(&self) -> bool {
        !self.entity_id.is_empty()
            && self.x.is_finite()
            && self.y.is_finite()
            && self.width.is_finite()
            && self.height.is_finite()
            && self.width > 0.0
            && self.height > 0.0
            && (self.x + self.width).is_finite()
            && (self.y + self.height).is_finite()
    }

    pub fn bounds(&self) -> Rect {
        Rect::new(self.x, self.y, self.width, self.height)
    }
}

/// In-memory + atomic disk borrow-and-return window journal.
#[derive(Debug, Clone, Default)]
pub struct WindowJournal {
    entries: HashMap<String, JournalEntry>,
    generations: HashMap<String, u64>,
    current_generation: u64,
}

impl WindowJournal {
    pub fn new() -> Self {
        Self::default()
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    #[inline]
    pub fn current_generation(&self) -> u64 {
        self.current_generation
    }

    /// Advances tiling generation monotonically (wraps safely via `wrapping_add` / saturating).
    pub fn bump_generation(&mut self) -> u64 {
        self.current_generation = self.current_generation.saturating_add(1);
        self.current_generation
    }

    pub fn get(&self, entity_id: &str) -> Option<&JournalEntry> {
        self.entries.get(entity_id)
    }

    pub fn contains(&self, entity_id: &str) -> bool {
        self.entries.contains_key(entity_id)
    }

    pub fn entries(&self) -> &HashMap<String, JournalEntry> {
        &self.entries
    }

    /// Records a borrowed window's original geometry.
    ///
    /// **Borrow-once invariant**: if `entry.entity_id` is already borrowed, preserves the original
    /// pre-stage coordinates/dimensions while updating its active generation tag and returning `false`.
    /// Invalid (non-finite or non-positive size) entries are rejected and return `false`.
    pub fn record_borrow(&mut self, entry: JournalEntry) -> bool {
        if !entry.is_valid() {
            return false;
        }
        let gen = self.current_generation;
        self.generations.insert(entry.entity_id.clone(), gen);
        if self.entries.contains_key(&entry.entity_id) {
            return false;
        }
        self.entries.insert(entry.entity_id.clone(), entry);
        true
    }

    /// Unconditionally marks a window as returned (idempotent: second call returns `None`).
    pub fn mark_returned(&mut self, entity_id: &str) -> Option<JournalEntry> {
        self.generations.remove(entity_id);
        self.entries.remove(entity_id)
    }

    /// Check the per-window generation before performing any external effects.
    pub fn return_candidate(&self, id: &str, expected: u64) -> Option<&JournalEntry> {
        if *self.generations.get(id)? > expected { return None; }
        self.entries.get(id)
    }

    /// Generation-guarded return: removes the journal entry ONLY if no newer generation re-borrowed
    /// the same window after `expected_generation`.
    pub fn mark_returned_if_generation(
        &mut self,
        entity_id: &str,
        expected_generation: u64,
    ) -> Option<JournalEntry> {
        self.return_candidate(entity_id, expected_generation)?;
        self.mark_returned(entity_id)
    }

    /// Drains all entries deterministically (sorted by `entity_id`) for restoration.
    /// Idempotent: calling twice yields an empty Vec on the second call.
    pub fn take_all_for_restore(&mut self) -> Vec<JournalEntry> {
        self.generations.clear();
        let mut list: Vec<JournalEntry> = self.entries.drain().map(|(_, v)| v).collect();
        list.sort_by(|a, b| a.entity_id.cmp(&b.entity_id));
        list
    }

    /// Atomically persists the journal to `path` (or removes `path` if empty).
    pub fn save_atomic(&self, path: &Path) -> io::Result<()> {
        if self.entries.is_empty() {
            match fs::remove_file(path) {
                Ok(()) => return Ok(()),
                Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
                Err(e) => return Err(e),
            }
        }
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)?;
            }
        }
        let payload = serde_json::to_vec(&self.entries)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;

        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let pid = std::process::id();
        let file_name = path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("journal.json");
        let tmp_path = path.with_file_name(format!(".{}.tmp.{}.{}", file_name, pid, seq));

        let write_result = (|| -> io::Result<()> {
            let mut f = File::create(&tmp_path)?;
            f.write_all(&payload)?;
            f.sync_all()?;
            Ok(())
        })();

        if let Err(e) = write_result {
            let _ = fs::remove_file(&tmp_path);
            return Err(e);
        }

        // Never unlink the previous snapshot before replacement. If rename
        // fails, leave the last committed generation available for recovery.
        if let Err(e) = fs::rename(&tmp_path, path) {
            let _ = fs::remove_file(&tmp_path);
            return Err(e);
        }
        Ok(())
    }

    /// Loads a journal file from disk, supporting both map format (`{ entityId: JournalEntry }`)
    /// and legacy single-entry format. A damaged snapshot must never become an empty,
    /// writable journal and silently overwrite a previous borrow.
    pub fn load_from_disk(path: &Path) -> io::Result<Self> {
        let bytes = match fs::read(path) {
            Ok(b) => b,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Self::new()),
            Err(e) => return Err(e),
        };
        Self::parse_disk_bytes(&bytes)
    }

    /// Parses journal JSON bytes (map or legacy single entry), returning an empty journal on corrupt input.
    pub fn from_json_bytes(bytes: &[u8]) -> Self {
        let mut journal = Self::new();
        for entry in Self::decode_entries(bytes).unwrap_or_default() {
            journal.record_borrow(entry);
        }
        journal
    }

    fn decode_entries(bytes: &[u8]) -> Result<Vec<JournalEntry>, serde_json::Error> {
        match serde_json::from_slice::<HashMap<String, JournalEntry>>(bytes) {
            Ok(map) => Ok(map.into_values().collect()),
            Err(map_error) => serde_json::from_slice::<JournalEntry>(bytes)
                .map(|entry| vec![entry])
                .map_err(|_| map_error),
        }
    }

    fn parse_disk_bytes(bytes: &[u8]) -> io::Result<Self> {
        let bytes = bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(bytes);
        let entries = match serde_json::from_slice::<HashMap<String, JournalEntry>>(bytes) {
            Ok(map) => {
                if map.iter().any(|(id, entry)| id != &entry.entity_id) {
                    return Err(io::Error::new(io::ErrorKind::InvalidData, "mismatched journal identity"));
                }
                map.into_values().collect::<Vec<_>>()
            }
            Err(_) => vec![serde_json::from_slice::<JournalEntry>(bytes)
                .map_err(|err| io::Error::new(io::ErrorKind::InvalidData, err))?],
        };
        let mut journal = Self::new();
        for entry in entries {
            if !journal.record_borrow(entry) {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "journal contains invalid window bounds, an empty ID, or duplicate window entries",
                ));
            }
        }
        Ok(journal)
    }

    /// Restores the entries in a disk journal and removes it only after every restore succeeds.
    /// Retains the original bytes on parse errors or failed window operations.
    pub fn restore_from_disk(
        path: &Path,
        mut restore: impl FnMut(&JournalEntry) -> bool,
    ) -> io::Result<usize> {
        let bytes = match fs::read(path) {
            Ok(bytes) => bytes,
            Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(0),
            Err(err) => return Err(err),
        };
        let entries = Self::parse_disk_bytes(&bytes)?.take_all_for_restore();
        let restored = entries.iter().filter(|entry| restore(entry)).count();
        if restored != entries.len() {
            return Err(io::Error::other(format!(
                "restored {restored} of {} window(s); saved journal retained",
                entries.len()
            )));
        }
        if fs::read(path)? != bytes {
            return Err(io::Error::other("journal changed during recovery; saved journal retained"));
        }
        fs::remove_file(path)?;
        Ok(restored)
    }

    /// Destructive ownership transfer for callers explicitly taking custody of all entries.
    /// OS restore paths must instead load, apply, and acknowledge only confirmed returns.
    pub fn recover_and_clear_file(path: &Path) -> io::Result<Vec<JournalEntry>> {
        let mut journal = Self::load_from_disk(path)?;
        let entries = journal.take_all_for_restore();
        match fs::remove_file(path) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
        Ok(entries)
    }

    /// Generation-guarded disk cleanup (`BUG-017`): only deletes the journal file on disk if
    /// no newer tiling generation has started and the in-memory journal is empty.
    pub fn delete_file_if_generation_unchanged(
        &self,
        path: &Path,
        expected_generation: u64,
    ) -> io::Result<bool> {
        if self.current_generation != expected_generation || !self.entries.is_empty() {
            return Ok(false);
        }
        match fs::remove_file(path) {
            Ok(()) => Ok(true),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
            Err(e) => Err(e),
        }
    }

    /// PID-recycling restore safety guard (`BUG-021`):
    /// when `expected_bundle_id` is non-empty, restoration is ONLY permitted if the currently
    /// running process for that PID reports a case-insensitive matching bundle/exe identity.
    #[inline]
    pub fn should_allow_restore(
        expected_bundle_id: Option<&str>,
        running_bundle_id: Option<&str>,
    ) -> bool {
        let Some(expected) = expected_bundle_id.map(str::trim).filter(|s| !s.is_empty()) else {
            return true;
        };
        let Some(running) = running_bundle_id.map(str::trim).filter(|s| !s.is_empty()) else {
            return false;
        };
        expected.eq_ignore_ascii_case(running)
    }
}
