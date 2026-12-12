//! Central Stage Windows application orchestrator wiring `macstage_core` domain engines
//! (`EntityMerger`, `RibbonStrip`, `FocusRailOrder`, `StageLayout`, `CapabilityRegistry`,
//! `parse_universal_quota_json`, `match_entity_to_quota`, `UniversalActivityFeed`,
//! `extract_title_activity`, `compute_marquee_frame`) with Win32 platform monitors, tiler,
//! journal, non-activating 60fps chrome, clipboard shelf, and DWM spatial wall.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

use macstage_core::capability::{
    is_untracked_same_pid_new_window, SlotReservationReason, SnapshotCachePolicy, WindowClass,
};
use macstage_core::feed::{
    extract_title_activity, ActivityPriority, AgentActivityFeed, AgentSignal, NotificationInbox,
    SystemNotificationItem, UniversalActivityFeed, UniversalAppSignal, UniversalFeedKind,
};
use macstage_core::layout::StageLayout;
use macstage_core::merger::{AgentsConfig, EntityMerger, MergeInput};
use macstage_core::model::{Rect, StageEntity, StageEntityKind, ThemeTone, ViewMode};
use macstage_core::quota::{
    match_entity_to_quota, parse_universal_quota_json, QuotaAccountInfo, QuotaEntityQuery,
    QuotaMatcher, TokenSpeedSample, MAX_QUOTA_DROP_FILE_BYTES,
};
use macstage_core::ribbon::{FocusRailCandidate, FocusRailOrder, FocusUsageStat, RibbonStrip};

use crate::engine::tiler::{StageTiler, TileBatchResult, Win32WindowOps, WinEventGuardian};
use crate::platform::monitors::{next_stage_monitor, resolve_stage_monitor, WinMonitor};
use crate::platform::windows::{
    process_stem_from_path, windows_to_running_apps, DiscoveredWindow, RawHwnd,
};
use crate::ui::chrome::{
    BackdropColumnFrame, BottomRailState, ChromeAction, ChromePanelCommand, ChromePanelSyncPlanner,
    ChromeRenderSnapshot, ClipboardShelf, MarqueeSegment, MarqueeState, NotificationPopoverLayout,
    UnifiedMode,
};
use crate::ui::spatial::{compute_spatial_grid, SpatialCardLayout, SpatialGridConfig};
use crate::ui::theme::WinPalette;

/// Launch configuration parsed from CLI flags.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LaunchConfig {
    pub theme: ThemeTone,
    pub columns: usize,
    pub initial_mode: ViewMode,
    pub journal_path: PathBuf,
    pub capabilities_path: Option<PathBuf>,
    pub agents_config_path: Option<PathBuf>,
    pub quotas_dir: Option<PathBuf>,
}

/// Stateful Stage Windows controller (100% testable with `MockWin32Ops` on any host OS).
pub struct StageApp<O: Win32WindowOps> {
    pub self_pid: u32,
    pub theme: ThemeTone,
    pub view_mode: ViewMode,
    pub desired_columns: usize,
    pub shelf_open: bool,
    /// Unified 44pt top-bar center toggle: show Universal Quota Strip (`true` by default, `#116`).
    pub show_quota_strip: bool,
    /// Unified 44pt top-bar center toggle: show Universal Activity Marquee (`true` by default, `#116`).
    pub show_activity_marquee: bool,
    pub quota_segments: Vec<MarqueeSegment>,
    pub activity_segments: Vec<MarqueeSegment>,
    pub monitors: Vec<WinMonitor>,
    pub pinned_monitor_id: Option<u32>,
    pub preferred_monitor_key: String,
    pub agents_config: AgentsConfig,
    pub entities: Vec<StageEntity>,
    pub entities_by_id: HashMap<String, StageEntity>,
    pub last_active_at: HashMap<String, f64>,
    pub focus_usage: HashMap<String, FocusUsageStat>,
    pub base_order_ids: Vec<String>,
    pub pinned_ids: Vec<String>,
    pub ribbon_offset: usize,
    pub active_entity_id: Option<String>,
    manually_returned: HashMap<String, (u32, RawHwnd)>,
    pub backdrop_columns: Vec<BackdropColumnFrame>,
    pub gutter_dividers: Vec<Rect>,
    pub auto_adopted_count: usize,
    pub last_adopted_entity_id: Option<String>,
    pub extra_quota_dirs: Vec<PathBuf>,
    pub quota_accounts: Vec<QuotaAccountInfo>,
    pub token_speeds: Vec<TokenSpeedSample>,
    /// Matched compact quota headline per running Stage entity (works for ANY stranger app!).
    pub matched_quotas_by_entity: HashMap<String, String>,
    /// Matched normalized `QuotaAccountInfo` per running Stage entity.
    pub matched_quota_accounts: HashMap<String, QuotaAccountInfo>,
    pub activity_feed: AgentActivityFeed,
    pub universal_feed: UniversalActivityFeed,
    pub prev_titles_by_entity: HashMap<String, String>,
    last_universal_signals: Vec<UniversalAppSignal>,
    pub marquee: MarqueeState,
    pub bottom_rail: BottomRailState,
    pub shelf: ClipboardShelf,
    /// Pure in-memory system notification inbox (`BUG-116..118`, `INV-064..065`, zero disk persistence!).
    pub notification_inbox: NotificationInbox,
    pub notifications_open: bool,
    pub notification_dnd: bool,
    pub notification_merge_marquee: bool,
    pub active_notification_banner: Option<SystemNotificationItem>,
    pub tiler: StageTiler<O>,
    pub guardian: WinEventGuardian,
    /// Round 6 zero-flicker chrome diff & generation fade planner (`BUG-123`, `INV-067`).
    pub panel_sync_planner: ChromePanelSyncPlanner,
    /// Round 6 single-cycle window-discovery snapshot cache policy with write invalidation (`INV-072`).
    pub discovery_snapshot_policy: SnapshotCachePolicy,
    discovery_snapshot: std::sync::Arc<[DiscoveredWindow]>,
    pub should_quit: bool,
}

impl<O: Win32WindowOps> StageApp<O> {
    pub fn new(self_pid: u32, cfg: LaunchConfig, ops: O) -> Self {
        let agents_config = cfg
            .agents_config_path
            .as_deref()
            .and_then(|p| AgentsConfig::from_file(p).ok())
            .unwrap_or_else(default_agents_config);

        let mut extra_quota_dirs = Vec::new();
        if let Some(qdir) = cfg.quotas_dir {
            extra_quota_dirs.push(qdir);
        }

        let tiler = match cfg.capabilities_path {
            Some(caps_path) => StageTiler::with_capabilities_path(ops, cfg.journal_path, caps_path),
            None => StageTiler::new(ops, cfg.journal_path),
        };

        Self {
            self_pid,
            theme: cfg.theme,
            view_mode: cfg.initial_mode,
            desired_columns: cfg.columns.clamp(1, 3),
            shelf_open: false,
            show_quota_strip: true,
            show_activity_marquee: true,
            quota_segments: Vec::new(),
            activity_segments: Vec::new(),
            monitors: Vec::new(),
            pinned_monitor_id: None,
            preferred_monitor_key: String::new(),
            agents_config,
            entities: Vec::new(),
            entities_by_id: HashMap::new(),
            last_active_at: HashMap::new(),
            focus_usage: HashMap::new(),
            base_order_ids: Vec::new(),
            pinned_ids: Vec::new(),
            ribbon_offset: 0,
            active_entity_id: None,
            manually_returned: HashMap::new(),
            backdrop_columns: Vec::new(),
            gutter_dividers: Vec::new(),
            auto_adopted_count: 0,
            last_adopted_entity_id: None,
            extra_quota_dirs,
            quota_accounts: Vec::new(),
            token_speeds: Vec::new(),
            matched_quotas_by_entity: HashMap::new(),
            matched_quota_accounts: HashMap::new(),
            activity_feed: AgentActivityFeed::new(),
            universal_feed: UniversalActivityFeed::new(),
            prev_titles_by_entity: HashMap::new(),
            last_universal_signals: Vec::new(),
            marquee: MarqueeState::new(38.0),
            bottom_rail: BottomRailState::default(),
            shelf: ClipboardShelf::new(),
            notification_inbox: NotificationInbox::new(),
            notifications_open: false,
            notification_dnd: false,
            notification_merge_marquee: true,
            active_notification_banner: None,
            tiler,
            guardian: WinEventGuardian::new(self_pid),
            panel_sync_planner: ChromePanelSyncPlanner::new(),
            discovery_snapshot_policy: SnapshotCachePolicy::new(),
            discovery_snapshot: std::sync::Arc::default(),
            should_quit: false,
        }
    }

