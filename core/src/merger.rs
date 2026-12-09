//! High-speed O(N + M) entity merger, declarative `agents.json` matcher, and app card profile router.

use std::collections::{HashMap, HashSet};
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::model::{
    prefix_chars, AgentTranscriptKind, BundleId, DiscoveredAgent, EntityId, FastBuildHasher,
    FastHashMap, FastHashSet, RunningApp, StageEntity, StageEntityKind, StoredMessage,
};

/// Declarative agent pattern matching `config/agents.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentPattern {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub bundle_match: Vec<String>,
    #[serde(default)]
    pub mode_label: String,
    #[serde(default)]
    pub cli_command: Option<String>,
}

/// Root schema of `config/agents.json`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentsConfig {
    #[serde(default)]
    pub patterns: Vec<AgentPattern>,
    #[serde(default)]
    pub custom_agents: Vec<AgentPattern>,
}

/// Splits an app bundle ID, path stem, or display name into lowercase boundary tokens
/// so short keywords like `"omp"` never falsely match `"com.mongodb.compass"` or `"Compressor"` (`BUG-055`).
fn has_exact_boundary_token(haystack: &str, needle: &str) -> bool {
    let n = needle.trim().to_lowercase();
    if n.is_empty() {
        return false;
    }
    let h = haystack.to_lowercase();
    if h == n {
        return true;
    }
    h.split(|c: char| !c.is_alphanumeric() && !('\u{4E00}'..='\u{9FFF}').contains(&c))
        .any(|seg| seg == n)
}

impl AgentsConfig {
    pub fn from_json_bytes(data: &[u8]) -> Result<Self, serde_json::Error> {
        serde_json::from_slice(data)
    }

    pub fn from_file(path: &Path) -> std::io::Result<Self> {
        let bytes = std::fs::read(path)?;
        serde_json::from_slice(&bytes)
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))
    }

    pub fn all_patterns(&self) -> impl Iterator<Item = &AgentPattern> {
        self.patterns.iter().chain(self.custom_agents.iter())
    }

    /// Matches a running app (macOS bundleId or Windows exe name/path/title) against `agents.json`.
    /// Short ASCII needles (`<= 4` chars, e.g. `"omp"`, `"trae"`, `"kiro"`) require exact boundary
    /// token equality so stranger apps like `com.mongodb.compass` or `Compressor` never collide (`BUG-055`).
    pub fn match_running_app(&self, app: &RunningApp) -> Option<&AgentPattern> {
        let bid = app.bundle_id.to_lowercase();
        let name = app.name.to_lowercase();
        let exe_stem = app
            .app_path
            .rsplit(['/', '\\'])
            .next()
            .unwrap_or("")
            .trim()
            .to_lowercase();
        let exe_stem = exe_stem
            .strip_suffix(".exe")
            .or_else(|| exe_stem.strip_suffix(".app"))
            .unwrap_or(&exe_stem);

        for pattern in self.all_patterns() {
            for needle in &pattern.bundle_match {
                let n = needle.trim().to_lowercase();
                if n.is_empty() {
                    continue;
                }
                let is_short_ascii = n.is_ascii() && n.len() <= 4;
                let matched = if is_short_ascii {
                    has_exact_boundary_token(&bid, &n)
                        || has_exact_boundary_token(&name, &n)
                        || (!exe_stem.is_empty() && has_exact_boundary_token(exe_stem, &n))
                } else {
                    bid.contains(&n)
                        || name.contains(&n)
                        || (!exe_stem.is_empty() && exe_stem.contains(&n))
                };
                if matched {
                    return Some(pattern);
                }
            }
        }
        None
    }

    /// Discovers agents from running apps using `agents.json` rules (cross-platform macOS + Windows).
    pub fn discover_running_agents(&self, running_apps: &[RunningApp]) -> Vec<DiscoveredAgent> {
        let mut out = Vec::new();
        let mut seen_ids: HashSet<String> = HashSet::new();
        for app in running_apps {
            if app.bundle_id == BundleId::MAC_STAGE {
                continue;
            }
            if let Some(pat) = self.match_running_app(app) {
                let entity_id = format!("agent-{}", pat.id);
                if seen_ids.insert(entity_id.clone()) {
                    out.push(DiscoveredAgent {
                        id: entity_id,
                        name: pat.name.clone(),
                        bundle_id: app.bundle_id.clone(),
                        app_path: Some(app.app_path.clone()),
                        mode_label: if pat.mode_label.is_empty() {
                            "Agent".to_string()
                        } else {
                            pat.mode_label.clone()
                        },
                        cwd: None,
                        cli_command: pat.cli_command.clone(),
                        source: "agents.json".to_string(),
                        running: true,
                    });
                }
            }
        }
        out
    }
}

