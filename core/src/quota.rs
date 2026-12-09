//! Declarative local quota & token-speed parser, merger, matcher, and formatter.
//! Zero network calls, zero lock contention, zero regex overhead.

use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};
use std::path::Path;

use memchr::memmem;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::model::prefix_chars;

/// Maximum custom quota drop file size (`quotas.d/*.json`): 512 KB.
pub const MAX_QUOTA_DROP_FILE_BYTES: u64 = 512 * 1024;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QuotaWindowInfo {
    pub id: String,
    pub label: String,
    pub pool: Option<String>,
    pub used_percent: f64,
    pub display: Option<String>,
    /// Unix epoch seconds.
    pub resets_at: Option<f64>,
    pub window_duration_seconds: Option<f64>,
}

impl QuotaWindowInfo {
    pub fn new(
        id: impl Into<String>,
        label: impl Into<String>,
        pool: Option<String>,
        used_percent: f64,
        display: Option<String>,
        resets_at: Option<f64>,
        window_duration_seconds: Option<f64>,
    ) -> Self {
        let used = if used_percent.is_finite() {
            used_percent.clamp(0.0, 100.0)
        } else {
            0.0
        };
        let dur = window_duration_seconds.filter(|d| d.is_finite() && *d > 0.0);
        let reset = resets_at.filter(|r| r.is_finite());
        Self {
            id: id.into(),
            label: label.into(),
            pool,
            used_percent: used,
            display,
            resets_at: reset,
            window_duration_seconds: dur,
        }
    }

    #[inline]
    pub fn remaining_percent(&self) -> f64 {
        let u = if self.used_percent.is_finite() {
            self.used_percent.clamp(0.0, 100.0)
        } else {
            0.0
        };
        (100.0 - u).clamp(0.0, 100.0)
    }