    pub fn set_monitors(&mut self, monitors: Vec<WinMonitor>) {
        self.monitors = monitors;
    }

    /// Returns the unified single top-bar logical height (ALWAYS `44pt` across all 4 Quota/Marquee
    /// toggle states — Quota Strip & Activity Marquee live in the top bar center, `#116`/`INV-044`).
    #[inline]
    pub fn effective_top_bar_height(&self) -> f64 {
        StageLayout::effective_top_bar_height(self.show_quota_strip, self.show_activity_marquee)
    }

    /// Resolves the active stage monitor via `macstage_core::layout::StageLayout::resolve_stage_display_id`.
    pub fn active_monitor(&self) -> Option<&WinMonitor> {
        let primary_id = self.monitors.iter().find(|m| m.is_primary).map(|m| m.id);
        resolve_stage_monitor(
            &self.monitors,
            &self.preferred_monitor_key,
            "",
            self.pinned_monitor_id,
            primary_id,
            primary_id,
        )
    }

    /// Ingests freshly discovered Win32 windows through `macstage_core::merger::EntityMerger`,
    /// feeds Win32 style probes into `StageTiler`, reconciles stable ribbon ordering via
    /// `RibbonStrip::reconcile_base_order`, dynamically matches universal quotas to ANY stranger
    /// app, and feeds live window title deltas across ALL running apps into
    /// `macstage_core::feed::UniversalActivityFeed` + clickable ambient marquee.
    pub fn refresh_windows(
        &mut self,
        discovered: &[DiscoveredWindow],
        foreground_hwnd: Option<RawHwnd>,
        now_secs: f64,
    ) {
        self.discovery_snapshot = discovered.into();
        self.discovery_snapshot_policy.record_capture(now_secs);
        self.apply_discovery(discovered, foreground_hwnd, now_secs);
    }

    /// Cache hits reuse the OS result without extending its original capture time.
    /// A newly announced HWND missing from the snapshot forces fresh enumeration.
    pub fn poll_windows(
        &mut self,
        foreground_hwnd: Option<RawHwnd>,
        now_secs: f64,
        enumerate: impl FnOnce() -> Vec<DiscoveredWindow>,
    ) -> usize {
        if foreground_hwnd.is_some_and(|h| !self.discovery_snapshot.iter().any(|w| w.hwnd == h)) {
            self.discovery_snapshot_policy.invalidate();
        }
        if !self.discovery_snapshot_policy.check_or_miss(now_secs) {
            self.discovery_snapshot = enumerate().into();
            self.discovery_snapshot_policy.record_capture(now_secs);
        }
        let snapshot = self.discovery_snapshot.clone();
        self.apply_discovery(&snapshot, foreground_hwnd, now_secs);
        snapshot.len()
    }

    fn apply_discovery(
        &mut self,
        discovered: &[DiscoveredWindow],
        foreground_hwnd: Option<RawHwnd>,
        now_secs: f64,
    ) {
        self.tiler.reconcile_destroyed();
        let classes = self.tiler.update_discovered_windows(discovered, self.self_pid);
        self.guardian.update_window_classes(classes);

        let running_apps = windows_to_running_apps(discovered, self.self_pid, foreground_hwnd);
        let agents = self.agents_config.discover_running_agents(&running_apps);
        let running_agent_ids: HashSet<String> = agents.iter().map(|a| a.id.clone()).collect();

        let merged = EntityMerger::merge(&MergeInput {
            agents,
            running_apps,
            messages: Vec::new(),
            running_agent_ids,
            window_aliases: HashMap::new(),
            last_active_at_by_id: self.last_active_at.clone(),
            project_root: String::new(),
            now: now_secs,
        });
        // The merger chooses a primary by sort order. Reuse native bindings before
        // assigning new IDs so removing the primary cannot rename a sibling.
        // The persisted borrow outlives a transient empty discovery snapshot.
        let mut bindings: HashMap<_, _> = self.entities.iter()
            .filter_map(|e| Some(((e.pid, e.window_id?), e.id.clone())))
            .collect();
        for entry in self.tiler.journal.pending() {
            if let Some(hwnd) = entry.window_handle {
                bindings.insert((entry.pid, hwnd), entry.entity_id);
            }
        }
        let mut used: HashSet<_> = bindings.values().cloned().collect();
        self.entities = merged.entities;
        for e in &mut self.entities {
            if let Some(hwnd) = e.window_id {
                if let Some(id) = bindings.get(&(e.pid, hwnd)) {
                    e.id.clone_from(id);
                } else if !used.insert(e.id.clone()) {
                    e.id = format!("{}#win-{}", e.base_id, hwnd);
                    if !used.insert(e.id.clone()) {
                        e.id = format!("{}#pid-{}#win-{}", e.base_id, e.pid, hwnd);
                        used.insert(e.id.clone());
                    }
                }
                e.is_active = foreground_hwnd == Some(hwnd);
            }
            if e.is_active && now_secs.is_finite() {
                self.last_active_at.insert(e.id.clone(), now_secs);
            }
            e.last_active_at = self.last_active_at.get(&e.id).copied().unwrap_or_default();
        }
        self.entities_by_id = self
            .entities
            .iter()
            .map(|e| (e.id.clone(), e.clone()))
            .collect();

        // Compute deterministic FocusRailOrder as initial tie-break order for newly discovered windows.
        let candidates: Vec<FocusRailCandidate> = self
            .entities
            .iter()
            .filter(|e| e.window_id.is_some())
            .map(|e| FocusRailCandidate {
                id: e.id.clone(),
                name: e.name.clone(),
                is_active: e.is_active,
                is_streaming: e.is_streaming,
                unread_count: e.unread_count,
                is_running: e.is_running,
                has_window: e.window_id.is_some(),
                last_active_at: e.last_active_at,
            })
            .collect();
        let focus_ordered = FocusRailOrder::order(&candidates, &self.focus_usage, now_secs);
        self.base_order_ids =
            RibbonStrip::reconcile_base_order(&self.base_order_ids, &focus_ordered);

        // Round 6 (`BUG-121`, `INV-069`): atomically bind materialized windows to active
        // cold-launch / splash->main / Ctrl+N slot reservations and prune expired entries.
        self.tiler.slot_reservations.prune_expired(now_secs);
        self.guardian.slot_reservations.prune_expired(now_secs);
        for e in &self.entities {
            if let Some(hwnd) = e.window_id {
                let _ = self.tiler.slot_reservations.bind_matching_window(
                    Some(&e.id),
                    &e.bundle_id,
                    e.pid,
                    hwnd,
                    now_secs,
                );
                let _ = self.guardian.slot_reservations.bind_matching_window(
                    Some(&e.id),
                    &e.bundle_id,
                    e.pid,
                    hwnd,
                    now_secs,
                );
            }
        }
        // Preserve active reserved entity keys in `base_order_ids` during brief splash->main gaps.
        for reserved_key in self.tiler.slot_reservations.active_keys(now_secs) {
            if self.entities_by_id.contains_key(&reserved_key)
                && !self.base_order_ids.contains(&reserved_key)
            {
                self.base_order_ids.push(reserved_key);
            }
        }

        if let Some(active) = self.entities.iter().find(|e| e.is_active && !self.manually_returned.contains_key(&e.id)) {
            self.active_entity_id = Some(active.id.clone());
        } else if self.active_entity_id.as_ref().is_none_or(|id| !self.entities_by_id.contains_key(id)) {
            self.active_entity_id = self.base_order_ids.iter().find(|id| !self.manually_returned.contains_key(*id)).cloned();
        }

        // Dynamic universal quota auto-matching across ALL running stranger Windows apps.
        self.recompute_matched_quotas(now_secs);

        // Build universal multi-app signals from live window title deltas on EVERY running app!
        let mut universal_signals = Vec::with_capacity(self.entities.len());
        let mut next_prev_titles = HashMap::with_capacity(self.entities.len());
        let mut agent_signals = Vec::new();

        for e in &self.entities {
            let prev_title = self.prev_titles_by_entity.get(&e.id).map(String::as_str);
            let extracted = extract_title_activity(
                prev_title,
                &e.window_title,
                None,
                None,
                e.is_streaming,
            );
            let unread = extracted
                .as_ref()
                .and_then(|x| x.unread_count)
                .unwrap_or(e.unread_count)
                .max(e.unread_count);
            let progress_pct = extracted.as_ref().and_then(|x| x.progress_pct);
            let is_busy = e.is_streaming
                || extracted
                    .as_ref()
                    .map(|x| x.is_live)
                    .unwrap_or(false);

            universal_signals.push(UniversalAppSignal {
                entity_id: e.id.clone(),
                app_name: e.name.clone(),
                window_title: e.window_title.clone(),
                badge_label: None,
                progress_pct,
                is_busy,
                is_streaming: e.is_streaming,
                unread_count: unread,
                last_turn_id: None,
                last_turn_role: None,
                last_assistant_preview: e.summary.clone(),
                session_updated_at: e.last_active_at,
            });
            next_prev_titles.insert(e.id.clone(), e.window_title.clone());

            if e.kind == StageEntityKind::Agent {
                agent_signals.push(AgentSignal {
                    id: e.id.clone(),
                    name: e.name.clone(),
                    is_streaming: e.is_streaming,
                    unread_count: unread,
                    last_turn_id: None,
                    last_turn_role: None,
                    last_assistant_preview: e.summary.clone(),
                    session_updated_at: e.last_active_at,
                });
            }
        }
        self.prev_titles_by_entity = next_prev_titles;
        self.activity_feed.ingest(&agent_signals, now_secs);
        self.universal_feed.ingest(&universal_signals, now_secs);
        self.last_universal_signals = universal_signals;
        self.rebuild_marquee_segments(now_secs);
        self.sync_bottom_rail_layout();
    }

