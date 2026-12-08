//! O(1) incremental byte-offset file tailer with truncation/inode-rotation/UTF-8 boundary safety
//! and SIMD-accelerated JSONL line splitting & pre-filtering.

use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom};
use std::path::Path;

use memchr::{memchr, memmem};

use crate::model::AgentTranscriptKind;

/// Stateless tail reader mirroring `FileTailReader.swift`.
pub struct FileTailReader;

impl FileTailReader {
    /// Reads at most `max_bytes` from the tail of `path`.
    /// Returns `(data, truncated_from_start)`.
    pub fn read_tail_data(path: &Path, max_bytes: u64) -> io::Result<(Vec<u8>, bool)> {
        let mut f = File::open(path)?;
        let end_offset = f.seek(SeekFrom::End(0))?;
        if end_offset == 0 {
            return Ok((Vec::new(), false));
        }
        if max_bytes == 0 {
            return Ok((Vec::new(), true));
        }
        let start_offset = end_offset.saturating_sub(max_bytes);
        let mut truncated_from_start = start_offset > 0;
        if start_offset > 0 {
            // Peek the preceding byte (`INV-021b`): if `start_offset` lands immediately after `\n`,
            // the first line in the tail slice is already complete and must NOT be dropped.
            f.seek(SeekFrom::Start(start_offset - 1))?;
            let mut prev = [0u8; 1];
            if f.read_exact(&mut prev).is_ok() && prev[0] == b'\n' {
                truncated_from_start = false;
            }
        } else {
            f.seek(SeekFrom::Start(0))?;
        }
        let to_read = end_offset - start_offset;
        let cap = (to_read.min(usize::MAX as u64)) as usize;
        let mut buf = Vec::with_capacity(cap.min(16 * 1024 * 1024));
        f.take(to_read).read_to_end(&mut buf)?;
        Ok((buf, truncated_from_start))
    }

    /// UTF-8 lossy decoding with optional drop of a potentially truncated leading line.
    /// Drops before the first `0x0A` byte *before* decoding so split multi-byte UTF-8 prefixes
    /// never leak replacement characters into valid lines.
    pub fn decode_tail_text(data: &[u8], drop_partial_first_line: bool) -> String {
        if data.is_empty() {
            return String::new();
        }
        let slice = if drop_partial_first_line {
            match memchr(b'\n', data) {
                Some(nl) => &data[nl + 1..],
                None => return String::new(),
            }
        } else {
            data
        };
        String::from_utf8_lossy(slice).into_owned()
    }

    /// Reads complete non-empty lines from the tail of `path` within `max_bytes`.
    pub fn read_tail_lines(path: &Path, max_bytes: u64) -> io::Result<Vec<String>> {
        let (data, truncated) = Self::read_tail_data(path, max_bytes)?;
        if data.is_empty() {
            return Ok(Vec::new());
        }
        let text = Self::decode_tail_text(&data, truncated);
        Ok(text
            .split('\n')
            .map(|l| l.strip_suffix('\r').unwrap_or(l))
            .filter(|l| !l.is_empty())
            .map(ToString::to_string)
            .collect())
    }
}

/// Incremental JSONL line splitter, deterministic 64-bit FNV-1a hasher, and SIMD keyword pre-filter.
pub struct TranscriptIncremental;

impl TranscriptIncremental {
    pub const DEFAULT_MAX_PARTIAL_BYTES: usize = 2_000_000;

    /// Deterministic 64-bit FNV-1a hash formatted as lowercase hex (exact match to Swift `String(hash, radix: 16)`).
    #[inline]
    pub fn stable_hash_hex(input: &str) -> String {
        let mut hash: u64 = 14_695_981_039_346_656_037;
        for &byte in input.as_bytes() {
            hash ^= byte as u64;
            hash = hash.wrapping_mul(1_099_511_628_211);
        }
        format!("{:x}", hash)
    }

    /// Splits complete `\n`-terminated JSONL lines across arbitrary byte chunks while buffering
    /// incomplete trailing bytes without corrupting multi-byte UTF-8 sequences.
    pub fn split_complete_jsonl_lines(
        previous_partial: &[u8],
        incoming: &[u8],
        drop_first_partial_line: bool,
        max_partial_bytes: usize,
    ) -> (Vec<String>, Vec<u8>) {
        let mut discarding = false;
        Self::split_complete_jsonl_lines_stateful(
            previous_partial,
            incoming,
            drop_first_partial_line,
            max_partial_bytes,
            &mut discarding,
        )
    }