    #[inline]
    pub fn is_expired(&self, updated_at: Option<f64>, now: f64) -> bool {
        if !now.is_finite() {
            return false;
        }
        if let Some(resets) = self.resets_at.filter(|r| r.is_finite()) {
            return resets <= now;
        }
        if let (Some(dur), Some(upd)) = (
            self.window_duration_seconds.filter(|d| d.is_finite() && *d > 0.0),
            updated_at.filter(|u| u.is_finite()),
        ) {
            return (now - upd) > dur;
        }
        false
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QuotaAccountInfo {
    pub id: String,
    pub provider: String,
    pub name: String,
    pub user: String,
    pub plan: Option<String>,
    /// Unix epoch seconds.
    pub updated_at: Option<f64>,
    pub windows: Vec<QuotaWindowInfo>,
    pub balance: Option<String>,
    pub source: String,
    pub is_active_account: bool,
    /// Optional explicit match aliases for universal stranger-app binding (`quotas.d/*.json`).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub match_aliases: Vec<String>,
    /// Optional explicit bundle IDs (macOS / cross-platform) bound to this quota account.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub bundle_ids: Vec<String>,
    /// Optional explicit process / executable names (Windows `.exe` or Unix binary stem).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub process_names: Vec<String>,
    /// Optional window-title keywords for browser/terminal-hosted stranger tools.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub title_keywords: Vec<String>,
}

impl QuotaAccountInfo {
    #[inline]
    pub fn has_quota_data(&self) -> bool {
        !self.windows.is_empty()
            || self
                .balance
                .as_deref()
                .map(|b| !b.is_empty())
                .unwrap_or(false)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum QuotaBarLayoutMode {
    TwoByTwo,
    SingleRow,
}

impl QuotaBarLayoutMode {
    pub fn title(self) -> &'static str {
        match self {
            Self::TwoByTwo => "2×2",
            Self::SingleRow => "单排",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum QuotaHealthLevel {
    High,
    Medium,
    Low,
    Critical,
    Expired,
}

impl QuotaHealthLevel {
    #[inline]
    pub fn from_remaining(remaining_percent: f64, is_expired: bool) -> Self {
        if is_expired {
            return Self::Expired;
        }
        let rem = if remaining_percent.is_finite() {
            remaining_percent
        } else {
            0.0
        };
        if rem >= 60.0 {
            Self::High
        } else if rem >= 30.0 {
            Self::Medium
        } else if rem >= 15.0 {
            Self::Low
        } else {
            Self::Critical
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TokenSpeedLevel {
    Fast,
    Normal,
    Slow,
    Sluggish,
}

impl TokenSpeedLevel {
    #[inline]
    pub fn from_tps(tokens_per_second: f64) -> Self {
        let tps = if tokens_per_second.is_finite() {
            tokens_per_second
        } else {
            0.0
        };
        if tps >= 70.0 {
            Self::Fast
        } else if tps >= 35.0 {
            Self::Normal
        } else if tps >= 15.0 {
            Self::Slow
        } else {
            Self::Sluggish
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TokenSpeedSample {
    pub provider: String,
    pub tokens_per_second: f64,
    pub last_output_tokens: usize,
    pub duration_seconds: f64,
    pub sampled_at: f64,
    pub model: Option<String>,
}

impl TokenSpeedSample {
    #[inline]
    pub fn is_live(&self, now: f64) -> bool {
        now.is_finite() && self.sampled_at.is_finite() && (now - self.sampled_at) <= 180.0
    }

    pub fn compact_text(&self) -> String {
        let tps = if self.tokens_per_second.is_finite() {
            self.tokens_per_second.max(0.0)
        } else {
            0.0
        };
        if tps >= 10.0 {
            format!("{}t/s", tps.round() as i64)
        } else {
            format!("{:.1}t/s", tps)
        }
    }

    pub fn detail_text(&self) -> String {
        let tps = if self.tokens_per_second.is_finite() {
            self.tokens_per_second.max(0.0)
        } else {
            0.0
        };
        if self.last_output_tokens > 0 && self.duration_seconds.is_finite() && self.duration_seconds > 0.0
        {
            format!(
                "{:.1} tok/s（{} tok / {:.1}s）",
                tps, self.last_output_tokens, self.duration_seconds
            )
        } else {
            format!("{:.1} tok/s", tps)
        }
    }
}

fn json_f64(v: Option<&Value>) -> Option<f64> {
    match v? {
        Value::Number(n) => n.as_f64().filter(|x| x.is_finite()),
        _ => None,
    }
}

fn json_usize(v: Option<&Value>) -> Option<usize> {
    match v? {
        Value::Number(n) => {
            if let Some(u) = n.as_u64() {
                usize::try_from(u).ok()
            } else if let Some(i) = n.as_i64() {
                if i >= 0 { usize::try_from(i).ok() } else { None }
            } else {
                let f = n.as_f64()?;
                if f.is_finite() && f >= 0.0 && f <= (usize::MAX as f64) {
                    Some(f.round() as usize)
                } else {
                    None
                }
            }
        }
        _ => None,
    }
}

fn json_str<'a>(v: Option<&'a Value>) -> Option<&'a str> {
    v?.as_str()
}

fn compare_opt_ts_desc(a: Option<f64>, b: Option<f64>) -> Ordering {
    let va = a.filter(|x| x.is_finite()).unwrap_or(f64::NEG_INFINITY);
    let vb = b.filter(|x| x.is_finite()).unwrap_or(f64::NEG_INFINITY);
    vb.total_cmp(&va)
}

fn deserialize_non_null<'de, D>(deserializer: D) -> Result<bool, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let opt = Option::<serde::de::IgnoredAny>::deserialize(deserializer)?;
    Ok(opt.is_some())
}

#[derive(Deserialize)]
#[serde(untagged)]
enum RawMagpieMaybeEntry {
    Entry(RawMagpieEntry),
    Other(serde::de::IgnoredAny),
}

#[derive(Deserialize)]
struct RawMagpieEntry {
    at: Option<String>,
    quota: Option<RawMagpieQuota>,
}

#[derive(Deserialize)]
struct RawMagpieQuota {
    provider: Option<String>,
    name: Option<String>,
    user: Option<String>,
    plan: Option<String>,
    balance: Option<String>,
    #[serde(default)]
    windows: Vec<RawMagpieWindow>,
}

#[derive(Deserialize)]
struct RawMagpieWindow {
    name: Option<String>,
    pool: Option<String>,
    used: Option<f64>,
    display: Option<String>,
    #[serde(rename = "resetsAt")]
    resets_at: Option<String>,
    #[serde(default, deserialize_with = "deserialize_non_null")]
    family: bool,
    text: Option<bool>,
}

pub struct QuotaParser;

impl QuotaParser {
    /// Parses Magpie `quotas.json` format via typed zero-DOM streaming deserialization.
    /// Filters out per-model (`family`) and pure-text (`text=true`) windows.
    pub fn parse_magpie_quotas(data: &[u8]) -> Vec<QuotaAccountInfo> {
        let Ok(root) = serde_json::from_slice::<HashMap<String, RawMagpieMaybeEntry>>(data) else {
            return Vec::new();
        };
        let mut out = Vec::with_capacity(root.len());
        for (key, maybe_entry) in root {
            let RawMagpieMaybeEntry::Entry(entry) = maybe_entry else {
                continue;
            };
            let Some(q) = entry.quota else { continue };
            let provider = q.provider.unwrap_or_else(|| key.clone());
            let name_raw = q.name.as_deref().unwrap_or("").trim();
            let name = if name_raw.is_empty() {
                provider.clone()
            } else {
                name_raw.to_string()
            };
            let mut windows = Vec::with_capacity(q.windows.len());
            for (idx, w) in q.windows.into_iter().enumerate() {
                if w.family || w.text == Some(true) {
                    continue;
                }
                let raw_name = w.name.as_deref().unwrap_or("额度");
                let (pool, period) = Self::split_pool(raw_name, w.pool.as_deref());
                let used = w.used.filter(|x| x.is_finite()).unwrap_or(0.0);
                windows.push(QuotaWindowInfo::new(
                    format!("{}#{}", key, idx),
                    Self::localized_period(&period),
                    pool,
                    used,
                    w.display,
                    w.resets_at.as_deref().and_then(Self::parse_iso8601_timestamp),
                    None,
                ));
            }
            let balance = q
                .balance
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string);
            out.push(QuotaAccountInfo {
                id: key,
                provider,
                name,
                user: q.user.unwrap_or_default(),
                plan: q.plan,
                updated_at: entry.at.as_deref().and_then(Self::parse_iso8601_timestamp),
                windows,
                balance,
                source: "Magpie".to_string(),
                is_active_account: false,
                match_aliases: Vec::new(),
                bundle_ids: Vec::new(),
                process_names: Vec::new(),
                title_keywords: Vec::new(),
            });
        }
        out.sort_by(|a, b| compare_opt_ts_desc(a.updated_at, b.updated_at).then_with(|| a.id.cmp(&b.id)));
        out
    }

    pub fn split_pool(raw_name: &str, explicit_pool: Option<&str>) -> (Option<String>, String) {
        if let Some(p) = explicit_pool {
            if !p.is_empty() {
                return (Some(p.to_string()), raw_name.to_string());
            }
        }
        let mut parts = raw_name.split(" · ");
        if let (Some(first), Some(second), None) = (parts.next(), parts.next(), parts.next()) {
            return (Some(first.to_string()), second.to_string());
        }
        (None, raw_name.to_string())
    }

    /// Zero-regex localized period parser (`"5 hours"` -> `"5 小时"`, `"7 days"` -> `"7 天"`).
    pub fn localized_period(raw: &str) -> String {
        let s = raw.trim();
        let lower = s.to_ascii_lowercase();
        if let Some((digits, unit)) = split_leading_digits_and_unit(&lower) {
            if unit == "hour" || unit == "hours" {
                return format!("{} 小时", digits);
            }
            if unit == "day" || unit == "days" {
                return format!("{} 天", digits);
            }
        }
        match lower.as_str() {
            "weekly" | "week" => "每周".to_string(),
            "month" | "monthly" => "本月".to_string(),
            "daily" | "day" => "每日".to_string(),
            "credits" => "积分".to_string(),
            "extra credits" | "add-on credits" => "附加积分".to_string(),
            "total credits" => "积分合计".to_string(),
            "daily grant" => "每日赠送".to_string(),
            _ => s.to_string(),
        }
    }

    /// Fast, lock-free, zero-regex RFC3339 / ISO-8601 timestamp parser supporting
    /// `Z`, `±HH:MM`, `±HHMM`, and arbitrary fractional seconds (ms/µs/ns).
    pub fn parse_iso8601_timestamp(input: &str) -> Option<f64> {
        let b = input.trim().as_bytes();
        // Minimum: "YYYY-MM-DDTHH:MM:SSZ" (20 bytes)
        if b.len() < 20 {
            return None;
        }
        if b[4] != b'-' || b[7] != b'-' || (b[10] != b'T' && b[10] != b't' && b[10] != b' ') {
            return None;
        }
        if b[13] != b':' || b[16] != b':' {
            return None;
        }
        let year = parse_u32_digits(&b[0..4])? as i64;
        let month = parse_u32_digits(&b[5..7])?;
        let day = parse_u32_digits(&b[8..10])?;
        let hour = parse_u32_digits(&b[11..13])?;
        let minute = parse_u32_digits(&b[14..16])?;
        let second = parse_u32_digits(&b[17..19])?;

        if !(1..=12).contains(&month) || hour > 23 || minute > 59 || second > 60 {
            return None;
        }
        let max_day = days_in_month(year, month);
        if day < 1 || day > max_day {
            return None;
        }

        let mut pos = 19;
        let mut frac_sec = 0.0_f64;
        if pos < b.len() && b[pos] == b'.' {
            pos += 1;
            let frac_start = pos;
            let mut scale = 0.1_f64;
            while pos < b.len() && b[pos].is_ascii_digit() {
                if pos - frac_start < 9 {
                    frac_sec += ((b[pos] - b'0') as f64) * scale;
                    scale *= 0.1;
                }
                pos += 1;
            }
            if pos == frac_start {
                return None;
            }
        }

        if pos >= b.len() {
            return None;
        }

        let tz_offset_secs: i64 = match b[pos] {
            b'Z' | b'z' => {
                pos += 1;
                0
            }
            b'+' | b'-' => {
                let sign: i64 = if b[pos] == b'+' { 1 } else { -1 };
                pos += 1;
                let rem = &b[pos..];
                let (tzh, tzm, consumed) = if rem.len() >= 5 && rem[2] == b':' {
                    (parse_u32_digits(&rem[0..2])?, parse_u32_digits(&rem[3..5])?, 5)
                } else if rem.len() >= 4 {
                    (parse_u32_digits(&rem[0..2])?, parse_u32_digits(&rem[2..4])?, 4)
                } else {
                    return None;
                };
                if tzh > 23 || tzm > 59 {
                    return None;
                }
                pos += consumed;
                sign * ((tzh as i64) * 3600 + (tzm as i64) * 60)
            }
            _ => return None,
        };

        if pos != b.len() {
            return None;
        }

        let days = days_from_civil(year, month, day);
        let whole_secs = days
            .checked_mul(86_400)?
            .checked_add((hour as i64) * 3600 + (minute as i64) * 60 + (second as i64))?
            .checked_sub(tz_offset_secs)?;
        let ts = (whole_secs as f64) + frac_sec;
        if ts.is_finite() { Some(ts) } else { None }
    }
}

fn split_leading_digits_and_unit(s: &str) -> Option<(&str, &str)> {
    let bytes = s.as_bytes();
    let mut i = 0;
    while i < bytes.len() && bytes[i].is_ascii_digit() {
        i += 1;
    }
    if i == 0 {
        return None;
    }
    let digits = &s[..i];
    let unit = s[i..].trim_start();
    if unit.is_empty() {
        None
    } else {
        Some((digits, unit))
    }
}

#[inline]
fn parse_u32_digits(bytes: &[u8]) -> Option<u32> {
    let mut acc: u32 = 0;
    for &c in bytes {
        if !c.is_ascii_digit() {
            return None;
        }
        acc = acc * 10 + (c - b'0') as u32;
    }
    Some(acc)
}

#[inline]
fn is_leap_year(y: i64) -> bool {
    (y % 4 == 0 && y % 100 != 0) || (y % 400 == 0)
}

#[inline]
fn days_in_month(y: i64, m: u32) -> u32 {
    match m {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            if is_leap_year(y) { 29 } else { 28 }
        }
        _ => 0,
    }
}

/// Howard Hinnant's branchless Gregorian calendar days since 1970-01-01.
#[inline]
fn days_from_civil(year: i64, month: u32, day: u32) -> i64 {
    let y = year - if month <= 2 { 1 } else { 0 };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let m = month as i64;
    let doy = (153 * (m + if m > 2 { -3 } else { 9 }) + 2) / 5 + (day as i64) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

/// Query descriptor for universal stranger-app-to-quota matching (`INV-039`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QuotaEntityQuery<'a> {
    pub bundle_id: Option<&'a str>,
    pub process_name: Option<&'a str>,
    pub app_name: &'a str,
    pub window_title: Option<&'a str>,
    pub bound_provider: Option<&'a str>,
}

const GENERIC_STOP_TOKENS: &[&str] = &[
    "app", "application", "code", "chat", "client", "desktop", "editor", "browser", "window",
    "main", "helper", "studio", "pro", "plus", "tool", "tools", "work", "home", "view", "viewer",
    "player", "mail", "note", "notes", "docs", "file", "files", "terminal", "shell", "console",
    "electron", "chromium", "exe", "bin", "com", "org", "net", "io", "ai", "dev", "mac", "win",
    "windows", "macos", "cn", "us", "local", "cloud", "web", "gui", "cli", "microsoft", "apple",
    "google", "tencent", "jetbrains",
];

fn is_generic_stop_token(tok: &str) -> bool {
    GENERIC_STOP_TOKENS.contains(&tok)
}

/// Normalizes a process path or executable name into its lowercase binary stem
/// (e.g. `C:\Program Files\Cursor\Cursor.exe` -> `cursor`, `/Applications/Code.app` -> `code`).
fn normalize_process_stem(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    // Split on both `/` and `\` so Windows paths parse identically on macOS/Linux.
    let base = trimmed
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or(trimmed)
        .trim()
        .to_lowercase();
    let stem = base
        .strip_suffix(".exe")
        .or_else(|| base.strip_suffix(".app"))
        .or_else(|| base.strip_suffix(".bin"))
        .or_else(|| base.strip_suffix(".cmd"))
        .or_else(|| base.strip_suffix(".bat"))
        .unwrap_or(&base);
    stem.trim().to_string()
}

/// Splits an identifier (`com.microsoft.VSCode`, `WeWorkMac`, `Visual Studio Code`) into lowercase
/// boundary tokens including whole dot-segments and camelCase sub-tokens.
fn split_identity_segments(raw: &str) -> Vec<String> {
    let mut out = Vec::new();
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return out;
    }
    let mut push_unique = |s: String| {
        if !s.is_empty() && !out.iter().any(|x| x == &s) {
            out.push(s);
        }
    };
    for part in trimmed.split(|c: char| !c.is_alphanumeric() && !('\u{4E00}'..='\u{9FFF}').contains(&c)) {
        if part.is_empty() {
            continue;
        }
        push_unique(part.to_lowercase());
        // Split camelCase boundaries (`xinWeChat` -> `xin`, `wechat`; `WeWorkMac` -> `we`, `work`, `mac`).
        let chars: Vec<char> = part.chars().collect();
        let mut start = 0usize;
        for i in 1..chars.len() {
            let prev = chars[i - 1];
            let curr = chars[i];
            let next_lower = chars.get(i + 1).map(|c| c.is_lowercase()).unwrap_or(false);
            let boundary = (prev.is_lowercase() && curr.is_uppercase())
                || (prev.is_uppercase() && curr.is_uppercase() && next_lower)
                || (prev.is_ascii_alphabetic() && curr.is_ascii_digit())
                || (prev.is_ascii_digit() && curr.is_ascii_alphabetic());
            if boundary {
                let seg: String = chars[start..i].iter().collect::<String>().to_lowercase();
                if seg.chars().count() >= 2 {
                    push_unique(seg);
                }
                start = i;
            }
        }
        if start > 0 && start < chars.len() {
            let seg: String = chars[start..].iter().collect::<String>().to_lowercase();
            if seg.chars().count() >= 2 {
                push_unique(seg);
            }
        }
    }
    out
}

/// Checks whether `needle` appears in `haystack` on token/word boundaries (case-insensitive).
fn contains_word_boundary_ci(haystack: &str, needle: &str) -> bool {
    let n = needle.trim().to_lowercase();
    if n.is_empty() {
        return false;
    }
    let h = haystack.to_lowercase();
    let is_cjk_needle = n.chars().any(|c| ('\u{4E00}'..='\u{9FFF}').contains(&c));
    let mut offset = 0usize;
    while let Some(pos) = h[offset..].find(&n) {
        let abs = offset + pos;
        let end = abs + n.len();
        if is_cjk_needle {
            return true;
        }
        let left_ok = h[..abs]
            .chars()
            .next_back()
            .map(|c| !c.is_alphanumeric())
            .unwrap_or(true);
        let right_ok = h[end..]
            .chars()
            .next()
            .map(|c| !c.is_alphanumeric())
            .unwrap_or(true);
        if left_ok && right_ok {
            return true;
        }
        offset = abs + n.chars().next().map_or(1, char::len_utf8);
        if offset >= h.len() {
            break;
        }
    }
    false
}

/// Identifies a distinct well-known app/IDE/chat family from its segments so cross-app collisions
/// (WeChat vs WeCom, VS Code vs Cursor vs Windsurf vs Codex) are structurally impossible (`INV-039`).
fn detect_distinct_family(
    bundle_id: Option<&str>,
    process_stem: &str,
    app_name: &str,
) -> Option<&'static str> {
    let mut segs = Vec::new();
    if let Some(bid) = bundle_id {
        segs.extend(split_identity_segments(bid));
    }
    if !process_stem.is_empty() {
        segs.extend(split_identity_segments(process_stem));
    }
    segs.extend(split_identity_segments(app_name));

    let norm_name = QuotaMatcher::normalized_token(app_name);
    let bid_low = bundle_id.unwrap_or("").trim().to_lowercase();

    let has = |tok: &str| segs.iter().any(|s| s == tok);

    // Distinct chat families (WeChat vs WeCom must NEVER collide!)
    if has("wework") || has("weworkmac") || has("wecom") || app_name.contains("企业微信") {
        return Some("wecom");
    }
    if has("xinwechat") || has("wechat") || app_name.contains("微信") {
        return Some("wechat");
    }
    // Distinct IDE/editor families (VS Code vs Cursor vs Windsurf vs Trae vs Kiro vs Zed)
    if bid_low == "com.microsoft.vscode"
        || bid_low == "com.microsoft.vscodeinsiders"
        || has("vscode")
        || has("vscodeinsiders")
        || norm_name == "visualstudiocode"
        || (process_stem == "code" && !has("codex") && !has("opencode") && !has("zcode"))
    {
        return Some("vscode");
    }
    if has("cursor") {
        return Some("cursor");
    }
    if has("windsurf") {
        return Some("windsurf");
    }
    if has("codex") || has("chatgpt") || has("openai") {
        return Some("codex");
    }
    if has("antigravity") || has("gemini") {
        return Some("antigravity");
    }
    if has("claude") {
        return Some("claude");
    }
    if has("opencode") {
        return Some("opencode");
    }
    if has("zcode") {
        return Some("zcode");
    }
    if has("deepseek") {
        return Some("deepseek");
    }
    if has("trae") {
        return Some("trae");
    }
    if has("qoder") {
        return Some("qoder");
    }
    if has("kiro") {
        return Some("kiro");
    }
    if has("workbuddy") || has("codebuddy") {
        return Some("workbuddy");
    }
    if has("cline") || has("clinepass") {
        return Some("cline");
    }
    if has("autoclaw") || has("zhipu") || has("glm") {
        return Some("autoclaw");
    }
    if has("raccoon") || app_name.contains("小浣熊") {
        return Some("raccoon");
    }
    if has("loomy") {
        return Some("loomy");
    }
    if has("copilot") {
        return Some("copilot");
    }
    if has("doubao") || app_name.contains("豆包") {
        return Some("doubao");
    }
    if has("kimi") || has("moonshot") {
        return Some("kimi");
    }
    if has("minimax") {
        return Some("minimax");
    }
    if has("qwen") || app_name.contains("通义") {
        return Some("qwen");
    }
    None
}

fn account_distinct_family(acc: &QuotaAccountInfo) -> Option<&'static str> {
    detect_distinct_family(None, &acc.provider, &acc.name)
}

pub struct QuotaMatcher;

const PROVIDER_RULES: &[(&[&str], &[&str])] = &[
    (&["codex", "chatgpt", "openai", "gpt"], &["codex"]),
    (&["antigravity", "gemini"], &["antigravity", "antigravity-bridge"]),
    (&["claude"], &["claude"]),
    (&["deepseek"], &["deepseek"]),
    (&["trae"], &["trae-cn", "trae"]),
    (&["qoder"], &["qoder-cn", "qoder"]),
    (&["kiro"], &["kiro"]),
    (&["workbuddy", "codebuddy"], &["workbuddy", "workbuddy-ai"]),
    (&["cline", "clinepass"], &["clinepass", "cline"]),
    (&["opencode"], &["opencode-go", "opencode"]),
    (&["autoclaw", "zhipu", "glm"], &["autoclaw-cn", "autoclaw"]),
    (&["raccoon", "小浣熊"], &["raccoon"]),
    (&["loomy"], &["loomy"]),
    (&["cursor"], &["cursor"]),
    (&["windsurf"], &["windsurf"]),
    (&["copilot"], &["copilot", "github-copilot"]),
    (&["doubao", "豆包"], &["doubao"]),
    (&["kimi", "moonshot"], &["kimi"]),
    (&["minimax"], &["minimax"]),
    (&["qwen", "通义"], &["qwen"]),
    (&["zcode"], &["zcode"]),
];

impl QuotaMatcher {
    pub fn providers(bundle_id: Option<&str>, name: &str) -> Vec<&'static str> {
        let mut segs = Vec::new();
        if let Some(bid) = bundle_id {
            segs.extend(split_identity_segments(bid));
        }
        segs.extend(split_identity_segments(name));
        let lower_name = name.to_lowercase();
        for &(needles, providers) in PROVIDER_RULES {
            if needles.iter().any(|&n| {
                let is_cjk = n.chars().any(|c| ('\u{4E00}'..='\u{9FFF}').contains(&c));
                if is_cjk {
                    lower_name.contains(n)
                } else {
                    segs.iter().any(|s| s == n)
                }
            }) {
                return providers.to_vec();
            }
        }
        Vec::new()
    }

    /// Fixed-point normalized provider/app token (`f(f(x)) == f(x)` for ALL UTF-8 inputs, `INV-025`/`INV-039b`).
    pub fn normalized_token(raw: &str) -> String {
        let mut s = raw.trim().to_lowercase();
        loop {
            let prev = s.clone();
            s = s
                .trim_end_matches(|c: char| {
                    !c.is_alphanumeric() && !('\u{4E00}'..='\u{9FFF}').contains(&c)
                })
                .to_string();
            for suffix in [
                "-bridge", "-cn", "-ai", "-go", "-pass", "pass", "-desktop", "-mac", "-app",
            ] {
                if let Some(stripped) = s.strip_suffix(suffix) {
                    if stripped.chars().count() > 2 {
                        s = stripped.to_string();
                        break;
                    }
                }
            }
            if s == prev {
                break;
            }
        }
        let mut clean: String = s
            .chars()
            .filter(|&c| c.is_alphanumeric() || ('\u{4E00}'..='\u{9FFF}').contains(&c))
            .collect();
        loop {
            if let Some(stripped) = clean.strip_suffix("pass") {
                if stripped.chars().count() > 2 {
                    clean = stripped.to_string();
                    continue;
                }
            }
            break;
        }
        clean
    }

    fn is_significant_token(tok: &str) -> bool {
        if tok.is_empty() {
            return false;
        }
        let has_cjk = tok.chars().any(|c| ('\u{4E00}'..='\u{9FFF}').contains(&c));
        let count = tok.chars().count();
        if has_cjk { count >= 2 } else { count >= 4 }
    }

    pub fn accounts(
        bundle_id: Option<&str>,
        name: &str,
        all: &[QuotaAccountInfo],
        bound_provider: Option<&str>,
    ) -> Vec<QuotaAccountInfo> {
        let query = QuotaEntityQuery {
            bundle_id,
            process_name: None,
            app_name: name,
            window_title: None,
            bound_provider,
        };
        Self::match_entity_to_quota(&query, all)
            .into_iter()
            .cloned()
            .collect()
    }

    /// Universal stranger-app auto-matcher (`INV-039`): binds ANY running app to its quota
    /// accounts via strict collision-free precedence:
    /// 1. Explicit `bound_provider` (tier 6)
    /// 2. Exact `bundle_ids` (tier 5)
    /// 3. Exact `process_names` stem (tier 4)
    /// 4. Exact `match_aliases` / alias normalized token (tier 3)
    /// 5. Boundary-checked known AI provider rules (tier 2)
    /// 6. Exact non-stopword `normalized_token` match (tier 1.5)
    /// 7. Word-boundary `title_keywords` match when app family does not conflict (tier 1)
    ///
    /// Returns matches from the highest achieved tier sorted deterministically by
    /// `(is_active_account DESC, updated_at DESC, id ASC)`.
    pub fn match_entity_to_quota<'a>(
        query: &QuotaEntityQuery<'_>,
        accounts: &'a [QuotaAccountInfo],
    ) -> Vec<&'a QuotaAccountInfo> {
        let available: Vec<&QuotaAccountInfo> =
            accounts.iter().filter(|a| a.has_quota_data()).collect();
        if available.is_empty() {
            return Vec::new();
        }

        let bid_trimmed = query.bundle_id.map(str::trim).filter(|s| !s.is_empty());
        let bid_lower = bid_trimmed.map(str::to_lowercase);
        let proc_stem = query
            .process_name
            .map(normalize_process_stem)
            .filter(|s| !s.is_empty())
            .unwrap_or_default();
        let app_trimmed = query.app_name.trim();
        let app_lower = app_trimmed.to_lowercase();
        let title_trimmed = query.window_title.map(str::trim).filter(|s| !s.is_empty());

        let norm_name = Self::normalized_token(app_trimmed);
        let norm_proc = Self::normalized_token(&proc_stem);
        let bid_last_seg = bid_trimmed
            .and_then(|b| b.rsplit('.').next())
            .unwrap_or("");
        let norm_bid_last = Self::normalized_token(bid_last_seg);

        let mut query_segments = Vec::new();
        if let Some(b) = bid_trimmed {
            query_segments.extend(split_identity_segments(b));
        }
        if !proc_stem.is_empty() {
            query_segments.extend(split_identity_segments(&proc_stem));
        }
        query_segments.extend(split_identity_segments(app_trimmed));

        let query_family = detect_distinct_family(bid_trimmed, &proc_stem, app_trimmed);
        let known_provider_keys = {
            let mut ks = Self::providers(bid_trimmed, app_trimmed);
            if ks.is_empty() && !proc_stem.is_empty() {
                ks = Self::providers(None, &proc_stem);
            }
            ks
        };

        let bound_trimmed = query.bound_provider.map(str::trim).filter(|s| !s.is_empty());
        let bound_norm = bound_trimmed.map(Self::normalized_token);

        let mut scored: Vec<(u16, &QuotaAccountInfo)> = Vec::new();
        let mut best_tier: u16 = 0;

        for acc in available {
            let acc_prov_norm = Self::normalized_token(&acc.provider);
            let acc_name_norm = Self::normalized_token(&acc.name);
            let acc_family = account_distinct_family(acc);

            // Tier 6 (600): explicit bound provider
            let mut tier: u16 = 0;
            if let Some(bound) = bound_trimmed {
                if acc.provider.eq_ignore_ascii_case(bound)
                    || bound_norm
                        .as_deref()
                        .map(|bn| !bn.is_empty() && bn == acc_prov_norm)
                        .unwrap_or(false)
                {
                    tier = 600;
                }
            }

            // Tier 5 (500): exact bundle_id match
            if tier == 0 {
                if let Some(ref bl) = bid_lower {
                    if acc
                        .bundle_ids
                        .iter()
                        .any(|b| b.trim().eq_ignore_ascii_case(bl))
                    {
                        tier = 500;
                    }
                }
            }

            // Tier 4 (400): exact process stem match
            if tier == 0 && !proc_stem.is_empty() {
                if acc
                    .process_names
                    .iter()
                    .any(|p| normalize_process_stem(p) == proc_stem)
                {
                    tier = 400;
                }
            }

            // Tier 3 (300): exact match_aliases match
            if tier == 0 && !acc.match_aliases.is_empty() {
                let matched_alias = acc.match_aliases.iter().any(|raw_alias| {
                    let al = raw_alias.trim().to_lowercase();
                    if al.is_empty() {
                        return false;
                    }
                    if (!app_lower.is_empty() && al == app_lower)
                        || (!proc_stem.is_empty() && normalize_process_stem(&al) == proc_stem)
                        || bid_lower.as_deref() == Some(al.as_str())
                    {
                        return true;
                    }
                    let al_norm = Self::normalized_token(&al);
                    if Self::is_significant_token(&al_norm) && !is_generic_stop_token(&al_norm) {
                        return (!norm_name.is_empty() && al_norm == norm_name)
                            || (!norm_proc.is_empty() && al_norm == norm_proc)
                            || (!norm_bid_last.is_empty() && al_norm == norm_bid_last);
                    }
                    false
                });
                if matched_alias {
                    tier = 300;
                }
            }

            // Family conflict barrier for automatic/fuzzy tiers (<= 200):
            // prevents e.g. VS Code matching Cursor/Windsurf/Codex, or WeCom matching WeChat.
            let family_conflicts = match (query_family, acc_family) {
                (Some(qf), Some(af)) => qf != af,
                _ => false,
            };

            // Tier 2 (200): boundary-checked known AI provider rules
            if tier == 0 && !family_conflicts && !known_provider_keys.is_empty() {
                if known_provider_keys
                    .iter()
                    .any(|&k| acc.provider.eq_ignore_ascii_case(k))
                {
                    tier = 200;
                }
            }

            // Tier 1.5 (150): exact non-stopword normalized_token match (NO loose substring!)
            if tier == 0 && !family_conflicts {
                let acc_tokens: Vec<&str> = [acc_prov_norm.as_str(), acc_name_norm.as_str()]
                    .into_iter()
                    .filter(|t| Self::is_significant_token(t) && !is_generic_stop_token(t))
                    .collect();

                let exact_norm_hit = acc_tokens.iter().any(|&tok| {
                    (Self::is_significant_token(&norm_name)
                        && !is_generic_stop_token(&norm_name)
                        && norm_name == tok)
                        || (Self::is_significant_token(&norm_proc)
                            && !is_generic_stop_token(&norm_proc)
                            && norm_proc == tok)
                        || (Self::is_significant_token(&norm_bid_last)
                            && !is_generic_stop_token(&norm_bid_last)
                            && norm_bid_last == tok)
                        || query_segments
                            .iter()
                            .any(|seg| !is_generic_stop_token(seg) && Self::normalized_token(seg) == tok)
                });
                if exact_norm_hit {
                    tier = 150;
                }
            }

            // Tier 1 (100): explicit window title_keywords (only if query isn't a conflicting app family)
            if tier == 0 && !family_conflicts && !acc.title_keywords.is_empty() {
                // Only allow title-keyword matching when query is a neutral/host app (e.g. browser/terminal)
                // or matches the account's own family.
                let host_or_same_family = query_family.is_none() || query_family == acc_family;
                if host_or_same_family {
                    if let Some(title) = title_trimmed {
                        if acc
                            .title_keywords
                            .iter()
                            .any(|kw| contains_word_boundary_ci(title, kw))
                        {
                            tier = 100;
                        }
                    }
                }
            }

            if tier > 0 {
                if tier > best_tier {
                    best_tier = tier;
                }
                scored.push((tier, acc));
            }
        }

        if best_tier == 0 {
            return Vec::new();
        }
        let mut out: Vec<&QuotaAccountInfo> = scored
            .into_iter()
            .filter(|(t, _)| *t == best_tier)
            .map(|(_, a)| a)
            .collect();
        out.sort_by(|a, b| {
            b.is_active_account
                .cmp(&a.is_active_account)
                .then_with(|| compare_opt_ts_desc(a.updated_at, b.updated_at))
                .then_with(|| a.id.cmp(&b.id))
        });
        out
    }

    /// Returns the single best matched quota account for a running stranger app, if any.
    #[inline]
    pub fn best_entity_quota<'a>(
        query: &QuotaEntityQuery<'_>,
        accounts: &'a [QuotaAccountInfo],
    ) -> Option<&'a QuotaAccountInfo> {
        Self::match_entity_to_quota(query, accounts).into_iter().next()
    }

    #[allow(clippy::too_many_arguments)]
    pub fn select_running_app_account(
        bundle_id: Option<&str>,
        name: &str,
        bound_provider: Option<&str>,
        direct_accounts: &[QuotaAccountInfo],
        merged_accounts: &[QuotaAccountInfo],
        allow_aggregator_fallback: bool,
        now: f64,
    ) -> Option<QuotaAccountInfo> {
        let pure_direct: Vec<QuotaAccountInfo> = direct_accounts
            .iter()
            .filter(|a| a.source != "Magpie")
            .cloned()
            .collect();
        let direct_best = Self::accounts(bundle_id, name, &pure_direct, bound_provider)
            .into_iter()
            .next();
        if !allow_aggregator_fallback {
            return direct_best;
        }
        let merged_best = Self::accounts(bundle_id, name, merged_accounts, bound_provider)
            .into_iter()
            .next();
        let Some(d) = direct_best else {
            return merged_best;
        };
        let Some(m) = merged_best else {
            return Some(d);
        };
        if d.id == m.id && d.source == m.source {
            return Some(d);
        }
        let d_all_expired = !d.windows.is_empty()
            && d.windows.iter().all(|w| w.is_expired(d.updated_at, now));
        let m_has_active = if m.windows.is_empty() {
            m.balance.as_deref().map(|b| !b.is_empty()).unwrap_or(false)
        } else {
            m.windows.iter().any(|w| !w.is_expired(m.updated_at, now))
        };
        let m_date = m.updated_at.filter(|x| x.is_finite()).unwrap_or(f64::NEG_INFINITY);
        let d_date = d.updated_at.filter(|x| x.is_finite()).unwrap_or(f64::NEG_INFINITY);
        // Never replace a live direct account with an expired aggregator snapshot (`INV-024`).
        if m_has_active && (d_all_expired || (m_date - d_date > 60.0)) {
            Some(m)
        } else {
            Some(d)
        }
    }

    pub fn all_provider_summaries(all: &[QuotaAccountInfo], now: f64) -> Vec<QuotaAccountInfo> {
        let mut best_by_provider: HashMap<String, QuotaAccountInfo> = HashMap::new();
        for acc in all.iter().filter(|a| a.has_quota_data()) {
            let p_key = acc.provider.to_lowercase();
            let replace = match best_by_provider.get(&p_key) {
                Some(prev) => {
                    if acc.is_active_account != prev.is_active_account {
                        acc.is_active_account
                    } else {
                        match compare_opt_ts_desc(acc.updated_at, prev.updated_at) {
                            Ordering::Less => true,
                            Ordering::Greater => false,
                            Ordering::Equal => acc.id < prev.id,
                        }
                    }
                }
                None => true,
            };
            if replace {
                best_by_provider.insert(p_key, acc.clone());
            }
        }
        let mut vals: Vec<QuotaAccountInfo> = best_by_provider.into_values().collect();
        vals.sort_by(|a, b| {
            b.is_active_account
                .cmp(&a.is_active_account)
                .then_with(|| {
                    let af = !QuotaFormat::is_stale(a.updated_at, now);
                    let bf = !QuotaFormat::is_stale(b.updated_at, now);
                    bf.cmp(&af)
                })
                .then_with(|| compare_opt_ts_desc(a.updated_at, b.updated_at))
                .then_with(|| a.provider.cmp(&b.provider))
        });
        vals
    }

    pub fn provider_display_name(acc: &QuotaAccountInfo) -> String {
        match acc.provider.to_lowercase().as_str() {
            "codex" => "GPT / Codex".to_string(),
            "antigravity" => "Antigravity".to_string(),
            "antigravity-bridge" => "AGY Bridge".to_string(),
            "claude" => "Claude".to_string(),
            "deepseek" => "DeepSeek".to_string(),
            "trae-cn" => "Trae CN".to_string(),
            "qoder-cn" => "Qoder CN".to_string(),
            "opencode-go" => "OpenCode".to_string(),
            "autoclaw-cn" => "AutoClaw".to_string(),
            "clinepass" => "ClinePass".to_string(),
            "workbuddy" => "WorkBuddy".to_string(),
            "workbuddy-ai" => "WorkBuddy AI".to_string(),
            "raccoon" => "小浣熊".to_string(),
            "kiro" => "Kiro".to_string(),
            "loomy" => "Loomy".to_string(),
            _ => {
                if acc.name.is_empty() {
                    acc.provider.clone()
                } else {
                    acc.name.clone()
                }
            }
        }
    }

    pub fn provider_short_name(acc: &QuotaAccountInfo) -> String {
        match acc.provider.to_lowercase().as_str() {
            "codex" => "GPT".to_string(),
            "antigravity" => "AGY".to_string(),
            "antigravity-bridge" => "AGY·B".to_string(),
            "claude" => "Claude".to_string(),
            "deepseek" => "DS".to_string(),
            "trae-cn" => "Trae".to_string(),
            "qoder-cn" => "Qoder".to_string(),
            "opencode-go" => "OC".to_string(),
            "autoclaw-cn" => "Claw".to_string(),
            "clinepass" => "Cline".to_string(),
            "workbuddy" => "WB".to_string(),
            "workbuddy-ai" => "WB·AI".to_string(),
            "raccoon" => "小浣熊".to_string(),
            _ => prefix_chars(&Self::provider_display_name(acc), 6).to_string(),
        }
    }

    pub fn headline_metric(acc: &QuotaAccountInfo, now: f64) -> String {
        if let Some(live) = acc.windows.iter().find(|w| !w.is_expired(acc.updated_at, now)) {
            return format!("{}%", live.remaining_percent().round() as i64);
        }
        if let Some(bal) = acc.balance.as_deref().filter(|b| !b.is_empty()) {
            return bal.to_string();
        }
        if acc.windows.is_empty() {
            "--".to_string()
        } else {
            "已重置".to_string()
        }
    }
}