    /// Scans a specific `quotas.d` directory through `macstage_core::quota::parse_universal_quota_json`
    /// and matches accounts to all running stranger apps.
    pub fn refresh_local_quotas(&mut self, quotas_dir: &Path, now_secs: f64) {
        let (accounts, speeds) = scan_universal_quota_dir(quotas_dir, now_secs);
        self.quota_accounts = accounts;
        self.token_speeds = speeds;
        self.recompute_matched_quotas(now_secs);
        self.rebuild_marquee_segments(now_secs);
    }

    /// Auto-discovers and scans ALL standard Windows `quotas.d` directories (`%STAGE_QUOTAS_DIR%`,
    /// `%LOCALAPPDATA%\Stage\quotas.d`, `%USERPROFILE%\.stage\quotas.d`, `%APPDATA%\Stage\quotas.d`,
    /// `%USERPROFILE%\.config\macstage\quotas.d`) plus local Claude/Codex/Cursor/OpenAI-compatible
    /// logs without any network calls.
    pub fn refresh_all_windows_quotas(&mut self, now_secs: f64) {
        let (accounts, speeds) =
            scan_universal_windows_quotas(&self.extra_quota_dirs, now_secs);
        self.quota_accounts = accounts;
        self.token_speeds = speeds;
        self.recompute_matched_quotas(now_secs);
        self.rebuild_marquee_segments(now_secs);
    }

    /// Dynamically matches normalized universal quota accounts to ANY running stranger Windows app
    /// using `macstage_core::quota::match_entity_to_quota` (zero cross-app collisions).
    pub fn recompute_matched_quotas(&mut self, now_secs: f64) {
        self.matched_quotas_by_entity.clear();
        self.matched_quota_accounts.clear();
        if self.quota_accounts.is_empty() {
            return;
        }
        for e in &self.entities {
            let proc_stem = match e.app_path.as_deref() {
                Some(p) if !p.is_empty() => process_stem_from_path(p),
                _ => e.name.clone(),
            };
            let query = QuotaEntityQuery {
                bundle_id: Some(e.bundle_id.as_str()).filter(|s| !s.is_empty()),
                process_name: Some(proc_stem.as_str()).filter(|s| !s.is_empty()),
                app_name: e.name.as_str(),
                window_title: Some(e.window_title.as_str()).filter(|s| !s.is_empty()),
                bound_provider: None,
            };
            if let Some(best) = match_entity_to_quota(&query, &self.quota_accounts)
                .into_iter()
                .next()
            {
                let metric = QuotaMatcher::headline_metric(best, now_secs);
                if !metric.is_empty() {
                    self.matched_quotas_by_entity.insert(e.id.clone(), metric);
                }
                self.matched_quota_accounts
                    .insert(e.id.clone(), best.clone());
            }
        }
    }

    fn find_entity_for_provider(&self, provider: &str) -> Option<String> {
        let needle = provider.trim().to_ascii_lowercase();
        for (eid, acc) in &self.matched_quota_accounts {
            if acc.provider.to_ascii_lowercase() == needle {
                return Some(eid.clone());
            }
        }
        None
    }

