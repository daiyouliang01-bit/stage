use macstage_core::{layout::DwmBorderInsets, model::Rect, pbt::check_property};
use stage_win::engine::{
    journal::StageJournal,
    tiler::{MockWin32Ops, MockWindowState, StageTiler},
};
use std::{
    fs,
    path::PathBuf,
    sync::atomic::{AtomicUsize, Ordering},
};

struct Fixture(PathBuf);
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn generated(name: &str, test: impl Fn(&mut StageTiler<MockWin32Ops>, u64) -> Result<(), String>) {
    static SEQ: AtomicUsize = AtomicUsize::new(0);
    check_property(
        name,
        80,
        238,
        |r| r.gen_range_usize(1, 4097) as u64,
        |n| if *n > 1 { vec![1, *n / 2] } else { vec![] },
        |&n| {
            let dir = std::env::temp_dir().join(format!(
                "restore-prop-{}-{}",
                std::process::id(),
                SEQ.fetch_add(1, Ordering::Relaxed)
            ));
            fs::create_dir(&dir).unwrap();
            let fixture = Fixture(dir);
            let mut t = StageTiler::new(MockWin32Ops::default(), fixture.0.join("journal.json"));
            t.journal.bump_generation();
            t.ops.insert(MockWindowState::new(
                n,
                Rect::new(5., 5., 700., 400.),
                DwmBorderInsets::ZERO,
            ));
            test(&mut t, n)
        },
    )
}

fn borrow(t: &mut StageTiler<MockWin32Ops>, n: u64) -> std::io::Result<bool> {
    t.journal.record_borrow_window(
        "a",
        42,
        None,
        n,
        "a",
        Rect::new(-(n as f64), 20., 800., 600.),
        1.,
        false,
    )
}

#[test]
fn prop_restore_01_stale_request_never_moves_a_reborrowed_window() {
    generated("stale", |t, n| {
        borrow(t, n).unwrap();
        let old = t.journal.current_generation();
        for _ in 0..(n % 7 + 1) {
            t.journal.bump_generation();
        }
        borrow(t, n).unwrap();
        if t.return_single_window("a", old)
            || t.ops.restore_calls != 0
            || t.ops.windows[&n].move_count != 0
            || !t.journal.contains("a")
        {
            return Err("stale request had side effects".into());
        }
        let generation = t.journal.current_generation();
        t.journal.bump_generation(); // another window changed, 'a' is still eligible
        if !t.return_single_window("a", generation)
            || t.ops.windows[&n].outer_rect.x != -(n as f64)
            || t.journal.contains("a")
        {
            return Err("valid return failed".into());
        }
        Ok(())
    });
}

#[test]
fn prop_restore_02_failed_return_is_retryable() {
    generated("retry", |t, n| {
        borrow(t, n).unwrap();
        t.ops.windows.get_mut(&n).unwrap().is_elevated = true;
        let g = t.journal.current_generation();
        if t.return_single_window("a", g)
            || !t.journal.contains("a")
            || !StageJournal::open_or_new(t.journal.path().to_owned())
                .unwrap()
                .contains("a")
        {
            return Err("lost original geometry after denied move".into());
        }
        t.ops.windows.get_mut(&n).unwrap().is_elevated = false;
        if !t.return_single_window("a", g)
            || t.return_single_window("a", g)
            || t.ops.windows[&n].outer_rect.x != -(n as f64)
        {
            return Err("retry not exactly once".into());
        }
        Ok(())
    });
}

#[test]
fn prop_restore_03_failed_save_cannot_poison_the_next_borrow() {
    generated("save", |t, n| {
        fs::create_dir(t.journal.path()).unwrap(); // directory cannot be replaced by a file
        if borrow(t, n).is_ok() || t.journal.contains("a") {
            return Err("failed write became a live borrow".into());
        }
        fs::remove_dir(t.journal.path()).unwrap();
        if !borrow(t, n).unwrap() || !t.journal.path().is_file() {
            return Err("retry never reached disk".into());
        }
        Ok(())
    });
}