pub struct LocalQuotaParser;

impl LocalQuotaParser {
    pub fn parse_antigravity_active_email(
        timeline_data: Option<&[u8]>,
        google_accounts_data: Option<&[u8]>,
        accounts_data: Option<&[u8]>,
    ) -> Option<String> {
        if let Some(data) = timeline_data {
            if let Ok(Value::Array(arr)) = serde_json::from_slice::<Value>(data) {
                for item in arr.iter().rev() {
                    if let Some(email) = item
                        .get("email")
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    {
                        return Some(email.to_string());
                    }
                }
            }
        }
        if let Some(data) = google_accounts_data {
            if let Ok(Value::Object(obj)) = serde_json::from_slice::<Value>(data) {
                if let Some(active) = obj
                    .get("active")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    return Some(active.to_string());
                }
            }
        }
        if let Some(data) = accounts_data {
            if let Ok(Value::Object(obj)) = serde_json::from_slice::<Value>(data) {
                if let (Some(active_id), Some(Value::Array(list))) = (
                    obj.get("activeId").and_then(|v| v.as_str()),
                    obj.get("accounts"),
                ) {
                    for item in list {
                        if item.get("id").and_then(|v| v.as_str()) == Some(active_id) {
                            if let Some(email) = item
                                .get("email")
                                .and_then(|v| v.as_str())
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                            {
                                return Some(email.to_string());
                            }
                        }
                    }
                }
            }
        }
        None
    }

    pub fn parse_antigravity_tiers(accounts_data: Option<&[u8]>) -> HashMap<String, String> {
        let mut out = HashMap::new();
        let Some(data) = accounts_data else { return out };
        let Ok(Value::Object(obj)) = serde_json::from_slice::<Value>(data) else {
            return out;
        };
        let Some(Value::Array(list)) = obj.get("accounts") else {
            return out;
        };
        for item in list {
            let Some(email) = item
                .get("email")
                .and_then(|v| v.as_str())
                .map(|s| s.trim().to_lowercase())
                .filter(|s| !s.is_empty())
            else {
                continue;
            };
            let Some(name) = item
                .get("tier")
                .and_then(|t| t.get("name"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            else {
                continue;
            };
            out.insert(email, name.to_string());
        }
        out
    }

    pub fn parse_antigravity_samples(
        data: &[u8],
        tiers: &HashMap<String, String>,
    ) -> Vec<QuotaAccountInfo> {
        let Ok(Value::Array(list)) = serde_json::from_slice::<Value>(data) else {
            return Vec::new();
        };
        struct BucketSample {
            email_raw: String,
            bucket: String,
            sample_at_ms: f64,
            remaining_fraction: f64,
            reset_time_ms: Option<f64>,
        }
        let mut latest_by_key: HashMap<String, BucketSample> = HashMap::new();
        for entry in &list {
            let Some(raw_id) = entry.get("id").and_then(|v| v.as_str()) else {
                continue;
            };
            let Some((email_part, bucket_part)) = raw_id.split_once("::") else {
                continue;
            };
            let email = email_part.trim();
            let bucket = bucket_part.trim().to_lowercase();
            if email.is_empty() || bucket.is_empty() {
                continue;
            }
            let Some(checkpoints) = entry.get("checkpoints").and_then(|v| v.as_array()) else {
                continue;
            };
            // Pick checkpoint with maximum `atMs` among valid finite fractions (`BUG-012`),
            // preserving last-seen tie-break when timestamps match.
            let mut best_cp: Option<(f64, f64)> = None;
            for cp in checkpoints {
                let Some(frac) = json_f64(cp.get("fraction")) else {
                    continue;
                };
                let at_ms = json_f64(cp.get("atMs")).unwrap_or(0.0);
                match best_cp {
                    Some((prev_at, _)) if at_ms < prev_at => {}
                    _ => best_cp = Some((at_ms, frac)),
                }
            }
            let Some((cp_at_ms, frac)) = best_cp else {
                continue;
            };
            let last_at = json_f64(entry.get("lastAt")).unwrap_or(0.0).max(cp_at_ms);
            if !(last_at > 0.0) {
                continue;
            }
            let key = format!("{}::{}", email.to_lowercase(), bucket);
            if let Some(prev) = latest_by_key.get(&key) {
                if prev.sample_at_ms > last_at {
                    continue;
                }
            }
            latest_by_key.insert(
                key,
                BucketSample {
                    email_raw: email.to_string(),
                    bucket,
                    sample_at_ms: last_at,
                    remaining_fraction: frac.clamp(0.0, 1.0),
                    reset_time_ms: json_f64(entry.get("resetTimeMs")),
                },
            );
        }

        let mut grouped: HashMap<String, Vec<BucketSample>> = HashMap::new();
        for s in latest_by_key.into_values() {
            grouped.entry(s.email_raw.to_lowercase()).or_default().push(s);
        }

        fn bucket_rank(b: &str) -> u8 {
            match b {
                "gemini-5h" => 0,
                "gemini-weekly" => 1,
                "3p-5h" => 2,
                "3p-weekly" => 3,
                _ => 10,
            }
        }

        let mut out = Vec::with_capacity(grouped.len());
        for (email_lower, mut samples) in grouped {
            samples.sort_by(|a, b| {
                bucket_rank(&a.bucket)
                    .cmp(&bucket_rank(&b.bucket))
                    .then_with(|| a.bucket.cmp(&b.bucket))
            });
            let email_display = samples
                .first()
                .map(|s| s.email_raw.clone())
                .unwrap_or_else(|| email_lower.clone());
            let newest_ms = samples
                .iter()
                .map(|s| s.sample_at_ms)
                .fold(0.0_f64, f64::max);
            let windows: Vec<QuotaWindowInfo> = samples
                .into_iter()
                .map(|s| {
                    let (pool, label, dur) = antigravity_bucket_meta(&s.bucket);
                    let resets_at = s.reset_time_ms.map(|ms| ms / 1000.0);
                    QuotaWindowInfo::new(
                        format!("agy-live/{}#{}", email_lower, s.bucket),
                        label,
                        pool,
                        (1.0 - s.remaining_fraction) * 100.0,
                        None,
                        resets_at,
                        dur,
                    )
                })
                .collect();
            out.push(QuotaAccountInfo {
                id: format!("agy-live/{}", email_lower),
                provider: "antigravity".to_string(),
                name: "Antigravity".to_string(),
                user: email_display,
                plan: tiers.get(&email_lower).cloned(),
                updated_at: if newest_ms > 0.0 {
                    Some(newest_ms / 1000.0)
                } else {
                    None
                },
                windows,
                balance: None,
                source: "Antigravity 实时".to_string(),
                is_active_account: false,
                match_aliases: Vec::new(),
                bundle_ids: Vec::new(),
                process_names: Vec::new(),
                title_keywords: Vec::new(),
            });
        }
        out.sort_by(|a, b| compare_opt_ts_desc(a.updated_at, b.updated_at).then_with(|| a.id.cmp(&b.id)));
        out
    }

    pub fn parse_antigravity_accounts_snapshot(data: &[u8]) -> Vec<QuotaAccountInfo> {
        let Ok(Value::Object(obj)) = serde_json::from_slice::<Value>(data) else {
            return Vec::new();
        };
        let Some(Value::Array(list)) = obj.get("accounts") else {
            return Vec::new();
        };
        let mut out = Vec::new();
        for item in list {
            let Some(email) = item
                .get("email")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            else {
                continue;
            };
            let tier_name = item
                .get("tier")
                .and_then(|t| t.get("name"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string);
            let synced_ms = json_f64(item.get("syncedAtMs")).unwrap_or(0.0);
            let mut windows = Vec::new();
            if let Some(groups) = item.get("groups").and_then(|v| v.as_array()) {
                for g in groups {
                    let g_name = g.get("displayName").and_then(|v| v.as_str()).unwrap_or("");
                    let g_low = g_name.to_lowercase();
                    let pool = if g_low.contains("gemini") {
                        "Gemini".to_string()
                    } else if g_low.contains("claude") || g_low.contains("gpt") {
                        "Claude & GPT".to_string()
                    } else {
                        g_name.to_string()
                    };
                    if let Some(buckets) = g.get("buckets").and_then(|v| v.as_array()) {
                        for b in buckets {
                            let Some(w_name) = b
                                .get("window")
                                .and_then(|v| v.as_str())
                                .map(str::to_lowercase)
                            else {
                                continue;
                            };
                            let Some(frac) = json_f64(b.get("remainingFraction")) else {
                                continue;
                            };
                            let (label, dur) = match w_name.as_str() {
                                "5h" => ("5 小时".to_string(), Some(5.0 * 3600.0)),
                                "weekly" => ("7 天".to_string(), Some(7.0 * 86_400.0)),
                                _ => (QuotaParser::localized_period(&w_name), None),
                            };
                            let resets_at = b
                                .get("resetTime")
                                .and_then(|v| v.as_str())
                                .and_then(QuotaParser::parse_iso8601_timestamp);
                            windows.push(QuotaWindowInfo::new(
                                format!("agy-acct/{}#{}#{}", email.to_lowercase(), pool, w_name),
                                label,
                                if pool.is_empty() { None } else { Some(pool.clone()) },
                                (1.0 - frac.clamp(0.0, 1.0)) * 100.0,
                                None,
                                resets_at,
                                dur,
                            ));
                        }
                    }
                }
            }
            if !windows.is_empty() {
                out.push(QuotaAccountInfo {
                    id: format!("agy-acct/{}", email.to_lowercase()),
                    provider: "antigravity".to_string(),
                    name: "Antigravity".to_string(),
                    user: email.to_string(),
                    plan: tier_name,
                    updated_at: if synced_ms > 0.0 {
                        Some(synced_ms / 1000.0)
                    } else {
                        None
                    },
                    windows,
                    balance: None,
                    source: "Antigravity 本地".to_string(),
                    is_active_account: false,
                    match_aliases: Vec::new(),
                    bundle_ids: Vec::new(),
                    process_names: Vec::new(),
                    title_keywords: Vec::new(),
                });
            }
        }
        out
    }

    pub fn parse_claude_account_meta(data: &[u8]) -> (Option<String>, Option<String>) {
        let Ok(Value::Object(obj)) = serde_json::from_slice::<Value>(data) else {
            return (None, None);
        };
        let Some(oa) = obj.get("oauthAccount").and_then(|v| v.as_object()) else {
            return (None, None);
        };
        let email = json_str(oa.get("emailAddress"))
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string);
        let sub = json_str(oa.get("subscriptionType"))
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let billing = json_str(oa.get("billingType")).map(str::trim);
        let plan = if let Some(s) = sub {
            Some(s.to_string())
        } else if billing == Some("apple_subscription") {
            Some("订阅".to_string())
        } else {
            None
        };
        (email, plan)
    }

    pub fn parse_claude_usage_history(
        data: &[u8],
        email: Option<&str>,
        plan: Option<&str>,
    ) -> Option<QuotaAccountInfo> {
        let obj: Value = serde_json::from_slice(data).ok()?;
        let samples = obj.get("samples")?.as_array()?;
        // Pick sample with maximum finite timestamp `t > 0` (order-independent, `INV-039b`).
        let mut best: Option<(&Value, f64)> = None;
        for sample in samples {
            if let Some(t) = json_f64(sample.get("t")).filter(|&t| t > 0.0) {
                if sample.get("u").and_then(|v| v.as_object()).is_some()
                    && best.map_or(true, |(_, bt)| t >= bt)
                {
                    best = Some((sample, t));
                }
            }
        }
        let (last, t_ms) = best?;
        let u = last.get("u")?.as_object()?;
        let mut windows = Vec::new();
        if let Some(fh) = json_f64(u.get("fh")) {
            windows.push(QuotaWindowInfo::new(
                "claude-local#5h",
                "5 小时",
                None,
                fh,
                None,
                None,
                Some(5.0 * 3600.0),
            ));
        }
        if let Some(sd) = json_f64(u.get("sd")) {
            windows.push(QuotaWindowInfo::new(
                "claude-local#7d",
                "7 天",
                None,
                sd,
                None,
                None,
                Some(7.0 * 86_400.0),
            ));
        }
        if windows.is_empty() {
            return None;
        }
        let who = match email.filter(|s| !s.is_empty()) {
            Some(e) => e.to_string(),
            None => last
                .get("org")
                .and_then(|v| v.as_str())
                .map(|o| prefix_chars(o, 8).to_string())
                .unwrap_or_else(|| "local".to_string()),
        };
        Some(QuotaAccountInfo {
            id: format!("claude-local/{}", who.to_lowercase()),
            provider: "claude".to_string(),
            name: "Claude".to_string(),
            user: who,
            plan: plan.map(ToString::to_string),
            updated_at: Some(t_ms / 1000.0),
            windows,
            balance: None,
            source: "Claude 本地".to_string(),
            is_active_account: false,
            match_aliases: Vec::new(),
            bundle_ids: Vec::new(),
            process_names: Vec::new(),
            title_keywords: Vec::new(),
        })
    }

    pub fn parse_codex_session_rate_limits(
        tail_data: &[u8],
        fallback_updated_at: Option<f64>,
        user: &str,
    ) -> Option<QuotaAccountInfo> {
        let text = String::from_utf8_lossy(tail_data);
        for raw_line in text.lines().rev() {
            if memmem::find(raw_line.as_bytes(), b"rate_limits").is_none() {
                continue;
            }
            let Ok(obj) = serde_json::from_str::<Value>(raw_line) else {
                continue;
            };
            let Some(rl) = obj
                .get("payload")
                .and_then(|p| p.get("rate_limits"))
                .and_then(|r| r.as_object())
            else {
                continue;
            };
            let mut windows = Vec::new();
            for (slot, key) in [(0usize, "primary"), (1usize, "secondary")] {
                let Some(w) = rl.get(key).and_then(|v| v.as_object()) else {
                    continue;
                };
                let Some(used) = json_f64(w.get("used_percent")) else {
                    continue;
                };
                let mins = json_f64(w.get("window_minutes"))
                    .map(|m| m.max(0.0) as u64)
                    .unwrap_or(0);
                let label = if mins == 300 {
                    "5 小时".to_string()
                } else if mins == 10_080 {
                    "7 天".to_string()
                } else if mins >= 1440 && mins % 1440 == 0 {
                    format!("{} 天", mins / 1440)
                } else if mins >= 60 && mins % 60 == 0 {
                    format!("{} 小时", mins / 60)
                } else if slot == 0 {
                    "5 小时".to_string()
                } else {
                    "7 天".to_string()
                };
                let resets_at = json_f64(w.get("resets_at"));
                windows.push(QuotaWindowInfo::new(
                    format!("codex-local#{}", key),
                    label,
                    None,
                    used,
                    None,
                    resets_at,
                    if mins > 0 { Some((mins as f64) * 60.0) } else { None },
                ));
            }
            if windows.is_empty() {
                continue;
            }
            let ts = obj
                .get("timestamp")
                .and_then(|v| v.as_str())
                .and_then(QuotaParser::parse_iso8601_timestamp)
                .or(fallback_updated_at);
            let plan = json_str(rl.get("plan_type"))
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string);
            let user_id = if user.is_empty() {
                "active".to_string()
            } else {
                user.to_lowercase()
            };
            return Some(QuotaAccountInfo {
                id: format!("codex-local/{}", user_id),
                provider: "codex".to_string(),
                name: "Codex".to_string(),
                user: user.to_string(),
                plan,
                updated_at: ts,
                windows,
                balance: None,
                source: "Codex 本地".to_string(),
                is_active_account: false,
                match_aliases: Vec::new(),
                bundle_ids: Vec::new(),
                process_names: Vec::new(),
                title_keywords: Vec::new(),
            });
        }
        None
    }
}