    fn rebuild_marquee_segments(&mut self, now_secs: f64) {
        let mut quota_segs: Vec<MarqueeSegment> = Vec::new();
        let mut activity_segs: Vec<MarqueeSegment> = Vec::new();
        let mut seg_idx = 0usize;

        if self.show_quota_strip {
            for acc in QuotaMatcher::all_provider_summaries(&self.quota_accounts, now_secs) {
                let short = QuotaMatcher::provider_short_name(&acc);
                let metric = QuotaMatcher::headline_metric(&acc, now_secs);
                if !metric.is_empty() {
                    let entity_id = self.find_entity_for_provider(&acc.provider);
                    let is_low = acc.windows.iter().any(|w| {
                        w.remaining_percent() < 20.0 && !w.is_expired(acc.updated_at, now_secs)
                    });
                    quota_segs.push(MarqueeSegment {
                        id: format!("quota-{}", seg_idx),
                        entity_id,
                        text: format!("{} {}", short, metric),
                        is_urgent: is_low,
                        is_live: false,
                        start_x: 0.0,
                        width_px: 0.0,
                    });
                    seg_idx += 1;
                }
            }
            for sp in &self.token_speeds {
                if sp.is_live(now_secs) {
                    let entity_id = self.find_entity_for_provider(&sp.provider);
                    quota_segs.push(MarqueeSegment {
                        id: format!("tps-{}", seg_idx),
                        entity_id,
                        text: format!("{} {}", sp.provider, sp.compact_text()),
                        is_urgent: false,
                        is_live: true,
                        start_x: 0.0,
                        width_px: 0.0,
                    });
                    seg_idx += 1;
                }
            }
        }

        if self.show_activity_marquee {
            for item in self
                .universal_feed
                .ticker_items(&self.last_universal_signals, now_secs, 12)
            {
                let repeat_suffix = if item.repeat_count > 1 {
                    format!(" (×{})", item.repeat_count)
                } else {
                    String::new()
                };
                let is_urgent = item.priority >= ActivityPriority::Urgent
                    || item.kind == UniversalFeedKind::Error;
                activity_segs.push(MarqueeSegment {
                    id: item.id.clone(),
                    entity_id: Some(item.entity_id.clone()),
                    text: format!("{} · {}{}", item.app_name, item.text, repeat_suffix),
                    is_urgent,
                    is_live: item.is_live,
                    start_x: 0.0,
                    width_px: 0.0,
                });
            }
            if self.notification_merge_marquee {
                for item in self.notification_inbox.to_marquee_items(now_secs, 4) {
                    let repeat_suffix = if item.repeat_count > 1 {
                        format!(" (×{})", item.repeat_count)
                    } else {
                        String::new()
                    };
                    activity_segs.push(MarqueeSegment {
                        id: item.id.clone(),
                        entity_id: self
                            .resolve_entity_for_notification_source(&item.entity_id, &item.app_name),
                        text: format!("🔔 {} · {}{}", item.app_name, item.text, repeat_suffix),
                        is_urgent: false,
                        is_live: false,
                        start_x: 0.0,
                        width_px: 0.0,
                    });
                }
            }
        }

        self.quota_segments = quota_segs.clone();
        self.activity_segments = activity_segs.clone();

        let mut combined = Vec::with_capacity(quota_segs.len() + activity_segs.len());
        combined.extend(quota_segs);
        combined.extend(activity_segs);
        self.marquee.set_rich_segments(combined);
    }

    fn resolve_entity_for_notification_source(
        &self,
        bundle_or_id: &str,
        app_name: &str,
    ) -> Option<String> {
        let key = bundle_or_id.trim();
        if !key.is_empty() && self.entities_by_id.contains_key(key) {
            return Some(key.to_string());
        }
        if !key.is_empty() {
            if let Some(ent) = self
                .entities
                .iter()
                .find(|e| e.bundle_id.eq_ignore_ascii_case(key))
            {
                return Some(ent.id.clone());
            }
        }
        let name = app_name.trim();
        if !name.is_empty() {
            if let Some(ent) = self
                .entities
                .iter()
                .find(|e| e.name.eq_ignore_ascii_case(name))
            {
                return Some(ent.id.clone());
            }
        }
        None
    }

    /// Ingests a captured system notification into the bounded in-memory `NotificationInbox`,
    /// gating floating banner presentation on `!notification_dnd && !notifications_open` (`INV-064..065`).
    pub fn ingest_system_notification(
        &mut self,
        item: SystemNotificationItem,
        now_secs: f64,
    ) -> bool {
        let Some(accepted) = self.notification_inbox.ingest(item, now_secs) else {
            return false;
        };
        if self
            .notification_inbox
            .should_present_banner(self.notification_dnd, self.notifications_open)
        {
            self.active_notification_banner = Some(accepted);
        }
        if self.notification_merge_marquee {
            self.rebuild_marquee_segments(now_secs);
        }
        true
    }

    /// Hit-tests a click on the scrolling ambient marquee and focuses that stranger app immediately.
    pub fn click_marquee_at(
        &mut self,
        click_x: f64,
        marquee_left_x: f64,
        viewport_width_px: f64,
        now_secs: f64,
    ) -> Option<String> {
        let entity_id = self
            .marquee
            .hit_test_click(click_x, marquee_left_x, viewport_width_px)?;
        self.handle_action(ChromeAction::SelectEntity(entity_id.clone()), now_secs);
        Some(entity_id)
    }

    /// Returns the canonical unified 4-state switcher mode (`[⊞ | 1 | 2 | 3]`).
    #[inline]
    pub fn unified_mode(&self) -> UnifiedMode {
        UnifiedMode::from_state(self.view_mode, self.desired_columns)
    }

    /// Refreshes the symmetric `44pt` bottom rail layout (active in BOTH Spatial and Stage modes!).
    pub fn sync_bottom_rail_layout(&mut self) {
        let Some(monitor) = self.active_monitor().cloned() else {
            return;
        };
        let has_shelf = self.shelf_open && self.desired_columns == 1;
        let top_bar_h = self.effective_top_bar_height();
        let phys_layout =
            monitor.compute_physical_stage_layout_with_top_bar(has_shelf, top_bar_h);
        let rail_client = Rect::new(
            0.0,
            0.0,
            phys_layout.ribbon_scroll_bar.width,
            phys_layout.ribbon_scroll_bar.height,
        );
        let vp = RibbonStrip::viewport(
            &self.base_order_ids,
            &self.pinned_ids,
            self.desired_columns,
            self.ribbon_offset,
        );
        let labels: HashMap<String, String> = self
            .entities
            .iter()
            .map(|e| (e.id.clone(), e.name.clone()))
            .collect();
        let streaming: HashSet<String> = self
            .entities
            .iter()
            .filter(|e| e.is_streaming)
            .map(|e| e.id.clone())
            .collect();
        self.bottom_rail.layout_pills(
            rail_client,
            &vp,
            &labels,
            self.active_entity_id.as_deref(),
            &streaming,
        );
        for item in &mut self.bottom_rail.items {
            item.quota_badge = self.matched_quotas_by_entity.get(&item.entity_id).cloned();
        }
    }

