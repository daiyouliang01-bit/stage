//! Release-mode microbenchmark harness matching `@verifier`'s Swift `-O` baseline workloads
//! (`baseline_metrics.md`) so exact ops/sec, ns/op, and Rust-vs-Swift speedups are directly comparable.

use std::collections::{HashMap, HashSet};
use std::hint::black_box;
use std::time::Instant;

use macstage_core::capability::{
    classify_foreground_activation, classify_window_role, fit_window_in_slot, neighbor_prewarm_ids,
    observe_actual_frame, plan_adaptive_columns, AdoptionGuard, CapabilityStore,
    ForegroundActivationInput, ResizableHint, TilingOp, TilingWavePlanner, WindowCapabilities,
    WindowRole, WindowStateFlags,
};
use macstage_core::feed::{
    compute_marquee_frame, extract_title_activity, AgentActivityFeed, AgentSignal,
    UniversalActivityFeed, UniversalAppSignal,
};
use macstage_core::journal::{JournalEntry, WindowJournal};
use macstage_core::layout::{DwmBorderInsets, StageLayout, TopBarPartition};
use macstage_core::merger::{EntityMerger, MergeInput};
use macstage_core::model::{
    AppWindowInfo, DiscoveredAgent, Rect, RunningApp, StoredMessage,
};
use macstage_core::quota::{
    match_entity_to_quota, parse_universal_quota_json, QuotaAccountInfo, QuotaEntityQuery,
    QuotaParser, QuotaWindowInfo,
};
use macstage_core::ribbon::{FocusRailCandidate, FocusRailOrder, FocusUsageStat, RibbonStrip};
use macstage_core::tail::TranscriptIncremental;

struct BenchResult {
    name: &'static str,
    iters: u64,
    ns_per_op: f64,
    ops_per_sec: f64,
    swift_baseline_ns: Option<f64>,
}

fn run_bench<F: FnMut()>(
    name: &'static str,
    iters: u64,
    swift_baseline_ns: Option<f64>,
    mut f: F,
) -> BenchResult {
    // Warmup
    for _ in 0..(iters / 20).clamp(10, 5_000) {
        f();
    }
    let start = Instant::now();
    for _ in 0..iters {
        f();
    }
    let elapsed_ns = start.elapsed().as_nanos() as f64;
    let ns_per_op = elapsed_ns / (iters as f64);
    let ops_per_sec = 1e9 / ns_per_op;
    BenchResult {
        name,
        iters,
        ns_per_op,
        ops_per_sec,
        swift_baseline_ns,
    }
}

