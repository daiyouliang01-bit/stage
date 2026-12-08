//! Ambient top-bar agent activity feed & marquee ticker (exact parity with `AgentActivityFeed.swift`).

use serde::{Deserialize, Serialize};

use crate::model::{FastBuildHasher, FastHashMap};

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
    pub fn ticker_items(&self, signals: &[AgentSignal], now: f64, limit: usize) -> Vec<AgentFeedItem> {
        if limit == 0 {
            return Vec::new();
        }
        let safe_now = if now.is_finite() { now } else { 0.0 };
        let mut working_ids: Vec<&str> = Vec::with_capacity(8);
        let mut out = Vec::with_capacity(limit);

        for s in signals.iter().filter(|s| s.is_streaming) {
            working_ids.push(s.id.as_str());
            if out.len() < limit {
                out.push(Self::make_live(s, AgentFeedKind::Working, "正在执行…".to_string()));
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
            out.push(Self::make_live(s, AgentFeedKind::Thinking, "处理中…".to_string()));
            if out.len() >= limit {
                return out;
            }
        }
        for s in signals.iter().filter(|s| s.unread_count > 0) {
            out.push(Self::make_live(
                s,
                AgentFeedKind::Unread,
                format!("{} 条未读", s.unread_count),
            ));
            if out.len() >= limit {
                return out;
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
            out.push(ev.clone());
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