    /// Stateful variant tracking `discarding_oversized` across chunks (`BUG-007`):
    /// if a single line exceeds `max_partial_bytes` without `\n`, subsequent chunks discard bytes
    /// until the terminating `\n` so broken mid-line tails are NEVER emitted as valid JSONL rows.
    /// Zero-copy on `incoming` even when `previous_partial` is non-empty (stitches ONLY the bridged first line).
    pub fn split_complete_jsonl_lines_stateful(
        previous_partial: &[u8],
        incoming: &[u8],
        drop_first_partial_line: bool,
        max_partial_bytes: usize,
        discarding_oversized: &mut bool,
    ) -> (Vec<String>, Vec<u8>) {
        if previous_partial.is_empty() && incoming.is_empty() {
            return (Vec::new(), Vec::new());
        }

        let effective_drop_first = drop_first_partial_line || *discarding_oversized;

        // Handle case where previous_partial is non-empty and we are NOT discarding it:
        // stitch ONLY up to the first `\n` in `incoming`, avoiding copying the rest of `incoming`.
        if !*discarding_oversized && !previous_partial.is_empty() {
            if incoming.is_empty() {
                if effective_drop_first {
                    return Self::scan_buf_zero_copy(
                        previous_partial,
                        true,
                        max_partial_bytes,
                        discarding_oversized,
                    );
                }
                if previous_partial.len() > max_partial_bytes {
                    *discarding_oversized = true;
                    return (Vec::new(), Vec::new());
                }
                return (Vec::new(), previous_partial.to_vec());
            }
            match memchr(b'\n', incoming) {
                None => {
                    if effective_drop_first {
                        return (Vec::new(), Vec::new());
                    }
                    let total = previous_partial.len().saturating_add(incoming.len());
                    if total > max_partial_bytes {
                        *discarding_oversized = true;
                        return (Vec::new(), Vec::new());
                    }
                    let mut combined = Vec::with_capacity(total);
                    combined.extend_from_slice(previous_partial);
                    combined.extend_from_slice(incoming);
                    return (Vec::new(), combined);
                }
                Some(nl_idx) => {
                    let mut lines = Vec::with_capacity((incoming.len() / 64).min(4096) + 1);
                    if !effective_drop_first {
                        let mut stitched = Vec::with_capacity(previous_partial.len() + nl_idx);
                        stitched.extend_from_slice(previous_partial);
                        stitched.extend_from_slice(&incoming[..nl_idx]);
                        if stitched.last() == Some(&b'\r') {
                            stitched.pop();
                        }
                        if !stitched.is_empty() {
                            let line = match String::from_utf8(stitched) {
                                Ok(valid) => valid,
                                Err(e) => String::from_utf8_lossy(e.as_bytes()).into_owned(),
                            };
                            if !line.is_empty() {
                                lines.push(line);
                            }
                        }
                    } else {
                        *discarding_oversized = false;
                    }
                    let (rest_lines, rem) = Self::scan_buf_zero_copy(
                        &incoming[nl_idx + 1..],
                        false,
                        max_partial_bytes,
                        discarding_oversized,
                    );
                    lines.extend(rest_lines);
                    return (lines, rem);
                }
            }
        }

        if incoming.is_empty() {
            return (Vec::new(), Vec::new());
        }
        Self::scan_buf_zero_copy(
            incoming,
            effective_drop_first,
            max_partial_bytes,
            discarding_oversized,
        )
    }

    fn scan_buf_zero_copy(
        buf: &[u8],
        drop_first: bool,
        max_partial_bytes: usize,
        discarding_oversized: &mut bool,
    ) -> (Vec<String>, Vec<u8>) {
        if buf.is_empty() {
            return (Vec::new(), Vec::new());
        }
        let mut start = 0usize;
        let mut skipped_first = !drop_first;
        let mut lines: Vec<String> = Vec::with_capacity((buf.len() / 64).min(4096));

        while start < buf.len() {
            let Some(rel_nl) = memchr(b'\n', &buf[start..]) else {
                break;
            };
            let nl_idx = start + rel_nl;
            if !skipped_first {
                skipped_first = true;
                *discarding_oversized = false;
                start = nl_idx + 1;
                continue;
            }
            let mut line_end = nl_idx;
            if line_end > start && buf[line_end - 1] == b'\r' {
                line_end -= 1;
            }
            if line_end > start {
                let raw = &buf[start..line_end];
                let line = match std::str::from_utf8(raw) {
                    Ok(valid) => valid.to_owned(),
                    Err(_) => String::from_utf8_lossy(raw).into_owned(),
                };
                if !line.is_empty() {
                    lines.push(line);
                }
            }
            start = nl_idx + 1;
        }

        if !skipped_first {
            return (Vec::new(), Vec::new());
        }
        if start >= buf.len() {
            return (lines, Vec::new());
        }
        let remaining = &buf[start..];
        if remaining.len() > max_partial_bytes {
            *discarding_oversized = true;
            return (lines, Vec::new());
        }
        (lines, remaining.to_vec())
    }