fn main() {
    let mut results: Vec<BenchResult> = Vec::new();

    // 1. EntityMerger.merge (20 agents / 60 running apps / 500 messages)
    {
        let agents: Vec<DiscoveredAgent> = (0..20)
            .map(|i| DiscoveredAgent {
                id: format!("agent-a{}", i),
                name: format!("Agent {}", i),
                bundle_id: format!("com.agent.a{}", i),
                app_path: Some(format!("/Applications/Agent{}.app", i)),
                mode_label: "Workspace Agent".to_string(),
                cwd: None,
                cli_command: None,
                source: "config".to_string(),
                running: true,
            })
            .collect();
        let running_apps: Vec<RunningApp> = (0..60)
            .map(|i| {
                let bid = if i < 20 {
                    format!("com.agent.a{}", i)
                } else {
                    format!("com.vendor.App.Number.{}", i)
                };
                let wins = if i % 5 == 0 {
                    vec![
                        AppWindowInfo {
                            window_id: (i * 10 + 1) as u64,
                            title: format!("Main Window {} - Workspace", i),
                            bounds: Rect::new(0.0, 0.0, 900.0, 700.0),
                        },
                        AppWindowInfo {
                            window_id: (i * 10 + 2) as u64,
                            title: format!("Secondary {} - Docs", i),
                            bounds: Rect::new(100.0, 100.0, 800.0, 600.0),
                        },
                    ]
                } else {
                    vec![AppWindowInfo {
                        window_id: (i * 10 + 1) as u64,
                        title: format!("Window {}", i),
                        bounds: Rect::new(0.0, 0.0, 900.0, 700.0),
                    }]
                };
                RunningApp {
                    pid: (1000 + i) as u32,
                    name: format!("App {}", i),
                    bundle_id: bid,
                    app_path: format!("/Applications/App{}.app", i),
                    is_active: i == 0,
                    window_count: wins.len(),
                    primary_window_id: wins.first().map(|w| w.window_id),
                    window_title: wins[0].title.clone(),
                    bounds: Some(wins[0].bounds),
                    windows: Some(wins),
                }
            })
            .collect();
        let messages: Vec<StoredMessage> = (0..500)
            .map(|i| StoredMessage {
                id: format!("msg-{}", i),
                entity_id: format!("agent-a{}", i % 20),
                sub_id: String::new(),
                role: "assistant".to_string(),
                author: "Agent".to_string(),
                text: format!("Completed step {} successfully with zero regressions", i),
                time_label: "12:00".to_string(),
                status: if i == 499 { "streaming".to_string() } else { "final".to_string() },
                progress: None,
                attachments: None,
                created_at: 1_700_000_000.0 + (i as f64),
            })
            .collect();
        let input = MergeInput {
            agents,
            running_apps,
            messages,
            running_agent_ids: HashSet::new(),
            window_aliases: HashMap::new(),
            last_active_at_by_id: HashMap::new(),
            project_root: "/workspace".to_string(),
            now: 1_700_000_500.0,
        };
        results.push(run_bench(
            "EntityMerger.merge (20a/60app/500msg)",
            5_000,
            Some(562_806.2),
            || {
                let out = EntityMerger::merge(black_box(&input));
                black_box(out.entities.len());
            },
        ));
    }

    // 2. StageLayout.fitRibbonColumnsZeroOverlap (+ zero-alloc buffer reuse variant)
    {
        let slot = Rect::new(12.0, 46.0, 1416.0, 670.0);
        let mins = [468.0, 468.0, 468.0];
        results.push(run_bench(
            "StageLayout.fitRibbonColumnsZeroOverlap",
            500_000,
            Some(182.7),
            || {
                let cols = StageLayout::fit_ribbon_columns_zero_overlap(
                    black_box(slot),
                    black_box(&mins),
                    StageLayout::MIN_RIBBON_COLUMN_WIDTH,
                );
                black_box(cols);
            },
        ));
        let mut scratch = Vec::with_capacity(4);
        results.push(run_bench(
            "StageLayout.fitRibbonColumnsInto (0-alloc)",
            2_000_000,
            Some(182.7),
            || {
                let ok = StageLayout::fit_ribbon_columns_into(
                    black_box(slot),
                    black_box(&mins),
                    StageLayout::MIN_RIBBON_COLUMN_WIDTH,
                    &mut scratch,
                );
                black_box((ok, scratch.len()));
            },
        ));
    }

    // 3. StageLayout.clampPopupRect
    {
        let stage = Rect::new(0.0, 30.0, 1440.0, 870.0);
        let safe = Rect::new(12.0, 156.0, 1416.0, 621.0);
        let popup = Rect::new(300.0, 38.0, 700.0, 500.0);
        results.push(run_bench(
            "StageLayout.clampPopupRect",
            2_000_000,
            Some(31.7),
            || {
                let r = StageLayout::clamp_popup_rect(black_box(popup), black_box(safe), black_box(stage));
                black_box(r);
            },
        ));
    }

    // 4. RibbonStrip.fitViewport (30 items)
    {
        let all: Vec<String> = (0..30).map(|i| format!("ent-{}", i)).collect();
        let pinned: Vec<String> = vec!["ent-0".to_string(), "ent-1".to_string()];
        let slot = Rect::new(12.0, 46.0, 1416.0, 639.0);
        results.push(run_bench(
            "RibbonStrip.fitViewport (30 items)",
            100_000,
            Some(29_454.5),
            || {
                let fitted = RibbonStrip::fit_viewport(
                    black_box(&all),
                    black_box(&pinned),
                    3,
                    Some(3),
                    5,
                    Some("ent-10"),
                    slot,
                    |id| if id == "ent-0" { 600.0 } else { 420.0 },
                );
                black_box(fitted.viewport.cap);
            },
        ));
    }

    // 5. FocusRailOrder.order (100 candidates)
    {
        let now = 1_700_000_000.0;
        let items: Vec<FocusRailCandidate> = (0..100)
            .map(|i| FocusRailCandidate {
                id: format!("app-{}", i),
                name: format!("Workspace App {}", i),
                is_active: i == 3,
                is_streaming: i % 19 == 0,
                unread_count: if i % 11 == 0 { 2 } else { 0 },
                is_running: i < 80,
                has_window: i < 65,
                last_active_at: now - (i as f64) * 37.0,
            })
            .collect();
        let mut usage = HashMap::new();
        for i in 0..100 {
            usage.insert(
                format!("app-{}", i),
                FocusUsageStat {
                    score: ((i * 7) % 25) as f64,
                    last: now - (i as f64) * 3600.0,
                },
            );
        }
        results.push(run_bench(
            "FocusRailOrder.order (100 candidates)",
            50_000,
            Some(80_161.6),
            || {
                let ordered = FocusRailOrder::order(black_box(&items), black_box(&usage), now);
                black_box(ordered.len());
            },
        ));
    }

    // 6. TranscriptIncremental.split64KB (2 chunks)
    {
        let mut payload = Vec::with_capacity(66_000);
        let mut i = 0;
        while payload.len() < 65_536 {
            let line = format!(
                "{{\"type\":\"PLANNER_RESPONSE\",\"id\":\"turn-{}\",\"content\":\"处理中文与性能基准测试数据 🚀 step {}\"}}\n",
                i, i
            );
            payload.extend_from_slice(line.as_bytes());
            i += 1;
        }
        let split_at = payload.len() / 2 + 3;
        let c1 = &payload[..split_at];
        let c2 = &payload[split_at..];
        results.push(run_bench(
            "TranscriptIncremental.split64KB (2ch)",
            20_000,
            Some(339_185.7),
            || {
                let (l1, rem) = TranscriptIncremental::split_complete_jsonl_lines(&[], black_box(c1), false, 2_000_000);
                let (l2, rem2) = TranscriptIncremental::split_complete_jsonl_lines(&rem, black_box(c2), false, 2_000_000);
                black_box(l1.len() + l2.len() + rem2.len());
            },
        ));
    }

    // 7. QuotaParser.parse (4 accounts JSON)
    {
        let json = r#"{
          "codex/a@b.com": {"at": "2026-12-06T06:31:10.123456+08:00",
            "quota": {"provider": "codex", "name": "Codex", "user": "alice1234@example.com", "plan": "plus",
              "windows": [{"name": "5 hours", "used": 12.5, "resetsAt": "2026-12-06T02:00:00Z"},
                          {"name": "7 days", "used": 7, "resetsAt": "2026-12-10T00:00:00Z"}]}},
          "antigravity/x": {"at": "2026-11-15T21:39:19.399032+08:00",
            "quota": {"provider": "antigravity", "name": "Antigravity", "user": "x@y.com",
              "windows": [{"name": "Gemini 3 Flash", "used": 0, "family": "Gemini", "pool": "Gemini"},
                          {"name": "7 days", "used": 5.7, "pool": "Gemini"},
                          {"name": "5 hours", "used": 0, "pool": "Claude & GPT"}]}},
          "bridge/k": {"at": "2026-11-14T23:16:28+08:00",
            "quota": {"provider": "antigravity-bridge", "windows": [{"name": "Claude & GPT · 7 days", "used": 44.6}]}},
          "empty/z": {"at": "2026-11-01T00:00:00Z", "quota": {"provider": "deepseek", "windows": []}}
        }"#
        .as_bytes();
        results.push(run_bench(
            "QuotaParser.parse (4 accounts JSON)",
            50_000,
            Some(888_255.9),
            || {
                let parsed = QuotaParser::parse_magpie_quotas(black_box(json));
                black_box(parsed.len());
            },
        ));
    }

    // 8. AgentActivityFeed.ingest + ticker (50 signals)
    {
        let sigs_a: Vec<AgentSignal> = (0..50)
            .map(|i| AgentSignal {
                id: format!("agent-{}", i),
                name: format!("Agent {}", i),
                is_streaming: i % 7 == 0,
                unread_count: i % 4,
                last_turn_id: Some(format!("t-{}", i)),
                last_turn_role: Some(if i % 3 == 0 { "user" } else { "assistant" }.to_string()),
                last_assistant_preview: "done".to_string(),
                session_updated_at: 1_700_000_000.0,
            })
            .collect();
        let mut sigs_b = sigs_a.clone();
        sigs_b[1].is_streaming = true;
        sigs_b[2].last_turn_id = Some("t-new".to_string());
        sigs_b[3].unread_count += 1;
        let mut feed = AgentActivityFeed::new();
        feed.ingest(&sigs_a, 1_700_000_010.0);
        let mut toggle = false;
        let mut ts = 1_700_000_020.0;
        results.push(run_bench(
            "AgentActivityFeed.ingest+ticker (50)",
            50_000,
            Some(25_359.3),
            || {
                toggle = !toggle;
                ts += 1.0;
                let s = if toggle { &sigs_b } else { &sigs_a };
                feed.ingest(black_box(s), ts);
                let items = feed.ticker_items(black_box(s), ts, 8);
                black_box(items.len());
            },
        ));
    }

    // 9. Cross-platform Windows DWM compensation + WindowJournal in-memory ops
    {
        let vis = Rect::new(100.0, 100.0, 703.0, 866.0);
        let insets = DwmBorderInsets { left: 7.0, top: 0.0, right: 7.0, bottom: 7.0 };
        results.push(run_bench(
            "DwmBorderInsets.compensate+visible",
            2_000_000,
            None,
            || {
                let outer = insets.compensate_target(black_box(vis));
                let back = insets.visible_from_outer(outer);
                black_box(back);
            },
        ));

        let entry = JournalEntry {
            entity_id: "app-chrome".to_string(),
            pid: 4242,
            process_started_at: None,
            bundle_id: Some("chrome.exe".to_string()),
            window_handle: Some(0xBEEF),
            window_title: "Chrome".to_string(),
            x: 100.0,
            y: 100.0,
            width: 1200.0,
            height: 800.0,
            dpi_scale: Some(1.5),
            was_maximized: Some(false),
            was_minimized: Some(false),
        };
        let mut j = WindowJournal::new();
        results.push(run_bench(
            "WindowJournal.borrow+return cycle",
            200_000,
            None,
            || {
                let g = j.bump_generation();
                j.record_borrow(black_box(entry.clone()));
                black_box(j.mark_returned_if_generation("app-chrome", g));
            },
        ));
    }

    // 10. Round 2 Universal Stranger-App Benchmarks (capability, universal quota, marquee)
    {
        let slot = Rect::new(12.0, 60.0, 1416.0, 800.0);
        let mut caps_aspect = WindowCapabilities::new();
        caps_aspect.aspect_ratio = Some(16.0 / 9.0);
        results.push(run_bench(
            "Capability.fit_window_in_slot (16:9)",
            2_000_000,
            None,
            || {
                black_box(fit_window_in_slot(black_box(slot), black_box(&caps_aspect)));
            },
        ));

        let mut caps_fixed = WindowCapabilities::new();
        caps_fixed.fixed_w = Some(420.0);
        caps_fixed.fixed_h = Some(560.0);
        let caps_3 = [caps_fixed, caps_aspect.clone(), WindowCapabilities::new()];
        results.push(run_bench(
            "Capability.plan_adaptive_columns (3-col)",
            500_000,
            None,
            || {
                black_box(plan_adaptive_columns(
                    black_box(slot),
                    black_box(&caps_3),
                    3,
                    StageLayout::MIN_RIBBON_COLUMN_WIDTH,
                ));
            },
        ));

        let mut learn_caps = WindowCapabilities::new();
        let req_r = Rect::new(0.0, 0.0, 700.0, 800.0);
        let act_r = Rect::new(0.0, 0.0, 700.0, 800.0);
        results.push(run_bench(
            "Capability.observe_actual_frame (settled)",
            2_000_000,
            None,
            || {
                black_box(observe_actual_frame(
                    &mut learn_caps,
                    black_box(req_r),
                    black_box(act_r),
                    ResizableHint::unknown(),
                ));
            },
        ));

        let parent = Some(Rect::new(0.0, 0.0, 1200.0, 800.0));
        results.push(run_bench(
            "Capability.classify_window_role",
            2_000_000,
            None,
            || {
                black_box(classify_window_role(
                    false,
                    true,
                    false,
                    false,
                    black_box(Rect::new(200.0, 200.0, 420.0, 300.0)),
                    parent,
                ));
            },
        ));

        let raw_univ_q = br#"{"provider":"openrouter","used":350,"limit":1000,"tok_s":88.5,"balance":12.4,"currency":"USD","matchAliases":["OpenRouter"],"bundleIds":["com.openrouter.app"],"processNames":["OpenRouter.exe"]}"#;
        results.push(run_bench(
            "Quota.parse_universal_quota_json",
            50_000,
            None,
            || {
                let b = parse_universal_quota_json(black_box(raw_univ_q), Some(1_750_000_000.0), "or.json");
                black_box(b.accounts.len());
            },
        ));

        let accounts: Vec<QuotaAccountInfo> = (0..20)
            .map(|i| QuotaAccountInfo {
                id: format!("q-{}", i),
                provider: format!("tool{}", i),
                name: format!("Tool {}", i),
                process_names: vec![format!("Tool{}.exe", i)],
                windows: vec![QuotaWindowInfo::new(format!("w{}", i), "5h", None, 25.0, None, None, None)],
                ..Default::default()
            })
            .collect();
        let query = QuotaEntityQuery {
            bundle_id: Some("com.vendor.Tool17"),
            process_name: Some("C:\\Apps\\Tool17.exe"),
            app_name: "Tool 17",
            window_title: Some("Workspace"),
            bound_provider: None,
        };
        results.push(run_bench(
            "Quota.match_entity_to_quota (20 accts)",
            50_000,
            None,
            || {
                let hits = match_entity_to_quota(black_box(&query), black_box(&accounts));
                black_box(hits.len());
            },
        ));

        results.push(run_bench(
            "Feed.extract_title_activity",
            500_000,
            None,
            || {
                black_box(extract_title_activity(
                    Some("Blender - Rendering 67%"),
                    black_box("Blender - Rendering 68%"),
                    Some("3"),
                    None,
                    false,
                ));
            },
        ));

        let mut ufeed = UniversalActivityFeed::new();
        let usigs: Vec<UniversalAppSignal> = (0..100)
            .map(|i| UniversalAppSignal {
                entity_id: format!("app-{}", i),
                app_name: format!("App {}", i),
                window_title: if i % 10 == 0 {
                    format!("Downloading {}%", (i * 7) % 99 + 1)
                } else if i % 7 == 0 {
                    "(3) Inbox".to_string()
                } else {
                    "Workspace".to_string()
                },
                is_busy: i % 10 == 0,
                ..Default::default()
            })
            .collect();
        ufeed.ingest(&usigs, 1000.0);
        results.push(run_bench(
            "Feed.UniversalActivityFeed (100 apps)",
            2_000,
            None,
            || {
                ufeed.ingest(black_box(&usigs), 1005.0);
                let items = ufeed.ticker_items(black_box(&usigs), 1005.0, 12);
                black_box(items.len());
            },
        ));

        results.push(run_bench(
            "Feed.compute_marquee_frame (5K width)",
            2_000_000,
            None,
            || {
                black_box(compute_marquee_frame(
                    black_box(5120.0),
                    black_box(240.0),
                    black_box(40.0),
                    black_box(123.456),
                    black_box(42.0),
                ));
            },
        ));
    }

    // 11. Round 3 1000x Adaptation Benchmarks (TopBarPartition, CapabilityStore, Waves, AdoptionFSM)
    {
        results.push(run_bench(
            "Layout.TopBarPartition.compute (1440pt)",
            2_000_000,
            None,
            || {
                black_box(TopBarPartition::compute(
                    black_box(1440.0),
                    true,
                    true,
                    true,
                    true,
                    false,
                ));
            },
        ));

        let mut store = CapabilityStore::new();
        let mut term_caps = WindowCapabilities::new();
        term_caps.grid_step_w = Some(9.0);
        term_caps.grid_step_h = Some(18.0);
        term_caps.grid_base_w = Some(16.0);
        term_caps.grid_base_h = Some(28.0);
        term_caps.converged = true;
        store.put("com.apple.Terminal", 2000, term_caps.clone(), 1_750_000_000.0, 1.0);
        let slot = Rect::new(0.0, 40.0, 717.0, 816.0);
        results.push(run_bench(
            "CapabilityStore.warm_fit (terminal grid)",
            1_000_000,
            None,
            || {
                black_box(store.warm_fit(
                    black_box("com.apple.Terminal"),
                    2000,
                    black_box(slot),
                    1_750_000_100.0,
                ));
            },
        ));

        let ops: Vec<TilingOp> = (0..6)
            .map(|i| TilingOp {
                entity_id: format!("app-{}", i),
                pid: 1000 + (i as u32 % 3),
                window_handle: Some(500 + i as u64),
                target_rect: Rect::new((i as f64) * 480.0, 40.0, 476.0, 816.0),
                state_flags: WindowStateFlags::default(),
                is_sink: false,
            })
            .collect();
        results.push(run_bench(
            "Capability.TilingWavePlanner (6 ops/3pid)",
            500_000,
            None,
            || {
                let plan = TilingWavePlanner::plan_waves(42, black_box(&ops));
                black_box(plan.waves.len());
            },
        ));

        let ordered: Vec<String> = (0..20).map(|i| format!("ent-{}", i)).collect();
        results.push(run_bench(
            "Capability.neighbor_prewarm_ids (20)",
            500_000,
            None,
            || {
                let ids = neighbor_prewarm_ids(black_box(&ordered), 5, 3);
                black_box(ids.len());
            },
        ));

        let act_input = ForegroundActivationInput {
            stage_active: true,
            is_own_stage_app: false,
            is_accessory_or_overlay: false,
            is_on_stage_display: true,
            within_programmatic_grace: false,
            is_manageable_regular_window: true,
            window_role: WindowRole::Main,
            state_flags: WindowStateFlags::default(),
            entity_id: Some("app-com-apple-systempreferences".to_string()),
            window_id: 9001,
            visible_tiled_entity_ids: vec!["app-deepseek".to_string()],
            visible_tiled_pids: vec![1001],
            foreground_pid: 2002,
        };
        results.push(run_bench(
            "Capability.classify_foreground_activation",
            1_000_000,
            None,
            || {
                black_box(classify_foreground_activation(black_box(&act_input)));
            },
        ));

        let mut guard = AdoptionGuard::new();
        let mut ts = 1_000.0;
        results.push(run_bench(
            "Capability.AdoptionGuard.evaluate",
            500_000,
            None,
            || {
                ts += 1.0;
                black_box(guard.evaluate(black_box(act_input.clone()), ts));
            },
        ));
    }

    println!("====================================================================================================");
    println!("macstage-core Release Benchmarks (vs Swift -O Baseline from baseline_metrics.md)");
    println!("====================================================================================================");
    println!(
        "{:<42} {:>9} {:>12} {:>14} {:>10} {:>9}",
        "Benchmark", "Iters", "Rust Latency", "Throughput", "Swift -O", "Speedup"
    );
    println!("----------------------------------------------------------------------------------------------------");
    for r in &results {
        let rust_lat = if r.ns_per_op >= 1000.0 {
            format!("{:.2} µs", r.ns_per_op / 1000.0)
        } else {
            format!("{:.1} ns", r.ns_per_op)
        };
        let (sw_str, sp_str) = match r.swift_baseline_ns {
            Some(sw) => {
                let sw_fmt = if sw >= 1000.0 {
                    format!("{:.1} µs", sw / 1000.0)
                } else {
                    format!("{:.1} ns", sw)
                };
                (sw_fmt, format!("{:.1}x", sw / r.ns_per_op))
            }
            None => ("—".to_string(), "—".to_string()),
        };
        println!(
            "{:<42} {:>9} {:>12} {:>11.0} op/s {:>10} {:>9}",
            r.name, r.iters, rust_lat, r.ops_per_sec, sw_str, sp_str
        );
    }
    println!("====================================================================================================");
}