/// Normalized output of [`parse_universal_quota_json`].
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UniversalQuotaBundle {
    pub accounts: Vec<QuotaAccountInfo>,
    pub speeds: Vec<TokenSpeedSample>,
}

/// Free-function alias for [`QuotaMatcher::match_entity_to_quota`].
#[inline]
pub fn match_entity_to_quota<'a>(
    query: &QuotaEntityQuery<'_>,
    accounts: &'a [QuotaAccountInfo],
) -> Vec<&'a QuotaAccountInfo> {
    QuotaMatcher::match_entity_to_quota(query, accounts)
}

/// Free-function alias for [`LocalQuotaParser::parse_universal_quota_json`].
#[inline]
pub fn parse_universal_quota_json(
    data: &[u8],
    fallback_updated_at: Option<f64>,
    file_name: &str,
) -> UniversalQuotaBundle {
    LocalQuotaParser::parse_universal_quota_json(data, fallback_updated_at, file_name)
}

fn json_f64_fuzzy(v: Option<&Value>) -> Option<f64> {
    let val = v?;
    if let Some(n) = val.as_f64() {
        return if n.is_finite() { Some(n) } else { None };
    }
    if let Some(s) = val.as_str() {
        let trimmed = s.trim().trim_end_matches('%').trim();
        if let Ok(n) = trimmed.parse::<f64>() {
            if n.is_finite() {
                return Some(n);
            }
        }
    }
    None
}