    /// SIMD substring pre-filter executed before JSON deserialization to skip irrelevant bulky lines.
    #[inline]
    pub fn should_decode_line(line: &str, kind: AgentTranscriptKind, is_head: bool) -> bool {
        if line.is_empty() {
            return false;
        }
        let bytes = line.as_bytes();
        match kind {
            AgentTranscriptKind::Antigravity => {
                if is_head {
                    memmem::find(bytes, b"USER_EXPLICIT").is_some()
                } else {
                    memmem::find(bytes, b"USER_INPUT").is_some()
                        || memmem::find(bytes, b"PLANNER_RESPONSE").is_some()
                }
            }
            AgentTranscriptKind::Claude => {
                if is_head {
                    memmem::find(bytes, b"customTitle").is_some()
                } else {
                    memmem::find(bytes, b"\"user\"").is_some()
                        || memmem::find(bytes, b"\"assistant\"").is_some()
                        || memmem::find(bytes, b"customTitle").is_some()
                }
            }
            AgentTranscriptKind::Omp => {
                if is_head {
                    memmem::find(bytes, b"\"title\"").is_some()
                } else {
                    memmem::find(bytes, b"\"message\"").is_some()
                }
            }
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct FileIdentity {
    #[cfg(unix)]
    dev: u64,
    #[cfg(unix)]
    ino: u64,
    #[cfg(not(unix))]
    created_nanos: Option<u128>,
}

impl FileIdentity {
    fn from_metadata(meta: &std::fs::Metadata) -> Self {
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            Self {
                dev: meta.dev(),
                ino: meta.ino(),
            }
        }
        #[cfg(not(unix))]
        {
            let created_nanos = meta
                .created()
                .ok()
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|d| d.as_nanos());
            Self { created_nanos }
        }
    }
}

/// Output of a single incremental tail poll.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TailPollResult {
    pub lines: Vec<String>,
    /// True if the file was opened for the first time, rotated (new inode), or truncated.
    pub reset: bool,
    pub bytes_read: u64,
    pub current_offset: u64,
}

/// O(1) stateful incremental byte-offset file tailer safe across appends, truncations,
/// inode rotations, and arbitrary multi-byte UTF-8 split boundaries.
#[derive(Debug, Clone)]
pub struct IncrementalFileTailer {
    offset: u64,
    file_id: Option<FileIdentity>,
    partial: Vec<u8>,
    discarding_oversized: bool,
    max_initial_bytes: u64,
    max_partial_bytes: usize,
}

impl IncrementalFileTailer {
    pub fn new(max_initial_bytes: u64) -> Self {
        Self {
            offset: 0,
            file_id: None,
            partial: Vec::new(),
            discarding_oversized: false,
            max_initial_bytes,
            max_partial_bytes: TranscriptIncremental::DEFAULT_MAX_PARTIAL_BYTES,
        }
    }

    pub fn with_max_partial_bytes(mut self, max_partial_bytes: usize) -> Self {
        self.max_partial_bytes = max_partial_bytes;
        self
    }

    pub fn offset(&self) -> u64 {
        self.offset
    }

    pub fn partial_bytes(&self) -> &[u8] {
        &self.partial
    }

    pub fn reset_state(&mut self) {
        self.offset = 0;
        self.file_id = None;
        self.partial.clear();
        self.discarding_oversized = false;
    }

    /// Polls `path` for newly appended lines in O(delta) bytes.
    pub fn poll(&mut self, path: &Path) -> io::Result<TailPollResult> {
        let mut f = File::open(path)?;
        let meta = f.metadata()?;
        let cur_id = FileIdentity::from_metadata(&meta);
        let file_len = meta.len();

        let rotated = self.file_id.map(|prev| prev != cur_id).unwrap_or(true);
        let truncated = file_len < self.offset;
        let reset = rotated || truncated;

        let drop_first_partial;
        if reset {
            self.partial.clear();
            self.discarding_oversized = false;
            self.file_id = Some(cur_id);
            if self.max_initial_bytes > 0 && file_len > self.max_initial_bytes {
                self.offset = file_len - self.max_initial_bytes;
                let mut prev = [0u8; 1];
                let starts_after_nl = f.seek(SeekFrom::Start(self.offset - 1)).is_ok()
                    && f.read_exact(&mut prev).is_ok()
                    && prev[0] == b'\n';
                drop_first_partial = !starts_after_nl;
            } else {
                self.offset = 0;
                drop_first_partial = false;
            }
        } else {
            drop_first_partial = false;
            if file_len == self.offset {
                return Ok(TailPollResult {
                    lines: Vec::new(),
                    reset: false,
                    bytes_read: 0,
                    current_offset: self.offset,
                });
            }
        }

        let delta = file_len.saturating_sub(self.offset);
        if delta == 0 {
            return Ok(TailPollResult {
                lines: Vec::new(),
                reset,
                bytes_read: 0,
                current_offset: self.offset,
            });
        }

        f.seek(SeekFrom::Start(self.offset))?;
        let cap = (delta.min(usize::MAX as u64)) as usize;
        let mut incoming = Vec::with_capacity(cap.min(16 * 1024 * 1024));
        f.take(delta).read_to_end(&mut incoming)?;
        let bytes_read = incoming.len() as u64;
        self.offset = self.offset.saturating_add(bytes_read);

        let (lines, remaining) = TranscriptIncremental::split_complete_jsonl_lines_stateful(
            &self.partial,
            &incoming,
            drop_first_partial,
            self.max_partial_bytes,
            &mut self.discarding_oversized,
        );
        self.partial = remaining;

        Ok(TailPollResult {
            lines,
            reset,
            bytes_read,
            current_offset: self.offset,
        })
    }
}
