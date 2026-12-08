//! Central Stage Windows application orchestrator wiring `macstage_core` domain engines
//! (`EntityMerger`, `RibbonStrip`, `FocusRailOrder`, `StageLayout`, `LocalQuotaParser`,
//! `QuotaMatcher`, `AgentActivityFeed`) with Win32 platform monitors, tiler, journal,
//! non-activating chrome, clipboard shelf, and DWM spatial wall.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use macstage_core::feed::{AgentActivityFeed, AgentSignal};
use macstage_core::merger::{AgentsConfig, EntityMerger, MergeInput};
use macstage_core::model::{Rect, StageEntity, StageEntityKind, ThemeTone, ViewMode};
use macstage_core::quota::{LocalQuotaParser, QuotaAccountInfo, QuotaMatcher, TokenSpeedSample};
use macstage_core::ribbon::{FocusRailCandidate, FocusRailOrder, FocusUsageStat, RibbonStrip};

use crate::engine::tiler::{StageTiler, TileBatchResult, Win32WindowOps, WinEventGuardian};
use crate::platform::monitors::{next_stage_monitor, resolve_stage_monitor, WinMonitor};
use crate::platform::windows::{windows_to_running_apps, DiscoveredWindow, RawHwnd};
use crate::ui::chrome::{
    BottomRailState, ChromeAction, ChromeRenderSnapshot, ClipboardShelf, MarqueeState,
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
    pub quota_accounts: Vec<QuotaAccountInfo>,
    pub token_speeds: Vec<TokenSpeedSample>,
    pub activity_feed: AgentActivityFeed,
    pub marquee: MarqueeState,
    pub bottom_rail: BottomRailState,
    pub shelf: ClipboardShelf,
    pub tiler: StageTiler<O>,
    pub guardian: WinEventGuardian,
    pub should_quit: bool,
}

impl<O: Win32WindowOps> StageApp<O> {
    pub fn new(self_pid: u32, cfg: LaunchConfig, ops: O) -> Self {
        let agents_config = cfg
            .agents_config_path
            .as_deref()
            .and_then(|p| AgentsConfig::from_file(p).ok())
            .unwrap_or_else(default_agents_config);

        Self {
            self_pid,
            theme: cfg.theme,
            view_mode: cfg.initial_mode,
            desired_columns: cfg.columns.clamp(1, 3),
            shelf_open: false,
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
            quota_accounts: Vec::new(),
            token_speeds: Vec::new(),
            activity_feed: AgentActivityFeed::new(),
            marquee: MarqueeState::new(38.0),
            bottom_rail: BottomRailState::default(),
            shelf: ClipboardShelf::new(),
            tiler: StageTiler::new(ops, cfg.journal_path),
            guardian: WinEventGuardian::new(self_pid),
            should_quit: false,
        }
    }