/// Spatial card content source routing — mirrors `AppProfile.swift`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CardSource {
    AgentTranscript(AgentTranscriptKind),
    ChatOcr,
    StructuredAppCard,
}

pub struct AppProfile;

impl AppProfile {
    pub fn card_source(bundle_id: &str, base_id: &str, name: &str) -> CardSource {
        if let Some(kind) = Self::transcript_kind(bundle_id, base_id, name) {
            return CardSource::AgentTranscript(kind);
        }
        if Self::is_self_drawn_chat_app(bundle_id, name) {
            return CardSource::ChatOcr;
        }
        CardSource::StructuredAppCard
    }

    pub fn transcript_kind(
        bundle_id: &str,
        base_id: &str,
        name: &str,
    ) -> Option<AgentTranscriptKind> {
        let bid = bundle_id.to_lowercase();
        let base = base_id.to_lowercase();
        let lname = name.to_lowercase();
        if base == EntityId::ANTIGRAVITY
            || bid.contains("antigravity")
            || lname.contains("antigravity")
        {
            return Some(AgentTranscriptKind::Antigravity);
        }
        if base == EntityId::CLAUDE || bid.contains("claude") || lname.contains("claude") {
            return Some(AgentTranscriptKind::Claude);
        }
        if base == EntityId::OMP
            || bid == BundleId::OMP_CLI
            || has_exact_boundary_token(&bid, "omp")
            || has_exact_boundary_token(&lname, "omp")
        {
            return Some(AgentTranscriptKind::Omp);
        }
        None
    }