fn entity(hwnd: u64) -> macstage_core::model::StageEntity {
    use macstage_core::model::{StageEntity, StageEntityKind};
    StageEntity {
        id: "a".into(),
        base_id: "a".into(),
        pid: 42,
        name: "A".into(),
        kind: StageEntityKind::DesktopApp,
        bundle_id: "com.test".into(),
        app_path: None,
        cli_command: None,
        cwd: None,
        mode_label: String::new(),
        window_id: Some(hwnd),
        window_title: "A".into(),
        window_bounds: None,
        window_badge: None,
        window_count: 1,
        is_active: true,
        last_active_at: 0.,
        is_running: true,
        is_streaming: false,
        unread_count: 0,
        summary: String::new(),
        active_sub_id: String::new(),
    }
}

#[test]
fn prop_restore_04_no_focus_or_tile_without_a_durable_original() {
    generated("before effect", |t, n| {
        fs::create_dir(t.journal.path()).unwrap();
        let e = entity(n);
        let monitor = stage_win::platform::monitors::WinMonitor::simulated(
            "test",
            Rect::new(0., 0., 1920., 1080.),
            40.,
            100,
            true,
        );
        let state = t.ops.windows.get_mut(&n).unwrap();
        state.is_iconic = n % 3 == 0;
        state.is_zoomed = n % 3 == 1;
        if n % 3 != 2 && t.prepare_window_for_focus(&e, Some(&monitor)) {
            return Err("focus despite failed save".into());
        }
        let _ = t.tile_ribbon_stage(
            &monitor,
            false,
            &["a".into()],
            &[],
            1,
            None,
            0,
            Some("a"),
            &[("a".into(), e)].into(),
            None,
        );
        if t.ops.restore_calls != 0 || t.ops.windows[&n].move_count != 0 || t.journal.contains("a")
        {
            return Err("mutation before durable borrow".into());
        }
        Ok(())
    });
}

#[test]
fn prop_restore_05_only_retry_failed_live_windows_after_restart() {
    generated("partial", |t, n| {
        borrow(t, n).unwrap();
        let other = n + 5000;
        t.ops.insert(MockWindowState::new(
            other,
            Rect::new(10., 10., 600., 400.),
            DwmBorderInsets::ZERO,
        ));
        t.journal
            .record_borrow_window(
                "b",
                45,
                None,
                other,
                "b",
                Rect::new(30., 20., 800., 600.),
                1.,
                false,
            )
            .unwrap();
        t.ops.windows.get_mut(&n).unwrap().is_elevated = true;
        let path = t.journal.path().to_owned();
        if t.restore_all_borrowed() != 1 || !t.journal.contains("a") || t.journal.contains("b") {
            return Err("bulk acknowledgement mismatch".into());
        }
        let mut next = StageTiler::new(std::mem::take(&mut t.ops), path.clone());
        if next.recover_crashed_session() != 0 || !path.exists() || !next.journal.contains("a") {
            return Err("lost denied restore on restart".into());
        }
        next.ops.windows.get_mut(&n).unwrap().is_elevated = false;
        if next.restore_all_borrowed() != 1
            || path.exists()
            || next.ops.windows[&other].move_count != 1
            || next.ops.windows[&n].outer_rect.x != -(n as f64)
        {
            return Err("wrong replay".into());
        }
        Ok(())
    });
}

#[test]
fn prop_restore_06_reused_display_id_cannot_authorize_a_different_handle() {
    generated("identity", |t, n| {
        borrow(t, n).unwrap();
        let other = n + 5000;
        t.ops.insert(MockWindowState::new_minimized(
            other,
            Rect::new(5., 5., 600., 400.),
            DwmBorderInsets::ZERO,
        ));
        if t.prepare_window_for_focus(&entity(other), None)
            || t.ops.restore_calls != 0
            || t.journal.get("a").unwrap().window_handle != Some(n)
        {
            return Err("borrow crossed window identity".into());
        }
        Ok(())
    });
}