    pub fn set_monitors(&mut self, monitors: Vec<WinMonitor>) {
        self.monitors = monitors;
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
    /// reconciles stable ribbon ordering via `RibbonStrip::reconcile_base_order`, and refreshes
    /// `AgentActivityFeed` signals + ambient marquee text.
    pub fn refresh_windows(
        &mut self,
        discovered: &[DiscoveredWindow],
        foreground_hwnd: Option<RawHwnd>,
        now_secs: f64,
    ) {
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
        self.last_active_at = merged.last_active_at_by_id;
        self.entities = merged.entities;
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

        if let Some(active) = self.entities.iter().find(|e| e.is_active) {
            self.active_entity_id = Some(active.id.clone());
        } else if self.active_entity_id.is_none() {
            self.active_entity_id = self.base_order_ids.first().cloned();
        }

        // Feed agent signals into `macstage_core::feed::AgentActivityFeed`.
        let signals: Vec<AgentSignal> = self
            .entities
            .iter()
            .filter(|e| e.kind == StageEntityKind::Agent)
            .map(|e| AgentSignal {
                id: e.id.clone(),
                name: e.name.clone(),
                is_streaming: e.is_streaming,
                unread_count: e.unread_count,
                last_turn_id: None,
                last_turn_role: None,
                last_assistant_preview: e.summary.clone(),
                session_updated_at: e.last_active_at,
            })
            .collect();
        self.activity_feed.ingest(&signals, now_secs);
        self.rebuild_marquee_segments(&signals, now_secs);
    }

    /// Scans `quotas.d/*.json` via `macstage_core::quota::LocalQuotaParser::scan_quotas_drop_dir`.
    pub fn refresh_local_quotas(&mut self, quotas_dir: &Path, now_secs: f64) {
        let (accounts, speeds) = LocalQuotaParser::scan_quotas_drop_dir(quotas_dir);
        self.quota_accounts = accounts;
        self.token_speeds = speeds;
        self.rebuild_marquee_segments(&[], now_secs);
    }

    fn rebuild_marquee_segments(&mut self, signals: &[AgentSignal], now_secs: f64) {
        let mut segments = Vec::new();
        for acc in QuotaMatcher::all_provider_summaries(&self.quota_accounts, now_secs) {
            let short = QuotaMatcher::provider_short_name(&acc);
            let metric = QuotaMatcher::headline_metric(&acc, now_secs);
            if !metric.is_empty() {
                segments.push(format!("{} {}", short, metric));
            }
        }
        for sp in &self.token_speeds {
            if sp.is_live(now_secs) {
                segments.push(format!("{} {}", sp.provider, sp.compact_text()));
            }
        }
        for item in self.activity_feed.ticker_items(signals, now_secs, 6) {
            segments.push(format!("{} · {}", item.name, item.text));
        }
        self.marquee.set_segments(segments);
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

        let res = self.tiler.tile_ribbon_stage(
            &monitor,
            has_shelf,
            &self.base_order_ids,
            &self.pinned_ids,
            self.desired_columns,
            None,
            self.ribbon_offset,
            self.active_entity_id.as_deref(),
            &self.entities_by_id,
            backdrop_hwnd,
        );
        self.ribbon_offset = res.fitted.viewport.offset;

        // Refresh 40pt bottom rail pill layout for hit-testing & paint.
        let phys_layout = monitor.compute_physical_stage_layout(has_shelf);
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
        self.bottom_rail.layout_pills(
            rail_client,
            &res.fitted.viewport,
            &labels,
            self.active_entity_id.as_deref(),
            &streaming,
        );

        self.guardian.update_active_sets(
            true,
            self.tiler.active_tiled_hwnds.iter().copied(),
            std::iter::empty(),
        );
        Some(res)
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
            ChromeAction::SetViewMode(mode) => {
                self.view_mode = mode;
                if mode == ViewMode::Spatial {
                    self.pinned_monitor_id = None;
                    self.guardian.stage_active = false;
                }
            }
            ChromeAction::SetColumns(cols) => {
                self.desired_columns = cols.clamp(1, 3);
                self.view_mode = ViewMode::Stage;
                if self.desired_columns > 1 {
                    self.shelf_open = false;
                }
            }
            ChromeAction::ToggleTheme => {
                self.theme = WinPalette::toggle(self.theme);
            }
            ChromeAction::ToggleShelf => {
                if self.view_mode == ViewMode::Stage && self.desired_columns == 1 {
                    self.shelf_open = !self.shelf_open;
                }
            }
            ChromeAction::SelectEntity(id) => {
                self.active_entity_id = Some(id.clone());
                let bumped = FocusRailOrder::bump(self.focus_usage.get(&id), now_secs);
                self.focus_usage.insert(id.clone(), bumped);
                let vp = RibbonStrip::viewport(
                    &self.base_order_ids,
                    &self.pinned_ids,
                    self.desired_columns,
                    self.ribbon_offset,
                );
                self.ribbon_offset = RibbonStrip::offset_to_include_in_viewport(&id, &vp);
                if let Some(hwnd) = self.entities_by_id.get(&id).and_then(|e| e.window_id) {
                    let _ = self.tiler.ops.set_foreground(hwnd);
                }
            }
            ChromeAction::TogglePinEntity(id) => {
                let (next_pinned, _) = RibbonStrip::toggle_pin(&id, &self.pinned_ids);
                self.pinned_ids = next_pinned;
            }
            ChromeAction::ReorderRibbon { from_id, to_index } => {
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
                let vp = RibbonStrip::viewport(
                    &self.base_order_ids,
                    &self.pinned_ids,
                    self.desired_columns,
                    self.ribbon_offset,
                );
                self.ribbon_offset = RibbonStrip::step_in_viewport(&vp, delta);
            }
            ChromeAction::ScrollRibbonToFront => {
                self.ribbon_offset = 0;
            }
            ChromeAction::CycleMonitor => {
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
            ChromeAction::RestoreAllWindows => {
                let _ = self.tiler.restore_all_borrowed();
                self.view_mode = ViewMode::Spatial;
                self.pinned_monitor_id = None;
            }
            ChromeAction::Quit => {
                let _ = self.tiler.restore_all_borrowed();
                self.should_quit = true;
            }
        }
    }

    /// Produces a thread-safe snapshot for Win32 GDI+/GDI panel painting.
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
            marquee_text: self.marquee.ticker_text(),
            marquee_offset_px: self.marquee.scroll_offset_px,
            monitor_label,
            rail_items: self.bottom_rail.items.clone(),
            shelf_items: self.shelf.items().cloned().collect(),
            shelf_open: self.shelf_open && self.desired_columns == 1,
        }
    }
}

/// Resolves default `quotas.d` directory on Windows (`%USERPROFILE%\.config\macstage\quotas.d`
/// or `MACSTAGE_QUOTAS_DIR`).
pub fn default_quotas_dir() -> Option<PathBuf> {
    if let Ok(ov) = std::env::var("MACSTAGE_QUOTAS_DIR") {
        let t = ov.trim();
        if !t.is_empty() {
            return Some(PathBuf::from(t));
        }
    }
    let home = std::env::var("USERPROFILE")
        .or_else(|_| std::env::var("HOME"))
        .ok()?;
    Some(PathBuf::from(home).join(".config").join("macstage").join("quotas.d"))
}

/// Built-in cross-platform agent matching fallback when `config/agents.json` is not alongside `Stage.exe`.
pub fn default_agents_config() -> AgentsConfig {
    let embedded = include_str!("../../config/agents.json");
    AgentsConfig::from_json_bytes(embedded.as_bytes()).unwrap_or_default()
}
