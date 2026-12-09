//! Ambient top-bar agent activity feed & marquee ticker (exact parity with `AgentActivityFeed.swift`).

use std::collections::{HashSet, VecDeque};

use serde::{Deserialize, Serialize};

use crate::model::{BundleId, FastBuildHasher, FastHashMap};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentSignal {
    pub id: String,
    pub name: String,
    pub is_streaming: bool,
    pub unread_count: usize,
    pub last_turn_id: Option<String>,
    pub last_turn_role: Option<String>,
    pub last_assistant_preview: String,
    pub session_updated_at: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AgentFeedKind {
    Working,
    Thinking,
    Unread,
    Replied,
    Finished,
    Started,
    Message,
}

impl AgentFeedKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Working => "working",
            Self::Thinking => "thinking",
            Self::Unread => "unread",
            Self::Replied => "replied",
            Self::Finished => "finished",
            Self::Started => "started",
            Self::Message => "message",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentFeedItem {
    pub id: String,
    pub entity_id: String,
    pub name: String,
    pub kind: AgentFeedKind,
    pub text: String,
    pub at: f64,
}

#[derive(Debug, Clone)]
struct BaselineEntry {
    is_streaming: bool,
    unread_count: usize,
    last_turn_id: Option<String>,
    stamp: u64,
}

#[derive(Debug, Clone, Default)]
pub struct AgentActivityFeed {
    events: Vec<AgentFeedItem>,
    last: FastHashMap<String, BaselineEntry>,
    has_baseline: bool,
    next_event_seq: u64,
    ingest_stamp: u64,
}

impl AgentActivityFeed {
    pub const EVENT_TTL: f64 = 15.0 * 60.0;
    pub const MAX_EVENTS: usize = 12;
    pub const THINKING_WINDOW: f64 = 120.0;

    pub fn new() -> Self {
        Self::default()
    }

    pub fn events(&self) -> &[AgentFeedItem] {
        &self.events
    }

    /// Ingests a round of signals with zero steady-state HashMap reallocations.
    /// First call builds baseline silently (no flood on startup).
    /// Returns `true` if new events were emitted.
    pub fn ingest(&mut self, signals: &[AgentSignal], now: f64) -> bool {
        let safe_now = if now.is_finite() { now } else { 0.0 };
        self.events
            .retain(|e| e.at.is_finite() && (safe_now - e.at) <= Self::EVENT_TTL);

        self.ingest_stamp = self.ingest_stamp.wrapping_add(1);
        let stamp = self.ingest_stamp;

        let mut added: Vec<AgentFeedItem> = Vec::new();
        if self.has_baseline {
            let mut next_seq = self.next_event_seq;
            let mut take_seq = || {
                next_seq = next_seq.wrapping_add(1);
                next_seq
            };
            let mut unique_seen = 0usize;
            for s in signals {
                if let Some(prev) = self.last.get_mut(s.id.as_str()) {
                    // Preserve Swift `uniquingKeysWith: { a, _ in a }`: ignore duplicate IDs in same round for baseline update.
                    let first_seen_this_round = prev.stamp != stamp;
                    if !prev.is_streaming && s.is_streaming {
                        let seq = take_seq();
                        added.push(Self::make_event(
                            s,
                            AgentFeedKind::Started,
                            "开始执行".to_string(),
                            safe_now,
                            seq,
                        ));
                    } else if prev.is_streaming && !s.is_streaming {
                        let seq = take_seq();
                        added.push(Self::make_event(
                            s,
                            AgentFeedKind::Finished,
                            "已完成".to_string(),
                            safe_now,
                            seq,
                        ));
                    }
                    if s.last_turn_role.as_deref() == Some("assistant") {
                        if let Some(tid) = s.last_turn_id.as_deref() {
                            if prev.last_turn_id.as_deref() != Some(tid) {
                                let preview = if s.last_assistant_preview.is_empty() {
                                    "有新回复".to_string()
                                } else {
                                    format!("回复：{}", s.last_assistant_preview)
                                };
                                let seq = take_seq();
                                added.push(Self::make_event(
                                    s,
                                    AgentFeedKind::Replied,
                                    preview,
                                    safe_now,
                                    seq,
                                ));
                            }
                        }
                    }
                    if s.unread_count > prev.unread_count {
                        let delta = s.unread_count - prev.unread_count;
                        let seq = take_seq();
                        added.push(Self::make_event(
                            s,
                            AgentFeedKind::Message,
                            format!("{} 条新消息", delta),
                            safe_now,
                            seq,
                        ));
                    }
                    if first_seen_this_round {
                        unique_seen += 1;
                        prev.is_streaming = s.is_streaming;
                        prev.unread_count = s.unread_count;
                        if prev.last_turn_id != s.last_turn_id {
                            prev.last_turn_id = s.last_turn_id.clone();
                        }
                        prev.stamp = stamp;
                    }
                } else {
                    unique_seen += 1;
                    self.last.insert(
                        s.id.clone(),
                        BaselineEntry {
                            is_streaming: s.is_streaming,
                            unread_count: s.unread_count,
                            last_turn_id: s.last_turn_id.clone(),
                            stamp,
                        },
                    );
                }
            }
            self.next_event_seq = next_seq;
            if self.last.len() != unique_seen {
                self.last.retain(|_, v| v.stamp == stamp);
            }
        } else {
            if self.last.capacity() < signals.len() {
                self.last = FastHashMap::with_capacity_and_hasher(signals.len(), FastBuildHasher);
            }
            for s in signals {
                self.last.entry(s.id.clone()).or_insert_with(|| BaselineEntry {
                    is_streaming: s.is_streaming,
                    unread_count: s.unread_count,
                    last_turn_id: s.last_turn_id.clone(),
                    stamp,
                });
            }
            self.has_baseline = true;
        }

        if added.is_empty() {
            return false;
        }
        let mut combined = Vec::with_capacity((added.len() + self.events.len()).min(Self::MAX_EVENTS));
        for item in added.into_iter().chain(self.events.drain(..)).take(Self::MAX_EVENTS) {
            combined.push(item);
        }
        self.events = combined;
        true
    }

    /// Builds marquee ticker list: live states (`Working > Thinking > Unread`) followed by recent events.
    /// Deduplicates emitted item IDs even if `signals` contains duplicate entity IDs (`INV-040a`).
    pub fn ticker_items(&self, signals: &[AgentSignal], now: f64, limit: usize) -> Vec<AgentFeedItem> {
        if limit == 0 {
            return Vec::new();
        }
        let safe_now = if now.is_finite() { now } else { 0.0 };
        let mut working_ids: Vec<&str> = Vec::with_capacity(8);
        let mut seen_ids: std::collections::HashSet<String> =
            std::collections::HashSet::with_capacity(limit * 2);
        let mut out = Vec::with_capacity(limit);

        for s in signals.iter().filter(|s| s.is_streaming) {
            if !working_ids.contains(&s.id.as_str()) {
                working_ids.push(s.id.as_str());
            }
            if out.len() < limit {
                let item = Self::make_live(s, AgentFeedKind::Working, "正在执行…".to_string());
                if seen_ids.insert(item.id.clone()) {
                    out.push(item);
                }
            }
        }
        if out.len() >= limit {
            return out;
        }
        for s in signals.iter().filter(|s| {
            !s.is_streaming
                && s.last_turn_role.as_deref() == Some("user")
                && s.session_updated_at.is_finite()
                && s.session_updated_at > 0.0
                && safe_now >= s.session_updated_at
                && (safe_now - s.session_updated_at) < Self::THINKING_WINDOW
        }) {
            let item = Self::make_live(s, AgentFeedKind::Thinking, "处理中…".to_string());
            if seen_ids.insert(item.id.clone()) {
                out.push(item);
                if out.len() >= limit {
                    return out;
                }
            }
        }
        for s in signals.iter().filter(|s| s.unread_count > 0) {
            let item = Self::make_live(
                s,
                AgentFeedKind::Unread,
                format!("{} 条未读", s.unread_count),
            );
            if seen_ids.insert(item.id.clone()) {
                out.push(item);
                if out.len() >= limit {
                    return out;
                }
            }
        }
        for ev in &self.events {
            if out.len() >= limit {
                break;
            }
            // Only suppress `.started` when the entity is actively `.working` (`INV-026b`).
            if ev.kind == AgentFeedKind::Started && working_ids.contains(&ev.entity_id.as_str()) {
                continue;
            }
            if seen_ids.insert(ev.id.clone()) {
                out.push(ev.clone());
            }
        }
        out
    }

    fn make_event(s: &AgentSignal, kind: AgentFeedKind, text: String, now: f64, seq: u64) -> AgentFeedItem {
        let ts_int = now.trunc() as i64;
        AgentFeedItem {
            id: format!("{}-{}-{}-{}", s.id, kind.as_str(), ts_int, seq),
            entity_id: s.id.clone(),
            name: s.name.clone(),
            kind,
            text,
            at: now,
        }
    }

    fn make_live(s: &AgentSignal, kind: AgentFeedKind, text: String) -> AgentFeedItem {
        AgentFeedItem {
            id: format!("{}-{}", s.id, kind.as_str()),
            entity_id: s.id.clone(),
            name: s.name.clone(),
            kind,
            text,
            at: 0.0,
        }
    }
}

// ===========================================================================
// Universal Multi-App Activity Marquee Engine (`INV-040`, `BUG-063..066`)
// ===========================================================================

/// Strict priority tiers for universal multi-app marquee scheduling.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ActivityPriority {
    Low = 0,
    Normal = 1,
    High = 2,
    Live = 3,
    Urgent = 4,
}