#[test]
fn prop_restore_07_recovery_can_drain_a_loaded_journal_exactly_once() {
    generated("loaded retry", |t, n| {
        borrow(t, n).unwrap();
        if t.recover_crashed_session() != 1
            || t.recover_crashed_session() != 0
            || t.ops.windows[&n].move_count != 1
            || t.ops.windows[&n].outer_rect.x != -(n as f64)
            || t.journal.path().exists()
        {
            return Err("loaded journal not drained once".into());
        }
        Ok(())
    });
}

#[test]
fn prop_restore_08_refused_preparation_does_not_publish_focus_or_adoption() {
    use macstage_core::model::{ThemeTone, ViewMode};
    use stage_win::{
        app::{LaunchConfig, StageApp},
        ui::chrome::ChromeAction,
    };
    generated("refused selection", |t, n| {
        fs::create_dir(t.journal.path()).unwrap();
        let cfg = LaunchConfig {
            theme: ThemeTone::Dusk,
            columns: 1,
            initial_mode: ViewMode::Stage,
            journal_path: t.journal.path().to_owned(),
            capabilities_path: None,
            agents_config_path: None,
            quotas_dir: None,
        };
        t.ops.windows.get_mut(&n).unwrap().is_iconic = true;
        let mut app = StageApp::new(9999, cfg, std::mem::take(&mut t.ops));
        app.set_monitors(vec![stage_win::platform::monitors::WinMonitor::simulated(
            "test", Rect::new(0., 0., 1920., 1080.), 40., 100, true,
        )]);
        app.entities_by_id.insert("a".into(), entity(n));
        app.entities.push(entity(n));
        app.base_order_ids.push("a".into());
        app.handle_action(ChromeAction::SelectEntity("a".into()), 1.);
        if app.tiler.ops.foreground_hwnd.is_some()
            || app.active_entity_id.is_some()
            || !app.focus_usage.is_empty()
        {
            return Err("selection published despite failed preparation".into());
        }
        if app
            .adopt_external_window(n, 42, Some("a"), None, None, 2.)
            .is_some()
            || app.auto_adopted_count != 0
            || app.active_entity_id.is_some()
        {
            return Err("adoption published despite failed preparation".into());
        }
        fs::remove_dir(app.tiler.journal.path()).unwrap();
        app.handle_action(ChromeAction::SelectEntity("a".into()), 3.);
        if !app.has_pending_stage_focus() || app.tiler.ops.foreground_hwnd.is_some()
            || !app.tiler.journal.path().is_file() {
            return Err("expected durable original and deferred focus before tiling".into());
        }
        app.sync_stage_tiling(None).ok_or("no layout after retry")?;
        if app.tiler.ops.foreground_hwnd != Some(n) || !app.tiler.journal.path().is_file() {
            return Err("selection did not resume".into());
        }
        Ok(())
    });
}

fn make_app(t: &mut StageTiler<MockWin32Ops>) -> stage_win::app::StageApp<MockWin32Ops> {
    use macstage_core::model::{ThemeTone, ViewMode};
    use stage_win::app::{LaunchConfig, StageApp};
    let mut app = StageApp::new(9999, LaunchConfig {
        theme: ThemeTone::Dusk,
        columns: 2,
        initial_mode: ViewMode::Stage,
        journal_path: t.journal.path().to_owned(),
        capabilities_path: None,
        agents_config_path: None,
        quotas_dir: None,
    }, std::mem::take(&mut t.ops));
    app.set_monitors(vec![stage_win::platform::monitors::WinMonitor::simulated(
        "test", Rect::new(0., 0., 1920., 1080.), 40., 100, true,
    )]);
    app
}