fn first_f64<'a>(obj: &'a serde_json::Map<String, Value>, keys: &[&str]) -> Option<f64> {
    for &k in keys {
        if let Some(v) = json_f64_fuzzy(obj.get(k)) {
            return Some(v);
        }
    }
    None
}

fn has_any_key(obj: &serde_json::Map<String, Value>, keys: &[&str]) -> bool {
    keys.iter().any(|&k| obj.contains_key(k))
}

fn first_str<'a>(obj: &'a serde_json::Map<String, Value>, keys: &[&str]) -> Option<&'a str> {
    for &k in keys {
        if let Some(s) = json_str(obj.get(k)).map(str::trim).filter(|s| !s.is_empty()) {
            return Some(s);
        }
    }
    None
}

fn json_string_list(obj: &serde_json::Map<String, Value>, keys: &[&str]) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    let mut push = |raw: &str| {
        let t = raw.trim();
        if t.is_empty() {
            return;
        }
        let low = t.to_lowercase();
        if seen.insert(low) {
            out.push(t.to_string());
        }
    };
    for &k in keys {
        match obj.get(k) {
            Some(Value::String(s)) => push(s),
            Some(Value::Array(arr)) => {
                for item in arr {
                    if let Some(s) = item.as_str() {
                        push(s);
                    }
                }
            }
            _ => {}
        }
    }
    out
}

fn merge_string_lists(dst: &mut Vec<String>, src: &[String]) {
    if src.is_empty() {
        return;
    }
    let mut seen: HashSet<String> = dst.iter().map(|s| s.to_lowercase()).collect();
    for item in src {
        let t = item.trim();
        if !t.is_empty() && seen.insert(t.to_lowercase()) {
            dst.push(t.to_string());
        }
    }
}

fn fmt_compact_metric(v: f64) -> String {
    if (v - v.round()).abs() < 1e-6 {
        format!("{}", v.round() as i64)
    } else {
        format!("{:.1}", v)
    }
}

fn parse_universal_window(
    w: &serde_json::Map<String, Value>,
    default_id: String,
    default_label: &str,
) -> Option<QuotaWindowInfo> {
    const LIMIT_KEYS: &[&str] = &[
        "limit",
        "total",
        "max",
        "quota",
        "budget",
        "cap",
        "capacity",
        "allowance",
    ];
    const CREDITS_LIMIT_KEYS: &[&str] = &[
        "credits_limit",
        "creditsLimit",
        "credits_total",
        "creditsTotal",
        "credit_limit",
        "creditLimit",
    ];
    const TOKENS_LIMIT_KEYS: &[&str] = &[
        "tokens_limit",
        "tokensLimit",
        "tokens_total",
        "tokensTotal",
    ];
    const REQ_LIMIT_KEYS: &[&str] = &[
        "requests_limit",
        "requestsLimit",
        "requests_total",
        "requestsTotal",
    ];

    // Pre-clamp numerator into `[0, den]` before dividing so extreme finite inputs like
    // `(1e308, 1e-308)` never overflow to `+Inf` (`INV-039a`).
    let used_pct_from_ratio = |num: f64, den: f64, invert: bool| -> Option<f64> {
        if !num.is_finite() || !den.is_finite() || den <= 0.0 {
            return None;
        }
        let clamped = num.clamp(0.0, den);
        let ratio = if clamped <= 0.0 {
            0.0
        } else if clamped >= den {
            1.0
        } else {
            (clamped / den).clamp(0.0, 1.0)
        };
        let pct = (ratio * 100.0).clamp(0.0, 100.0);
        if !pct.is_finite() {
            return None;
        }
        Some(if invert {
            (100.0 - pct).clamp(0.0, 100.0)
        } else {
            pct
        })
    };

    let mut used_pct: Option<f64> = None;
    let mut auto_display: Option<String> = None;

    // 1) Explicit ratio pairs: credits_used/credits_limit, tokens_used/tokens_limit, requests_used/requests_limit
    if used_pct.is_none() {
        if let (Some(u), Some(l)) = (
            first_f64(w, &["credits_used", "creditsUsed", "credit_used", "creditUsed"]),
            first_f64(w, CREDITS_LIMIT_KEYS),
        ) {
            if let Some(p) = used_pct_from_ratio(u, l, false) {
                used_pct = Some(p);
                auto_display = Some(format!("{} / {}", fmt_compact_metric(u), fmt_compact_metric(l)));
            }
        }
    }
    if used_pct.is_none() {
        if let (Some(r), Some(l)) = (
            first_f64(w, &["credits_remaining", "creditsRemaining", "credit_remaining", "creditRemaining"]),
            first_f64(w, CREDITS_LIMIT_KEYS),
        ) {
            if let Some(p) = used_pct_from_ratio(r, l, true) {
                used_pct = Some(p);
                auto_display = Some(format!("{} / {}", fmt_compact_metric(r), fmt_compact_metric(l)));
            }
        }
    }
    if used_pct.is_none() {
        if let (Some(u), Some(l)) = (
            first_f64(w, &["tokens_used", "tokensUsed"]),
            first_f64(w, TOKENS_LIMIT_KEYS),
        ) {
            if let Some(p) = used_pct_from_ratio(u, l, false) {
                used_pct = Some(p);
                auto_display = Some(format!("{} / {}", fmt_compact_metric(u), fmt_compact_metric(l)));
            }
        }
    }
    if used_pct.is_none() {
        if let (Some(r), Some(l)) = (
            first_f64(w, &["tokens_remaining", "tokensRemaining"]),
            first_f64(w, TOKENS_LIMIT_KEYS),
        ) {
            if let Some(p) = used_pct_from_ratio(r, l, true) {
                used_pct = Some(p);
                auto_display = Some(format!("{} / {}", fmt_compact_metric(r), fmt_compact_metric(l)));
            }
        }
    }
    if used_pct.is_none() {
        if let (Some(u), Some(l)) = (
            first_f64(w, &["requests_used", "requestsUsed"]),
            first_f64(w, REQ_LIMIT_KEYS),
        ) {
            if let Some(p) = used_pct_from_ratio(u, l, false) {
                used_pct = Some(p);
                auto_display = Some(format!("{} / {}", fmt_compact_metric(u), fmt_compact_metric(l)));
            }
        }
    }

    // 2) Generic `used / limit` or `remaining / total` pairs
    let has_limit_field = has_any_key(w, LIMIT_KEYS)
        || has_any_key(w, CREDITS_LIMIT_KEYS)
        || has_any_key(w, TOKENS_LIMIT_KEYS)
        || has_any_key(w, REQ_LIMIT_KEYS);

    if used_pct.is_none() {
        if let (Some(u), Some(l)) = (
            first_f64(w, &["used", "usage", "consumed", "spent", "current", "count"]),
            first_f64(w, LIMIT_KEYS),
        ) {
            if let Some(p) = used_pct_from_ratio(u, l, false) {
                used_pct = Some(p);
                auto_display = Some(format!("{} / {}", fmt_compact_metric(u), fmt_compact_metric(l)));
            }
        }
    }
    if used_pct.is_none() {
        if let (Some(r), Some(t)) = (
            first_f64(w, &["remaining", "left", "available"]),
            first_f64(w, LIMIT_KEYS),
        ) {
            if let Some(p) = used_pct_from_ratio(r, t, true) {
                used_pct = Some(p);
                auto_display = Some(format!("{} / {}", fmt_compact_metric(r), fmt_compact_metric(t)));
            }
        }
    }

    // 3) Complementary `(used, remaining)` pair without explicit total
    if used_pct.is_none() && !has_limit_field {
        if let (Some(u), Some(r)) = (
            first_f64(w, &["used", "credits_used", "creditsUsed"]),
            first_f64(w, &["remaining", "left", "credits_remaining", "creditsRemaining"]),
        ) {
            if u >= 0.0 && r >= 0.0 && (u + r) > 0.0 && (u + r).is_finite() {
                used_pct = used_pct_from_ratio(u, u + r, false);
            }
        }
    }

    // 4) Explicit percentage fields (`usedPercent` / `remainingPercent` etc.)
    if used_pct.is_none() {
        if let Some(u) = first_f64(
            w,
            &[
                "usedPercent",
                "used_percent",
                "percentUsed",
                "percent_used",
                "usagePercent",
                "usage_percent",
                "usedPct",
                "used_pct",
                "utilization",
            ],
        ) {
            used_pct = Some(u.clamp(0.0, 100.0));
        } else if let Some(rem) = first_f64(
            w,
            &[
                "remainingPercent",
                "remaining_percent",
                "percentRemaining",
                "percent_remaining",
                "leftPercent",
                "left_percent",
                "remainingPct",
                "remaining_pct",
            ],
        ) {
            used_pct = Some((100.0 - rem.clamp(0.0, 100.0)).clamp(0.0, 100.0));
        } else if let Some(ratio) = first_f64(w, &["usedRatio", "used_ratio", "usedFraction", "used_fraction"]) {
            used_pct = Some((ratio.clamp(0.0, 1.0) * 100.0).clamp(0.0, 100.0));
        } else if let Some(ratio) = first_f64(
            w,
            &[
                "remainingRatio",
                "remaining_ratio",
                "remainingFraction",
                "remaining_fraction",
            ],
        ) {
            used_pct = Some(((1.0 - ratio.clamp(0.0, 1.0)) * 100.0).clamp(0.0, 100.0));
        } else if !has_limit_field {
            // Standalone `used` or `remaining` percentage shorthand (only when no denominator key is present).
            if let Some(u) = json_f64_fuzzy(w.get("used")) {
                used_pct = Some(u.clamp(0.0, 100.0));
            } else if let Some(rem) = json_f64_fuzzy(w.get("remaining")) {
                used_pct = Some((100.0 - rem.clamp(0.0, 100.0)).clamp(0.0, 100.0));
            }
        }
    }

    let final_used = used_pct
        .filter(|x| x.is_finite())
        .map(|x| ((x.clamp(0.0, 100.0) * 10_000.0).round() / 10_000.0).clamp(0.0, 100.0))?;

    let id = first_str(w, &["id"])
        .map(ToString::to_string)
        .unwrap_or(default_id);
    let raw_label = first_str(w, &["label", "name", "window", "period"]).unwrap_or(default_label);
    let label = normalize_drop_window_label(raw_label);
    let pool = first_str(w, &["pool", "family", "group", "tier"]).map(ToString::to_string);
    let display = first_str(w, &["display", "summary", "text"])
        .map(ToString::to_string)
        .or(auto_display);
    let resets_at = parse_drop_timestamp(
        w.get("resetsAt")
            .or_else(|| w.get("resets_at"))
            .or_else(|| w.get("resetAt"))
            .or_else(|| w.get("reset_at"))
            .or_else(|| w.get("resetTime"))
            .or_else(|| w.get("reset_time"))
            .or_else(|| w.get("resetTimeMs"))
            .or_else(|| w.get("reset_time_ms")),
    );
    let dur_sec = first_f64(
        w,
        &[
            "windowDurationSeconds",
            "window_duration_seconds",
            "windowSeconds",
            "window_seconds",
        ],
    )
    .filter(|&s| s > 0.0)
    .or_else(|| {
        first_f64(w, &["windowMinutes", "window_minutes"])
            .filter(|&m| m > 0.0)
            .map(|m| m * 60.0)
    })
    .or_else(|| {
        first_f64(w, &["windowHours", "window_hours"])
            .filter(|&h| h > 0.0)
            .map(|h| h * 3600.0)
    });

    Some(QuotaWindowInfo::new(
        id,
        label,
        pool,
        final_used,
        display,
        resets_at,
        dur_sec,
    ))
}