/// Activity category extracted from ANY stranger desktop app, CLI agent, or quota hook.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum UniversalFeedKind {
    Error,
    Working,
    Progress,
    Unread,
    Replied,
    Finished,
    Started,
    Ready,
    Status,
}

impl UniversalFeedKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Error => "error",
            Self::Working => "working",
            Self::Progress => "progress",
            Self::Unread => "unread",
            Self::Replied => "replied",
            Self::Finished => "finished",
            Self::Started => "started",
            Self::Ready => "ready",
            Self::Status => "status",
        }
    }

    pub fn default_priority(self) -> ActivityPriority {
        match self {
            Self::Error => ActivityPriority::Urgent,
            Self::Working | Self::Progress => ActivityPriority::Live,
            Self::Unread => ActivityPriority::High,
            Self::Replied | Self::Finished | Self::Started | Self::Ready => ActivityPriority::Normal,
            Self::Status => ActivityPriority::Low,
        }
    }
}

/// Universal per-app signal combining window title, Dock/OS badge, explicit progress/busy flags,
/// and optional agent transcript metadata.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UniversalAppSignal {
    pub entity_id: String,
    pub app_name: String,
    pub window_title: String,
    pub badge_label: Option<String>,
    pub progress_pct: Option<f64>,
    pub is_busy: bool,
    pub is_streaming: bool,
    pub unread_count: usize,
    pub last_turn_id: Option<String>,
    pub last_turn_role: Option<String>,
    pub last_assistant_preview: String,
    pub session_updated_at: f64,
}

impl From<&AgentSignal> for UniversalAppSignal {
    fn from(a: &AgentSignal) -> Self {
        Self {
            entity_id: a.id.clone(),
            app_name: a.name.clone(),
            window_title: String::new(),
            badge_label: None,
            progress_pct: None,
            is_busy: a.is_streaming,
            is_streaming: a.is_streaming,
            unread_count: a.unread_count,
            last_turn_id: a.last_turn_id.clone(),
            last_turn_role: a.last_turn_role.clone(),
            last_assistant_preview: a.last_assistant_preview.clone(),
            session_updated_at: a.session_updated_at,
        }
    }
}

/// Result of [`extract_title_activity`] for any stranger app window.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExtractedTitleActivity {
    pub kind: UniversalFeedKind,
    pub priority: ActivityPriority,
    pub summary: String,
    pub unread_count: Option<usize>,
    pub progress_pct: Option<f64>,
    pub is_live: bool,
}

/// Parses an OS badge label (`"3"`, `"99+"`, `"•"`, `"!"`) into a positive unread count.
fn parse_badge_unread(badge_label: Option<&str>) -> Option<usize> {
    let raw = badge_label?.trim();
    if raw.is_empty() {
        return None;
    }
    if raw == "•" || raw == "●" || raw == "!" || raw == "*" {
        return Some(1);
    }
    let cleaned = raw.trim_end_matches('+').trim();
    if let Ok(n) = cleaned.parse::<usize>() {
        if n > 0 {
            return Some(n.min(999_999));
        }
    }
    None
}

/// Scans a window title for unread badge patterns like `(3)`, `[12]`, `（4）`, `【8】`, `(99+)`,
/// `• 5`, `3 unread`, `3 条未读`, `3 条新消息` while ignoring years `(2025)` or ports `(8080)`.
fn parse_title_unread(title: &str) -> Option<usize> {
    let trimmed = title.trim();
    if trimmed.is_empty() {
        return None;
    }
    // 1) Bracketed counts at start or end (or separated by whitespace): `(3)`, `[12]`, `(99+)`, `（4）`, `【8】`
    let chars: Vec<char> = trimmed.chars().collect();
    let n_chars = chars.len();
    let mut i = 0usize;
    while i < n_chars {
        let close = match chars[i] {
            '(' => Some(')'),
            '[' => Some(']'),
            '（' => Some('）'),
            '【' => Some('】'),
            _ => None,
        };
        if let Some(close_ch) = close {
            let at_start = i == 0;
            let prev_sep = at_start
                || chars[i - 1].is_whitespace()
                || matches!(chars[i - 1], '-' | '·' | '|' | ':');
            if prev_sep {
                let mut j = i + 1;
                let mut val: usize = 0;
                let mut digits = 0usize;
                while j < n_chars && chars[j].is_ascii_digit() {
                    if digits < 6 {
                        val = val.saturating_mul(10).saturating_add((chars[j] as u8 - b'0') as usize);
                    }
                    digits += 1;
                    j += 1;
                }
                let has_plus = j < n_chars && chars[j] == '+';
                if has_plus {
                    j += 1;
                }
                if digits > 0 && j < n_chars && chars[j] == close_ch {
                    let at_end = j + 1 == n_chars;
                    let next_sep = at_end
                        || chars[j + 1].is_whitespace()
                        || matches!(chars[j + 1], '-' | '·' | '|' | ':' | '—');
                    // Reject 4-digit years like (2025) / (2026) or ports (8080) unless `+` suffix present.
                    if next_sep && val > 0 && (val <= 999 || has_plus) {
                        return Some(val.min(999_999));
                    }
                }
            }
        }
        i += 1;
    }

    // 2) Bullet unread: `• 5` or `● 12`
    for bullet in ['•', '●'] {
        if let Some(pos) = trimmed.find(bullet) {
            let after = trimmed[pos + bullet.len_utf8()..].trim_start();
            let num_str: String = after.chars().take_while(|c| c.is_ascii_digit()).collect();
            if !num_str.is_empty() && num_str.len() <= 3 {
                if let Ok(v) = num_str.parse::<usize>() {
                    if v > 0 {
                        return Some(v);
                    }
                }
            }
        }
    }

    // 3) Explicit text: `3 unread`, `5 new messages`, `3 条未读`, `3 条新消息`
    let lower = trimmed.to_lowercase();
    for marker in [" unread", " new message", "条未读", " 条未读", "条新消息", " 条新消息"] {
        if let Some(pos) = lower.find(marker) {
            let before = lower[..pos].trim_end();
            let digits_rev: String = before
                .chars()
                .rev()
                .take_while(|c| c.is_ascii_digit())
                .collect();
            if !digits_rev.is_empty() && digits_rev.len() <= 5 {
                let digits: String = digits_rev.chars().rev().collect();
                if let Ok(v) = digits.parse::<usize>() {
                    if v > 0 {
                        return Some(v.min(999_999));
                    }
                }
            }
        }
    }
    None
}