fn discovered(n: u64) -> stage_win::platform::windows::DiscoveredWindow {
    use stage_win::platform::windows::{DiscoveredWindow, WindowStyleProbe};
    let mon = stage_win::platform::monitors::WinMonitor::simulated(
        "test", Rect::new(0., 0., 1920., 1080.), 40., 100, true,
    );
    DiscoveredWindow::simulated(
        n, 42, "Notepad", "Same", "Notepad", Rect::new(n as f64, 5., 700., 400.),
        DwmBorderInsets::ZERO, mon.dpi, WindowStyleProbe::standard_resizable(), false,
    )
}

#[test]
fn prop_restore_09_cancelled_close_preserves_card_and_durable_original() {
    use stage_win::ui::chrome::ChromeAction;
    generated("close prompt", |t, n| {
        let mut app = make_app(t);
        app.refresh_windows(&[discovered(n)], Some(n), 1.);
        app.sync_stage_tiling(None).unwrap();
        let id = app.entities[0].id.clone();
        let path = app.tiler.journal.path().to_owned();
        app.tiler.ops.defer_close = true;
        app.handle_action(ChromeAction::QuitEntity(id.clone()), 2.);
        if app.tiler.ops.close_requests != [n] || !app.entities_by_id.contains_key(&id)
            || !app.tiler.journal.contains(&id)
            || !StageJournal::open_or_new(path.clone()).unwrap().contains(&id) {
            return Err("posted close lost a live window or journal".into());
        }
        for i in 0..n%5 {
            app.refresh_windows(&[discovered(n)], Some(n), 3. + i as f64);
        }
        if n % 2 == 0 {
            if app.tiler.restore_all_borrowed() != 1 || app.tiler.ops.windows[&n].outer_rect.x != 5. {
                return Err("cancelled close lost original".into());
            }
        } else {
            app.tiler.ops.windows.remove(&n);
            app.refresh_windows(&[], None, 11.);
            app.refresh_windows(&[], None, 12.);
            if app.tiler.journal.contains(&id) || app.tiler.ops.restore_calls != 0 {
                return Err("confirmed destruction not reconciled".into());
            }
        }
        if path.exists() { return Err("acknowledged entry remained on disk".into()); }
        Ok(())
    });
}

#[test]
fn prop_restore_10_a_partial_resize_is_not_acknowledged() {
    generated("geometry readback", |t, n| {
        borrow(t, n).unwrap();
        t.ops.windows.get_mut(&n).unwrap().hard_min_visible_width_px = 802. + n as f64;
        let gen = t.journal.current_generation();
        if t.return_single_window("a", gen) || !t.journal.path().is_file() {
            return Err("successful API call hid width mismatch".into());
        }
        t.ops.windows.get_mut(&n).unwrap().hard_min_visible_width_px = 0.;
        if !t.return_single_window("a", gen) || t.ops.windows[&n].move_count != 2 {
            return Err("partial restore not retried".into());
        }
        Ok(())
    });
}

#[test]
fn prop_restore_11_normal_sibling_cannot_consume_another_borrow() {
    generated("cross handle", |t, n| {
        borrow(t, n).unwrap();
        let other = n + 5000;
        t.ops.insert(MockWindowState::new(other, Rect::new(10., 20., 500., 600.), DwmBorderInsets::ZERO));
        if t.prepare_window_for_focus(&entity(other), None)
            || t.quit_entity_window("a", 42, 9999, other)
            || !t.ops.close_requests.is_empty() || !t.journal.contains("a") {
            return Err("another live sibling accepted under borrowed ID".into());
        }
        if t.journal.record_borrow_window("b", 42, None, n, "b", Rect::new(0., 0., 300., 200.), 1., false).is_ok() {
            return Err("same handle acquired two independent originals".into());
        }
        Ok(())
    });
}