    /// Executes an atomic tiling pass on the active monitor if currently in `ViewMode::Stage`.
    pub fn sync_stage_tiling(&mut self, backdrop_hwnd: Option<RawHwnd>) -> Option<TileBatchResult> {
        if self.view_mode != ViewMode::Stage {
            self.guardian.stage_active = false;
            return None;
        }
        let monitor = self.active_monitor()?.clone();
        self.pinned_monitor_id = Some(monitor.id);
        let has_shelf = self.shelf_open && self.desired_columns == 1;

        let top_bar_h = self.effective_top_bar_height();
        // Keep returned windows selectable on the rail, but out of automatic layout.
        self.manually_returned.retain(|id, (pid, hwnd)| {
            self.entities_by_id.get(id).is_none_or(|e| e.pid == *pid && e.window_id == Some(*hwnd))
        });
        let eligible = |id: &&String| !self.manually_returned.contains_key(*id);
        let order: Vec<_> = self.base_order_ids.iter().filter(eligible).cloned().collect();
        let pinned: Vec<_> = self.pinned_ids.iter().filter(eligible).cloned().collect();
        let res = self.tiler.tile_ribbon_stage_with_top_bar(
            &monitor,
            has_shelf,
            top_bar_h,
            &order,
            &pinned,
            self.desired_columns,
            None,
            self.ribbon_offset,
            self.active_entity_id.as_deref(),
            &self.entities_by_id,
            backdrop_hwnd,
        );
        // Any window move/sink invalidates the single-cycle discovery snapshot cache (`INV-072`).
        if !res.displaced_sunk_hwnds.is_empty()
            || res.plans.iter().any(|p| !p.skipped_settled && !p.skipped_elevated)
        {
            self.discovery_snapshot_policy.invalidate();
        }
        self.ribbon_offset = res.fitted.viewport.offset;

        // Build crisp backdrop active-column focus rings & inter-column gutter dividers (`INV-045`, `BUG-092`).
        let col_phys_pairs: Vec<(String, Rect)> = res
            .plans
            .iter()
            .map(|p| {
                (
                    p.entity_id.clone(),
                    monitor.logical_to_physical(p.logical_column_rect),
                )
            })
            .collect();
        let (backdrop_cols, gutter_divs) = BackdropColumnFrame::build_frames(
            monitor.work_area,
            &col_phys_pairs,
            self.active_entity_id.as_deref(),
            &self.pinned_ids,
            monitor.dpi.factor(),
        );
        self.backdrop_columns = backdrop_cols;
        self.gutter_dividers = gutter_divs;

        // Refresh symmetric 44pt bottom rail pill layout (including matched universal quota badges!).
        let phys_layout =
            monitor.compute_physical_stage_layout_with_top_bar(has_shelf, top_bar_h);
        let rail_client = Rect::new(
            0.0,
            0.0,
            phys_layout.ribbon_scroll_bar.width,
            phys_layout.ribbon_scroll_bar.height,
        );
        let labels: HashMap<String, String> = self
            .entities
            .iter()
            .map(|e| (e.id.clone(), e.name.clone()))
            .collect();
        let streaming: HashSet<String> = self
            .entities
            .iter()
            .filter(|e| e.is_streaming)
            .map(|e| e.id.clone())
            .collect();
        let mut rail = res.fitted.viewport.clone();
        if !self.manually_returned.is_empty() {
            rail.ordered_ids = RibbonStrip::viewport(
                &self.base_order_ids, &self.pinned_ids, self.desired_columns, self.ribbon_offset,
            ).ordered_ids;
        }
        self.bottom_rail.layout_pills(
            rail_client,
            &rail,
            &labels,
            self.active_entity_id.as_deref(),
            &streaming,
        );
        for item in &mut self.bottom_rail.items {
            item.quota_badge = self.matched_quotas_by_entity.get(&item.entity_id).cloned();
        }

        let entity_by_hwnd: HashMap<RawHwnd, String> = self
            .entities
            .iter()
            .filter_map(|e| e.window_id.map(|h| (h, e.id.clone())))
            .collect();
        let visible_tiled_pids: Vec<u32> = res
            .plans
            .iter()
            .filter_map(|p| self.entities_by_id.get(&p.entity_id).map(|e| e.pid))
            .collect();
        self.guardian.update_active_sets(
            true,
            self.tiler.active_tiled_hwnds.iter().copied(),
            std::iter::empty(),
        );
        self.guardian.update_adoption_context(
            entity_by_hwnd,
            res.fitted.viewport.visible_ids.clone(),
            visible_tiled_pids,
        );
        Some(res)
    }

    /// Immediately auto-adopts a newly opened or externally activated regular Windows app into the
    /// active Stage slot (`BUG-081`, `INV-051`), tiles it inside `stage_slot` (ZERO overlap with
    /// `right_drawer`), and deterministically sinks every displaced window behind `backdrop_hwnd`!
    pub fn adopt_external_window(
        &mut self,
        hwnd: RawHwnd,
        pid: u32,
        known_entity_id: Option<&str>,
        refreshed_windows: Option<&[DiscoveredWindow]>,
        backdrop_hwnd: Option<RawHwnd>,
        now_secs: f64,
    ) -> Option<String> {
        if self.view_mode != ViewMode::Stage {
            return None;
        }
        if hwnd == 0 || pid == 0 || pid == self.self_pid { return None; }
        if self.manually_returned.values().any(|&pair| pair == (pid, hwnd)) { return None; }
        if let Some(wins) = refreshed_windows {
            let active = self.active_entity_id.clone();
            self.refresh_windows(wins, Some(hwnd), now_secs);
            self.active_entity_id = active.filter(|id| self.entities_by_id.contains_key(id));
        }
        let visible_tiled_pids: Vec<u32> = self
            .tiler
            .active_tiled_entity_ids
            .iter()
            .filter_map(|id| self.entities_by_id.get(id).map(|e| e.pid))
            .collect();
        let win_class = self
            .tiler
            .window_classes
            .get(&hwnd)
            .copied()
            .unwrap_or(WindowClass::AdaptiveMain);
        let is_same_pid_new = is_untracked_same_pid_new_window(
            hwnd,
            pid,
            &self.tiler.active_tiled_hwnds,
            &visible_tiled_pids,
            win_class,
        );
        let exact_eid = known_entity_id
            .filter(|id| {
                self.entities_by_id
                    .get(*id)
                    .is_some_and(|e| e.window_id == Some(hwnd) && e.pid == pid)
            })
            .map(str::to_string)
            .or_else(|| {
                self.entities
                    .iter()
                    .find(|e| e.window_id == Some(hwnd) && e.pid == pid)
                    .map(|e| e.id.clone())
            });
        // BUG-121 / INV-069: when a same-PID new main window (`Ctrl+N`) has not yet materialized
        // in `entities`, NEVER silently alias the already-tiled older sibling — reserve its slot
        // until the discovery snapshot materializes `hwnd`!
        let eid = match exact_eid {
            Some(found) => found,
            None if is_same_pid_new => {
                let res_key = format!("win-hwnd-{}", hwnd);
                let _ = self.tiler.reserve_slot(
                    &res_key,
                    "",
                    pid,
                    0,
                    SlotReservationReason::NewWindowSamePid,
                    now_secs,
                    None,
                );
                let _ = self.guardian.slot_reservations.reserve(
                    &res_key,
                    "",
                    pid,
                    0,
                    SlotReservationReason::NewWindowSamePid,
                    now_secs,
                    None,
                );
                return None;
            }
            None => return None,
        };

        self.discovery_snapshot_policy.invalidate();
        let monitor = self.active_monitor().cloned();
        let target = self.entities_by_id.get(&eid)?;
        if !self.tiler.prepare_window_for_focus(target, monitor.as_ref()) {
            return None;
        }

        // Reserve slot across splash->main / adoption transition; released once tiling confirms!
        let bundle_for_res = self
            .entities_by_id
            .get(&eid)
            .map(|e| e.bundle_id.clone())
            .unwrap_or_default();
        let _ = self.tiler.reserve_slot(
            &eid,
            &bundle_for_res,
            pid,
            0,
            if is_same_pid_new {
                SlotReservationReason::NewWindowSamePid
            } else {
                SlotReservationReason::ColdLaunch
            },
            now_secs,
            None,
        );
        let _ = self
            .tiler
            .slot_reservations
            .bind_matching_window(Some(&eid), &bundle_for_res, pid, hwnd, now_secs);

        self.guardian.mark_programmatic_switch(now_secs);
        self.active_entity_id = Some(eid.clone());
        let bumped = FocusRailOrder::bump(self.focus_usage.get(&eid), now_secs);
        self.focus_usage.insert(eid.clone(), bumped);

        let vp = RibbonStrip::viewport(
            &self.base_order_ids,
            &self.pinned_ids,
            self.desired_columns,
            self.ribbon_offset,
        );
        self.ribbon_offset = RibbonStrip::offset_to_include_in_viewport(&eid, &vp);

        let _ = self.sync_stage_tiling(backdrop_hwnd);
        self.auto_adopted_count = self.auto_adopted_count.saturating_add(1);
        self.last_adopted_entity_id = Some(eid.clone());
        Some(eid)
    }

    /// Computes Spatial Card Wall card positions for the active monitor.
    pub fn compute_spatial_cards(&self, viewport: Rect, scroll_y: f64) -> Vec<SpatialCardLayout> {
        compute_spatial_grid(
            viewport,
            &self.entities,
            self.active_entity_id.as_deref(),
            &self.pinned_ids,
            scroll_y,
            SpatialGridConfig::default(),
        )
    }

