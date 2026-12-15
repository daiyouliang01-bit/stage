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
use crate::platform::monitors::{next_stage_monitor, resolve_stage_monitor, window_monitor, WinMonitor};
use crate::platform::windows::{
    process_stem_from_path, windows_to_running_apps, DiscoveredWindow, RawHwnd,
};
use crate::ui::chrome::{
    BackdropColumnFrame, BottomRailState, ChromeAction, ChromePanelCommand, ChromePanelSyncPlanner,
    ChromeRenderSnapshot, ClipboardShelf, MarqueeSegment, MarqueeState, NotificationPopoverLayout,
    UnifiedMode,
};
use crate::ui::spatial::{
    layout_spatial_grid, SpatialCardLayout, SpatialGridConfig, SpatialLayoutMemory, SpatialScrollbar,
    SpatialWindow,
};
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

struct PanStrip {
    units: usize,
    slot: Rect,
    start: f64,
    pitch: f64,
    limit: f64,
    order: Vec<String>,
    layout: macstage_core::ribbon::FittedViewport,
}

struct RibbonScroll {
    anchor_id: String,
    toward_front: bool,
    started_at: f64,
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
    detached_windows: HashMap<RawHwnd, u32>,
    last_tile_monitor: Option<u32>,
    pub ribbon_offset: usize,
    pub active_entity_id: Option<String>,
    pan: Option<PanStrip>,
    pan_bounds: HashMap<RawHwnd, Rect>,
    last_widths: HashMap<RawHwnd, f64>,
    ribbon_effective_columns: Option<usize>,
    pending_ribbon_scroll: Option<RibbonScroll>,
    ribbon_activation_retry: Option<RawHwnd>,
    pending_stage_focus: Option<String>,
    // A click can display non-adjacent rail items without reordering the rail itself.
    selected_slots: Vec<String>,
    spatial_cards: std::sync::Arc<[SpatialCardLayout]>,
    spatial_scroll_y: f64,
    spatial_scroll_max: f64,
    spatial_scrollbar: Option<SpatialScrollbar>,
    spatial_original_bounds: HashMap<RawHwnd, Rect>,
    spatial_keys: HashMap<RawHwnd, String>,
    spatial_memory: SpatialLayoutMemory,
    spatial_memory_path: PathBuf,
    spatial_viewport: Rect,
    pub spatial_peek_entity: Option<String>,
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

        let spatial_memory_path = cfg.journal_path.with_extension("spatial-layout.json");
        let spatial_memory = SpatialLayoutMemory::load(&spatial_memory_path);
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
            detached_windows: HashMap::new(),
            last_tile_monitor: None,
            ribbon_offset: 0,
            active_entity_id: None,
            pan: None,
            pan_bounds: HashMap::new(),
            last_widths: HashMap::new(),
            ribbon_effective_columns: None,
            pending_ribbon_scroll: None,
            ribbon_activation_retry: None,
            pending_stage_focus: None,
            selected_slots: Vec::new(),
            spatial_cards: Default::default(),
            spatial_scroll_y: 0.0,
            spatial_scroll_max: 0.0,
            spatial_scrollbar: None,
            spatial_original_bounds: HashMap::new(),
            spatial_keys: HashMap::new(),
            spatial_memory,
            spatial_memory_path,
            spatial_viewport: Rect::ZERO,
            spatial_peek_entity: None,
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

    pub fn has_pending_stage_focus(&self) -> bool {
        self.pending_stage_focus.is_some() || self.pending_ribbon_scroll.is_some()
    }

    pub fn has_pending_ribbon_scroll(&self) -> bool {
        self.pending_ribbon_scroll.is_some()
    }