/// Scans a window title for percentage progress (`68%`, `45.2%`) or step fraction (`[3/10]`).
fn parse_title_progress(title: &str) -> Option<f64> {
    let bytes = title.as_bytes();
    // 1) `<number>%`
    for (idx, &b) in bytes.iter().enumerate() {
        if b == b'%' && idx > 0 {
            let mut start = idx;
            let mut seen_dot = false;
            while start > 0 {
                let prev = bytes[start - 1];
                if prev.is_ascii_digit() {
                    start -= 1;
                } else if prev == b'.' && !seen_dot {
                    seen_dot = true;
                    start -= 1;
                } else {
                    break;
                }
            }
            if start < idx {
                // Ensure the number isn't glued to a word character on the left (e.g. `v25%`).
                let left_ok = start == 0 || !bytes[start - 1].is_ascii_alphabetic();
                if left_ok {
                    if let Ok(s) = std::str::from_utf8(&bytes[start..idx]) {
                        if let Ok(pct) = s.parse::<f64>() {
                            if pct.is_finite() && (0.0..=100.0).contains(&pct) {
                                return Some(pct);
                            }
                        }
                    }
                }
            }
        }
    }

    // 2) Bracketed step fraction `[3/10]` or `(3/10)`
    let chars: Vec<char> = title.chars().collect();
    for i in 0..chars.len() {
        let close = match chars[i] {
            '[' => Some(']'),
            '(' => Some(')'),
            _ => None,
        };
        if let Some(close_ch) = close {
            if let Some(rel_end) = chars[i + 1..].iter().position(|&c| c == close_ch) {
                let inner: String = chars[i + 1..i + 1 + rel_end].iter().collect();
                if let Some((a, b)) = inner.split_once('/') {
                    if let (Ok(num), Ok(den)) = (a.trim().parse::<f64>(), b.trim().parse::<f64>()) {
                        if num.is_finite()
                            && den.is_finite()
                            && den > 0.0
                            && num >= 0.0
                            && num <= den
                            && den <= 10_000.0
                        {
                            return Some(((num / den) * 100.0).clamp(0.0, 100.0));
                        }
                    }
                }
            }
        }
    }
    None
}

fn contains_ci_token(lower_title: &str, token: &str) -> bool {
    let is_cjk = token.chars().any(|c| ('\u{4E00}'..='\u{9FFF}').contains(&c));
    if is_cjk || token.contains(' ') || !token.chars().all(|c| c.is_ascii_alphanumeric()) {
        return lower_title.contains(token);
    }
    let mut offset = 0usize;
    while let Some(pos) = lower_title[offset..].find(token) {
        let abs = offset + pos;
        let end = abs + token.len();
        let left_ok = lower_title[..abs]
            .chars()
            .next_back()
            .map(|c| !c.is_alphanumeric() && c != '_')
            .unwrap_or(true);
        let right_ok = lower_title[end..]
            .chars()
            .next()
            .map(|c| !c.is_alphanumeric() && c != '_')
            .unwrap_or(true);
        if left_ok && right_ok {
            return true;
        }
        offset = abs + 1;
        if offset >= lower_title.len() {
            break;
        }
    }
    false
}

fn detect_error_phrase(lower_title: &str) -> Option<&'static str> {
    const ERROR_MARKERS: &[(&str, &str)] = &[
        ("build failed", "构建失败"),
        ("compile failed", "编译失败"),
        ("compilation failed", "编译失败"),
        ("test failed", "测试失败"),
        ("tests failed", "测试失败"),
        ("rate limit", "触发限流"),
        ("429", "请求限流 (429)"),
        ("crashed", "进程崩溃"),
        ("crash", "进程崩溃"),
        ("error:", "运行出错"),
        ("[error]", "运行出错"),
        ("failed", "执行失败"),
        ("构建失败", "构建失败"),
        ("编译失败", "编译失败"),
        ("下载失败", "下载失败"),
        ("运行失败", "运行失败"),
        ("报错", "运行报错"),
        ("出错", "运行出错"),
        ("失败", "执行失败"),
        ("❌", "执行出错"),
        ("🔴", "异常告警"),
    ];
    for &(marker, label) in ERROR_MARKERS {
        if contains_ci_token(lower_title, marker) {
            return Some(label);
        }
    }
    None
}

fn detect_busy_verb(lower_title: &str) -> Option<&'static str> {
    const BUSY_MARKERS: &[(&str, &str)] = &[
        ("compiling", "编译中"),
        ("building", "构建中"),
        ("downloading", "下载中"),
        ("uploading", "上传中"),
        ("rendering", "渲染中"),
        ("exporting", "导出中"),
        ("indexing", "索引中"),
        ("syncing", "同步中"),
        ("installing", "安装中"),
        ("updating", "更新中"),
        ("deploying", "部署中"),
        ("testing", "测试中"),
        ("running", "运行中"),
        ("generating", "生成中"),
        ("thinking", "思考中"),
        ("streaming", "输出中"),
        ("loading", "加载中"),
        ("编译中", "编译中"),
        ("构建中", "构建中"),
        ("下载中", "下载中"),
        ("上传中", "上传中"),
        ("渲染中", "渲染中"),
        ("导出中", "导出中"),
        ("索引中", "索引中"),
        ("同步中", "同步中"),
        ("安装中", "安装中"),
        ("更新中", "更新中"),
        ("运行中", "运行中"),
        ("生成中", "生成中"),
        ("思考中", "思考中"),
        ("处理中", "处理中"),
        ("加载中", "加载中"),
        ("⏳", "处理中"),
        ("🔄", "同步中"),
    ];
    for &(marker, label) in BUSY_MARKERS {
        if contains_ci_token(lower_title, marker) {
            return Some(label);
        }
    }
    None
}

fn detect_ready_phrase(lower_title: &str) -> Option<(UniversalFeedKind, &'static str)> {
    const DONE_MARKERS: &[(&str, UniversalFeedKind, &str)] = &[
        ("build succeeded", UniversalFeedKind::Finished, "构建成功"),
        ("succeeded", UniversalFeedKind::Finished, "已完成"),
        ("completed", UniversalFeedKind::Finished, "已完成"),
        ("finished", UniversalFeedKind::Finished, "已完成"),
        ("passed", UniversalFeedKind::Finished, "测试通过"),
        ("done", UniversalFeedKind::Finished, "已完成"),
        ("ready", UniversalFeedKind::Ready, "已就绪"),
        ("构建成功", UniversalFeedKind::Finished, "构建成功"),
        ("编译成功", UniversalFeedKind::Finished, "编译成功"),
        ("下载完成", UniversalFeedKind::Finished, "下载完成"),
        ("导出完成", UniversalFeedKind::Finished, "导出完成"),
        ("已完成", UniversalFeedKind::Finished, "已完成"),
        ("完成", UniversalFeedKind::Finished, "已完成"),
        ("已就绪", UniversalFeedKind::Ready, "已就绪"),
        ("✅", UniversalFeedKind::Finished, "已完成"),
        ("🟢", UniversalFeedKind::Ready, "已就绪"),
    ];
    for &(marker, kind, label) in DONE_MARKERS {
        if contains_ci_token(lower_title, marker) {
            return Some((kind, label));
        }
    }
    None
}