    /// Applies a UI/hotkey/tray action cleanly and updates stage layout or window restoration.
    pub fn handle_action(&mut self, action: ChromeAction, now_secs: f64) {
        match action {
            ChromeAction::SelectUnifiedMode(mode) => {
                self.guardian.mark_programmatic_switch(now_secs);
                match mode.canonical() {
                    UnifiedMode::Spatial => {
                        // Preserves `desired_columns` (`ribbon_max_columns`) across Spatial <-> Stage!
                        self.view_mode = ViewMode::Spatial;
                        self.pinned_monitor_id = None;
                        self.guardian.stage_active = false;
                        self.backdrop_columns.clear();
                        self.gutter_dividers.clear();
                        self.sync_bottom_rail_layout();
                    }
                    UnifiedMode::Stage(cols) => {
                        self.desired_columns = cols.clamp(1, 3);
                        self.view_mode = ViewMode::Stage;
                        if self.desired_columns > 1 {
                            self.shelf_open = false;
                        }
                        self.sync_bottom_rail_layout();
                    }
                }
            }
            ChromeAction::SetViewMode(mode) => {
                self.guardian.mark_programmatic_switch(now_secs);
                self.view_mode = mode;
                if mode == ViewMode::Spatial {
                    self.pinned_monitor_id = None;
                    self.guardian.stage_active = false;
                    self.backdrop_columns.clear();
                    self.gutter_dividers.clear();
                }
                self.sync_bottom_rail_layout();
            }
            ChromeAction::SetColumns(cols) => {
                self.handle_action(
                    ChromeAction::SelectUnifiedMode(UnifiedMode::Stage(cols.clamp(1, 3))),
                    now_secs,
                );
            }
            ChromeAction::OpenExplorer => {
                let _ = self.tiler.ops.open_explorer();
            }
            ChromeAction::OpenDownloads => {
                let _ = self.tiler.ops.open_downloads();
            }
            ChromeAction::ToggleTheme => {
                self.theme = WinPalette::toggle(self.theme);
            }
            ChromeAction::ToggleShelf => {
                if self.view_mode == ViewMode::Stage && self.desired_columns == 1 {
                    self.shelf_open = !self.shelf_open;
                }
            }
            ChromeAction::ToggleQuotaStrip => {
                self.show_quota_strip = !self.show_quota_strip;
                self.rebuild_marquee_segments(now_secs);
            }
            ChromeAction::ToggleActivityMarquee => {
                self.show_activity_marquee = !self.show_activity_marquee;
                self.rebuild_marquee_segments(now_secs);
            }
            ChromeAction::SelectEntity(id) => {
                let target = self.entities_by_id.get(&id).cloned();
                if let Some(ent) = target.as_ref().filter(|e| e.window_id.is_some()) {
                    if ent.pid == self.self_pid || !self.tiler.can_target(ent) { return; }
                    self.discovery_snapshot_policy.invalidate();
                }
                if self.view_mode == ViewMode::Stage {
                    let mon = self.active_monitor().cloned();
                    if let Some(ent) = target.as_ref().filter(|e| e.window_id.is_some()) {
                        if !self.tiler.prepare_window_for_focus(ent, mon.as_ref()) {
                            return;
                        }
                    }
                }
                self.guardian.mark_programmatic_switch(now_secs);
                self.manually_returned.remove(&id);
                self.active_entity_id = Some(id.clone());
                for col in &mut self.backdrop_columns {
                    col.is_active = col.entity_id == id;
                }
                let bumped = FocusRailOrder::bump(self.focus_usage.get(&id), now_secs);
                self.focus_usage.insert(id.clone(), bumped);
                let vp = RibbonStrip::viewport(
                    &self.base_order_ids,
                    &self.pinned_ids,
                    self.desired_columns,
                    self.ribbon_offset,
                );
                self.ribbon_offset = RibbonStrip::offset_to_include_in_viewport(&id, &vp);
                if let Some(hwnd) = target.filter(|e| self.tiler.can_target(e)).and_then(|ent| ent.window_id) {
                    if self.view_mode != ViewMode::Stage && self.tiler.ops.is_iconic(hwnd) {
                        let _ = self.tiler.ops.restore_window(hwnd);
                    }
                    let _ = self.tiler.ops.set_foreground(hwnd);
                }
            }
            ChromeAction::TogglePinEntity(id) => {
                self.guardian.mark_programmatic_switch(now_secs);
                let (next_pinned, _) = RibbonStrip::toggle_pin(&id, &self.pinned_ids);
                self.pinned_ids = next_pinned;
            }
            ChromeAction::ReorderRibbon { from_id, to_index } => {
                self.guardian.mark_programmatic_switch(now_secs);
                let res = RibbonStrip::reorder(
                    &self.base_order_ids,
                    &self.pinned_ids,
                    &from_id,
                    to_index,
                );
                self.base_order_ids = res.base_order_ids;
                self.pinned_ids = res.pinned_ids;
            }
            ChromeAction::ScrollRibbon(delta) => {
                self.guardian.mark_programmatic_switch(now_secs);
                let vp = RibbonStrip::viewport(
                    &self.base_order_ids,
                    &self.pinned_ids,
                    self.desired_columns,
                    self.ribbon_offset,
                );
                self.ribbon_offset = RibbonStrip::step_in_viewport(&vp, delta);
                let next_vp = RibbonStrip::viewport(
                    &self.base_order_ids,
                    &self.pinned_ids,
                    self.desired_columns,
                    self.ribbon_offset,
                );
                if self
                    .active_entity_id
                    .as_deref()
                    .is_none_or(|aid| !next_vp.visible_ids.iter().any(|v| v == aid))
                {
                    self.active_entity_id = next_vp.visible_ids.first().cloned();
                }
            }
            ChromeAction::ScrollRibbonToFront => {
                self.guardian.mark_programmatic_switch(now_secs);
                self.ribbon_offset = 0;
                let next_vp = RibbonStrip::viewport(
                    &self.base_order_ids,
                    &self.pinned_ids,
                    self.desired_columns,
                    0,
                );
                if self
                    .active_entity_id
                    .as_deref()
                    .is_none_or(|aid| !next_vp.visible_ids.iter().any(|v| v == aid))
                {
                    self.active_entity_id = next_vp.visible_ids.first().cloned();
                }
            }
            ChromeAction::CycleMonitor => {
                self.guardian.mark_programmatic_switch(now_secs);
                let cur = self.active_monitor().map(|m| m.id);
                if let Some(next) = next_stage_monitor(&self.monitors, cur) {
                    let next_id = next.id;
                    let next_key = next.to_display_descriptor().persistence_key();
                    self.pinned_monitor_id = Some(next_id);
                    self.preferred_monitor_key = next_key;
                }
            }
            ChromeAction::TogglePinShelfItem(id) => {
                let _ = self.shelf.toggle_pin(&id);
            }
            ChromeAction::PasteShelfItem(_id) => {
                // On Windows GUI loop, `win32::write_clipboard_and_paste` delivers this item.
            }
            ChromeAction::ReturnEntity(id) => {
                self.discovery_snapshot_policy.invalidate();
                self.guardian.mark_programmatic_switch(now_secs);
                let cur_gen = self.tiler.journal.current_generation();
                let target = self.tiler.journal.get(&id)
                    .and_then(|e| e.window_handle.map(|h| (e.pid, h)));
                if let Some(pair) = target {
                    if self.tiler.return_single_window(&id, cur_gen) {
                        self.manually_returned.insert(id.clone(), pair);
                        if self.active_entity_id.as_ref() == Some(&id) {
                            self.active_entity_id = self.base_order_ids.iter()
                                .find(|other| !self.manually_returned.contains_key(*other)).cloned();
                        }
                    }
                }
            }
            ChromeAction::QuitEntity(id) => {
                self.discovery_snapshot_policy.invalidate();
                if let Some(ent) = self.entities_by_id.get(&id).cloned() {
                    if ent.pid != 0 && ent.pid != self.self_pid && self.tiler.can_target(&ent) {
                        if let Some(hwnd) = ent.window_id {
                            self.guardian.mark_programmatic_switch(now_secs);
                            if self
                                .tiler
                                .quit_entity_window(&id, ent.pid, self.self_pid, hwnd)
                            {
                                self.entities.retain(|e| e.id != id);
                                self.entities_by_id.remove(&id);
                                self.pinned_ids.retain(|p| p != &id);
                                self.base_order_ids.retain(|b| b != &id);
                                self.backdrop_columns.retain(|c| c.entity_id != id);
                                if self.active_entity_id.as_deref() == Some(id.as_str()) {
                                    self.active_entity_id = self.base_order_ids.first().cloned();
                                }
                                self.sync_bottom_rail_layout();
                            }
                        }
                    }
                }
            }
            ChromeAction::ResetCapability(id) => {
                let bundle = self.entities_by_id.get(&id).map(|e| e.bundle_id.clone());
                let _ = self.tiler.reset_capability(&id, bundle.as_deref());
            }
            ChromeAction::ResetAllCapabilities => {
                let _ = self.tiler.reset_all_capabilities();
            }
            ChromeAction::OpenSettingsMenu => {
                // Handled directly via Win32 popup context menu in `chrome::win32::panel_wnd_proc`.
            }
            ChromeAction::ToggleNotificationCenter => {
                self.notifications_open = !self.notifications_open;
                if self.notifications_open {
                    self.active_notification_banner = None;
                }
            }
            ChromeAction::ToggleNotificationDnd => {
                self.notification_dnd = !self.notification_dnd;
                if self.notification_dnd {
                    self.active_notification_banner = None;
                }
            }
            ChromeAction::ClearNotifications => {
                self.notification_inbox.clear_all();
                self.active_notification_banner = None;
                self.rebuild_marquee_segments(now_secs);
            }
            ChromeAction::ActivateNotificationSource(id_or_source) => {
                let matched_item = self
                    .notification_inbox
                    .items()
                    .iter()
                    .find(|it| it.id == id_or_source)
                    .cloned();
                let _ = self.notification_inbox.mark_read(&id_or_source);
                self.notifications_open = false;
                if self
                    .active_notification_banner
                    .as_ref()
                    .is_some_and(|b| b.id == id_or_source)
                {
                    self.active_notification_banner = None;
                }
                let target_eid = if let Some(it) = matched_item {
                    self.resolve_entity_for_notification_source(
                        it.bundle_id.as_deref().unwrap_or(""),
                        &it.app_name,
                    )
                } else {
                    self.resolve_entity_for_notification_source(&id_or_source, &id_or_source)
                };
                if let Some(eid) = target_eid {
                    self.handle_action(ChromeAction::SelectEntity(eid), now_secs);
                }
            }
            ChromeAction::RestoreAllWindows => {
                self.discovery_snapshot_policy.invalidate();
                self.guardian.mark_programmatic_switch(now_secs);
                let _ = self.tiler.restore_all_borrowed();
                self.view_mode = ViewMode::Spatial;
                self.pinned_monitor_id = None;
                self.backdrop_columns.clear();
                self.gutter_dividers.clear();
            }
            ChromeAction::Quit => {
                let _ = self.tiler.restore_all_borrowed();
                self.notification_inbox.clear_all();
                self.active_notification_banner = None;
                self.panel_sync_planner.reset();
                self.discovery_snapshot_policy.invalidate();
                self.should_quit = true;
            }
        }
    }