fn parse_universal_speed(
    obj: &serde_json::Map<String, Value>,
    fallback_provider: &str,
    fallback_ts: f64,
) -> Option<TokenSpeedSample> {
    let provider = first_str(obj, &["provider", "service", "tool"])
        .map(str::to_lowercase)
        .unwrap_or_else(|| fallback_provider.to_string());
    if provider.is_empty() {
        return None;
    }

    let direct_tps = first_f64(
        obj,
        &[
            "tokensPerSecond",
            "tokens_per_second",
            "tokPerSec",
            "tok_per_sec",
            "tok_s",
            "tokS",
            "tps",
            "outputTps",
            "output_tps",
            "speed",
        ],
    );
    let nested_tps = obj
        .get("speed")
        .or_else(|| obj.get("metrics"))
        .or_else(|| obj.get("performance"))
        .and_then(|v| v.as_object())
        .and_then(|sub| {
            first_f64(
                sub,
                &[
                    "tokensPerSecond",
                    "tokens_per_second",
                    "tokPerSec",
                    "tok_per_sec",
                    "tok_s",
                    "tps",
                ],
            )
        });
    let tps = direct_tps.or(nested_tps)?;
    if !tps.is_finite() || tps <= 0.0 || tps > 50_000.0 {
        return None;
    }
    let tps = ((tps * 1000.0).round() / 1000.0).clamp(0.001, 50_000.0);
    let out_toks = json_usize(
        obj.get("lastOutputTokens")
            .or_else(|| obj.get("last_output_tokens"))
            .or_else(|| obj.get("outputTokens"))
            .or_else(|| obj.get("output_tokens")),
    )
    .unwrap_or(0);
    let dur_sec = first_f64(
        obj,
        &[
            "durationSeconds",
            "duration_seconds",
            "duration",
            "elapsedSeconds",
            "elapsed_seconds",
        ],
    )
    .map(|d| d.max(0.0))
    .unwrap_or(0.0);
    let sampled_at = if obj.get("sampledAt").and_then(|v| v.as_f64()) == Some(0.0) {
        0.0
    } else {
        parse_drop_timestamp(
            obj.get("sampledAt")
                .or_else(|| obj.get("sampled_at"))
                .or_else(|| obj.get("updatedAt"))
                .or_else(|| obj.get("updated_at")),
        )
        .filter(|t| t.is_finite())
        .unwrap_or(if fallback_ts.is_finite() { fallback_ts } else { 0.0 })
    };
    let model = first_str(obj, &["model", "modelName", "model_name"]).map(ToString::to_string);

    Some(TokenSpeedSample {
        provider,
        tokens_per_second: tps,
        last_output_tokens: out_toks,
        duration_seconds: dur_sec,
        sampled_at,
        model,
    })
}

fn looks_like_single_account_entry(dict: &serde_json::Map<String, Value>) -> bool {
    const MARKERS: &[&str] = &[
        "provider",
        "windows",
        "limits",
        "buckets",
        "rate_limits",
        "rateLimits",
        "used",
        "limit",
        "remaining",
        "total",
        "usedPercent",
        "used_percent",
        "remainingPercent",
        "remaining_percent",
        "credits_used",
        "creditsUsed",
        "credits_limit",
        "creditsLimit",
        "balance",
        "tokensPerSecond",
        "tokens_per_second",
        "tok_s",
        "tps",
        "matchAliases",
        "match_aliases",
        "bundleIds",
        "bundle_ids",
        "processNames",
        "process_names",
    ];
    MARKERS.iter().any(|&k| dict.contains_key(k))
}

fn format_numeric_balance(val: f64, currency: Option<&str>) -> Option<String> {
    if !val.is_finite() {
        return None;
    }
    let sym = match currency.map(|c| c.trim().to_uppercase()).as_deref() {
        Some("USD") | Some("$") => "$",
        Some("CNY") | Some("RMB") | Some("¥") => "¥",
        Some("EUR") | Some("€") => "€",
        Some("GBP") | Some("£") => "£",
        _ => "",
    };
    if sym.is_empty() {
        Some(format!("{:.2}", val))
    } else {
        Some(format!("{}{:.2}", sym, val))
    }
}

impl LocalQuotaParser {
    /// Universal zero-config fuzzy JSON normalizer (`INV-039`) accepting arbitrary third-party
    /// and user-authored `quotas.d/*.json` schemas (`used/limit`, `remaining/total`,
    /// `usedPercent`, `remainingPercent`, `credits_used/credits_limit`, `windows[]`,
    /// `rate_limits`, `tok_s`/`tps`/`tokensPerSecond`, `matchAliases`/`bundleIds`/`processNames`/`titleKeywords`).
    ///
    /// Guarantees strict `[0, 100]` complementarity, zero-division/NaN/Inf immunity, finite
    /// speed `> 0`, and idempotent re-parsing of serialized [`UniversalQuotaBundle`] output.
    pub fn parse_universal_quota_json(
        data: &[u8],
        fallback_updated_at: Option<f64>,
        file_name: &str,
    ) -> UniversalQuotaBundle {
        let Ok(root) = serde_json::from_slice::<Value>(data) else {
            return UniversalQuotaBundle::default();
        };

        let file_stem = Path::new(file_name)
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .trim()
            .to_lowercase();

        let safe_fallback_ts = fallback_updated_at.and_then(normalize_epoch_seconds);

        let mut out_accounts = Vec::new();
        let mut out_speeds = Vec::new();

        // Collect `(implicit_provider_override, &Map)` entries deterministically.
        let mut entries: Vec<(Option<String>, &serde_json::Map<String, Value>)> = Vec::new();

        match &root {
            Value::Array(arr) => {
                for item in arr {
                    if let Some(obj) = item.as_object() {
                        entries.push((None, obj));
                    }
                }
            }
            Value::Object(dict) => {
                if let Some(Value::Array(sp_arr)) = dict.get("speeds") {
                    for sp_val in sp_arr {
                        if let Some(sp_obj) = sp_val.as_object() {
                            if let Some(s) = parse_universal_speed(
                                sp_obj,
                                &file_stem,
                                safe_fallback_ts.unwrap_or(0.0),
                            ) {
                                out_speeds.push(s);
                            }
                        }
                    }
                }
                let mut found_container = false;
                for container_key in ["accounts", "providers", "quotas", "items", "entries", "services", "tools"] {
                    if let Some(Value::Array(nested)) = dict.get(container_key) {
                        found_container = true;
                        for item in nested {
                            if let Some(obj) = item.as_object() {
                                entries.push((None, obj));
                            }
                        }
                        break;
                    }
                }
                if !found_container {
                    if let Some(data_val) = dict.get("data") {
                        if let Some(arr) = data_val.as_array() {
                            found_container = true;
                            for item in arr {
                                if let Some(obj) = item.as_object() {
                                    entries.push((None, obj));
                                }
                            }
                        } else if let Some(obj) = data_val.as_object() {
                            found_container = true;
                            entries.push((None, obj));
                        }
                    }
                }
                if !found_container {
                    if !looks_like_single_account_entry(dict)
                        && !dict.is_empty()
                        && dict.values().all(|val| val.is_object())
                    {
                        // Provider-keyed dictionary: `{ "cursor": {...}, "windsurf": {...} }`
                        let mut keys: Vec<&String> = dict.keys().collect();
                        keys.sort();
                        for k in keys {
                            if k == "speeds" {
                                continue;
                            }
                            if let Some(obj) = dict.get(k).and_then(|x| x.as_object()) {
                                entries.push((Some(k.trim().to_lowercase()), obj));
                            }
                        }
                    } else if !dict.contains_key("speeds") || looks_like_single_account_entry(dict) {
                        entries.push((None, dict));
                    }
                }
            }
            _ => {}
        }

        for (idx, (implicit_prov, entry)) in entries.into_iter().enumerate() {
            let provider = first_str(entry, &["provider", "service", "tool", "vendor"])
                .map(str::to_lowercase)
                .or(implicit_prov.filter(|s| !s.is_empty()))
                .unwrap_or_else(|| file_stem.clone());
            if provider.is_empty() {
                continue;
            }
            let name = first_str(entry, &["name", "displayName", "display_name", "title"])
                .map(ToString::to_string)
                .unwrap_or_else(|| provider.clone());
            let user = first_str(entry, &["user", "email", "account", "username"])
                .unwrap_or("")
                .to_string();
            let plan = first_str(entry, &["plan", "tier", "subscription"]).map(ToString::to_string);
            let source = first_str(entry, &["source"])
                .filter(|s| !s.eq_ignore_ascii_case("Magpie"))
                .map(ToString::to_string)
                .unwrap_or_else(|| "自定义本地".to_string());
            let is_active = entry
                .get("isActiveAccount")
                .or_else(|| entry.get("is_active_account"))
                .or_else(|| entry.get("isActive"))
                .or_else(|| entry.get("active"))
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            let updated_at = parse_drop_timestamp(
                entry
                    .get("updatedAt")
                    .or_else(|| entry.get("updated_at"))
                    .or_else(|| entry.get("timestamp"))
                    .or_else(|| entry.get("at")),
            )
            .or(safe_fallback_ts);

            let currency = first_str(entry, &["currency", "unit"]);
            let balance = first_str(entry, &["balance", "balanceText", "balance_text"])
                .map(ToString::to_string)
                .or_else(|| {
                    first_f64(entry, &["balance", "credits_balance", "creditsBalance"])
                        .and_then(|v| format_numeric_balance(v, currency))
                });

            let match_aliases = json_string_list(
                entry,
                &["matchAliases", "match_aliases", "aliases", "alias"],
            );
            let bundle_ids = json_string_list(
                entry,
                &["bundleIds", "bundle_ids", "bundleId", "bundle_id"],
            );
            let process_names = json_string_list(
                entry,
                &[
                    "processNames",
                    "process_names",
                    "processName",
                    "process_name",
                    "executables",
                    "executable",
                    "exe",
                ],
            );
            let title_keywords = json_string_list(
                entry,
                &[
                    "titleKeywords",
                    "title_keywords",
                    "windowTitles",
                    "window_titles",
                ],
            );

            let mut windows = Vec::new();

            // 1) Array window containers (`windows`, `limits`, `buckets`, `quotas`)
            for arr_key in ["windows", "limits", "buckets", "quotas"] {
                if let Some(Value::Array(raw_wins)) = entry.get(arr_key) {
                    for (w_idx, w_val) in raw_wins.iter().enumerate() {
                        if let Some(w_obj) = w_val.as_object() {
                            if let Some(parsed) = parse_universal_window(
                                w_obj,
                                format!("custom-drop/{}/{}#{}", provider, idx, windows.len() + w_idx),
                                "额度",
                            ) {
                                windows.push(parsed);
                            }
                        }
                    }
                    if !windows.is_empty() {
                        break;
                    }
                }
            }

            // 2) `rate_limits` / `rateLimits` (supports both Array and Object map `{ primary: {...}, secondary: {...} }`)
            if windows.is_empty() {
                if let Some(rl_val) = entry.get("rate_limits").or_else(|| entry.get("rateLimits")) {
                    match rl_val {
                        Value::Array(arr) => {
                            for (w_idx, item) in arr.iter().enumerate() {
                                if let Some(w_obj) = item.as_object() {
                                    if let Some(parsed) = parse_universal_window(
                                        w_obj,
                                        format!("custom-drop/{}/{}#rl{}", provider, idx, w_idx),
                                        "额度",
                                    ) {
                                        windows.push(parsed);
                                    }
                                }
                            }
                        }
                        Value::Object(map) => {
                            let mut keys: Vec<&String> = map.keys().collect();
                            keys.sort();
                            for (w_idx, k) in keys.into_iter().enumerate() {
                                if let Some(w_obj) = map.get(k).and_then(|v| v.as_object()) {
                                    let default_lbl = match k.as_str() {
                                        "primary" => "5 小时",
                                        "secondary" => "7 天",
                                        other => other,
                                    };
                                    if let Some(parsed) = parse_universal_window(
                                        w_obj,
                                        format!("custom-drop/{}/{}#{}", provider, idx, w_idx),
                                        default_lbl,
                                    ) {
                                        windows.push(parsed);
                                    }
                                }
                            }
                        }
                        _ => {}
                    }
                }
            }

            // 3) Nested single usage/quota/credits object
            if windows.is_empty() {
                for nested_key in ["quota", "usage", "credits"] {
                    if let Some(sub) = entry.get(nested_key).and_then(|v| v.as_object()) {
                        if let Some(parsed) = parse_universal_window(
                            sub,
                            format!("custom-drop/{}/{}#0", provider, idx),
                            "额度",
                        ) {
                            windows.push(parsed);
                            break;
                        }
                    }
                }
            }

            // 4) Shorthand top-level metrics on `entry` itself
            if windows.is_empty() {
                if let Some(shorthand) = parse_universal_window(
                    entry,
                    format!("custom-drop/{}/{}#0", provider, idx),
                    "额度",
                ) {
                    windows.push(shorthand);
                }
            }

            if !windows.is_empty() || balance.is_some() {
                let user_slug = if user.is_empty() {
                    file_stem.clone()
                } else {
                    user.to_lowercase()
                };
                let id = first_str(entry, &["id"])
                    .map(ToString::to_string)
                    .unwrap_or_else(|| format!("custom-drop/{}/{}#{}", provider, user_slug, idx));
                out_accounts.push(QuotaAccountInfo {
                    id,
                    provider: provider.clone(),
                    name,
                    user,
                    plan,
                    updated_at,
                    windows,
                    balance,
                    source,
                    is_active_account: is_active,
                    match_aliases,
                    bundle_ids,
                    process_names,
                    title_keywords,
                });
            }

            if let Some(sp) = parse_universal_speed(entry, &provider, updated_at.unwrap_or(0.0)) {
                out_speeds.push(sp);
            }
        }

        UniversalQuotaBundle {
            accounts: out_accounts,
            speeds: out_speeds,
        }
    }