#[test]
fn prop_restore_12_lost_observation_and_sibling_exit_preserve_surviving_borrow() {
    generated("survivor", |t, n| {
        let other = n + 5000;
        t.ops.insert(MockWindowState::new(other, Rect::new(10., 20., 500., 600.), DwmBorderInsets::ZERO));
        let mut app = make_app(t);
        app.refresh_windows(&[discovered(n), discovered(other)], Some(n), 1.);
        app.sync_stage_tiling(None).unwrap();
        let id = app.entities.iter().find(|e| e.window_id == Some(other)).unwrap().id.clone();
        if n % 2 == 0 { app.refresh_windows(&[], None, 2.); }
        app.tiler.ops.windows.remove(&n);
        app.refresh_windows(&[discovered(other)], Some(other), 3.);
        if app.entities[0].id != id || app.tiler.journal.len() != 1 {
            return Err("surviving window changed identity or dead window retained".into());
        }
        app.sync_stage_tiling(None).unwrap();
        if app.tiler.restore_all_borrowed() != 1 || app.tiler.ops.windows[&other].outer_rect.x != 10. {
            return Err("survivor did not receive original geometry".into());
        }
        Ok(())
    });
}

#[test]
fn prop_restore_13_unreadable_journal_cannot_be_overwritten() {
    generated("corrupt journal", |t, n| {
        let path = t.journal.path().to_owned();
        let bytes = format!("{{\"a\":{{\"pid\":{n},");
        fs::write(&path, &bytes).unwrap();
        t.recover_crashed_session();
        if borrow(t, n).is_ok() || fs::read_to_string(&path).unwrap() != bytes {
            return Err("borrowing overwrote unreadable previous state".into());
        }
        Ok(())
    });
}

#[cfg(not(windows))]
#[test]
fn emergency_cli_on_unsupported_host_cannot_consume_windows_journal() {
    let fixture = Fixture(std::env::temp_dir().join(format!("stage-r3-cli-{}", std::process::id())));
    fs::create_dir(&fixture.0).unwrap();
    let path = fixture.0.join("journal.json");
    let mut t = StageTiler::new(MockWin32Ops::default(), path.clone());
    borrow(&mut t, 5).unwrap();
    let before = fs::read(&path).unwrap();
    let result = std::process::Command::new(env!("CARGO_BIN_EXE_Stage"))
        .arg("--restore-windows").arg("--journal").arg(&path).output().unwrap();
    assert!(!result.status.success() && fs::read(&path).ok() == Some(before));
}

#[test]
fn prop_restore_14_emergency_acknowledges_only_confirmed_success_or_destruction() {
    generated("emergency replay", |t, n| {
        borrow(t, n).unwrap();
        let path = t.journal.path().to_owned();
        let b = n + 5000;
        let c = n + 10000;
        t.ops.insert(MockWindowState::new(b, Rect::new(10., 5., 400., 400.), DwmBorderInsets::ZERO));
        for (id, hwnd) in [("b", b), ("c", c)] {
            t.journal.record_borrow_window(id, 42, None, hwnd, id, Rect::new(3., 5., 600., 600.), 1., false).unwrap();
        }
        if n % 2 == 0 { t.ops.owner_unavailable.insert(n); }
        else { t.ops.windows.get_mut(&n).unwrap().is_elevated = true; }
        let report = StageTiler::recover_with_ops(&mut t.ops, &path).unwrap();
        let disk = StageJournal::open_or_new(path.clone()).unwrap();
        if (report.restored, report.gone, report.pending) != (1, 1, 1)
            || disk.len() != 1 || !disk.contains("a") || t.ops.windows[&n].move_count != 0 {
            return Err("emergency acknowledgement was not per-window".into());
        }
        t.ops.owner_unavailable.remove(&n);
        t.ops.windows.get_mut(&n).unwrap().is_elevated = false;
        let retry = StageTiler::recover_with_ops(&mut t.ops, &path).unwrap();
        let duplicate = StageTiler::recover_with_ops(&mut t.ops, &path).unwrap();
        if retry.restored != 1 || duplicate.restored != 0 || path.exists()
            || t.ops.windows[&n].move_count != 1 || t.ops.windows[&b].move_count != 1 {
            return Err("emergency replay repeated or lost an effect".into());
        }
        Ok(())
    });
}