    pub fn take_ribbon_activation_retry(&mut self) -> Option<RawHwnd> {
        self.ribbon_activation_retry.take()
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
        self.manually_returned.retain(|_, (pid, hwnd)| {
            self.tiler.ops.is_window(*hwnd) && !discovered.iter().any(|w| w.hwnd == *hwnd && w.pid != *pid)
        });
        let stage = self.active_monitor().map(|monitor| monitor.id);
        self.detached_windows.retain(|hwnd, pid| discovered.iter().any(|window| {
            window.hwnd == *hwnd && window.pid == *pid
                && (window.is_minimized || self.tiler.ops.is_moving_or_resizing(*hwnd)
                    || window_monitor(&self.monitors, window.visible_rect, stage) != stage)
        }));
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
        for (id, &pair) in &self.manually_returned {
            bindings.entry(pair).or_insert_with(|| id.clone());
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
        let live: HashSet<_> = self.entities.iter().filter_map(|entity| entity.window_id).collect();
        self.spatial_keys.retain(|hwnd, _| live.contains(hwnd));
        let mut used: HashSet<_> = self.spatial_keys.values().cloned().collect();
        for entity in &self.entities {
            let Some(hwnd) = entity.window_id else { continue };
            self.spatial_keys.entry(hwnd).or_insert_with(|| {
                let base = format!("{}|{}", entity.bundle_id, entity.window_title.trim());
                for index in 0.. {
                    let key = if index == 0 { base.clone() } else { format!("{base}|{index}") };
                    if used.insert(key.clone()) {
                        return key;
                    }
                }
                unreachable!()
            });
        }
        let mut previous_bounds = std::mem::take(&mut self.spatial_original_bounds);
        self.spatial_original_bounds = self.entities.iter().filter_map(|entity| {
            let hwnd = entity.window_id?;
            // Resizing a real window for Peek or Stage must not push other cards around.
            let bounds = previous_bounds.remove(&hwnd).or_else(|| {
                self.tiler.journal.get(&entity.id).map(|entry| entry.bounds())
            }).or(entity.window_bounds)?;
            (!bounds.is_empty()).then_some((hwnd, bounds))
        }).collect();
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
        let previous_order = if self.spatial_memory.ribbon_order.is_empty() {
            self.base_order_ids.clone()
        } else {
            let ids_by_key: HashMap<_, _> = self.entities.iter().filter_map(|entity| {
                Some((self.spatial_keys.get(&entity.window_id?)?.as_str(), entity.id.as_str()))
            }).collect();
            self.spatial_memory.ribbon_order.iter()
                .filter_map(|key| ids_by_key.get(key.as_str()).map(|id| (*id).to_owned()))
                .chain(self.base_order_ids.iter().cloned()).collect()
        };
        self.base_order_ids = RibbonStrip::reconcile_base_order(&previous_order, &focus_ordered);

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

        if !self.has_pending_stage_focus() {
            if let Some(active) = self.entities.iter().find(|e| e.is_active && !self.manually_returned.contains_key(&e.id)) {
                self.active_entity_id = Some(active.id.clone());
            } else if self.active_entity_id.as_ref().is_none_or(|id| !self.entities_by_id.contains_key(id)) {
                self.active_entity_id = self.base_order_ids.iter().find(|id| !self.manually_returned.contains_key(*id)).cloned();
            }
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
        let mut vp = RibbonStrip::viewport(
            &self.base_order_ids, &self.pinned_ids, self.desired_columns, self.ribbon_offset,
        );
        if self.view_mode == ViewMode::Stage {
            let (order, pins) = self.ribbon_order();
            let cap = self.ribbon_effective_columns.unwrap_or(self.desired_columns).min(self.desired_columns);
            let mut actual = RibbonStrip::viewport(&order, &pins, cap, self.ribbon_offset);
            actual.ordered_ids = vp.ordered_ids;
            actual.pinned_count = vp.pinned_count;
            actual.visible_ids = self.tiler.active_tiled_entity_ids.clone();
            if let Some(pan) = &self.pan {
                actual.max_offset = pan.layout.viewport.max_offset;
                actual.offset = pan.layout.viewport.offset;
            }
            vp = actual;
        }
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

    /// Do not retile a destroyed window or reopen one hidden to the tray.
    pub fn prune_closed_windows(&mut self) -> bool {
        let mut changed = false;
        for entity in &self.entities {
            let Some(h) = entity.window_id else { continue };
            if self.tiler.ops.window_shown(h) { continue; }
            changed = true;
            let id = &entity.id;
            self.tiler.forget_tiled_window(id, h);
            if self.tiler.journal.get(id).is_some_and(|entry| entry.window_handle == Some(h)) {
                let _ = self.tiler.journal.remove_returned(std::slice::from_ref(id));
            }
            self.pinned_ids.retain(|pin| pin != id);
            if self.active_entity_id.as_ref() == Some(id) { self.active_entity_id = None; }
            if self.pending_stage_focus.as_ref() == Some(id) { self.pending_stage_focus = None; }
        }
        changed
    }

    #[cfg(windows)]
    pub fn uncover_borrowed_tiles(&mut self, bg: RawHwnd) {
        use windows_sys::Win32::Foundation::POINT;
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            GetAncestor, GetForegroundWindow, GetWindowThreadProcessId, WindowFromPoint, GA_ROOT,
        };
        let tiles = &self.tiler.active_tiled_hwnds;
        let edges = self.pan_edges();
        for &tile in tiles {
            let Some(r) = self.tiler.ops.get_window_rect(tile) else { continue };
            let sample = edges.iter().find(|(h, _)| *h == tile)
                .and_then(|(_, area)| area.intersection(r)).unwrap_or(r);
            let pt = POINT { x: sample.mid_x() as i32, y: sample.mid_y() as i32 };
            let hit = unsafe { GetAncestor(WindowFromPoint(pt), GA_ROOT) };
            let h = hit as usize as RawHwnd;
            if h == 0 || h == bg || tiles.contains(&h) || self.detached_windows.contains_key(&h)
                || hit == unsafe { GetForegroundWindow() } { continue; }
            // A previously displaced tile can rise above the requested pane.
            // Leave unrelated overlays, dialogs and user-moved windows alone.
            let Some(old) = self.entities.iter().find(|e| e.window_id == Some(h)) else { continue };
            let mut pid = 0;
            unsafe { GetWindowThreadProcessId(hit, &mut pid); }
            // Never push a free-floating desktop window back behind Stage.
            // Only repair a former pane that still occupies this exact slot.
            let Some(old_rect) = self.tiler.ops.get_window_rect(h) else { continue };
            if (old_rect.x - r.x).abs() > 20.0 || (old_rect.y - r.y).abs() > 20.0
                || (old_rect.max_x() - r.max_x()).abs() > 20.0
                || (old_rect.max_y() - r.max_y()).abs() > 20.0 { continue; }
            if pid == old.pid && !self.tiler.ops.is_moving_or_resizing(h)
                && self.tiler.journal.get(&old.id).is_some_and(|entry| entry.window_handle == Some(h))
            {
                self.tiler.ops.sink_window_behind_backdrop(h, bg);
            }
        }
    }

    fn stage_order(&self) -> Vec<String> {
        self.base_order_ids.iter().filter(|id| {
            !self.manually_returned.contains_key(*id)
                && !self.entities_by_id.get(*id).and_then(|entity| entity.window_id)
                .is_some_and(|hwnd| self.detached_windows.contains_key(&hwnd))
        }).cloned().collect()
    }

    // Keep all live pins at the head of the strip, including when the pinned
    // group itself needs more than one screen. In that case pan the whole strip.
    fn ribbon_order(&self) -> (Vec<String>, Vec<String>) {
        let mut order = self.stage_order();
        let mut pins: Vec<_> = self.pinned_ids.iter().filter(|id| order.contains(id)).cloned().collect();
        if pins.len() >= 3 && self.desired_columns == 3 {
            order.retain(|id| !pins.contains(id));
            pins.extend(order);
            return (pins, Vec::new());
        }
        (order, pins)
    }

    fn select_rail_slot(&mut self, id: &str) {
        let visible = &self.tiler.active_tiled_entity_ids;
        if visible.iter().any(|current| current == id) { return; }
        let has_pin = visible.iter().any(|item| self.pinned_ids.contains(item));
        if has_pin && visible.len() == self.desired_columns && visible.len() < 3 {
            self.desired_columns += 1;
            self.shelf_open = false;
            self.ribbon_effective_columns = None;
            self.selected_slots.clone_from(visible);
            self.selected_slots.push(id.to_owned());
            return;
        }
        if visible.len() < 2 || self.pinned_ids.iter().any(|pin| pin == id) {
            self.selected_slots.clear();
            return;
        }
        // Keep two pins alongside an ordinary click, even when the user has
        // panned all the way past the pinned group. Explicit panning stays free.
        if visible.len() == 3 && self.pinned_ids.len() >= 3 {
            let order = self.stage_order();
            self.selected_slots = self.pinned_ids.iter().filter(|pin| order.contains(pin))
                .take(2).cloned().collect();
            if self.selected_slots.len() == 2 {
                self.selected_slots.push(id.to_owned());
                return;
            }
        }
        self.selected_slots.clone_from(visible);
        self.selected_slots[visible.len() - 1] = id.to_owned();
    }

    fn tiling_order(&mut self, order: Vec<String>, pins: &[String]) -> Vec<String> {
        if self.selected_slots.is_empty() { return order; }
        let vp = RibbonStrip::viewport(&order, pins, self.desired_columns, self.ribbon_offset);
        if self.selected_slots.len() != vp.visible_ids.len()
            || !self.selected_slots.starts_with(&vp.frozen_ids)
            || self.selected_slots.iter().any(|id| !order.contains(id))
        {
            self.selected_slots.clear();
            return order;
        }
        // Fit the requested slots through the usual width/placement engine. The
        // scroll offset and saved drag order always refer to the original rail.
        let mut arranged = vp.ordered_ids;
        for (index, id) in self.selected_slots.iter().enumerate().skip(vp.frozen_count) {
            if let Some(source) = arranged.iter().position(|item| item == id) {
                arranged.swap(index + vp.offset, source);
            }
        }
        arranged
    }

    /// A manual transfer ends Stage's borrow, including for locked ribbon slots.
    pub fn release_moved_tiles(&mut self) -> bool {
        if self.view_mode != ViewMode::Stage || self.monitors.len() < 2 { return false; }
        let Some(origin) = self.last_tile_monitor.filter(|id| self.monitors.iter().any(|m| m.id == *id)) else { return false };
        let mut changed = false;
        for id in self.tiler.active_tiled_entity_ids.clone() {
            let Some(entry) = self.tiler.journal.get(&id) else { continue };
            let Some(hwnd) = entry.window_handle else { continue };
            let pid = entry.pid;
            if !self.tiler.active_tiled_hwnds.contains(&hwnd) || self.tiler.ops.is_iconic(hwnd) { continue; }
            let Some(rect) = self.tiler.ops.get_window_rect(hwnd) else { continue };
            // A partially exposed pane may have its centre on the adjacent screen.
            if self.pan_bounds.get(&hwnd).is_some_and(|old| *old == rect) { continue; }
            if window_monitor(&self.monitors, rect, Some(origin)).is_none_or(|id| id == origin)
                || self.tiler.ops.is_moving_or_resizing(hwnd) { continue; }
            if let Err(err) = self.tiler.journal.remove_returned(std::slice::from_ref(&id)) {
                eprintln!("Stage could not release the transferred window: {err}");
                continue;
            }
            self.tiler.forget_tiled_window(&id, hwnd);
            self.detached_windows.insert(hwnd, pid);
            self.pinned_ids.retain(|p| *p != id);
            if self.active_entity_id.as_ref() == Some(&id) { self.active_entity_id = None; }
            self.spatial_original_bounds.insert(hwnd, rect);
            changed = true;
        }
        changed
    }

    /// Executes an atomic tiling pass on the active monitor if currently in `ViewMode::Stage`.
    pub fn sync_stage_tiling(&mut self, backdrop_hwnd: Option<RawHwnd>) -> Option<TileBatchResult> {
        if self.view_mode != ViewMode::Stage {
            self.guardian.stage_active = false;
            return None;
        }
        self.release_moved_tiles();
        if self.tiler.active_tiled_hwnds.iter().any(|&h| self.tiler.ops.is_moving_or_resizing(h)) {
            return None;
        }
        let (order, pins) = self.ribbon_order();
        let order = self.tiling_order(order, &pins);
        let monitor = self.active_monitor()?.clone();
        self.pinned_monitor_id = Some(monitor.id);
        let has_shelf = self.shelf_open && self.desired_columns == 1;

        let top_bar_h = self.effective_top_bar_height();
        let scroll = self.pending_ribbon_scroll.take();
        let anchor = scroll.as_ref().map(|step| step.anchor_id.as_str()).or(self.active_entity_id.as_deref());
        if let Some(pan) = &self.pan {
            let slot = monitor.compute_physical_stage_layout_with_top_bar(false, top_bar_h).stage_slot;
            if slot != pan.slot || pan.order.len() != order.len() || !pan.order.iter().all(|id| order.contains(id)) {
                self.pan = None;
            } else {
                self.pan = self.canvas_layout(pan.order.clone(), &pins, Some(pan.units), None);
            }
        }
        if self.pan.is_none() && order.iter().any(|id| self.saved_width(id).is_some()) {
            let reveal = self.pending_stage_focus.as_deref().or(scroll.as_ref().map(|s| s.anchor_id.as_str()));
            self.pan = self.canvas_layout(order.clone(), &pins, None, reveal);
        }
        self.tiler.pan_layout = self.pan.as_ref().map(|p| p.layout.clone());
        let res = self.tiler.tile_ribbon_stage_with_top_bar(
            &monitor,
            has_shelf,
            top_bar_h,
            &order,
            &pins,
            self.desired_columns,
            self.ribbon_effective_columns.filter(|_| scroll.is_some()),
            self.ribbon_offset,
            anchor,
            &self.entities_by_id,
            backdrop_hwnd,
        );
        // Only park an outgoing fragment if it is still exactly where we left it.
        // Otherwise a later Alt+Tab would expose a window halfway off-screen.
        for (hwnd, mut r) in self.pan_bounds.drain() {
            if res.displaced_sunk_hwnds.contains(&hwnd) && self.tiler.ops.get_window_rect(hwnd) == Some(r)
                && !self.tiler.ops.is_iconic(hwnd)
            {
                let work = monitor.work_area;
                r.x = r.x.clamp(work.x, (work.max_x() - r.width).max(work.x));
                self.tiler.ops.set_window_rect_single(hwnd, r, true);
            }
        }
        if let Some(pan) = &self.pan {
            for &h in &self.tiler.active_tiled_hwnds {
                if let Some(r) = self.tiler.ops.get_window_rect(h) {
                    if r.x < pan.slot.x - 12.0 || r.max_x() > pan.slot.max_x() + 12.0 {
                        self.pan_bounds.insert(h, r);
                    }
                }
            }
        }
        self.last_widths = res.plans.iter().map(|p| (p.hwnd, p.actual_visible_rect.width)).collect();
        self.last_tile_monitor = Some(monitor.id);
        // Any window move/sink invalidates the single-cycle discovery snapshot cache (`INV-072`).
        if !res.displaced_sunk_hwnds.is_empty()
            || res.plans.iter().any(|p| !p.skipped_settled && !p.skipped_elevated)
        {
            self.discovery_snapshot_policy.invalidate();
        }
        self.ribbon_offset = res.fitted.viewport.offset;
        self.ribbon_effective_columns = Some(res.fitted.viewport.cap);
        if !self.selected_slots.is_empty() && self.selected_slots != res.fitted.viewport.visible_ids {
            self.selected_slots.clear();
        }
        self.ribbon_activation_retry = None;
        if let Some(step) = scroll {
            let visible = &res.fitted.viewport.visible_ids;
            if self.active_entity_id.as_ref().is_none_or(|id| !visible.contains(id)) {
                let can_focus = |id: &str| res.plans.iter().any(|plan| plan.entity_id == id && !plan.skipped_elevated);
                let mut scrollable = visible.iter().skip(res.fitted.viewport.frozen_count)
                    .filter(|id| can_focus(id));
                let next = if step.toward_front { scrollable.next() } else { scrollable.next_back() };
                self.active_entity_id = visible.iter().find(|id| **id == step.anchor_id && can_focus(id))
                    .or(next).or_else(|| visible.iter().find(|id| can_focus(id))).cloned();
                self.pending_stage_focus = self.active_entity_id.clone();
                if let Some(id) = &self.active_entity_id {
                    let bumped = FocusRailOrder::bump(self.focus_usage.get(id), step.started_at);
                    self.focus_usage.insert(id.clone(), bumped);
                }
            }
        }

        // Build crisp backdrop active-column focus rings & inter-column gutter dividers (`INV-045`, `BUG-092`).
        let col_phys_pairs: Vec<(String, Rect)> = res
            .plans
            .iter()
            .map(|p| {
                (
                    p.entity_id.clone(),
                    {
                        let rect = monitor.logical_to_physical(p.logical_column_rect);
                        self.pan.as_ref().and_then(|pan| {
                            let mut clip = pan.slot;
                            if !pan.layout.viewport.frozen_ids.contains(&p.entity_id) {
                                clip.x += pan.start;
                                clip.width -= pan.start;
                            }
                            rect.intersection(clip)
                        }).unwrap_or(rect)
                    },
                )
            })
            .collect();
        let phys_layout = monitor.compute_physical_stage_layout_with_top_bar(has_shelf, top_bar_h);
        let (backdrop_cols, gutter_divs) = BackdropColumnFrame::build_frames(
            phys_layout.stage_slot,
            &col_phys_pairs,
            self.active_entity_id.as_deref(),
            &self.pinned_ids,
            monitor.dpi.factor(),
        );
        self.backdrop_columns = backdrop_cols;
        self.gutter_dividers = gutter_divs;

        // Refresh symmetric 44pt bottom rail pill layout (including matched universal quota badges!).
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
        // Keep detached apps reachable by an explicit click, but skip them in automatic tiling.
        let mut rail_view = res.fitted.viewport.clone();
        // A width/anchor change can invalidate selected_slots during this very pass.
        // Never use the temporary tiling permutation as the rail's display order.
        let canonical = RibbonStrip::viewport(
            &self.base_order_ids, &self.pinned_ids, self.desired_columns, 0,
        );
        rail_view.ordered_ids = canonical.ordered_ids;
        rail_view.pinned_count = canonical.pinned_count;
        self.bottom_rail.layout_pills(
            rail_client,
            &rail_view,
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
        if let Some(id) = self.pending_stage_focus.take() {
            if self.active_entity_id.as_deref() == Some(id.as_str()) {
                if let Some(plan) = res.plans.iter().find(|plan| {
                    plan.entity_id == id && !plan.skipped_elevated
                }) {
                    if self.entities_by_id.get(&id).is_some_and(|e| self.tiler.can_target(e))
                        && !self.tiler.ops.set_foreground(plan.hwnd) {
                        self.ribbon_activation_retry = Some(plan.hwnd);
                    }
                }
            }
        }
        Some(res)
    }

    // Distances are measured along one continuous strip. Widths are independent
    // of scroll offset, so rounding can only translate the entire row.
    fn saved_width(&self, id: &str) -> Option<f64> {
        let h = self.entities_by_id.get(id)?.window_id?;
        let key = self.spatial_keys.get(&h)?;
        self.spatial_memory.pane_widths.iter().find(|(k, _)| k == key).map(|(_, w)| *w)
    }

    pub fn remember_resize(&mut self, h: RawHwnd) -> bool {
        if self.view_mode != ViewMode::Stage || self.desired_columns < 2
            || !self.tiler.active_tiled_hwnds.contains(&h)
            || self.tiler.ops.is_zoomed(h) || self.tiler.ops.is_iconic(h) { return false; }
        let Some(key) = self.spatial_keys.get(&h).cloned() else { return false };
        let Some(m) = self.active_monitor() else { return false };
        let Some(r) = self.tiler.ops.get_dwm_extended_frame_bounds(h)
            .or_else(|| self.tiler.ops.get_window_rect(h)) else { return false };
        if self.last_widths.get(&h).is_none_or(|w| (r.width - w).abs() < 2.0)
            || window_monitor(&self.monitors, r, Some(m.id)).is_some_and(|id| id != m.id) { return false; }
        let width = r.width / m.dpi.factor();
        self.spatial_memory.pane_widths.retain(|(k, _)| *k != key);
        self.spatial_memory.pane_widths.insert(0, (key, width));
        self.spatial_memory.pane_widths.truncate(512);
        self.save_spatial_layout();
        true
    }

    fn canvas_layout(&self, order: Vec<String>, pins: &[String], units: Option<usize>, reveal: Option<&str>) -> Option<PanStrip> {
        if self.view_mode != ViewMode::Stage || self.desired_columns < 2 || order.len() < 2 { return None; }
        let m = self.active_monitor()?;
        let slot = m.compute_physical_stage_layout_with_top_bar(false, self.effective_top_bar_height()).stage_slot;
        let cap = self.desired_columns.min(order.len());
        let gap = (6.0 * m.dpi.factor()).round();
        let pitch = (slot.width + gap) / cap as f64;
        let mut vp = RibbonStrip::viewport(&order, pins, cap, self.ribbon_offset);
        let regular = pitch.floor() - gap;
        let widths: Vec<f64> = vp.ordered_ids.iter().map(|id| {
            self.saved_width(id).map(|v| (v * m.dpi.factor()).round()).unwrap_or(regular)
                .clamp(1.0, slot.width.max(1.0))
        }).collect();

        // If pins take the entire screen let excess pins travel with the strip.
        let mut start = 0.0;
        let mut fixed = 0;
        for &w in widths.iter().take(vp.frozen_count.min(widths.len() - 1)) {
            if start + w + gap > slot.width - pitch.min(160.0) { break; }
            fixed += 1;
            start += w + gap;
        }
        vp.frozen_count = fixed;
        vp.frozen_ids = vp.ordered_ids[..fixed].to_vec();
        vp.scrollable_ids = vp.ordered_ids[fixed..].to_vec();
        vp.free_slots = cap - fixed;
        let mut lefts = Vec::with_capacity(order.len());
        let mut x = 0.0;
        // Allocate rounding remainders to gutters, never to the app widths.
        for (i, &width) in widths.iter().enumerate() {
            lefts.push(x);
            x += width + gap;
            if i + 1 < widths.len() {
                x += (pitch * (i+1) as f64).round() - (pitch * i as f64).round() - pitch.floor();
            }
        }
        start = lefts[fixed];
        let extent = (x - gap - slot.width).max(0.0);
        let limit = extent / pitch;
        let mut offset = units.map(|u| (u as f64 * pitch / 1024.0).round())
            .unwrap_or_else(|| lefts.get(fixed + self.ribbon_offset).map_or(extent, |x| x - start));
        if let Some(i) = reveal.and_then(|id| vp.ordered_ids.iter().position(|v| v == id)).filter(|&i| i >= fixed) {
            offset = offset.max(lefts[i] + widths[i] - slot.width).min(lefts[i] - start);
        }
        offset = offset.clamp(0.0, extent);
        vp.max_offset = limit.ceil() as usize;
        vp.offset = (offset / pitch).floor() as usize;
        vp.visible_ids.clear();
        let mut rects = Vec::new();
        for (i, id) in vp.ordered_ids.iter().enumerate() {
            let x = lefts[i] - if i < fixed { 0.0 } else { offset };
            if i >= fixed && (x + widths[i] <= start || x >= slot.width) { continue; }
            vp.visible_ids.push(id.clone());
            rects.push(m.physical_to_logical(Rect::new(slot.x + x, slot.y, widths[i], slot.height)));
        }
        let units = (offset / pitch * 1024.0).round() as usize;
        let layout = macstage_core::ribbon::FittedViewport { viewport: vp, rects, desired_cap: self.desired_columns };
        Some(PanStrip { units, slot, start, pitch, limit, order, layout })
    }

    pub fn pan_step(&self, action: &ChromeAction) -> Option<usize> {
        let pan = self.pan.as_ref()?;
        let delta = match action {
            ChromeAction::ScrollRibbonToFront => return Some(0),
            ChromeAction::ScrollRibbon(d) => *d,
            _ => return None,
        };
        let limit = (pan.limit * 1024.0).round() as usize;
        Some(pan.units.saturating_add_signed(delta.saturating_mul(1024)).min(limit))
    }

    fn pan_strip(&mut self, units: usize) -> Option<PanStrip> {
        let (order, pins) = self.ribbon_order();
        let order = if let Some(pan) = &self.pan {
            let mut ids = pan.order.clone();
            ids.retain(|id| order.contains(id));
            for id in order { if !ids.contains(&id) { ids.push(id); } }
            ids
        } else { self.tiling_order(order, &pins) };
        self.canvas_layout(order, &pins, Some(units), None)
    }

    // While membership is unchanged the native batch only needs one delta.
    // Avoid probing capabilities, updating the journal or rebuilding the rail.
    pub fn translate_row(&mut self, units: usize) -> bool {
        use crate::engine::tiler::{DeferPosCommand, DeferZOrder};
        let Some(next) = self.pan_strip(units) else { return false };
        let Some(old) = &self.pan else { return false };
        let vp = &next.layout.viewport;
        if vp.visible_ids != old.layout.viewport.visible_ids
            || vp.visible_ids != self.tiler.active_tiled_entity_ids
            || vp.frozen_count != old.layout.viewport.frozen_count
            || next.slot != old.slot || next.start != old.start { return false; }
        let Some(m) = self.active_monitor().cloned() else { return false };
        let mut commands = Vec::new();
        let mut columns = Vec::new();
        let mut clip = next.slot;
        clip.x += next.start;
        clip.width -= next.start;
        for (i, id) in vp.visible_ids.iter().enumerate() {
            let r = m.logical_to_physical(next.layout.rects[i]);
            if i < vp.frozen_count {
                columns.push((id.clone(), r));
                continue;
            }
            let Some(hwnd) = self.entities_by_id.get(id).and_then(|e| e.window_id) else { return false };
            if !self.tiler.active_tiled_hwnds.contains(&hwnd) || self.tiler.ops.is_iconic(hwnd)
                || self.tiler.ops.is_moving_or_resizing(hwnd)
                || !self.tiler.live_borrow(hwnd) { return false; }
            let prev = m.logical_to_physical(old.layout.rects[i]);
            if prev.width != r.width || prev.y != r.y || prev.height != r.height { return false; }
            let Some(mut outer) = self.tiler.ops.get_window_rect(hwnd) else { return false };
            if (outer.mid_x() - prev.mid_x()).abs() > 12.0 { return false; }
            outer.x += r.x - prev.x;
            commands.push(DeferPosCommand::tiled(hwnd, DeferZOrder::Unchanged, outer, r, false));
            columns.push((id.clone(), r.intersection(clip).unwrap_or(r)));
        }
        if self.tiler.ops.apply_defer_window_pos_batch(&commands).len() != commands.len() { return false; }
        self.pan_bounds.clear();
        for cmd in commands {
            let r = cmd.target_outer_rect;
            if r.x < next.slot.x - 12.0 || r.max_x() > next.slot.max_x() + 12.0 {
                self.pan_bounds.insert(cmd.hwnd, r);
            }
        }
        (self.backdrop_columns, self.gutter_dividers) = BackdropColumnFrame::build_frames(
            next.slot, &columns, self.active_entity_id.as_deref(), &self.pinned_ids, m.dpi.factor());
        self.ribbon_offset = vp.offset;
        self.pan = Some(next);
        true
    }

    /// Windows clips the client region but can still composite the active DWM
    /// caption across a frozen pane. Lower only that edge behind the overlapping
    /// pins. Never raise a pin, change foreground, or go behind the backdrop.
    #[cfg(windows)]
    pub fn protect_pin_frames(&self, backdrop: RawHwnd) {
        use windows_sys::Win32::Foundation::HWND;
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            GetForegroundWindow, GetWindow, SetWindowPos, GW_HWNDNEXT,
            SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SWP_NOOWNERZORDER,
        };
        let Some(pan) = &self.pan else { return };
        let vp = &pan.layout.viewport;
        if vp.frozen_count == 0 { return; }
        let handle = |id: &String| self.entities_by_id.get(id).and_then(|e| e.window_id);
        let Some(edge) = vp.visible_ids.get(vp.frozen_count).and_then(handle) else { return };
        if !self.tiler.active_tiled_hwnds.contains(&edge)
            || unsafe { GetForegroundWindow() as usize as RawHwnd } != edge { return; }
        let Some(bounds) = self.tiler.ops.get_window_rect(edge) else { return };
        if bounds.x >= pan.slot.x + pan.start - 12.0 { return; }
        let pins: Vec<_> = vp.frozen_ids.iter().filter_map(handle).filter(|h| {
            self.tiler.active_tiled_hwnds.contains(h) && !self.tiler.ops.is_iconic(*h)
                && self.tiler.ops.get_window_rect(*h).is_some_and(|r| r.intersection(bounds).is_some())
        }).collect();
        if pins.is_empty() { return; }
        unsafe {
            let hwnd = edge as usize as HWND;
            let mut current = hwnd;
            let mut below = None;
            for _ in 0..128 {
                current = GetWindow(current, GW_HWNDNEXT);
                if current.is_null() { return; }
                let id = current as usize as RawHwnd;
                if id == backdrop {
                    if let Some(pin) = below {
                        if GetForegroundWindow() == hwnd {
                            SetWindowPos(hwnd, pin, 0, 0, 0, 0,
                                SWP_NOACTIVATE | SWP_NOMOVE | SWP_NOSIZE | SWP_NOOWNERZORDER);
                        }
                    }
                    return;
                }
                if pins.contains(&id) { below = Some(current); }
            }
        }
    }

    pub fn pan_edges(&self) -> Vec<(RawHwnd, Rect)> {
        let Some(pan) = &self.pan else { return Vec::new() };
        let vp = &pan.layout.viewport;
        let mut area = pan.slot;
        area.x += pan.start;
        area.width -= pan.start;
        vp.visible_ids.iter().skip(vp.frozen_count).filter_map(|id| {
            let h = self.entities_by_id.get(id)?.window_id?;
            self.tiler.active_tiled_hwnds.contains(&h).then_some((h, area))
        }).collect()
    }

    fn scroll_ribbon(&mut self, delta: isize, now_secs: f64) {
        if self.view_mode != ViewMode::Stage { return; }
        let (mut order, mut pins) = self.ribbon_order();
        let expand = delta > 0 && self.desired_columns < 3 && pins.len() >= self.desired_columns
            && order.len() > self.desired_columns;
        if expand {
            self.desired_columns += 1;
            self.shelf_open = false;
            self.ribbon_effective_columns = None;
            self.ribbon_offset = 0;
            (order, pins) = self.ribbon_order();
        }
        let cap = self.ribbon_effective_columns.unwrap_or(self.desired_columns).min(self.desired_columns);
        let current = RibbonStrip::viewport(&order, &pins, cap, self.ribbon_offset);
        let offset = RibbonStrip::step_in_viewport(&current, delta - isize::from(expand));
        if !expand && offset == current.offset { return; }
        let next = RibbonStrip::viewport(&order, &pins, cap, offset);
        let toward_front = delta < 0;
        let anchor = if toward_front { next.visible_ids.get(next.frozen_count) } else { next.visible_ids.last() };
        let Some(anchor_id) = anchor.cloned() else { return; };
        self.guardian.mark_programmatic_switch(now_secs);
        self.selected_slots.clear();
        self.ribbon_offset = next.offset;
        self.pending_ribbon_scroll = Some(RibbonScroll { anchor_id, toward_front, started_at: now_secs });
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
        if self.view_mode != ViewMode::Stage || self.detached_windows.get(&hwnd) == Some(&pid) {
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
        self.selected_slots.clear();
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
        let mut cards = layout_spatial_grid(
            viewport,
            &self.entities,
            self.active_entity_id.as_deref(),
            &self.pinned_ids,
            scroll_y,
            SpatialGridConfig::default(),
            |entity| entity.window_id
                .and_then(|hwnd| self.spatial_original_bounds.get(&hwnd).copied())
                .or(entity.window_bounds),
        );
        let unread_counts: HashMap<_, _> = self.last_universal_signals.iter()
            .filter(|signal| signal.unread_count > 0)
            .map(|signal| (signal.entity_id.as_str(), signal.unread_count))
            .collect();
        for card in &mut cards {
            if let Some(&count) = unread_counts.get(card.entity_id.as_str()) {
                card.unread_count = count;
            }
        }
        cards
    }

    pub fn prune_closed_spatial_peek(&mut self) {
        if self.spatial_peek_entity.as_ref().is_some_and(|id| {
            self.tiler.journal.get(id).and_then(|entry| entry.window_handle)
                .is_none_or(|hwnd| !self.tiler.ops.is_window(hwnd))
        }) {
            self.close_spatial_peek();
        }
    }

    pub fn update_spatial_cards(&mut self, viewport: Rect) -> &[SpatialCardLayout] {
        self.spatial_viewport = viewport;
        let cfg = SpatialGridConfig::default();
        let mut cards = self.spatial_canvas(viewport);
        let content_bottom = cards.iter().map(|card| card.card_rect.max_y())
            .reduce(f64::max).unwrap_or(viewport.y);
        let max_scroll = (content_bottom + cfg.padding - viewport.max_y()).max(0.0);
        self.spatial_scroll_max = max_scroll;
        self.spatial_scroll_y = self.spatial_scroll_y.clamp(0.0, max_scroll);
        self.spatial_scrollbar = SpatialScrollbar::new(viewport, max_scroll, self.spatial_scroll_y);
        let offset = self.spatial_scroll_y.round();
        cards.retain_mut(|card| {
            card.offset_y(-offset);
            viewport.overlaps_strictly(card.card_rect)
        });
        self.spatial_cards = cards.into();
        &self.spatial_cards
    }

    fn spatial_scale(&self) -> f64 {
        self.active_monitor().map_or(1.0, |monitor| monitor.dpi.factor())
    }

    fn spatial_canvas(&self, viewport: Rect) -> Vec<SpatialCardLayout> {
        let cards = self.compute_spatial_cards(viewport, 0.0);
        if !self.spatial_memory.manual || viewport.is_empty() {
            return cards;
        }
        let scale = self.spatial_scale();
        let positions: HashMap<_, _> = self.spatial_memory.cards.iter().enumerate()
            .map(|(order, (key, rect))| (key.as_str(), (order, *rect))).collect();
        let mut saved = Vec::new();
        let mut added = Vec::new();
        for mut card in cards {
            let position = card.source_hwnd.and_then(|hwnd| self.spatial_keys.get(&hwnd))
                .and_then(|key| positions.get(key.as_str()));
            if let Some(&(order, rect)) = position {
                let width = (rect.width * scale).clamp(1.0, (viewport.width - 32.0).max(1.0));
                let height = (rect.height * scale * width / (rect.width * scale)).max(100.0);
                let max_x = (viewport.width - width - 16.0).max(0.0);
                card.set_rect(Rect::new(
                    (rect.x * scale).clamp(0.0, max_x).round(),
                    (rect.y * scale).clamp(0.0, 24_000.0).round(),
                    width.round(), height.round(),
                ));
                saved.push((order, card));
            } else {
                added.push(card);
            }
        }
        if let (Some(bottom), Some(top)) = (
            saved.iter().map(|(_, card)| card.card_rect.max_y()).reduce(f64::max),
            added.iter().map(|card| card.card_rect.y).reduce(f64::min),
        ) {
            for card in &mut added {
                card.offset_y((bottom + 14.0 - top).max(0.0));
            }
        }
        saved.sort_by_key(|(order, _)| *order);
        added.extend(saved.into_iter().map(|(_, card)| card));
        added
    }

    fn edit_spatial_card(&mut self, id: &str, dx: i32, dy: i32, resize: bool, commit: bool) {
        if self.view_mode != ViewMode::Spatial || self.spatial_peek_entity.is_some() {
            return;
        }
        if dx != 0 || dy != 0 {
            let viewport = self.spatial_viewport;
            let scale = self.spatial_scale();
            let canvas = self.spatial_canvas(viewport);
            let logical = |r: Rect| Rect::new(r.x / scale, r.y / scale, r.width / scale, r.height / scale);
            let Some(card) = canvas.iter().find(|card| card.entity_id == id) else { return };
            let Some(key) = card.source_hwnd.and_then(|hwnd| self.spatial_keys.get(&hwnd)).cloned() else { return };
            if !self.spatial_memory.manual {
                let starting: Vec<_> = canvas.iter().filter_map(|card| {
                    let key = self.spatial_keys.get(&card.source_hwnd?)?;
                    Some((key.clone(), logical(card.card_rect)))
                }).collect();
                self.spatial_memory.cards.retain(|(key, _)| !starting.iter().any(|(other, _)| key == other));
                self.spatial_memory.cards.extend(starting);
                self.spatial_memory.manual = true;
            }
            let mut rect = card.card_rect;
            if resize {
                let max_width = (viewport.width - rect.x - 16.0).max(1.0);
                let new_width = (rect.width + f64::from(dx) + f64::from(dy) * 0.45)
                    .clamp((220.0 * scale).min(max_width), (1120.0 * scale).min(max_width));
                let preview_height = (rect.height - card.header_rect.height - 10.0).max(1.0);
                rect.height = card.header_rect.height + 10.0
                    + (preview_height * new_width / rect.width).clamp(90.0, 1000.0);
                rect.width = new_width;
            } else {
                rect.x = (rect.x + f64::from(dx)).clamp(0.0, (viewport.width - rect.width - 16.0).max(0.0));
                rect.y = (rect.y + f64::from(dy)).clamp(0.0, 24_000.0);
            }
            self.spatial_memory.cards.retain(|(other, _)| other != &key);
            self.spatial_memory.cards.push((key, logical(rect)));
            let excess = self.spatial_memory.cards.len().saturating_sub(512);
            self.spatial_memory.cards.drain(..excess);
        }
        if commit {
            self.save_spatial_layout();
        }
    }

    fn save_spatial_layout(&self) {
        if let Err(err) = self.spatial_memory.save(&self.spatial_memory_path) {
            eprintln!("Stage could not save the spatial layout: {err}");
        }
    }

    fn close_spatial_peek(&mut self) {
        if self.release_spatial_peek_on_other_monitor() {
            return;
        }
        if let Some(id) = self.spatial_peek_entity.take() {
            self.tiler.return_single_window(&id, self.tiler.journal.current_generation());
        }
    }

    /// A completed move to another display ends the preview without moving the window again.
    pub fn release_spatial_peek_on_other_monitor(&mut self) -> bool {
        let Some(id) = self.spatial_peek_entity.as_ref() else { return false };
        let Some(hwnd) = self.tiler.journal.get(id).and_then(|entry| entry.window_handle) else {
            return false;
        };
        let Some(stage) = self.active_monitor() else { return false };
        let Some(bounds) = self.tiler.ops.get_window_rect(hwnd).filter(|rect| !rect.is_empty()) else {
            return false;
        };
        if window_monitor(&self.monitors, bounds, Some(stage.id)).is_none_or(|id| id == stage.id)
            || self.tiler.ops.is_iconic(hwnd)
            || self.tiler.ops.is_moving_or_resizing(hwnd)
        {
            return false;
        }
        // Remove the persisted borrow before dismissing Peek, so neither exit nor recovery
        // can undo the user's new window position.
        if let Err(err) = self.tiler.journal.remove_returned(std::slice::from_ref(id)) {
            eprintln!("Stage could not release the moved preview window: {err}");
            return false;
        }
        if let Some(entity) = self.entities_by_id.get(id) { self.detached_windows.insert(hwnd, entity.pid); }
        self.spatial_peek_entity = None;
        self.spatial_original_bounds.insert(hwnd, bounds);
        self.discovery_snapshot_policy.invalidate();
        true
    }

    fn peek_spatial_entity(&mut self, entity: StageEntity) {
        if self.view_mode != ViewMode::Spatial || self.spatial_peek_entity.as_ref() == Some(&entity.id) {
            return;
        }
        let Some(monitor) = self.active_monitor().cloned() else { return; };
        self.close_spatial_peek();
        let layout = monitor.compute_physical_stage_layout_with_top_bar(false, self.effective_top_bar_height());
        let area = crate::ui::chrome::spatial_window_rect(monitor.work_area, &layout);
        if self.tiler.show_spatial_peek(&entity, &monitor, area) {
            self.active_entity_id = Some(entity.id.clone());
            self.spatial_peek_entity = Some(entity.id);
        }
    }

    fn enter_spatial_mode(&mut self) {
        if self.view_mode == ViewMode::Stage {
            self.tiler.restore_all_borrowed();
        }
        self.view_mode = ViewMode::Spatial;
        self.pending_stage_focus = None;
        self.selected_slots.clear();
        self.pending_ribbon_scroll = None;
        self.ribbon_effective_columns = None;
        self.pinned_monitor_id = None;
        self.guardian.stage_active = false;
        self.backdrop_columns.clear();
        self.gutter_dividers.clear();
        self.sync_bottom_rail_layout();
    }

    fn spatial_entity(&self, window: SpatialWindow) -> Option<&StageEntity> {
        self.entities.iter().find(|entity| {
            entity.window_id == Some(window.hwnd) && entity.pid == window.pid
        })
    }

    /// Applies a UI/hotkey/tray action cleanly and updates stage layout or window restoration.
    pub fn handle_action(&mut self, action: ChromeAction, now_secs: f64) {
        // Focusing a visible window must not reset the scroll position.
        let visible_click = matches!(&action, ChromeAction::SelectRailEntity(id) | ChromeAction::SelectEntity(id)
            if self.pan.as_ref().is_some_and(|pan| pan.layout.viewport.visible_ids.contains(id)));
        if !visible_click && matches!(action, ChromeAction::SelectUnifiedMode(_) | ChromeAction::SetViewMode(_)
            | ChromeAction::SetColumns(_) | ChromeAction::SelectEntity(_) | ChromeAction::SelectRailEntity(_)
            | ChromeAction::CycleMonitor | ChromeAction::ReorderRibbon { .. } | ChromeAction::TogglePinEntity(_)
            | ChromeAction::ScrollRibbon(_) | ChromeAction::ScrollRibbonToFront | ChromeAction::RestoreAllWindows) {
            self.pan = None;
        }
        match action {
            ChromeAction::ResumeWorkspace => {
                if self.view_mode != ViewMode::Stage { return; }
                self.guardian.mark_programmatic_switch(now_secs);
                self.release_moved_tiles();
                self.prune_closed_windows();
                let visible = &self.tiler.active_tiled_entity_ids;
                let target = self.active_entity_id.as_ref().filter(|id| visible.contains(id))
                    .or_else(|| visible.first()).cloned();
                if let Some(id) = target {
                    self.tiler.last_tiled_z_order.clear();
                    self.active_entity_id = Some(id.clone());
                    self.pending_stage_focus = Some(id);
                } else {
                    self.enter_spatial_mode();
                }
            }
            ChromeAction::SelectUnifiedMode(mode) => {
                self.close_spatial_peek();
                self.guardian.mark_programmatic_switch(now_secs);
                match mode.canonical() {
                    UnifiedMode::Spatial => self.enter_spatial_mode(),
                    UnifiedMode::Stage(cols) => {
                        if cols != self.desired_columns { self.selected_slots.clear(); }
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
                self.close_spatial_peek();
                self.guardian.mark_programmatic_switch(now_secs);
                if mode == ViewMode::Spatial {
                    self.enter_spatial_mode();
                } else {
                    self.view_mode = mode;
                    self.sync_bottom_rail_layout();
                }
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
            ChromeAction::ScrollSpatial(delta) => {
                if self.view_mode == ViewMode::Spatial && self.spatial_peek_entity.is_none() {
                    // Win32 wheel messages can contain partial detents from a touchpad.
                    let scale = self.active_monitor().map_or(1.0, |monitor| monitor.dpi.factor());
                    self.spatial_scroll_y = (self.spatial_scroll_y - f64::from(delta) * (144.0 / 120.0) * scale)
                        .clamp(0.0, self.spatial_scroll_max);
                }
            }
            ChromeAction::ScrollSpatialTo(fraction) => {
                if self.view_mode == ViewMode::Spatial && self.spatial_peek_entity.is_none() {
                    self.spatial_scroll_y = self.spatial_scroll_max * f64::from(fraction) / 1000.0;
                }
            }
            ChromeAction::EditSpatialCard { id, dx, dy, resize, commit } => {
                self.edit_spatial_card(&id, dx, dy, resize, commit);
            }
            ChromeAction::ToggleSpatialLayout => {
                self.spatial_memory.manual = !self.spatial_memory.manual;
                self.spatial_scroll_y = 0.0;
                self.save_spatial_layout();
            }
            ChromeAction::PeekSpatialCard(window) => {
                if let Some(entity) = self.spatial_entity(window).cloned() {
                    self.peek_spatial_entity(entity);
                }
            }
            ChromeAction::CloseSpatialPeek => self.close_spatial_peek(),
            ChromeAction::OpenSpatialCard(window) => {
                if self.view_mode == ViewMode::Spatial && self.tiler.ops.is_window(window.hwnd) {
                    let Some(id) = self.spatial_entity(window).map(|entity| entity.id.clone()) else { return; };
                    // The same window goes straight from Peek into the tile. Retain its original
                    // journal rectangle so the intermediate restore cannot flash on screen.
                    if self.spatial_peek_entity.as_deref() == Some(id.as_str()) {
                        self.spatial_peek_entity = None;
                    }
                    self.handle_action(ChromeAction::SetColumns(1), now_secs);
                    self.handle_action(ChromeAction::SelectEntity(id), now_secs);
                }
            }
            ChromeAction::SelectRailEntity(id) => {
                if self.view_mode == ViewMode::Spatial {
                    if let Some(entity) = self.entities_by_id.get(&id).cloned() {
                        self.guardian.mark_programmatic_switch(now_secs);
                        let usage = FocusRailOrder::bump(self.focus_usage.get(&id), now_secs);
                        self.focus_usage.insert(id, usage);
                        self.peek_spatial_entity(entity);
                    }
                } else if self.entities_by_id.contains_key(&id) {
                    self.select_rail_slot(&id);
                    self.handle_action(ChromeAction::SelectEntity(id), now_secs);
                }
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
                if !self.selected_slots.contains(&id) { self.selected_slots.clear(); }
                if let Some(hwnd) = self.entities_by_id.get(&id).and_then(|entity| entity.window_id) {
                    self.detached_windows.remove(&hwnd);
                }
                self.pending_ribbon_scroll = None;
                self.guardian.mark_programmatic_switch(now_secs);
                self.manually_returned.remove(&id);
                self.active_entity_id = Some(id.clone());
                for col in &mut self.backdrop_columns {
                    col.is_active = col.entity_id == id;
                }
                let bumped = FocusRailOrder::bump(self.focus_usage.get(&id), now_secs);
                self.focus_usage.insert(id.clone(), bumped);
                let (order, pins) = self.ribbon_order();
                let vp = RibbonStrip::viewport(
                    &order,
                    &pins,
                    self.desired_columns,
                    self.ribbon_offset,
                );
                // Resume wheel navigation relative to the clicked item's actual column.
                self.ribbon_offset = if visible_click { self.ribbon_offset } else { match (
                    self.selected_slots.iter().position(|slot| slot == &id),
                    vp.ordered_ids.iter().position(|item| item == &id),
                ) {
                    (Some(slot), Some(index)) if slot >= vp.frozen_count => {
                        index.saturating_sub(slot).min(vp.max_offset)
                    }
                    _ => RibbonStrip::offset_to_include_in_viewport(&id, &vp),
                }};
                if self.view_mode == ViewMode::Stage {
                    // Raising an offstage window before tiling exposes its old bounds while
                    // the target application handles its resize.
                    self.pending_stage_focus = Some(id);
                } else if let Some(hwnd) = self.entities_by_id.get(&id).filter(|e| self.tiler.can_target(e)).and_then(|e| e.window_id) {
                    if self.tiler.ops.is_iconic(hwnd) {
                        let _ = self.tiler.ops.restore_window(hwnd);
                    }
                    let _ = self.tiler.ops.set_foreground(hwnd);
                }
            }
            ChromeAction::TogglePinEntity(id) => {
                self.selected_slots.clear();
                self.guardian.mark_programmatic_switch(now_secs);
                let (next_pinned, _) = RibbonStrip::toggle_pin(&id, &self.pinned_ids);
                self.pinned_ids = next_pinned;
                self.ribbon_offset = 0;
                self.pending_ribbon_scroll = None;
            }
            ChromeAction::ReorderRibbon { from_id, to_index } => {
                self.guardian.mark_programmatic_switch(now_secs);
                let res = RibbonStrip::reorder(
                    &self.base_order_ids,
                    &self.pinned_ids,
                    &from_id,
                    to_index,
                );
                if self.base_order_ids == res.base_order_ids && self.pinned_ids == res.pinned_ids {
                    return;
                }
                self.selected_slots.clear();
                self.base_order_ids = res.base_order_ids;
                self.pinned_ids = res.pinned_ids;
                self.spatial_memory.ribbon_order = self.base_order_ids.iter().filter_map(|id| {
                    let hwnd = self.entities_by_id.get(id)?.window_id?;
                    self.spatial_keys.get(&hwnd).cloned()
                }).take(512).collect();
                self.save_spatial_layout();
            }
            ChromeAction::PanRibbon { units, finish } => {
                if let Some(pan) = self.pan_strip(units) {
                    let vp = &pan.layout.viewport;
                    self.guardian.mark_programmatic_switch(now_secs);
                    self.pending_ribbon_scroll = None;
                    self.selected_slots.clear();
                    if finish && self.active_entity_id.as_ref().is_none_or(|id| !vp.visible_ids.contains(id)) {
                        let center = vp.frozen_count + (vp.visible_ids.len() - vp.frozen_count) / 2;
                        self.active_entity_id = vp.visible_ids.get(center).cloned();
                        self.pending_stage_focus = self.active_entity_id.clone();
                    }
                    self.ribbon_offset = vp.offset;
                    self.pan = Some(pan);
                }
            }
            ChromeAction::ScrollRibbon(delta) => self.scroll_ribbon(delta, now_secs),
            ChromeAction::ScrollRibbonToFront => self.scroll_ribbon(isize::MIN, now_secs),
            ChromeAction::CycleMonitor => {
                self.close_spatial_peek();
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
                        self.pending_ribbon_scroll = None;
                        self.selected_slots.clear();
                        if self.pending_stage_focus.as_ref() == Some(&id) { self.pending_stage_focus = None; }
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
                if self.view_mode != ViewMode::Stage {
                    self.tiler.restore_all_borrowed();
                }
                self.spatial_peek_entity = None;
                self.enter_spatial_mode();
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
        let is_presented = |hwnd| {
            self.tiler.ops.window_shown(hwnd)
                && !self.tiler.ops.is_iconic(hwnd)
                && !self.tiler.ops.is_cloaked(hwnd)
        };
        let (stage_windows, preview_id) = match self.view_mode {
            ViewMode::Stage => (
                self.tiler.active_tiled_hwnds.iter().copied().filter(|&hwnd| is_presented(hwnd)).collect::<Vec<_>>(),
                None,
            ),
            ViewMode::Spatial => (
                Vec::new(),
                self.spatial_peek_entity.as_deref().filter(|id| {
                    self.tiler.journal.get(id).and_then(|entry| entry.window_handle).is_some_and(is_presented)
                }),
            ),
        };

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
            spatial_peek: self.spatial_peek_entity.is_some(),
            spatial_manual: self.spatial_memory.manual,
            spatial_scrollbar: self.spatial_scrollbar,
            spatial_cards: if self.view_mode == ViewMode::Spatial {
                self.spatial_cards.clone()
            } else {
                Default::default()
            },
            rail_mode_buttons: self.bottom_rail.mode_buttons.clone(),
            rail_column_buttons: self.bottom_rail.column_buttons.clone(),
            rail_items: self.bottom_rail.items.iter().cloned().map(|mut item| {
                let entity = self.entities_by_id.get(&item.entity_id);
                item.app_path = entity.and_then(|entity| entity.app_path.clone());
                item.is_visible_in_stage = entity.and_then(|entity| entity.window_id)
                    .is_some_and(|hwnd| stage_windows.contains(&hwnd));
                let id = Some(item.entity_id.as_str());
                item.is_active = preview_id == id
                    || (item.is_visible_in_stage && self.active_entity_id.as_deref() == id);
                item
            }).collect(),
            rail_range: self.bottom_rail.range.filter(|_| self.view_mode == ViewMode::Stage).map(|mut range| {
                if let Some(pan) = &self.pan {
                    range.position = (pan.units as f64 / 1024.0).min(pan.limit);
                    range.pitch = pan.pitch;
                    range.limit = pan.limit;
                    range.view = (pan.slot.width - pan.start) / pan.pitch;
                } else if self.backdrop_columns.len() >= 2 {
                    range.pitch = (self.backdrop_columns[1].slot_rect.x - self.backdrop_columns[0].slot_rect.x).max(1.0);
                }
                range
            }),
            stage_visible_columns: self.ribbon_effective_columns.map(|_| stage_windows.len()),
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