/// Universal title / badge / progress / busy activity extractor for ANY stranger app (`BUG-063`).
///
/// Automatically detects:
/// - Build / runtime errors (`Error`, priority `Urgent`)
/// - Explicit or title-embedded progress (`68%`, `[3/10]`, priority `Live`)
/// - Unread badges from `badge_label` or title `(3)`, `[12]`, `• 5`, `3 unread` (priority `High`)
/// - Active build/compile/download/render/sync/busy states (`Working`, priority `Live`)
/// - Completed / ready transitions (`Finished` / `Ready`, priority `Normal`)
pub fn extract_title_activity(
    prev_title: Option<&str>,
    curr_title: &str,
    badge_label: Option<&str>,
    progress_pct: Option<f64>,
    is_busy: bool,
) -> Option<ExtractedTitleActivity> {
    let curr_trimmed = curr_title.trim();
    let lower_curr = curr_trimmed.to_lowercase();

    let unread = parse_badge_unread(badge_label).or_else(|| parse_title_unread(curr_trimmed));
    let pct = progress_pct
        .filter(|p| p.is_finite())
        .map(|p| p.clamp(0.0, 100.0))
        .or_else(|| parse_title_progress(curr_trimmed));
    let busy_verb = detect_busy_verb(&lower_curr);

    // 1) Error / failure always takes highest priority (`Urgent`).
    if let Some(err_label) = detect_error_phrase(&lower_curr) {
        return Some(ExtractedTitleActivity {
            kind: UniversalFeedKind::Error,
            priority: ActivityPriority::Urgent,
            summary: err_label.to_string(),
            unread_count: unread,
            progress_pct: pct,
            is_live: true,
        });
    }

    // 2) Active percentage progress (`68%`, `[3/10]`, or explicit `progress_pct`).
    if let Some(p) = pct {
        if p >= 99.95 && !is_busy {
            let prev_had_incomplete = prev_title
                .and_then(parse_title_progress)
                .map(|pp| pp < 99.95)
                .unwrap_or(false);
            if prev_had_incomplete || prev_title.is_none() {
                return Some(ExtractedTitleActivity {
                    kind: UniversalFeedKind::Finished,
                    priority: ActivityPriority::Normal,
                    summary: "已完成 100%".to_string(),
                    unread_count: unread,
                    progress_pct: Some(100.0),
                    is_live: false,
                });
            }
        } else {
            let label = match busy_verb {
                Some(v) => format!("{} {:.0}%", v, p),
                None => format!("进度 {:.0}%", p),
            };
            return Some(ExtractedTitleActivity {
                kind: UniversalFeedKind::Progress,
                priority: ActivityPriority::Live,
                summary: label,
                unread_count: unread,
                progress_pct: Some(p),
                is_live: true,
            });
        }
    }

    // 3) Active busy / compiling / downloading / rendering state.
    if is_busy || busy_verb.is_some() {
        let summary = match busy_verb {
            Some(v) => format!("{}…", v),
            None => "活动中…".to_string(),
        };
        return Some(ExtractedTitleActivity {
            kind: UniversalFeedKind::Working,
            priority: ActivityPriority::Live,
            summary,
            unread_count: unread,
            progress_pct: None,
            is_live: true,
        });
    }

    // 4) Unread count from badge or window title.
    if let Some(n) = unread {
        return Some(ExtractedTitleActivity {
            kind: UniversalFeedKind::Unread,
            priority: ActivityPriority::High,
            summary: format!("{} 条未读", n),
            unread_count: Some(n),
            progress_pct: None,
            is_live: true,
        });
    }

    // 5) Completed / ready markers or transition out of a busy/progress previous title.
    if let Some((kind, label)) = detect_ready_phrase(&lower_curr) {
        return Some(ExtractedTitleActivity {
            kind,
            priority: ActivityPriority::Normal,
            summary: label.to_string(),
            unread_count: None,
            progress_pct: None,
            is_live: false,
        });
    }

    if let Some(prev) = prev_title {
        let lower_prev = prev.trim().to_lowercase();
        let prev_was_active =
            detect_busy_verb(&lower_prev).is_some() || parse_title_progress(prev).is_some();
        if prev_was_active && prev.trim() != curr_trimmed {
            return Some(ExtractedTitleActivity {
                kind: UniversalFeedKind::Finished,
                priority: ActivityPriority::Normal,
                summary: "已完成".to_string(),
                unread_count: None,
                progress_pct: None,
                is_live: false,
            });
        }
    }

    None
}

/// Event or live status entry produced by [`UniversalActivityFeed`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UniversalFeedItem {
    pub id: String,
    pub entity_id: String,
    pub app_name: String,
    pub kind: UniversalFeedKind,
    pub priority: ActivityPriority,
    pub text: String,
    pub at: f64,
    pub seq: u64,
    pub is_live: bool,
    pub repeat_count: u32,
}

/// Finite-safe descending timestamp key guaranteeing strict weak ordering (no NaN comparison traps).
#[inline]
fn finite_ts(v: f64) -> f64 {
    if v.is_finite() { v } else { f64::NEG_INFINITY }
}

/// Strict total ordering comparator on [`UniversalFeedItem`] (`INV-040`):
/// `(priority DESC, is_live DESC, at DESC, seq DESC, entity_id ASC, id ASC)`.
pub fn compare_feed_items(a: &UniversalFeedItem, b: &UniversalFeedItem) -> std::cmp::Ordering {
    b.priority
        .cmp(&a.priority)
        .then_with(|| b.is_live.cmp(&a.is_live))
        .then_with(|| finite_ts(b.at).total_cmp(&finite_ts(a.at)))
        .then_with(|| b.seq.cmp(&a.seq))
        .then_with(|| a.entity_id.cmp(&b.entity_id))
        .then_with(|| a.id.cmp(&b.id))
}

#[derive(Debug, Clone)]
struct UniversalBaselineEntry {
    is_streaming: bool,
    is_busy: bool,
    unread_count: usize,
    last_turn_id: Option<String>,
    window_title: String,
    last_extracted_kind: Option<UniversalFeedKind>,
    last_extracted_summary: String,
    stamp: u64,
}

/// Universal multi-app activity feed with per-entity anti-spam coalescing, bounded capacity,
/// unique monotonic IDs, strict weak ordering, and anti-starvation round-robin fairness (`INV-040`).
#[derive(Debug, Clone)]
pub struct UniversalActivityFeed {
    events: Vec<UniversalFeedItem>,
    last: FastHashMap<String, UniversalBaselineEntry>,
    has_baseline: bool,
    next_event_seq: u64,
    ingest_stamp: u64,
    max_events: usize,
    max_per_entity: usize,
    coalesce_window_secs: f64,
}

impl Default for UniversalActivityFeed {
    fn default() -> Self {
        Self::new()
    }
}

impl UniversalActivityFeed {
    pub const EVENT_TTL: f64 = 15.0 * 60.0;
    pub const DEFAULT_MAX_EVENTS: usize = 24;
    pub const DEFAULT_MAX_PER_ENTITY: usize = 3;
    pub const DEFAULT_COALESCE_WINDOW: f64 = 30.0;
    pub const THINKING_WINDOW: f64 = 120.0;

    pub fn new() -> Self {
        Self::with_limits(
            Self::DEFAULT_MAX_EVENTS,
            Self::DEFAULT_MAX_PER_ENTITY,
            Self::DEFAULT_COALESCE_WINDOW,
        )
    }

    pub fn with_limits(max_events: usize, max_per_entity: usize, coalesce_window_secs: f64) -> Self {
        Self {
            events: Vec::new(),
            last: FastHashMap::with_hasher(FastBuildHasher),
            has_baseline: false,
            next_event_seq: 0,
            ingest_stamp: 0,
            max_events: max_events.max(1),
            max_per_entity: max_per_entity.max(1),
            coalesce_window_secs: if coalesce_window_secs.is_finite() && coalesce_window_secs >= 0.0 {
                coalesce_window_secs
            } else {
                Self::DEFAULT_COALESCE_WINDOW
            },
        }
    }

    pub fn events(&self) -> &[UniversalFeedItem] {
        &self.events
    }

    pub fn max_events(&self) -> usize {
        self.max_events
    }

    pub fn max_per_entity(&self) -> usize {
        self.max_per_entity
    }

    fn effective_unread(s: &UniversalAppSignal, extracted: Option<&ExtractedTitleActivity>) -> usize {
        let from_badge = parse_badge_unread(s.badge_label.as_deref()).unwrap_or(0);
        let from_title = extracted.and_then(|e| e.unread_count).unwrap_or(0);
        s.unread_count.max(from_badge).max(from_title)
    }

    fn push_or_coalesce(
        events: &mut Vec<UniversalFeedItem>,
        next_seq: &mut u64,
        coalesce_window: f64,
        entity_id: &str,
        app_name: &str,
        kind: UniversalFeedKind,
        priority: ActivityPriority,
        text: String,
        now: f64,
    ) {
        let mut prev_repeats = 0u32;
        if let Some(pos) = events.iter().position(|e| {
            e.entity_id == entity_id
                && e.kind == kind
                && e.at.is_finite()
                && (now - e.at).abs() <= coalesce_window
        }) {
            prev_repeats = events[pos].repeat_count;
            events.remove(pos);
        }
        *next_seq = next_seq.wrapping_add(1).max(1);
        let seq = *next_seq;
        let ts_int = now.trunc() as i64;
        events.push(UniversalFeedItem {
            id: format!("{}-{}-{}-{}", entity_id, kind.as_str(), ts_int, seq),
            entity_id: entity_id.to_string(),
            app_name: app_name.to_string(),
            kind,
            priority,
            text,
            at: now,
            seq,
            is_live: false,
            repeat_count: prev_repeats.saturating_add(1),
        });
    }