#[test]
fn prop_restore_15_recycled_hwnd_or_pid_never_receives_old_coordinates() {
    generated("native owner", |t, n| {
        t.ops.owners.insert(n, (42, n + 1));
        if !t.prepare_window_for_focus(&entity(n), None) { return Err("initial borrow failed".into()); }
        let path = t.journal.path().to_owned();
        if StageJournal::open_or_new(path.clone()).unwrap().get("a").unwrap().process_started_at != Some(n + 1) {
            return Err("process identity did not survive restart".into());
        }
        t.ops.owners.insert(n, (if n % 2 == 0 { 42 } else { 88 }, n + 2));
        if t.prepare_window_for_focus(&entity(n), None) || t.quit_entity_window("a", 42, 9999, n)
            || !t.ops.close_requests.is_empty() {
            return Err("replacement authorized by stale identity".into());
        }
        let report = StageTiler::recover_with_ops(&mut t.ops, &path).unwrap();
        if report.gone != 1 || t.ops.restore_calls != 0 || t.ops.windows[&n].move_count != 0 || path.exists() {
            return Err("recovered into a different process".into());
        }
        Ok(())
    });
}

#[test]
fn prop_restore_16_discovery_hits_avoid_enumeration_and_writes_invalidate() {
    use stage_win::ui::chrome::ChromeAction;
    generated("discovery count", |t, n| {
        let mut app = make_app(t);
        let mut calls = 0usize;
        let mut fetch = || { calls += 1; vec![discovered(n)] };
        let base = 10. + n as f64;
        app.poll_windows(Some(n), base, &mut fetch);
        app.poll_windows(Some(n), base + 0.012, &mut fetch);
        app.poll_windows(Some(n), base + 0.026, &mut fetch);
        app.poll_windows(Some(n), base - 1., &mut fetch);
        app.poll_windows(Some(n + 1), base - 0.999, &mut fetch);
        app.sync_stage_tiling(None).unwrap();
        app.poll_windows(Some(n), base - 0.998, &mut fetch);
        let id = app.entities[0].id.clone();
        app.handle_action(ChromeAction::ReturnEntity(id), base);
        app.poll_windows(Some(n), base - 0.997, &mut fetch);
        if calls != 6 || app.discovery_snapshot_policy.hit_count() != 1 {
            return Err(format!("expected six enumerations and one cache hit, observed {calls}"));
        }
        Ok(())
    });
}

#[test]
fn prop_restore_17_stale_adoption_never_selects_another_handle() {
    generated("adoption target", |t, n| {
        let mut app = make_app(t);
        app.refresh_windows(&[discovered(n)], Some(n), 1.);
        let id = app.entities[0].id.clone();
        app.active_entity_id = None;
        let (event_hwnd, event_pid) = if n % 2 == 0 { (n + 1, 42) } else { (n, 88) };
        if app.adopt_external_window(event_hwnd, event_pid, Some(&id), None, None, 2.).is_some()
            || app.active_entity_id.is_some() || !app.focus_usage.is_empty()
            || app.tiler.ops.windows[&n].move_count != 0 {
            return Err("stale activation adopted a sibling".into());
        }
        Ok(())
    });
}

#[test]
fn prop_restore_18_manual_return_survives_next_stage_sync_until_reselected() {
    use stage_win::ui::chrome::ChromeAction;
    generated("return and redraw", |t, n| {
        let mut app = make_app(t);
        app.refresh_windows(&[discovered(n)], Some(n), 1.);
        app.sync_stage_tiling(None).unwrap();
        let id = app.entities[0].id.clone();
        app.handle_action(ChromeAction::ReturnEntity(id.clone()), 2.);
        let after = app.tiler.ops.windows[&n].move_count;
        for tick in 0..(1 + n % 3) {
            app.refresh_windows(&[discovered(n)], None, tick as f64 + 3.);
            app.sync_stage_tiling(None).unwrap();
        }
        if app.tiler.ops.windows[&n].move_count != after || !app.tiler.journal.is_empty()
            || app.tiler.ops.windows[&n].outer_rect.x != 5. {
            return Err("UI synchronization immediately re-borrowed the returned window".into());
        }
        app.handle_action(ChromeAction::SelectEntity(id.clone()), 9.);
        app.sync_stage_tiling(None).unwrap();
        if !app.tiler.journal.contains(&id) || app.tiler.ops.windows[&n].move_count == after {
            return Err("explicit selection could not re-borrow the window".into());
        }
        Ok(())
    });
}