    pub fn parse_custom_quota_drop_file(
        data: &[u8],
        fallback_updated_at: Option<f64>,
        file_name: &str,
    ) -> (Vec<QuotaAccountInfo>, Vec<TokenSpeedSample>) {
        let bundle = Self::parse_universal_quota_json(data, fallback_updated_at, file_name);
        (bundle.accounts, bundle.speeds)
    }

    /// Scans a `quotas.d` directory safely (non-hidden `*.json`, skips `*.json.example`, `<= 512 KB`).
    pub fn scan_quotas_drop_dir(dir: &Path) -> (Vec<QuotaAccountInfo>, Vec<TokenSpeedSample>) {
        let Ok(entries) = std::fs::read_dir(dir) else {
            return (Vec::new(), Vec::new());
        };
        let mut paths: Vec<(String, std::path::PathBuf, u64, Option<f64>)> = Vec::new();
        for ent in entries.flatten() {
            let path = ent.path();
            let Some(fname) = path.file_name().and_then(|s| s.to_str()) else {
                continue;
            };
            if fname.starts_with('.') || !fname.ends_with(".json") {
                continue;
            }
            let Ok(meta) = ent.metadata() else { continue };
            if !meta.is_file() || meta.len() == 0 || meta.len() > MAX_QUOTA_DROP_FILE_BYTES {
                continue;
            }
            let mtime = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|d| d.as_secs_f64());
            paths.push((fname.to_string(), path, meta.len(), mtime));
        }
        // Deterministic filename order across OS filesystems.
        paths.sort_by(|a, b| a.0.cmp(&b.0));

        let mut all_accounts = Vec::new();
        let mut all_speeds = Vec::new();
        for (fname, path, _len, mtime) in paths {
            let Ok(bytes) = std::fs::read(&path) else {
                continue;
            };
            let bundle = Self::parse_universal_quota_json(&bytes, mtime, &fname);
            all_accounts.extend(bundle.accounts);
            all_speeds.extend(bundle.speeds);
        }
        (all_accounts, all_speeds)
    }
}

fn antigravity_bucket_meta(bucket: &str) -> (Option<String>, String, Option<f64>) {
    match bucket {
        "gemini-5h" => (Some("Gemini".to_string()), "5 小时".to_string(), Some(5.0 * 3600.0)),
        "gemini-weekly" => (Some("Gemini".to_string()), "7 天".to_string(), Some(7.0 * 86_400.0)),
        "3p-5h" => (Some("Claude & GPT".to_string()), "5 小时".to_string(), Some(5.0 * 3600.0)),
        "3p-weekly" => (Some("Claude & GPT".to_string()), "7 天".to_string(), Some(7.0 * 86_400.0)),
        _ => {
            if let Some((p, w)) = bucket.split_once('-') {
                let pool = if p == "3p" {
                    "Claude & GPT".to_string()
                } else {
                    capitalize_first(p)
                };
                let (label, dur) = match w {
                    "5h" => ("5 小时".to_string(), Some(5.0 * 3600.0)),
                    "weekly" => ("7 天".to_string(), Some(7.0 * 86_400.0)),
                    _ => (QuotaParser::localized_period(w), None),
                };
                (Some(pool), label, dur)
            } else {
                (None, QuotaParser::localized_period(bucket), None)
            }
        }
    }
}

fn capitalize_first(s: &str) -> String {
    let mut chars = s.chars();
    match chars.next() {
        None => String::new(),
        Some(c) => c.to_uppercase().collect::<String>() + chars.as_str(),
    }
}

fn normalize_epoch_seconds(raw: f64) -> Option<f64> {
    if !raw.is_finite() || raw <= 0.0 || raw > 1e19 {
        return None;
    }
    let mut num = raw;
    for _ in 0..3 {
        if num <= 10_000_000_000.0 {
            break;
        }
        num /= 1000.0;
    }
    if num.is_finite() && num > 0.0 && num <= 10_000_000_000.0 {
        // Canonical millisecond precision guarantees exact JSON decimal round-trip idempotence (`INV-039`).
        Some((num * 1000.0).round() / 1000.0)
    } else {
        None
    }
}

fn parse_drop_timestamp(v: Option<&Value>) -> Option<f64> {
    let val = v?;
    if let Some(s) = val.as_str() {
        return QuotaParser::parse_iso8601_timestamp(s).and_then(normalize_epoch_seconds);
    }
    if let Some(num) = json_f64(Some(val)) {
        return normalize_epoch_seconds(num);
    }
    None
}

fn normalize_drop_window_label(raw: &str) -> String {
    let trimmed = raw.trim();
    let lower = trimmed.to_ascii_lowercase();
    if let Some((digits, unit)) = split_leading_digits_and_unit(&lower) {
        if unit == "h" {
            return format!("{} 小时", digits);
        }
        if unit == "d" {
            return format!("{} 天", digits);
        }
    }
    QuotaParser::localized_period(trimmed)
}

pub struct QuotaMerger;

impl QuotaMerger {
    pub fn merge(
        direct: &[QuotaAccountInfo],
        magpie: &[QuotaAccountInfo],
        active_users_by_provider: &HashMap<String, String>,
    ) -> Vec<QuotaAccountInfo> {
        let magpie_codex_users: HashSet<&str> = magpie
            .iter()
            .filter(|a| a.provider == "codex" && !a.user.is_empty())
            .map(|a| a.user.as_str())
            .collect();
        let sole_codex_user = if magpie_codex_users.len() == 1 {
            magpie_codex_users.into_iter().next()
        } else {
            None
        };

        let normalized_direct: Vec<QuotaAccountInfo> = direct
            .iter()
            .map(|acc| {
                if acc.provider == "codex" && acc.user.is_empty() {
                    if let Some(u) = sole_codex_user {
                        let mut cloned = acc.clone();
                        cloned.id = format!("codex-local/{}", u.to_lowercase());
                        cloned.user = u.to_string();
                        return cloned;
                    }
                }
                acc.clone()
            })
            .collect();

        let mut best_by_key: HashMap<String, QuotaAccountInfo> = HashMap::new();
        let mut plan_by_key: HashMap<String, String> = HashMap::new();
        let mut balance_by_key: HashMap<String, String> = HashMap::new();
        let mut aliases_by_key: HashMap<String, Vec<String>> = HashMap::new();
        let mut bundles_by_key: HashMap<String, Vec<String>> = HashMap::new();
        let mut procs_by_key: HashMap<String, Vec<String>> = HashMap::new();
        let mut titles_by_key: HashMap<String, Vec<String>> = HashMap::new();

        for acc in magpie.iter().chain(normalized_direct.iter()) {
            let user_key = acc.user.trim().to_lowercase();
            let key = if user_key.is_empty() {
                format!("{}|{}", acc.provider.to_lowercase(), acc.id)
            } else {
                format!("{}|{}", acc.provider.to_lowercase(), user_key)
            };

            if !acc.match_aliases.is_empty() {
                merge_string_lists(aliases_by_key.entry(key.clone()).or_default(), &acc.match_aliases);
            }
            if !acc.bundle_ids.is_empty() {
                merge_string_lists(bundles_by_key.entry(key.clone()).or_default(), &acc.bundle_ids);
            }
            if !acc.process_names.is_empty() {
                merge_string_lists(procs_by_key.entry(key.clone()).or_default(), &acc.process_names);
            }
            if !acc.title_keywords.is_empty() {
                merge_string_lists(titles_by_key.entry(key.clone()).or_default(), &acc.title_keywords);
            }

            if let Some(p) = acc.plan.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                match plan_by_key.get(&key) {
                    Some(existing) if existing == "订阅" && p != "订阅" => {
                        plan_by_key.insert(key.clone(), p.to_string());
                    }
                    None => {
                        plan_by_key.insert(key.clone(), p.to_string());
                    }
                    _ => {}
                }
            }
            if let Some(b) = acc.balance.as_deref().filter(|s| !s.is_empty()) {
                balance_by_key.entry(key.clone()).or_insert_with(|| b.to_string());
            }

            let replace = match best_by_key.get(&key) {
                Some(prev) => {
                    let prev_date = prev.updated_at.filter(|x| x.is_finite()).unwrap_or(f64::NEG_INFINITY);
                    let cur_date = acc.updated_at.filter(|x| x.is_finite()).unwrap_or(f64::NEG_INFINITY);
                    let cur_is_direct = acc.source != "Magpie";
                    let prev_is_direct = prev.source != "Magpie";
                    cur_date > prev_date || (cur_date == prev_date && cur_is_direct && !prev_is_direct)
                }
                None => true,
            };
            if replace {
                best_by_key.insert(key, acc.clone());
            }
        }

        let mut active_pairs: Vec<(&String, &String)> = active_users_by_provider.iter().collect();
        active_pairs.sort_by(|a, b| a.0.cmp(b.0));
        let mut active_lower: HashMap<String, String> = HashMap::with_capacity(active_pairs.len());
        for (k, v) in active_pairs {
            active_lower.insert(k.to_lowercase(), v.trim().to_lowercase());
        }

        let mut out: Vec<QuotaAccountInfo> = best_by_key
            .into_iter()
            .map(|(key, mut acc)| {
                let chosen_plan = match acc.plan.as_deref() {
                    Some(p) if !p.is_empty() && p != "订阅" => Some(p.to_string()),
                    _ => plan_by_key.get(&key).cloned().or(acc.plan.clone()),
                };
                let chosen_balance = if acc.balance.as_deref().map(|b| !b.is_empty()).unwrap_or(false) {
                    acc.balance.clone()
                } else {
                    balance_by_key.get(&key).cloned()
                };
                let is_active = match active_lower
                    .get(&acc.provider.to_lowercase())
                    .filter(|s| !s.is_empty())
                {
                    Some(active_user) => acc.user.trim().to_lowercase() == *active_user,
                    None => acc.is_active_account,
                };
                acc.plan = chosen_plan;
                acc.balance = chosen_balance;
                acc.is_active_account = is_active;
                if let Some(v) = aliases_by_key.remove(&key) {
                    acc.match_aliases = v;
                }
                if let Some(v) = bundles_by_key.remove(&key) {
                    acc.bundle_ids = v;
                }
                if let Some(v) = procs_by_key.remove(&key) {
                    acc.process_names = v;
                }
                if let Some(v) = titles_by_key.remove(&key) {
                    acc.title_keywords = v;
                }
                acc
            })
            .collect();

        out.sort_by(|a, b| compare_opt_ts_desc(a.updated_at, b.updated_at).then_with(|| a.id.cmp(&b.id)));
        out
    }
}

pub struct QuotaFormat;