    /// Enforces per-entity cap and global cap with anti-starvation fairness (`INV-040`).
    fn enforce_bounds(&mut self) {
        // Group by entity_id, keep top `max_per_entity` per entity, then pick globally fair top `max_events`.
        let mut by_entity: FastHashMap<String, Vec<UniversalFeedItem>> =
            FastHashMap::with_hasher(FastBuildHasher);
        for item in self.events.drain(..) {
            by_entity.entry(item.entity_id.clone()).or_default().push(item);
        }

        let mut ranked: Vec<(usize, UniversalFeedItem)> = Vec::new();
        for (_eid, mut list) in by_entity {
            list.sort_by(compare_feed_items);
            list.truncate(self.max_per_entity);
            for (rank, item) in list.into_iter().enumerate() {
                ranked.push((rank, item));
            }
        }

        // Fair round-robin retention: every active app keeps its #1 event before any noisy app keeps #2!
        ranked.sort_by(|(ra, a), (rb, b)| ra.cmp(rb).then_with(|| compare_feed_items(a, b)));
        ranked.truncate(self.max_events);

        // Store sorted by strict total order (`compare_feed_items`) for deterministic inspection.
        let mut kept: Vec<UniversalFeedItem> = ranked.into_iter().map(|(_, item)| item).collect();
        kept.sort_by(compare_feed_items);
        self.events = kept;
    }

    /// Ingests one snapshot of arbitrary running apps/agents. First call establishes baseline
    /// silently (no startup flood). Returns `true` if any event was added or coalesced.
    pub fn ingest(&mut self, signals: &[UniversalAppSignal], now: f64) -> bool {
        let safe_now = if now.is_finite() { now } else { 0.0 };
        self.events
            .retain(|e| e.at.is_finite() && (safe_now - e.at) <= Self::EVENT_TTL);

        self.ingest_stamp = self.ingest_stamp.wrapping_add(1);
        let stamp = self.ingest_stamp;

        if !self.has_baseline {
            if self.last.capacity() < signals.len() {
                self.last = FastHashMap::with_capacity_and_hasher(signals.len(), FastBuildHasher);
            }
            for s in signals {
                let extracted = extract_title_activity(
                    None,
                    &s.window_title,
                    s.badge_label.as_deref(),
                    s.progress_pct,
                    s.is_busy,
                );
                let eff_unread = Self::effective_unread(s, extracted.as_ref());
                self.last.entry(s.entity_id.clone()).or_insert_with(|| UniversalBaselineEntry {
                    is_streaming: s.is_streaming,
                    is_busy: s.is_busy,
                    unread_count: eff_unread,
                    last_turn_id: s.last_turn_id.clone(),
                    window_title: s.window_title.clone(),
                    last_extracted_kind: extracted.as_ref().map(|e| e.kind),
                    last_extracted_summary: extracted.map(|e| e.summary).unwrap_or_default(),
                    stamp,
                });
            }
            self.has_baseline = true;
            return false;
        }

        let mut emitted = false;
        let mut unique_seen = 0usize;
        let mut next_seq = self.next_event_seq;
        let coalesce = self.coalesce_window_secs;

        for s in signals {
            if let Some(prev) = self.last.get_mut(s.entity_id.as_str()) {
                let first_seen = prev.stamp != stamp;
                let extracted = extract_title_activity(
                    Some(prev.window_title.as_str()),
                    &s.window_title,
                    s.badge_label.as_deref(),
                    s.progress_pct,
                    s.is_busy,
                );
                let eff_unread = Self::effective_unread(s, extracted.as_ref());

                // 1) Streaming transitions
                if !prev.is_streaming && s.is_streaming {
                    Self::push_or_coalesce(
                        &mut self.events,
                        &mut next_seq,
                        coalesce,
                        &s.entity_id,
                        &s.app_name,
                        UniversalFeedKind::Started,
                        ActivityPriority::Normal,
                        "开始执行".to_string(),
                        safe_now,
                    );
                    emitted = true;
                } else if prev.is_streaming && !s.is_streaming {
                    Self::push_or_coalesce(
                        &mut self.events,
                        &mut next_seq,
                        coalesce,
                        &s.entity_id,
                        &s.app_name,
                        UniversalFeedKind::Finished,
                        ActivityPriority::Normal,
                        "已完成".to_string(),
                        safe_now,
                    );
                    emitted = true;
                }

                // 2) Agent assistant reply delta
                if s.last_turn_role.as_deref() == Some("assistant") {
                    if let Some(tid) = s.last_turn_id.as_deref() {
                        if prev.last_turn_id.as_deref() != Some(tid) {
                            let preview = if s.last_assistant_preview.is_empty() {
                                "有新回复".to_string()
                            } else {
                                format!("回复：{}", s.last_assistant_preview)
                            };
                            Self::push_or_coalesce(
                                &mut self.events,
                                &mut next_seq,
                                coalesce,
                                &s.entity_id,
                                &s.app_name,
                                UniversalFeedKind::Replied,
                                ActivityPriority::Normal,
                                preview,
                                safe_now,
                            );
                            emitted = true;
                        }
                    }
                }

                // 3) Unread count increase (from OS badge, title `(3)`, or unread_count)
                if eff_unread > prev.unread_count {
                    let delta = eff_unread - prev.unread_count;
                    Self::push_or_coalesce(
                        &mut self.events,
                        &mut next_seq,
                        coalesce,
                        &s.entity_id,
                        &s.app_name,
                        UniversalFeedKind::Unread,
                        ActivityPriority::High,
                        format!("{} 条新消息", delta),
                        safe_now,
                    );
                    emitted = true;
                }

                // 4) Stranger-app title/progress/error/busy/ready delta
                if let Some(ref ex) = extracted {
                    let changed = prev.last_extracted_kind != Some(ex.kind)
                        || prev.last_extracted_summary != ex.summary
                        || (prev.is_busy != s.is_busy);
                    if changed && ex.kind != UniversalFeedKind::Unread {
                        Self::push_or_coalesce(
                            &mut self.events,
                            &mut next_seq,
                            coalesce,
                            &s.entity_id,
                            &s.app_name,
                            ex.kind,
                            ex.priority,
                            ex.summary.clone(),
                            safe_now,
                        );
                        emitted = true;
                    }
                } else if prev.is_busy && !s.is_busy && !prev.is_streaming {
                    Self::push_or_coalesce(
                        &mut self.events,
                        &mut next_seq,
                        coalesce,
                        &s.entity_id,
                        &s.app_name,
                        UniversalFeedKind::Finished,
                        ActivityPriority::Normal,
                        "已完成".to_string(),
                        safe_now,
                    );
                    emitted = true;
                }

                if first_seen {
                    unique_seen += 1;
                    prev.is_streaming = s.is_streaming;
                    prev.is_busy = s.is_busy;
                    prev.unread_count = eff_unread;
                    if prev.last_turn_id != s.last_turn_id {
                        prev.last_turn_id = s.last_turn_id.clone();
                    }
                    if prev.window_title != s.window_title {
                        prev.window_title = s.window_title.clone();
                    }
                    prev.last_extracted_kind = extracted.as_ref().map(|e| e.kind);
                    prev.last_extracted_summary = extracted.map(|e| e.summary).unwrap_or_default();
                    prev.stamp = stamp;
                }
            } else {
                unique_seen += 1;
                let extracted = extract_title_activity(
                    None,
                    &s.window_title,
                    s.badge_label.as_deref(),
                    s.progress_pct,
                    s.is_busy,
                );
                let eff_unread = Self::effective_unread(s, extracted.as_ref());
                self.last.insert(
                    s.entity_id.clone(),
                    UniversalBaselineEntry {
                        is_streaming: s.is_streaming,
                        is_busy: s.is_busy,
                        unread_count: eff_unread,
                        last_turn_id: s.last_turn_id.clone(),
                        window_title: s.window_title.clone(),
                        last_extracted_kind: extracted.as_ref().map(|e| e.kind),
                        last_extracted_summary: extracted.map(|e| e.summary).unwrap_or_default(),
                        stamp,
                    },
                );
            }
        }

        self.next_event_seq = next_seq;
        if self.last.len() != unique_seen {
            self.last.retain(|_, v| v.stamp == stamp);
        }

        if emitted {
            self.enforce_bounds();
        }
        emitted
    }