#[test]
fn prop_restore_19_fresh_focus_invalidates_delayed_return_before_redraw() {
    generated("focus generation", |t, n| {
        borrow(t, n).unwrap();
        let generation = t.journal.current_generation();
        if !t.prepare_window_for_focus(&entity(n), None)
            || t.return_single_window("a", generation)
            || t.ops.windows[&n].move_count != 0 || !t.journal.contains("a") {
            return Err("old return still authorized after fresh focus".into());
        }
        Ok(())
    });
}

#[test]
fn prop_restore_20_failed_cleanup_preserves_memory_and_disk_until_retry() {
    generated("cleanup failure", |t, n| {
        borrow(t, n).unwrap();
        let generation = t.journal.current_generation();
        let path = t.journal.path().to_owned();
        let saved = path.with_extension("saved");
        fs::rename(&path, &saved).unwrap();
        fs::create_dir(&path).unwrap();
        if t.journal.rollback_unmoved_borrow("a", generation).is_ok() || !t.journal.contains("a")
            || !StageJournal::open_or_new(saved.clone()).unwrap().contains("a") {
            return Err("failed cleanup invalidated retry state".into());
        }
        fs::remove_dir(&path).unwrap();
        fs::rename(&saved, &path).unwrap();
        if !t.return_single_window("a", generation) || path.exists() {
            return Err("retry did not consume the retained record".into());
        }
        Ok(())
    });
}

#[test]
fn prop_shelf_paste_requires_foreground_and_exact_revision() {
    use stage_win::ui::chrome::may_paste_to_foreground;
    check_property(
        "clipboard version and foreground", 400, 238,
        |r| r.gen_range_usize(1, 65535) as u32,
        |n| if *n > 1 { vec![1, *n / 2] } else { vec![] },
        |&seq| {
            for mask in 0..16 {
                let target = if mask & 1 == 0 { 7 } else { 0 };
                let fg = if mask & 2 == 0 { 7 } else { 8 };
                let written = (mask & 4 == 0).then_some(seq);
                let now = if mask & 8 == 0 { seq } else { seq + 1 };
                if may_paste_to_foreground(target, fg, written, now) != (mask == 0)
                    || may_paste_to_foreground(target, fg, Some(0), 0)
                {
                    return Err(format!("invalid dispatch with mask {mask}"));
                }
            }
            Ok(())
        },
    )
}

#[test]
fn prop_restore_21_recovery_clears_edge_clip_left_by_terminated_stage() {
    generated("edge clip recovery", |t, n| {
        borrow(t, n).unwrap();
        let path = t.journal.path().to_owned();
        // Stage 被强制结束：裁剪标记留在窗口上，Clip 的析构没有执行。
        t.ops.edge_clipped.insert(n);
        t.ops.edge_clip_release_fails.insert(n);
        let failed = StageTiler::recover_with_ops(&mut t.ops, &path).unwrap();
        if failed.pending != 1 || !path.exists() || t.ops.windows[&n].move_count != 0 {
            return Err("journal acknowledged while the window was still clipped".into());
        }
        t.ops.edge_clip_release_fails.remove(&n);
        let report = StageTiler::recover_with_ops(&mut t.ops, &path).unwrap();
        if report.restored != 1 || path.exists() || t.ops.edge_clipped.contains(&n) {
            return Err("recovery left the window clipped".into());
        }
        Ok(())
    });
}