    /// Computes minimal diff-filtered Win32 chrome panel commands via `PanelFrameDiffCache` +
    /// `MonotonicBackdropPolicy` (`BUG-123`, `INV-067`): emits 0 commands when unchanged!
    pub fn plan_chrome_sync(&mut self) -> Vec<ChromePanelCommand> {
        let Some(mon) = self.active_monitor().cloned() else {
            return Vec::new();
        };
        let is_stage = self.view_mode == ViewMode::Stage;
        let has_shelf = self.shelf_open && self.desired_columns == 1;
        let phys_layout =
            mon.compute_physical_stage_layout_with_top_bar(has_shelf, self.effective_top_bar_height());
        let is_dark = WinPalette::for_tone(self.theme).is_dark;
        let has_tiled_anchor = !self.tiler.active_tiled_hwnds.is_empty();
        let notif_rect = if self.notifications_open {
            Some(
                NotificationPopoverLayout::compute_popover(
                    mon.work_area,
                    phys_layout.top_bar,
                    self.notification_inbox.items(),
                )
                .panel_rect,
            )
        } else if self.active_notification_banner.is_some() {
            Some(NotificationPopoverLayout::compute_banner(
                mon.work_area,
                phys_layout.top_bar,
            ))
        } else {
            None
        };
        self.panel_sync_planner.plan_perimeter_sync(
            mon.work_area,
            &phys_layout,
            is_stage,
            has_tiled_anchor,
            has_shelf,
            is_dark,
            notif_rect,
        )
    }

    /// Produces a thread-safe snapshot for Win32 GDI+/GDI 60fps panel painting.
    pub fn render_snapshot(&self) -> ChromeRenderSnapshot {
        let monitor_label = self
            .active_monitor()
            .map(|m| {
                format!(
                    "{} ({}×{} @ {}%)",
                    m.friendly_name,
                    m.work_area.width.round() as i32,
                    m.work_area.height.round() as i32,
                    m.dpi.percent()
                )
            })
            .unwrap_or_else(|| "Primary Display".to_string());

        ChromeRenderSnapshot {
            theme: self.theme,
            view_mode: self.view_mode,
            columns: self.desired_columns,
            show_quota_strip: self.show_quota_strip,
            show_activity_marquee: self.show_activity_marquee,
            quota_items: self.quota_segments.clone(),
            activity_items: self.activity_segments.clone(),
            marquee_text: self.marquee.ticker_text(),
            marquee_offset_px: self.marquee.scroll_offset_px,
            marquee_items: self.marquee.items.clone(),
            marquee_elapsed_secs: self.marquee.elapsed_secs,
            marquee_speed_px_per_sec: self.marquee.speed_px_per_sec,
            marquee_content_width_px: self.marquee.content_width_px,
            marquee_gap_px: self.marquee.gap_px,
            marquee_paused: self.marquee.paused_on_hover,
            monitor_label,
            online_count: self.entities.len(),
            backdrop_columns: self.backdrop_columns.clone(),
            gutter_dividers: self.gutter_dividers.clone(),
            rail_mode_buttons: self.bottom_rail.mode_buttons.clone(),
            rail_column_buttons: self.bottom_rail.column_buttons.clone(),
            rail_items: self.bottom_rail.items.clone(),
            shelf_items: self.shelf.items().cloned().collect(),
            shelf_open: self.shelf_open && self.desired_columns == 1,
            notifications_open: self.notifications_open,
            notification_dnd: self.notification_dnd,
            unread_notification_count: self.notification_inbox.unread_count(),
            notification_items: self.notification_inbox.items().to_vec(),
            active_notification_banner: self.active_notification_banner.clone(),
        }
    }
}