    /// Builds a fair, anti-starvation, strictly-ordered marquee ticker list across ALL apps (`INV-040`).
    ///
    /// - Every active entity gets its #1 highest-priority item (round-robin rank 0) before any
    ///   noisy entity gets a #2 item (rank 1).
    /// - Within each round-robin pass, items are ordered by [`compare_feed_items`]
    ///   (`Urgent > Live > High > Normal > Low`, live first, newest first, deterministic ID tie-break).
    /// - Strictly bounded to `<= limit` with unique IDs.
    pub fn ticker_items(
        &self,
        signals: &[UniversalAppSignal],
        now: f64,
        limit: usize,
    ) -> Vec<UniversalFeedItem> {
        if limit == 0 {
            return Vec::new();
        }
        let safe_now = if now.is_finite() { now } else { 0.0 };

        let mut working_ids: Vec<&str> = Vec::new();
        let mut by_entity: FastHashMap<String, Vec<UniversalFeedItem>> =
            FastHashMap::with_hasher(FastBuildHasher);
        let mut seen_ids: std::collections::HashSet<String> = std::collections::HashSet::new();

        let mut add_cand = |item: UniversalFeedItem| {
            if seen_ids.insert(item.id.clone()) {
                by_entity.entry(item.entity_id.clone()).or_default().push(item);
            }
        };

        // 1) Live signals from all running stranger apps & agents
        for s in signals {
            let extracted = extract_title_activity(
                None,
                &s.window_title,
                s.badge_label.as_deref(),
                s.progress_pct,
                s.is_busy,
            );
            let eff_unread = Self::effective_unread(s, extracted.as_ref());

            if let Some(ref ex) = extracted {
                if ex.kind == UniversalFeedKind::Error {
                    add_cand(UniversalFeedItem {
                        id: format!("{}-live-error", s.entity_id),
                        entity_id: s.entity_id.clone(),
                        app_name: s.app_name.clone(),
                        kind: UniversalFeedKind::Error,
                        priority: ActivityPriority::Urgent,
                        text: ex.summary.clone(),
                        at: safe_now,
                        seq: 0,
                        is_live: true,
                        repeat_count: 1,
                    });
                } else if ex.kind == UniversalFeedKind::Progress {
                    working_ids.push(s.entity_id.as_str());
                    add_cand(UniversalFeedItem {
                        id: format!("{}-live-progress", s.entity_id),
                        entity_id: s.entity_id.clone(),
                        app_name: s.app_name.clone(),
                        kind: UniversalFeedKind::Progress,
                        priority: ActivityPriority::Live,
                        text: ex.summary.clone(),
                        at: safe_now,
                        seq: 0,
                        is_live: true,
                        repeat_count: 1,
                    });
                } else if ex.kind == UniversalFeedKind::Working && !s.is_streaming {
                    working_ids.push(s.entity_id.as_str());
                    add_cand(UniversalFeedItem {
                        id: format!("{}-live-working", s.entity_id),
                        entity_id: s.entity_id.clone(),
                        app_name: s.app_name.clone(),
                        kind: UniversalFeedKind::Working,
                        priority: ActivityPriority::Live,
                        text: ex.summary.clone(),
                        at: safe_now,
                        seq: 0,
                        is_live: true,
                        repeat_count: 1,
                    });
                }
            }

            if s.is_streaming {
                working_ids.push(s.entity_id.as_str());
                add_cand(UniversalFeedItem {
                    id: format!("{}-live-working", s.entity_id),
                    entity_id: s.entity_id.clone(),
                    app_name: s.app_name.clone(),
                    kind: UniversalFeedKind::Working,
                    priority: ActivityPriority::Live,
                    text: "正在执行…".to_string(),
                    at: safe_now,
                    seq: 0,
                    is_live: true,
                    repeat_count: 1,
                });
            } else if s.last_turn_role.as_deref() == Some("user")
                && s.session_updated_at.is_finite()
                && s.session_updated_at > 0.0
                && safe_now >= s.session_updated_at
                && (safe_now - s.session_updated_at) < Self::THINKING_WINDOW
            {
                add_cand(UniversalFeedItem {
                    id: format!("{}-live-thinking", s.entity_id),
                    entity_id: s.entity_id.clone(),
                    app_name: s.app_name.clone(),
                    kind: UniversalFeedKind::Working,
                    priority: ActivityPriority::Live,
                    text: "处理中…".to_string(),
                    at: s.session_updated_at,
                    seq: 0,
                    is_live: true,
                    repeat_count: 1,
                });
            }

            if eff_unread > 0 {
                add_cand(UniversalFeedItem {
                    id: format!("{}-live-unread", s.entity_id),
                    entity_id: s.entity_id.clone(),
                    app_name: s.app_name.clone(),
                    kind: UniversalFeedKind::Unread,
                    priority: ActivityPriority::High,
                    text: format!("{} 条未读", eff_unread),
                    at: safe_now,
                    seq: 0,
                    is_live: true,
                    repeat_count: 1,
                });
            }
        }

        // 2) Historical events (suppressing redundant `Started` while entity is actively working, `INV-026b`).
        for ev in &self.events {
            if !ev.at.is_finite() || (safe_now - ev.at) > Self::EVENT_TTL {
                continue;
            }
            if ev.kind == UniversalFeedKind::Started
                && working_ids.contains(&ev.entity_id.as_str())
            {
                continue;
            }
            add_cand(ev.clone());
        }

        // 3) Round-robin fairness ranking: rank 0 of every app precedes rank 1 of any noisy app!
        let mut ranked: Vec<(usize, UniversalFeedItem)> = Vec::new();
        for (_eid, mut list) in by_entity {
            list.sort_by(compare_feed_items);
            for (rank, item) in list.into_iter().enumerate() {
                ranked.push((rank, item));
            }
        }

        ranked.sort_by(|(ra, a), (rb, b)| ra.cmp(rb).then_with(|| compare_feed_items(a, b)));
        ranked.truncate(limit);
        ranked.into_iter().map(|(_, item)| item).collect()
    }
}

/// Seamless marquee track layout & animation frame math (`INV-040`, `BUG-065`, `BUG-066`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarqueeFrame {
    pub should_scroll: bool,
    pub cycle_width: f64,
    pub primary_offset: f64,
    pub primary_x: f64,
    pub secondary_x: f64,
    pub repeat_count: usize,
}

/// Maximum tiled copies emitted for ultra-wide marquee strips (`BUG-065`).
pub const MAX_MARQUEE_REPEATS: usize = 64;

/// Computes seamless, constant-velocity marquee track geometry across `[640, 10000]` (and arbitrary
/// adversarial) viewport widths with zero blank-gap seams and zero duration-clamping speed drift
/// (`INV-040`, `BUG-065`, `BUG-066`).
pub fn compute_marquee_frame(
    viewport_width: f64,
    content_width: f64,
    gap: f64,
    elapsed_seconds: f64,
    speed_px_per_sec: f64,
) -> MarqueeFrame {
    if !viewport_width.is_finite()
        || viewport_width <= 0.0
        || !content_width.is_finite()
        || content_width <= 0.0
    {
        return MarqueeFrame::default();
    }
    let safe_gap = if gap.is_finite() && gap >= 0.0 {
        gap.min(viewport_width.max(256.0))
    } else {
        32.0
    };
    let safe_speed = if speed_px_per_sec.is_finite() && speed_px_per_sec > 0.0 {
        speed_px_per_sec.clamp(1.0, 2000.0)
    } else {
        0.0
    };

    let cycle_width = content_width + safe_gap;
    if !cycle_width.is_finite() || cycle_width <= 0.0 {
        return MarqueeFrame::default();
    }

    if safe_speed == 0.0 {
        return MarqueeFrame {
            should_scroll: false,
            cycle_width,
            primary_offset: 0.0,
            primary_x: 0.0,
            secondary_x: cycle_width,
            repeat_count: 1,
        };
    }

    let safe_t = if elapsed_seconds.is_finite() {
        elapsed_seconds
    } else {
        0.0
    };

    // Wrap elapsed time modulo exact period `cycle_width / safe_speed` first so huge timestamps
    // (e.g. `1e12` seconds) never lose sub-pixel mantissa precision (`BUG-066`).
    let period = cycle_width / safe_speed;
    let mut offset = if period.is_finite() && period > 0.0 {
        let wrapped_t = safe_t.rem_euclid(period);
        (wrapped_t * safe_speed).rem_euclid(cycle_width)
    } else {
        0.0
    };
    if !offset.is_finite() || offset < 0.0 || offset >= cycle_width {
        offset = 0.0;
    }

    // Guarantee `repeat_count * cycle_width >= viewport_width + cycle_width` (capped at 64)
    // so even at offset -> cycle_width there is NEVER a blank gap on 5K/ultrawide `[640, 10000]` (`BUG-065`).
    let mut repeat_count = ((viewport_width / cycle_width).ceil() as usize)
        .saturating_add(1)
        .max(2)
        .min(MAX_MARQUEE_REPEATS);
    while repeat_count < MAX_MARQUEE_REPEATS
        && (repeat_count as f64) * cycle_width < viewport_width + cycle_width
    {
        repeat_count += 1;
    }

    MarqueeFrame {
        should_scroll: true,
        cycle_width,
        primary_offset: offset,
        primary_x: -offset,
        secondary_x: cycle_width - offset,
        repeat_count,
    }
}