    pub fn is_self_drawn_chat_app(bundle_id: &str, name: &str) -> bool {
        let bid = bundle_id.to_lowercase();
        let lname = name.to_lowercase();
        bid.contains("xinwechat")
            || bid.contains("wechat")
            || lname.contains("微信")
            || lname.contains("wechat")
            || bid.contains("qq")
            || bid.contains("telegram")
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MergeInput {
    pub agents: Vec<DiscoveredAgent>,
    pub running_apps: Vec<RunningApp>,
    pub messages: Vec<StoredMessage>,
    pub running_agent_ids: HashSet<String>,
    pub window_aliases: HashMap<String, String>,
    pub last_active_at_by_id: HashMap<String, f64>,
    pub project_root: String,
    pub now: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MergeOutput {
    pub entities: Vec<StageEntity>,
    pub last_active_at_by_id: HashMap<String, f64>,
}

struct MessageDigest<'a> {
    has_streaming: bool,
    last_text: &'a str,
}

pub struct EntityMerger;

impl EntityMerger {
    /// O(N + M) deterministic entity merge: pre-indexes messages and running apps in a single pass,
    /// avoids regex compilation, and deduplicates multi-window IDs for both agents and desktop apps.
    pub fn merge(input: &MergeInput) -> MergeOutput {
        let mut result: Vec<StageEntity> =
            Vec::with_capacity(input.agents.len() + input.running_apps.len());
        let mut seen_bundle_ids: FastHashSet<&str> =
            FastHashSet::with_capacity_and_hasher(input.agents.len() + input.running_apps.len(), FastBuildHasher);
        let mut seen_ids: FastHashSet<String> =
            FastHashSet::with_capacity_and_hasher(input.agents.len() + input.running_apps.len() * 2, FastBuildHasher);
        let mut last_active = input.last_active_at_by_id.clone();
        let now_sec = if input.now.is_finite() { input.now } else { 0.0 };

        // O(A) running app lookup by bundleId (first wins, matching Swift's `uniquingKeysWith: { a, _ in a }`).
        let mut running_by_bundle: FastHashMap<&str, &RunningApp> =
            FastHashMap::with_capacity_and_hasher(input.running_apps.len(), FastBuildHasher);
        for app in &input.running_apps {
            running_by_bundle.entry(app.bundle_id.as_str()).or_insert(app);
        }

        // O(M) single pass message digest per entity_id (eliminates Swift's O(N*M) filter loops!).
        let mut msg_digest: FastHashMap<&str, MessageDigest<'_>> =
            FastHashMap::with_capacity_and_hasher(input.agents.len() + 8, FastBuildHasher);
        for m in &input.messages {
            let streaming = m.status == "streaming";
            msg_digest
                .entry(m.entity_id.as_str())
                .and_modify(|d| {
                    d.has_streaming |= streaming;
                    d.last_text = m.text.as_str();
                })
                .or_insert(MessageDigest {
                    has_streaming: streaming,
                    last_text: m.text.as_str(),
                });
        }

        // 1) Agents take precedence over desktop apps sharing the same bundleId.
        for agent in &input.agents {
            if agent.bundle_id == BundleId::MAC_STAGE {
                continue;
            }
            if seen_ids.contains(&agent.id) || seen_bundle_ids.contains(agent.bundle_id.as_str()) {
                continue;
            }
            seen_ids.insert(agent.id.clone());
            seen_bundle_ids.insert(agent.bundle_id.as_str());

            let running_match = running_by_bundle.get(agent.bundle_id.as_str()).copied();
            let digest = msg_digest.get(agent.id.as_str());
            let is_stream = input.running_agent_ids.contains(&agent.id)
                || digest.map(|d| d.has_streaming).unwrap_or(false);
            let last_msg_trimmed = digest.map(|d| d.last_text.trim()).unwrap_or("");

            let summary_text = if !last_msg_trimmed.is_empty() {
                prefix_chars(last_msg_trimmed, 46).to_string()
            } else if let Some(title) = running_match
                .map(|r| r.window_title.as_str())
                .filter(|t| !t.is_empty())
            {
                title.to_string()
            } else {
                format!("{} · 待命中", agent.mode_label)
            };

            let is_act = running_match.map(|r| r.is_active).unwrap_or(false);
            let raw_windows = running_match
                .and_then(|r| r.windows.as_deref())
                .unwrap_or(&[]);
            let app_windows = dedup_windows(raw_windows);

            if app_windows.len() >= 2 {
                let front_win_id = app_windows.first().map(|w| w.window_id);
                let mut sorted_indices: Vec<usize> = (0..app_windows.len()).collect();
                sorted_indices.sort_by_key(|&i| app_windows[i].window_id);

                for (idx, &wi) in sorted_indices.iter().enumerate() {
                    let w = app_windows[wi];
                    let is_front = Some(w.window_id) == front_win_id;
                    let win_entity_id = if idx == 0 {
                        agent.id.clone()
                    } else {
                        format!("{}#win-{}", agent.id, w.window_id)
                    };
                    if idx > 0 && !seen_ids.insert(win_entity_id.clone()) {
                        continue;
                    }
                    if is_act && is_front {
                        last_active.insert(win_entity_id.clone(), now_sec);
                    }
                    let badge = Self::window_badge(
                        &w.title,
                        idx,
                        input.window_aliases.get(&win_entity_id).map(|s| s.as_str()),
                        app_windows.len(),
                    );
                    let window_title = if w.title.is_empty() {
                        agent.mode_label.clone()
                    } else {
                        w.title.clone()
                    };
                    let summary = if w.title.is_empty() {
                        summary_text.clone()
                    } else {
                        prefix_chars(&w.title, 46).to_string()
                    };
                    result.push(StageEntity {
                        id: win_entity_id.clone(),
                        base_id: agent.id.clone(),
                        pid: running_match.map(|r| r.pid).unwrap_or(0),
                        name: agent.name.clone(),
                        kind: StageEntityKind::Agent,
                        bundle_id: agent.bundle_id.clone(),
                        app_path: running_match
                            .map(|r| r.app_path.clone())
                            .or_else(|| agent.app_path.clone()),
                        cli_command: agent.cli_command.clone(),
                        cwd: Some(
                            agent
                                .cwd
                                .clone()
                                .unwrap_or_else(|| input.project_root.clone()),
                        ),
                        mode_label: agent.mode_label.clone(),
                        window_id: Some(w.window_id),
                        window_title,
                        window_bounds: Some(w.bounds),
                        window_badge: badge,
                        window_count: app_windows.len(),
                        is_active: is_act && is_front,
                        last_active_at: last_active.get(&win_entity_id).copied().unwrap_or(0.0),
                        is_running: true,
                        is_streaming: is_stream && is_front,
                        unread_count: 0,
                        summary,
                        active_sub_id: String::new(),
                    });
                }
            } else {
                if is_act {
                    last_active.insert(agent.id.clone(), now_sec);
                }
                let first_win = app_windows.first();
                let window_id = first_win
                    .map(|w| w.window_id)
                    .or_else(|| running_match.and_then(|r| r.primary_window_id));
                let window_title = first_win
                    .map(|w| w.title.clone())
                    .or_else(|| running_match.map(|r| r.window_title.clone()))
                    .unwrap_or_else(|| agent.mode_label.clone());
                let window_bounds = first_win
                    .map(|w| w.bounds)
                    .or_else(|| running_match.and_then(|r| r.bounds));
                result.push(StageEntity {
                    id: agent.id.clone(),
                    base_id: agent.id.clone(),
                    pid: running_match.map(|r| r.pid).unwrap_or(0),
                    name: agent.name.clone(),
                    kind: StageEntityKind::Agent,
                    bundle_id: agent.bundle_id.clone(),
                    app_path: running_match
                        .map(|r| r.app_path.clone())
                        .or_else(|| agent.app_path.clone()),
                    cli_command: agent.cli_command.clone(),
                    cwd: Some(
                        agent
                            .cwd
                            .clone()
                            .unwrap_or_else(|| input.project_root.clone()),
                    ),
                    mode_label: agent.mode_label.clone(),
                    window_id,
                    window_title,
                    window_bounds,
                    window_badge: input.window_aliases.get(&agent.id).cloned(),
                    window_count: running_match.map(|r| r.window_count).unwrap_or(0),
                    is_active: is_act,
                    last_active_at: last_active.get(&agent.id).copied().unwrap_or(0.0),
                    is_running: agent.running || running_match.is_some() || is_stream,
                    is_streaming: is_stream,
                    unread_count: 0,
                    summary: summary_text,
                    active_sub_id: String::new(),
                });
            }
        }

        // 2) Remaining running desktop apps (preserving empty-bundleId & multi-PID stranger instances, `BUG-051`).
        let mut seen_bundle_pids: FastHashSet<(&str, u32)> =
            FastHashSet::with_capacity_and_hasher(input.running_apps.len(), FastBuildHasher);
        for agent in &input.agents {
            if !agent.bundle_id.is_empty() {
                if let Some(rm) = running_by_bundle.get(agent.bundle_id.as_str()) {
                    seen_bundle_pids.insert((agent.bundle_id.as_str(), rm.pid));
                }
            }
        }

        for app in &input.running_apps {
            if app.bundle_id == BundleId::MAC_STAGE {
                continue;
            }
            if !seen_bundle_pids.insert((app.bundle_id.as_str(), app.pid)) {
                continue;
            }

            let is_duplicate_bundle = !app.bundle_id.is_empty()
                && !seen_bundle_ids.insert(app.bundle_id.as_str());

            let base_entity_id = if app.bundle_id.is_empty() {
                Self::entity_id_for_app_with_pid(&app.bundle_id, &app.name, app.pid)
            } else if is_duplicate_bundle {
                format!(
                    "{}#pid-{}",
                    Self::entity_id_for_app(&app.bundle_id, &app.name),
                    app.pid
                )
            } else {
                Self::entity_id_for_app(&app.bundle_id, &app.name)
            };
            let app_windows = dedup_windows(app.windows.as_deref().unwrap_or(&[]));

            if app_windows.len() >= 2 {
                let front_win_id = app_windows.first().map(|w| w.window_id);
                let mut sorted_indices: Vec<usize> = (0..app_windows.len()).collect();
                sorted_indices.sort_by_key(|&i| app_windows[i].window_id);

                for (idx, &wi) in sorted_indices.iter().enumerate() {
                    let w = app_windows[wi];
                    let is_front = Some(w.window_id) == front_win_id;
                    let win_entity_id = if idx == 0 {
                        base_entity_id.clone()
                    } else {
                        format!("{}#win-{}", base_entity_id, w.window_id)
                    };
                    if !seen_ids.insert(win_entity_id.clone()) {
                        continue;
                    }
                    if app.is_active && is_front {
                        last_active.insert(win_entity_id.clone(), now_sec);
                    }
                    let badge = Self::window_badge(
                        &w.title,
                        idx,
                        input.window_aliases.get(&win_entity_id).map(|s| s.as_str()),
                        app_windows.len(),
                    );
                    let title_txt = if w.title.is_empty() {
                        app.name.as_str()
                    } else {
                        w.title.as_str()
                    };
                    result.push(StageEntity {
                        id: win_entity_id.clone(),
                        base_id: base_entity_id.clone(),
                        pid: app.pid,
                        name: app.name.clone(),
                        kind: StageEntityKind::DesktopApp,
                        bundle_id: app.bundle_id.clone(),
                        app_path: Some(app.app_path.clone()),
                        cli_command: None,
                        cwd: None,
                        mode_label: badge.clone().unwrap_or_else(|| "多窗口".to_string()),
                        window_id: Some(w.window_id),
                        window_title: title_txt.to_string(),
                        window_bounds: Some(w.bounds),
                        window_badge: badge,
                        window_count: app_windows.len(),
                        is_active: app.is_active && is_front,
                        last_active_at: last_active.get(&win_entity_id).copied().unwrap_or(0.0),
                        is_running: true,
                        is_streaming: false,
                        unread_count: 0,
                        summary: prefix_chars(title_txt, 46).to_string(),
                        active_sub_id: String::new(),
                    });
                }
            } else {
                if !seen_ids.insert(base_entity_id.clone()) {
                    continue;
                }
                if app.is_active {
                    last_active.insert(base_entity_id.clone(), now_sec);
                }

                let last_msg = msg_digest.get(base_entity_id.as_str()).map(|d| d.last_text);
                let summary_owned;
                let summary_src: &str = if !app.window_title.is_empty() {
                    &app.window_title
                } else if let Some(m) = last_msg {
                    m
                } else {
                    summary_owned = format!("{} 个活动窗口", app.window_count);
                    &summary_owned
                };

                let first_win = app_windows.first();
                let window_title = first_win
                    .map(|w| w.title.clone())
                    .unwrap_or_else(|| {
                        if app.window_title.is_empty() {
                            app.name.clone()
                        } else {
                            app.window_title.clone()
                        }
                    });
                result.push(StageEntity {
                    id: base_entity_id.clone(),
                    base_id: base_entity_id.clone(),
                    pid: app.pid,
                    name: app.name.clone(),
                    kind: StageEntityKind::DesktopApp,
                    bundle_id: app.bundle_id.clone(),
                    app_path: Some(app.app_path.clone()),
                    cli_command: None,
                    cwd: None,
                    mode_label: "桌面应用".to_string(),
                    window_id: first_win.map(|w| w.window_id).or(app.primary_window_id),
                    window_title,
                    window_bounds: first_win.map(|w| w.bounds).or(app.bounds),
                    window_badge: input.window_aliases.get(&base_entity_id).cloned(),
                    window_count: app.window_count,
                    is_active: app.is_active,
                    last_active_at: last_active.get(&base_entity_id).copied().unwrap_or(0.0),
                    is_running: true,
                    is_streaming: false,
                    unread_count: 0,
                    summary: prefix_chars(summary_src, 46).to_string(),
                    active_sub_id: String::new(),
                });
            }
        }

        MergeOutput {
            entities: result,
            last_active_at_by_id: last_active,
        }
    }

    /// Zero-regex O(len) entity slug generator.
    /// Fixes `BUG-005` (WeCom `"企业微信"` / DevTools no longer collide with WeChat `"app-wechat"`)
    /// and `BUG-006` (trims spurious leading/trailing dashes).
    pub fn entity_id_for_app(bundle_id: &str, name: &str) -> String {
        let trimmed_name = name.trim();
        if bundle_id.eq_ignore_ascii_case(BundleId::WECHAT)
            || (bundle_id.is_empty()
                && (trimmed_name == "微信" || trimmed_name.eq_ignore_ascii_case("wechat")))
        {
            return EntityId::WECHAT.to_string();
        }
        if bundle_id.eq_ignore_ascii_case(BundleId::CHROME) {
            return EntityId::CHROME.to_string();
        }
        let mut slug = String::with_capacity(bundle_id.len());
        let mut in_sep = false;
        for ch in bundle_id.chars() {
            if ch.is_ascii_alphanumeric() {
                slug.push(ch.to_ascii_lowercase());
                in_sep = false;
            } else if !in_sep && !slug.is_empty() {
                slug.push('-');
                in_sep = true;
            }
        }
        while slug.ends_with('-') {
            slug.pop();
        }
        format!("app-{}", slug)
    }

    /// PID-disambiguated entity slug for stranger apps that lack a bundle ID (`BUG-051`).
    pub fn entity_id_for_app_with_pid(bundle_id: &str, name: &str, pid: u32) -> String {
        if !bundle_id.trim().is_empty() {
            return Self::entity_id_for_app(bundle_id, name);
        }
        let mut slug = String::new();
        let mut in_sep = false;
        for ch in name.trim().chars() {
            if ch.is_ascii_alphanumeric() {
                slug.push(ch.to_ascii_lowercase());
                in_sep = false;
            } else if !in_sep && !slug.is_empty() {
                slug.push('-');
                in_sep = true;
            }
        }
        while slug.ends_with('-') {
            slug.pop();
        }
        if slug.is_empty() {
            format!("app-pid-{}", pid)
        } else {
            format!("app-{}-pid-{}", slug, pid)
        }
    }

    /// Short disambiguating badge for multi-window apps.
    pub fn window_badge(
        title: &str,
        fallback_index: usize,
        alias: Option<&str>,
        total_windows: usize,
    ) -> Option<String> {
        if let Some(custom) = alias.map(|s| s.trim()).filter(|s| !s.is_empty()) {
            return Some(custom.to_string());
        }
        let clean = title.trim();
        if clean.is_empty() {
            return if total_windows > 1 {
                Some(format!("窗 {}", fallback_index + 1))
            } else {
                None
            };
        }
        if clean.contains(" - ") {
            let parts: Vec<&str> = clean
                .split(" - ")
                .map(|p| p.trim())
                .filter(|p| !p.is_empty())
                .collect();
            if parts.len() >= 2 {
                if let Some(&last) = parts.last() {
                    if last != "Google Chrome" && last.chars().count() <= 14 {
                        return Some(last.to_string());
                    }
                }
            }
            if let Some(&first) = parts.first() {
                return Some(prefix_chars(first, 10).to_string());
            }
        }
        Some(prefix_chars(clean, 9).to_string())
    }
}

/// Deduplicates OS window listings by `window_id` preserving front-to-back first-seen order (`BUG-006`).
fn dedup_windows(windows: &[crate::model::AppWindowInfo]) -> Vec<&crate::model::AppWindowInfo> {
    let mut out = Vec::with_capacity(windows.len());
    let mut seen: HashSet<u64> = HashSet::with_capacity(windows.len());
    for w in windows {
        if seen.insert(w.window_id) {
            out.push(w);
        }
    }
    out
}