/// Discovers all universal Windows `quotas.d` drop directories in priority order:
/// 1. `%STAGE_QUOTAS_DIR%`
/// 2. `%MACSTAGE_QUOTAS_DIR%`
/// 3. `%LOCALAPPDATA%\Stage\quotas.d`
/// 4. `%USERPROFILE%\.stage\quotas.d`
/// 5. `%APPDATA%\Stage\quotas.d`
/// 6. `%USERPROFILE%\.config\macstage\quotas.d`
pub fn discover_windows_quota_dirs() -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    let mut push_unique = |p: PathBuf| {
        if !dirs.iter().any(|existing: &PathBuf| existing == &p) {
            dirs.push(p);
        }
    };

    for var in ["STAGE_QUOTAS_DIR", "MACSTAGE_QUOTAS_DIR"] {
        if let Ok(ov) = std::env::var(var) {
            let t = ov.trim();
            if !t.is_empty() {
                push_unique(PathBuf::from(t));
            }
        }
    }
    if let Ok(local_app) = std::env::var("LOCALAPPDATA") {
        let t = local_app.trim();
        if !t.is_empty() {
            push_unique(PathBuf::from(t).join("Stage").join("quotas.d"));
        }
    }
    if let Ok(home) = std::env::var("USERPROFILE").or_else(|_| std::env::var("HOME")) {
        let t = home.trim();
        if !t.is_empty() {
            let h = PathBuf::from(t);
            push_unique(h.join(".stage").join("quotas.d"));
            push_unique(h.join(".config").join("macstage").join("quotas.d"));
        }
    }
    if let Ok(roaming) = std::env::var("APPDATA") {
        let t = roaming.trim();
        if !t.is_empty() {
            push_unique(PathBuf::from(t).join("Stage").join("quotas.d"));
        }
    }
    dirs
}

/// Discovers local Windows AI agent log/quota directories (Claude, Codex, Cursor, OpenAI-compatible)
/// scanned read-only without any network calls.
pub fn discover_windows_local_agent_dirs() -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    let mut push_if = |p: PathBuf| {
        if !dirs.iter().any(|existing: &PathBuf| existing == &p) {
            dirs.push(p);
        }
    };
    if let Ok(home) = std::env::var("USERPROFILE").or_else(|_| std::env::var("HOME")) {
        let t = home.trim();
        if !t.is_empty() {
            let h = PathBuf::from(t);
            push_if(h.join(".claude"));
            push_if(h.join(".codex"));
            push_if(h.join(".cursor"));
            push_if(h.join(".stage").join("logs"));
        }
    }
    if let Ok(roaming) = std::env::var("APPDATA") {
        let t = roaming.trim();
        if !t.is_empty() {
            let a = PathBuf::from(t);
            push_if(a.join("Claude"));
            push_if(a.join("Cursor").join("User").join("globalStorage"));
        }
    }
    if let Ok(local_app) = std::env::var("LOCALAPPDATA") {
        let t = local_app.trim();
        if !t.is_empty() {
            push_if(PathBuf::from(t).join("Stage").join("logs"));
        }
    }
    dirs
}

/// Scans a single directory of universal `*.json` quota/usage files using
/// `macstage_core::quota::parse_universal_quota_json`.
pub fn scan_universal_quota_dir(
    dir: &Path,
    fallback_now_secs: f64,
) -> (Vec<QuotaAccountInfo>, Vec<TokenSpeedSample>) {
    let Ok(rd) = fs::read_dir(dir) else {
        return (Vec::new(), Vec::new());
    };
    let mut files: Vec<PathBuf> = rd
        .filter_map(|e| e.ok().map(|entry| entry.path()))
        .filter(|p| {
            p.extension()
                .and_then(|ext| ext.to_str())
                .map(|ext| ext.eq_ignore_ascii_case("json"))
                .unwrap_or(false)
        })
        .collect();
    files.sort();

    let mut accounts_by_key: BTreeMap<(String, String), QuotaAccountInfo> = BTreeMap::new();
    let mut speeds_by_provider: BTreeMap<String, TokenSpeedSample> = BTreeMap::new();

    for path in files {
        let Ok(meta) = fs::metadata(&path) else {
            continue;
        };
        if !meta.is_file() || meta.len() == 0 || meta.len() > MAX_QUOTA_DROP_FILE_BYTES {
            continue;
        }
        let mtime = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_secs_f64())
            .or(Some(fallback_now_secs));
        let Ok(bytes) = fs::read(&path) else {
            continue;
        };
        let fname = path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("quota.json");
        let bundle = parse_universal_quota_json(&bytes, mtime, fname);
        for acc in bundle.accounts {
            let key = (acc.provider.to_ascii_lowercase(), acc.id.clone());
            let replace = match accounts_by_key.get(&key) {
                None => true,
                Some(prev) => acc.updated_at.unwrap_or(0.0) >= prev.updated_at.unwrap_or(0.0),
            };
            if replace {
                accounts_by_key.insert(key, acc);
            }
        }
        for sp in bundle.speeds {
            let key = sp.provider.to_ascii_lowercase();
            let replace = match speeds_by_provider.get(&key) {
                None => true,
                Some(prev) => sp.sampled_at >= prev.sampled_at,
            };
            if replace {
                speeds_by_provider.insert(key, sp);
            }
        }
    }

    (
        accounts_by_key.into_values().collect(),
        speeds_by_provider.into_values().collect(),
    )
}

/// Scans all discovered universal Windows `quotas.d` directories and local Claude/Codex/Cursor/
/// OpenAI-compatible quota/stats JSON files, merging deduplicated accounts and live token speeds.
pub fn scan_universal_windows_quotas(
    extra_dirs: &[PathBuf],
    now_secs: f64,
) -> (Vec<QuotaAccountInfo>, Vec<TokenSpeedSample>) {
    let mut all_dirs: Vec<PathBuf> = Vec::new();
    let mut seen = HashSet::new();
    let mut push_dir = |p: PathBuf| {
        let key = p.to_string_lossy().to_ascii_lowercase();
        if seen.insert(key) {
            all_dirs.push(p);
        }
    };
    for d in extra_dirs {
        push_dir(d.clone());
    }
    for d in discover_windows_quota_dirs() {
        push_dir(d);
    }
    for d in discover_windows_local_agent_dirs() {
        push_dir(d);
    }

    let mut accounts_by_key: BTreeMap<(String, String), QuotaAccountInfo> = BTreeMap::new();
    let mut speeds_by_provider: BTreeMap<String, TokenSpeedSample> = BTreeMap::new();

    for dir in all_dirs {
        if !dir.is_dir() {
            continue;
        }
        let (accs, sps) = scan_universal_quota_dir(&dir, now_secs);
        for acc in accs {
            if !acc.has_quota_data() {
                continue;
            }
            let key = (acc.provider.to_ascii_lowercase(), acc.id.clone());
            let replace = match accounts_by_key.get(&key) {
                None => true,
                Some(prev) => acc.updated_at.unwrap_or(0.0) >= prev.updated_at.unwrap_or(0.0),
            };
            if replace {
                accounts_by_key.insert(key, acc);
            }
        }
        for sp in sps {
            let key = sp.provider.to_ascii_lowercase();
            let replace = match speeds_by_provider.get(&key) {
                None => true,
                Some(prev) => sp.sampled_at >= prev.sampled_at,
            };
            if replace {
                speeds_by_provider.insert(key, sp);
            }
        }
    }

    (
        accounts_by_key.into_values().collect(),
        speeds_by_provider.into_values().collect(),
    )
}

/// Resolves the primary default `quotas.d` directory on Windows.
pub fn default_quotas_dir() -> Option<PathBuf> {
    discover_windows_quota_dirs().into_iter().next()
}

/// Built-in cross-platform agent matching fallback when `config/agents.json` is not alongside `Stage.exe`.
pub fn default_agents_config() -> AgentsConfig {
    let embedded = include_str!("../../config/agents.json");
    AgentsConfig::from_json_bytes(embedded.as_bytes()).unwrap_or_default()
}