/// Advances marquee phase continuously across content/signature updates without snapping back to `x = 0` (`BUG-066`).
#[inline]
pub fn advance_marquee_phase(
    prev_offset: f64,
    dt_seconds: f64,
    speed_px_per_sec: f64,
    new_cycle_width: f64,
) -> f64 {
    if !new_cycle_width.is_finite() || new_cycle_width <= 0.0 {
        return 0.0;
    }
    let p = if prev_offset.is_finite() { prev_offset } else { 0.0 };
    let dt = if dt_seconds.is_finite() && dt_seconds >= 0.0 {
        dt_seconds.min(10.0)
    } else {
        0.0
    };
    let spd = if speed_px_per_sec.is_finite() && speed_px_per_sec > 0.0 {
        speed_px_per_sec.clamp(1.0, 2000.0)
    } else {
        0.0
    };
    let next = (p + dt * spd).rem_euclid(new_cycle_width);
    if next.is_finite() && next >= 0.0 && next < new_cycle_width {
        next
    } else {
        0.0
    }
}

/// Maps a visual tap coordinate `tap_x` in the marquee viewport back into canonical track coordinate
/// `[0.0, frame.cycle_width)` for accurate click-to-focus on ANY stranger app (`BUG-066`).
#[inline]
pub fn marquee_hit_test_x(tap_x: f64, frame: &MarqueeFrame) -> Option<f64> {
    if !tap_x.is_finite() || !frame.cycle_width.is_finite() || frame.cycle_width <= 0.0 {
        return None;
    }
    let off = if frame.primary_offset.is_finite() {
        frame.primary_offset
    } else {
        0.0
    };
    let pos = (tap_x + off).rem_euclid(frame.cycle_width);
    if pos.is_finite() && pos >= 0.0 && pos < frame.cycle_width {
        Some(pos)
    } else {
        Some(0.0)
    }
}

// ===========================================================================
// Round 5: Cross-Platform In-Memory System Notification Inbox (`BUG-116..118`, `INV-064..065`)
// ===========================================================================

/// Single captured system notification entry (in-memory only; never persisted to disk, `INV-064`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SystemNotificationItem {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub ax_identifier: Option<String>,
    #[serde(default)]
    pub app_name: String,
    #[serde(default)]
    pub bundle_id: Option<String>,
    #[serde(default)]
    pub app_path: Option<String>,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub subtitle: String,
    #[serde(default)]
    pub body: String,
    #[serde(default)]
    pub received_at: f64,
    #[serde(default)]
    pub is_read: bool,
    #[serde(default = "default_repeat_count")]
    pub repeat_count: u32,
}

fn default_repeat_count() -> u32 {
    1
}

/// Truncates a UTF-8 string safely to at most `max_chars` Unicode scalar values after trimming.
fn truncate_notification_field(raw: &str, max_chars: usize) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() || max_chars == 0 {
        return String::new();
    }
    let mut iter = trimmed.chars();
    let collected: String = iter.by_ref().take(max_chars).collect();
    collected
}

/// Self-loop guard rejecting notifications originating from Stage itself or internal self-probes (`INV-064`).
pub fn is_self_notification_source(bundle_id: Option<&str>, app_name: &str, title: &str) -> bool {
    if let Some(bid) = bundle_id {
        let b = bid.trim().to_ascii_lowercase();
        if b == BundleId::MAC_STAGE.to_ascii_lowercase()
            || b == "com.macstage.app"
            || b == "macstage"
            || b == "stage"
            || b == "stage-win"
            || b.starts_with("com.macstage.")
        {
            return true;
        }
    }
    let app = app_name.trim().to_ascii_lowercase();
    if matches!(app.as_str(), "macstage" | "stage" | "stage-win")
        || app.starts_with("macstage-probe")
        || app.starts_with("[macstage-probe]")
    {
        return true;
    }
    let ttl = title.trim().to_ascii_lowercase();
    ttl.starts_with("[macstage-probe]")
        || ttl.starts_with("[stage-probe]")
        || ttl.starts_with("__macstage_probe__")
        || ttl.starts_with("macstage-probe:")
}

/// Multi-locale matcher for native macOS notification dismiss/close AXAction names (`BUG-117`).
pub fn is_dismiss_action_name(action_name: &str) -> bool {
    let lower = action_name.trim().to_ascii_lowercase();
    if lower.is_empty() {
        return false;
    }
    lower.contains("关闭")
        || lower.contains("關閉")
        || lower.contains("清除")
        || lower.contains("close")
        || lower.contains("clear")
        || lower.contains("dismiss")
        || lower == "axcancel"
}

/// Extracts the originating application display name from a macOS 27 `AXNotificationCenterBanner`
/// `AXDescription` string (`"<AppName> <title>, <subtitle>, <body>"` or `"<AppName> <body>"`).
pub fn extract_source_app_name(description: &str, title: &str, body: &str) -> Option<String> {
    let desc = description.trim();
    if desc.is_empty() {
        return None;
    }
    for anchor in [title.trim(), body.trim()] {
        if !anchor.is_empty() {
            if let Some(pos) = desc.find(anchor) {
                let prefix = desc[..pos].trim().trim_end_matches([',', '，', ':', '：', '-', '—']).trim();
                if !prefix.is_empty() {
                    return Some(truncate_notification_field(prefix, NotificationInbox::MAX_TITLE_CHARS));
                }
            }
        }
    }
    None
}

/// Pure in-memory bounded ring notification inbox isomorphic with macOS Swift `NotificationInbox`
/// (`BUG-116..118`, `INV-064..065`).
///
/// Guarantees:
/// - Strictly bounded to `<= MAX_ITEMS` (`64`) items in memory (zero disk persistence!).
/// - Dual deduplication: bounded UUID LRU (`<= 256`) + content-fingerprint time window (`>= 3.0s`,
///   default `5.0s`), coalescing duplicates into `repeat_count += 1`.
/// - Self-loop rejection (`com.macstage.app` / `MacStage` / `Stage` / probe prefixes).
/// - Strict per-field character truncation (`title`/`subtitle <= 160`, `body <= 400`).
/// - Immune to NaN / Inf / negative / out-of-order timestamps.
#[derive(Debug, Clone)]
pub struct NotificationInbox {
    items: Vec<SystemNotificationItem>,
    seen_uuids: VecDeque<String>,
    seen_uuid_set: HashSet<String>,
    dedup_window_secs: f64,
    next_seq: u64,
}

impl Default for NotificationInbox {
    fn default() -> Self {
        Self::new()
    }
}

impl NotificationInbox {
    pub const MAX_ITEMS: usize = 64;
    pub const MIN_DEDUP_WINDOW_SECS: f64 = 3.0;
    pub const DEFAULT_DEDUP_WINDOW_SECS: f64 = 5.0;
    pub const MAX_SEEN_UUIDS: usize = 256;
    pub const MAX_TITLE_CHARS: usize = 160;
    pub const MAX_SUBTITLE_CHARS: usize = 160;
    pub const MAX_BODY_CHARS: usize = 400;
    pub const MARQUEE_TTL_SECS: f64 = 120.0;

    pub fn new() -> Self {
        Self::with_dedup_window(Self::DEFAULT_DEDUP_WINDOW_SECS)
    }

    pub fn with_dedup_window(dedup_window_secs: f64) -> Self {
        let win = if dedup_window_secs.is_finite() {
            dedup_window_secs.max(Self::MIN_DEDUP_WINDOW_SECS)
        } else {
            Self::DEFAULT_DEDUP_WINDOW_SECS
        };
        Self {
            items: Vec::new(),
            seen_uuids: VecDeque::new(),
            seen_uuid_set: HashSet::new(),
            dedup_window_secs: win,
            next_seq: 0,
        }
    }