impl QuotaFormat {
    pub fn reset_text(resets_at: Option<f64>, now: f64) -> Option<String> {
        let date = resets_at.filter(|x| x.is_finite())?;
        if !now.is_finite() {
            return None;
        }
        let secs = (date - now).trunc() as i64;
        if secs <= 0 {
            return Some("已重置".to_string());
        }
        if secs < 60 {
            return Some("即将重置".to_string());
        }
        let d = secs / 86_400;
        let h = (secs % 86_400) / 3600;
        let m = (secs % 3600) / 60;
        if d > 0 {
            return Some(if h > 0 {
                format!("{} 天 {} 小时后重置", d, h)
            } else {
                format!("{} 天后重置", d)
            });
        }
        if h > 0 {
            return Some(if m > 0 {
                format!("{} 小时 {} 分后重置", h, m)
            } else {
                format!("{} 小时后重置", h)
            });
        }
        Some(format!("{} 分后重置", m))
    }

    pub fn age_text(date: Option<f64>, now: f64) -> String {
        let Some(d) = date.filter(|x| x.is_finite()) else {
            return "更新时间未知".to_string();
        };
        if !now.is_finite() {
            return "更新时间未知".to_string();
        }
        let secs = ((now - d).trunc() as i64).max(0);
        if secs < 60 {
            "刚刚更新".to_string()
        } else if secs < 3600 {
            format!("{} 分钟前", secs / 60)
        } else if secs < 86_400 {
            format!("{} 小时前", secs / 3600)
        } else {
            format!("{} 天前", secs / 86_400)
        }
    }

    #[inline]
    pub fn is_stale(date: Option<f64>, now: f64) -> bool {
        let Some(d) = date.filter(|x| x.is_finite()) else {
            return true;
        };
        if !now.is_finite() {
            return true;
        }
        (now - d) > 6.0 * 3600.0
    }

    pub fn short_reset(resets_at: Option<f64>, now: f64) -> Option<String> {
        let date = resets_at.filter(|x| x.is_finite())?;
        if !now.is_finite() {
            return None;
        }
        let secs = (date - now).trunc() as i64;
        if secs <= 0 {
            return None;
        }
        let d = secs / 86_400;
        let h = (secs % 86_400) / 3600;
        let m = (secs % 3600) / 60;
        if d > 0 {
            Some(if h > 0 {
                format!("{}d{}h", d, h)
            } else {
                format!("{}d", d)
            })
        } else if h > 0 {
            // Exact hour omits phantom "1m" (`BUG-011`).
            Some(if m > 0 {
                format!("{}h{}m", h, m)
            } else {
                format!("{}h", h)
            })
        } else {
            Some(format!("{}m", m.max(1)))
        }
    }

    pub fn short_label(w: &QuotaWindowInfo) -> String {
        let base = if let Some(digits) = w.label.strip_suffix(" 小时") {
            if !digits.is_empty() && digits.chars().all(|c| c.is_numeric()) {
                format!("{}h", digits)
            } else {
                prefix_chars(&w.label, 4).to_string()
            }
        } else if let Some(digits) = w.label.strip_suffix(" 天") {
            if !digits.is_empty() && digits.chars().all(|c| c.is_numeric()) {
                format!("{}d", digits)
            } else {
                prefix_chars(&w.label, 4).to_string()
            }
        } else {
            match w.label.as_str() {
                "每周" => "周".to_string(),
                "本月" => "月".to_string(),
                "每日" => "日".to_string(),
                "积分合计" => "合计".to_string(),
                "附加积分" => "附加".to_string(),
                "每日赠送" => "赠送".to_string(),
                _ => prefix_chars(&w.label, 4).to_string(),
            }
        };
        match w.pool.as_deref().filter(|p| !p.is_empty()) {
            Some(pool) => format!("{}·{}", Self::pool_abbrev(pool), base),
            None => base,
        }
    }

    pub fn pool_abbrev(pool: &str) -> String {
        pool.split(|c| c == ' ' || c == '&' || c == '/')
            .filter(|w| !w.is_empty())
            .filter_map(|w| w.chars().next())
            .flat_map(|c| c.to_uppercase())
            .collect()
    }

    pub fn age_short(date: Option<f64>, now: f64) -> String {
        let Some(d) = date.filter(|x| x.is_finite()) else {
            return "未知".to_string();
        };
        if !now.is_finite() {
            return "未知".to_string();
        }
        let secs = ((now - d).trunc() as i64).max(0);
        if secs < 60 {
            "刚刚".to_string()
        } else if secs < 3600 {
            format!("{}分", secs / 60)
        } else if secs < 86_400 {
            format!("{}时", secs / 3600)
        } else {
            format!("{}天", secs / 86_400)
        }
    }

    pub fn short_model(model: &str) -> String {
        let mut m = model.rsplit('/').next().unwrap_or(model).to_string();
        let lower = m.to_ascii_lowercase();
        for prefix in ["claude-", "anthropic-"] {
            if lower.starts_with(prefix) {
                m = m[prefix.len()..].to_string();
                break;
            }
        }
        m
    }

    pub fn masked_user(user: &str) -> String {
        let Some(at_idx) = user.find('@') else {
            return user.to_string();
        };
        let local = &user[..at_idx];
        let rest = &user[at_idx..];
        format!("{}***{}", prefix_chars(local, 3), rest)
    }
}

pub struct LocalTokenSpeedParser;

impl LocalTokenSpeedParser {
    pub fn parse_antigravity_transcript(
        tail_data: &[u8],
        fallback_end_at: Option<f64>,
    ) -> Option<TokenSpeedSample> {
        struct Row {
            kind: String,
            created_at: Option<f64>,
            output_tokens: usize,
            model: Option<String>,
        }
        let text = String::from_utf8_lossy(tail_data);
        let mut rows = Vec::new();
        for raw_line in text.lines() {
            if raw_line.is_empty() {
                continue;
            }
            let Ok(obj) = serde_json::from_str::<Value>(raw_line) else {
                continue;
            };
            let Some(kind) = obj.get("type").and_then(|v| v.as_str()) else {
                continue;
            };
            let ts = obj
                .get("created_at")
                .and_then(|v| v.as_str())
                .and_then(QuotaParser::parse_iso8601_timestamp);
            let out_tok = json_usize(obj.get("output_tokens")).unwrap_or(0);
            let model = obj
                .get("model")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string);
            rows.push(Row {
                kind: kind.to_string(),
                created_at: ts,
                output_tokens: out_tok,
                model,
            });
        }
        if rows.is_empty() {
            return None;
        }
        for i in (0..rows.len()).rev() {
            let cur = &rows[i];
            if cur.kind != "PLANNER_RESPONSE" || cur.output_tokens == 0 {
                continue;
            }
            let Some(start) = cur.created_at else {
                continue;
            };
            let mut end_at: Option<f64> = None;
            for next_row in &rows[(i + 1)..] {
                if let Some(ts) = next_row.created_at {
                    if ts > start {
                        end_at = Some(ts);
                        break;
                    }
                }
            }
            if end_at.is_none() && i == rows.len() - 1 {
                end_at = fallback_end_at.filter(|x| x.is_finite());
            }
            let Some(end) = end_at else { continue };
            let dt = end - start;
            if !(0.8..=600.0).contains(&dt) {
                continue;
            }
            let tps = (cur.output_tokens as f64) / dt;
            if !(0.5..=600.0).contains(&tps) {
                continue;
            }
            return Some(TokenSpeedSample {
                provider: "antigravity".to_string(),
                tokens_per_second: tps,
                last_output_tokens: cur.output_tokens,
                duration_seconds: dt,
                sampled_at: end,
                model: cur.model.clone(),
            });
        }
        None
    }

    pub fn parse_codex_session(tail_data: &[u8]) -> Option<TokenSpeedSample> {
        struct Row {
            ts: f64,
            payload_type: String,
            output_tokens: usize,
            model: Option<String>,
        }
        let text = String::from_utf8_lossy(tail_data);
        let mut rows = Vec::new();
        let mut latest_model: Option<String> = None;
        for raw_line in text.lines() {
            if raw_line.is_empty() {
                continue;
            }
            let Ok(obj) = serde_json::from_str::<Value>(raw_line) else {
                continue;
            };
            let Some(ts) = obj
                .get("timestamp")
                .and_then(|v| v.as_str())
                .and_then(QuotaParser::parse_iso8601_timestamp)
            else {
                continue;
            };
            let Some(payload) = obj.get("payload").and_then(|v| v.as_object()) else {
                continue;
            };
            let Some(p_type) = json_str(payload.get("type")) else {
                continue;
            };
            let info = payload.get("info").and_then(|v| v.as_object());
            if let Some(m) = info
                .and_then(|i| json_str(i.get("model")))
                .or_else(|| json_str(payload.get("model")))
                .filter(|s| !s.is_empty())
            {
                latest_model = Some(m.to_string());
            }
            let out_tok = if p_type == "token_count" {
                info.and_then(|i| i.get("last_token_usage"))
                    .and_then(|u| u.as_object())
                    .and_then(|u| json_usize(u.get("output_tokens")))
                    .unwrap_or(0)
            } else {
                0
            };
            rows.push(Row {
                ts,
                payload_type: p_type.to_string(),
                output_tokens: out_tok,
                model: latest_model.clone(),
            });
        }
        if rows.len() < 2 {
            return None;
        }
        for i in (1..rows.len()).rev() {
            let cur = &rows[i];
            if cur.payload_type != "token_count" || cur.output_tokens == 0 {
                continue;
            }
            let mut start_at: Option<f64> = None;
            for j in (0..i).rev() {
                if cur.ts - rows[j].ts >= 0.5 {
                    start_at = Some(rows[j].ts);
                    break;
                }
            }
            let Some(start) = start_at else { continue };
            let dt = cur.ts - start;
            if !(0.5..=600.0).contains(&dt) {
                continue;
            }
            let tps = (cur.output_tokens as f64) / dt;
            if !(0.5..=600.0).contains(&tps) {
                continue;
            }
            return Some(TokenSpeedSample {
                provider: "codex".to_string(),
                tokens_per_second: tps,
                last_output_tokens: cur.output_tokens,
                duration_seconds: dt,
                sampled_at: cur.ts,
                model: cur.model.clone(),
            });
        }
        None
    }

    pub fn parse_claude_session(tail_data: &[u8]) -> Option<TokenSpeedSample> {
        struct RawRow {
            ts: f64,
            kind: String,
            msg_id: Option<String>,
            output_tokens: usize,
            model: Option<String>,
        }
        struct MergedTurn {
            start_idx: usize,
            kind: String,
            msg_id: Option<String>,
            t_end: f64,
            output_tokens: usize,
            model: Option<String>,
        }
        let text = String::from_utf8_lossy(tail_data);
        let mut raw_rows = Vec::new();
        for raw_line in text.lines() {
            if raw_line.is_empty() {
                continue;
            }
            let Ok(obj) = serde_json::from_str::<Value>(raw_line) else {
                continue;
            };
            let Some(ts) = obj
                .get("timestamp")
                .and_then(|v| v.as_str())
                .and_then(QuotaParser::parse_iso8601_timestamp)
            else {
                continue;
            };
            let Some(kind) = obj.get("type").and_then(|v| v.as_str()) else {
                continue;
            };
            let msg = obj.get("message").and_then(|v| v.as_object());
            let msg_id = msg
                .and_then(|m| json_str(m.get("id")))
                .map(ToString::to_string);
            let usage = msg
                .and_then(|m| m.get("usage"))
                .or_else(|| obj.get("usage"))
                .and_then(|v| v.as_object());
            let out_tok = usage
                .and_then(|u| json_usize(u.get("output_tokens")))
                .unwrap_or(0);
            let model = msg
                .and_then(|m| json_str(m.get("model")))
                .or_else(|| obj.get("model").and_then(|v| v.as_str()))
                .map(ToString::to_string);
            raw_rows.push(RawRow {
                ts,
                kind: kind.to_string(),
                msg_id,
                output_tokens: out_tok,
                model,
            });
        }
        if raw_rows.len() < 2 {
            return None;
        }
        let mut merged: Vec<MergedTurn> = Vec::with_capacity(raw_rows.len());
        for (idx, r) in raw_rows.iter().enumerate() {
            let can_merge = merged.last().is_some_and(|last| {
                r.kind == "assistant"
                    && last.kind == "assistant"
                    && r.msg_id.as_deref().is_some_and(|mid| !mid.is_empty() && last.msg_id.as_deref() == Some(mid))
            });
            if can_merge {
                let last = merged.last_mut().unwrap();
                last.t_end = last.t_end.max(r.ts);
                last.output_tokens = last.output_tokens.max(r.output_tokens);
                if r.model.is_some() {
                    last.model = r.model.clone();
                }
            } else {
                merged.push(MergedTurn {
                    start_idx: idx,
                    kind: r.kind.clone(),
                    msg_id: r.msg_id.clone(),
                    t_end: r.ts,
                    output_tokens: r.output_tokens,
                    model: r.model.clone(),
                });
            }
        }

        for turn in merged.iter().rev() {
            if turn.kind != "assistant" || turn.output_tokens == 0 {
                continue;
            }
            let mut start_at: Option<f64> = None;
            if turn.start_idx > 0 {
                for j in (0..turn.start_idx).rev() {
                    let candidate = &raw_rows[j];
                    if turn.msg_id.is_some() && candidate.msg_id == turn.msg_id {
                        continue;
                    }
                    if turn.t_end - candidate.ts >= 0.5 {
                        start_at = Some(candidate.ts);
                        break;
                    }
                }
            }
            let Some(start) = start_at else { continue };
            let dt = turn.t_end - start;
            if !(0.5..=600.0).contains(&dt) {
                continue;
            }
            let tps = (turn.output_tokens as f64) / dt;
            if !(0.5..=600.0).contains(&tps) {
                continue;
            }
            return Some(TokenSpeedSample {
                provider: "claude".to_string(),
                tokens_per_second: tps,
                last_output_tokens: turn.output_tokens,
                duration_seconds: dt,
                sampled_at: turn.t_end,
                model: turn.model.clone(),
            });
        }
        None
    }
}