    #[inline]
    pub fn dedup_window_secs(&self) -> f64 {
        self.dedup_window_secs
    }

    #[inline]
    pub fn items(&self) -> &[SystemNotificationItem] {
        &self.items
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.items.len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.items.is_empty()
    }

    #[inline]
    pub fn unread_count(&self) -> usize {
        self.items.iter().filter(|it| !it.is_read).count()
    }

    #[inline]
    pub fn seen_uuid_count(&self) -> usize {
        self.seen_uuids.len()
    }

    fn record_seen_uuid(&mut self, uuid: &str) {
        let trimmed = uuid.trim();
        if trimmed.is_empty() || self.seen_uuid_set.contains(trimmed) {
            return;
        }
        while self.seen_uuids.len() >= Self::MAX_SEEN_UUIDS {
            if let Some(old) = self.seen_uuids.pop_front() {
                self.seen_uuid_set.remove(&old);
            } else {
                break;
            }
        }
        let owned = trimmed.to_string();
        self.seen_uuid_set.insert(owned.clone());
        self.seen_uuids.push_back(owned);
    }

    /// Silently records currently visible banner UUIDs on startup to prevent an initial notification flood.
    pub fn seed_baseline_uuids<S: AsRef<str>>(&mut self, uuids: &[S]) {
        for u in uuids {
            self.record_seen_uuid(u.as_ref());
        }
    }

    fn content_fingerprint(item: &SystemNotificationItem) -> (String, String, String, String) {
        let source_key = item
            .bundle_id
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(item.app_name.as_str())
            .trim()
            .to_ascii_lowercase();
        (
            source_key,
            item.title.clone(),
            item.subtitle.clone(),
            item.body.clone(),
        )
    }

    fn sort_and_cap(&mut self) {
        self.items.sort_by(|a, b| {
            finite_ts(b.received_at)
                .total_cmp(&finite_ts(a.received_at))
                .then_with(|| b.id.cmp(&a.id))
        });
        if self.items.len() > Self::MAX_ITEMS {
            self.items.truncate(Self::MAX_ITEMS);
        }
    }

    /// Ingests one captured notification into the bounded in-memory ring buffer.
    /// Returns `Some(item)` when newly added or coalesced into an existing item, or `None` when
    /// rejected (self-loop, empty content, duplicate UUID, or evicted as older than all 64 items).
    pub fn ingest(
        &mut self,
        mut item: SystemNotificationItem,
        now: f64,
    ) -> Option<SystemNotificationItem> {
        item.app_name = truncate_notification_field(&item.app_name, Self::MAX_TITLE_CHARS);
        item.title = truncate_notification_field(&item.title, Self::MAX_TITLE_CHARS);
        item.subtitle = truncate_notification_field(&item.subtitle, Self::MAX_SUBTITLE_CHARS);
        item.body = truncate_notification_field(&item.body, Self::MAX_BODY_CHARS);
        item.ax_identifier = item
            .ax_identifier
            .take()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        item.bundle_id = item
            .bundle_id
            .take()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        item.app_path = item
            .app_path
            .take()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());

        if item.title.is_empty() && item.subtitle.is_empty() && item.body.is_empty() {
            return None;
        }
        if is_self_notification_source(item.bundle_id.as_deref(), &item.app_name, &item.title) {
            return None;
        }

        let safe_now = if now.is_finite() && now >= 0.0 { now } else { 0.0 };
        let ts = if item.received_at.is_finite() && item.received_at >= 0.0 {
            item.received_at
        } else {
            safe_now
        };
        item.received_at = ts;
        item.repeat_count = item.repeat_count.max(1);

        // 1. UUID deduplication against bounded LRU (`<= 256`).
        if let Some(ref uuid) = item.ax_identifier {
            if self.seen_uuid_set.contains(uuid.as_str()) {
                return None;
            }
        }

        // 2. Content-fingerprint deduplication within `dedup_window_secs` (`>= 3.0s`), merging `repeat_count`.
        let fp = Self::content_fingerprint(&item);
        let dedup_win = self.dedup_window_secs;
        if let Some(pos) = self.items.iter().position(|existing| {
            Self::content_fingerprint(existing) == fp
                && (ts - existing.received_at).abs() <= dedup_win
        }) {
            if let Some(ref uuid) = item.ax_identifier {
                self.record_seen_uuid(uuid);
            }
            let merged_id = {
                let existing = &mut self.items[pos];
                existing.repeat_count = existing.repeat_count.saturating_add(item.repeat_count);
                existing.received_at = existing.received_at.max(ts);
                existing.is_read = false;
                if existing.bundle_id.is_none() {
                    existing.bundle_id = item.bundle_id;
                }
                if existing.app_path.is_none() {
                    existing.app_path = item.app_path;
                }
                existing.id.clone()
            };
            self.sort_and_cap();
            return self.items.iter().find(|it| it.id == merged_id).cloned();
        }

        // 3. Insert as a distinct entry in the bounded ring (`<= 64`).
        if let Some(ref uuid) = item.ax_identifier {
            self.record_seen_uuid(uuid);
        }
        let clean_id = item.id.trim().to_string();
        if clean_id.is_empty() || self.items.iter().any(|it| it.id == clean_id) {
            self.next_seq = self.next_seq.saturating_add(1);
            item.id = format!("notif-{}", self.next_seq);
        } else {
            item.id = clean_id;
        }
        let inserted_id = item.id.clone();
        self.items.push(item);
        self.sort_and_cap();
        self.items.iter().find(|it| it.id == inserted_id).cloned()
    }

    pub fn mark_read(&mut self, id: &str) -> bool {
        if let Some(item) = self.items.iter_mut().find(|it| it.id == id) {
            if !item.is_read {
                item.is_read = true;
                return true;
            }
        }
        false
    }

    pub fn mark_all_read(&mut self) -> usize {
        let mut changed = 0usize;
        for item in &mut self.items {
            if !item.is_read {
                item.is_read = true;
                changed += 1;
            }
        }
        changed
    }

    pub fn dismiss(&mut self, id: &str) -> bool {
        if let Some(pos) = self.items.iter().position(|it| it.id == id) {
            self.items.remove(pos);
            true
        } else {
            false
        }
    }

    /// Immediately wipes all notification content from memory (`INV-064`).
    pub fn clear_all(&mut self) {
        self.items.clear();
    }

    /// Gate deciding whether a newly captured notification should pop a non-blocking banner card (`INV-065`).
    #[inline]
    pub fn should_present_banner(&self, dnd: bool, has_blocking_modal: bool) -> bool {
        !dnd && !has_blocking_modal
    }

    /// Projects recent notifications (within `MARQUEE_TTL_SECS = 120s`) into `UniversalFeedItem`s
    /// at `ActivityPriority::High` for optional merging into the top-bar activity marquee.
    pub fn to_marquee_items(&self, now: f64, limit: usize) -> Vec<UniversalFeedItem> {
        if limit == 0 || self.items.is_empty() {
            return Vec::new();
        }
        let safe_now = if now.is_finite() { now } else { 0.0 };
        let mut out = Vec::with_capacity(limit.min(self.items.len()));
        for (idx, item) in self.items.iter().enumerate() {
            if out.len() >= limit {
                break;
            }
            if !item.received_at.is_finite() {
                continue;
            }
            let age = safe_now - item.received_at;
            if age > Self::MARQUEE_TTL_SECS {
                continue;
            }
            let summary = if !item.title.is_empty() && !item.body.is_empty() && item.title != item.app_name {
                format!("{}: {}", item.title, item.body)
            } else if !item.body.is_empty() {
                item.body.clone()
            } else if !item.title.is_empty() {
                item.title.clone()
            } else {
                item.subtitle.clone()
            };
            let entity_id = item
                .bundle_id
                .clone()
                .filter(|b| !b.is_empty())
                .unwrap_or_else(|| format!("notif-source:{}", item.app_name));
            let app_name = if item.app_name.is_empty() {
                "Notification".to_string()
            } else {
                item.app_name.clone()
            };
            out.push(UniversalFeedItem {
                id: format!("notif-marquee-{}", item.id),
                entity_id,
                app_name,
                kind: UniversalFeedKind::Unread,
                priority: ActivityPriority::High,
                text: truncate_notification_field(&summary, 120),
                at: item.received_at,
                seq: (idx as u64) + 1,
                is_live: false,
                repeat_count: item.repeat_count,
            });
        }
        out
    }
}
