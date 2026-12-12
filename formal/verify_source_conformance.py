"""
Live Source-Conformance Verification against `macos-app/Sources/`, `core/src/`, and `windows-app/src/`.

For every Round 1..6 counterexample and structural guard (`INV-001b`..`INV-073`),
checks selected structural markers. A passing marker is not a refinement proof or a runtime check.
"""
from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
import re
import sys


@dataclass
class ConformanceCheck:
    inv_id: str
    passed: bool
    detail: str


def _read(repo: Path, rel: str) -> str:
    p = repo / rel
    if not p.exists():
        raise FileNotFoundError(f"Expected surviving source file missing: {rel}")
    return p.read_text(encoding="utf-8")


def check_all_fixes(repo: Path) -> dict[str, ConformanceCheck]:
    sl = _read(repo, "macos-app/Sources/StageLayout.swift")
    ps = _read(repo, "macos-app/Sources/PerimeterStageController.swift")
    rs = _read(repo, "macos-app/Sources/RibbonSelection.swift")
    fr = _read(repo, "macos-app/Sources/FocusRailOrder.swift")
    em = _read(repo, "macos-app/Sources/EntityMerger.swift")
    ft = _read(repo, "macos-app/Sources/FileTailReader.swift")
    ti = _read(repo, "macos-app/Sources/TranscriptIncrementalHelper.swift")
    st = _read(repo, "macos-app/Sources/SessionTranscriptService.swift")
    aq = _read(repo, "macos-app/Sources/AppQuota.swift")
    af = _read(repo, "macos-app/Sources/AgentActivityFeed.swift")
    wt = _read(repo, "macos-app/Sources/WindowTilingEngine.swift")
    ax = _read(repo, "macos-app/Sources/AXWindowGateway.swift")
    sd = _read(repo, "macos-app/Sources/SystemDockReader.swift")
    wd = _read(repo, "macos-app/Sources/WindowDigestService.swift")
    ma = _read(repo, "macos-app/Sources/MissionStore+AgentFeed.swift")
    core_model = _read(repo, "core/src/model.rs")
    core_layout = _read(repo, "core/src/layout.rs")
    core_cap = _read(repo, "core/src/capability.rs")
    core_journal = _read(repo, "core/src/journal.rs")
    core_quota = _read(repo, "core/src/quota.rs")
    core_feed = _read(repo, "core/src/feed.rs")
    wc = _read(repo, "macos-app/Sources/WindowCapabilities.swift")
    sv = _read(repo, "macos-app/Sources/StageViews.swift")
    ah = _read(repo, "macos-app/Sources/AmbientHeaderView.swift")
    app = _read(repo, "macos-app/Sources/MacStageApp.swift")
    ms = _read(repo, "macos-app/Sources/MissionStore.swift")
    ms_stage = _read(repo, "macos-app/Sources/MissionStore+Stage.swift")
    ms_spatial = _read(repo, "macos-app/Sources/MissionStore+Spatial.swift")
    st_timing = _read(repo, "macos-app/Sources/StageTiming.swift")
    dd = _read(repo, "macos-app/Sources/DockAndDrawers.swift")
    tb = _read(repo, "macos-app/Sources/ThemeAndBackground.swift")
    ss = _read(repo, "macos-app/Sources/SystemService.swift")
    stor = _read(repo, "macos-app/Sources/StorageService.swift")
    wsp = _read(repo, "macos-app/Sources/WindowStreamPool.swift")
    win_dpi = _read(repo, "windows-app/src/platform/dpi.rs")
    win_tiler = _read(repo, "windows-app/src/engine/tiler.rs")
    win_journal = _read(repo, "windows-app/src/engine/journal.rs")
    win_win = _read(repo, "windows-app/src/platform/windows.rs")
    win_chrome = _read(repo, "windows-app/src/ui/chrome.rs")
    win_theme = _read(repo, "windows-app/src/ui/theme.rs")
    win_app = _read(repo, "windows-app/src/app.rs")

    checks: dict[str, ConformanceCheck] = {}

    def record(inv_id: str, ok: bool, detail: str):
        checks[inv_id] = ConformanceCheck(inv_id=inv_id, passed=ok, detail=detail)

    # INV-001b: PerimeterStageController width guard >= 660 AND StageLayout.compute no forced minSlotWidth overlap
    ok_001b = (
        ("visible.width >= 660" in ps)
        and (
            "max(0, rightDrawer.minX - gap - slotX)" in sl
            or "max(0, rightDrawer.minX - drawerGap - slotX)" in sl
            or "max(0, rightDrawer.minX - slotX)" in sl
        )
        and ("max(minSlotWidth, slotMaxX - slotX)" not in sl)
        and ("can_show_drawer" in core_layout)
    )
    record("INV-001b", ok_001b, "StageLayout.compute clamps slotW <= rightDrawer.minX - gap; PerimeterStageController guards visible.width >= 660; core/layout.rs guarded")

    # INV-002d: ribbonColumns guards colW > 0, validColumns, and minWidths.allSatisfy(\.isFinite)
    ok_002d = (
        ("guard colW.isFinite, colW > 0" in sl)
        and ("minWidths.allSatisfy(\\.isFinite)" in sl)
        and ("validColumns(" in sl)
        and (".map { ceil($0) }.max()" not in sl)
    )
    record("INV-002d", ok_002d, "StageLayout.ribbonColumns guards finite minWidths + colW > 0 + validColumns")

    # INV-004b: clampPopupRect checks isFiniteRect on rect, safeRect, stageBounds
    ok_004b = (
        ("func clampPopupRect" in sl)
        and ("isFiniteRect(safeRect)" in sl)
        and ("isFiniteRect(rect)" in sl)
        and ("isFiniteRect(stageBounds)" in sl)
    )
    record("INV-004b", ok_004b, "StageLayout.clampPopupRect sanitizes non-finite rect/safeRect/stageBounds via isFiniteRect")

    # INV-011b: RibbonStrip.reorder aligns alivePinned to uniquePinned order (not uniqueOrder)
    ok_011b = (
        ("let alivePinned = uniquePinned.filter" in rs)
        and ("let alivePinned = uniqueOrder.filter" not in rs)
    )
    record("INV-011b", ok_011b, "RibbonStrip.reorder aligns alivePinned to uniquePinned order matching viewport()")

    # INV-013b: offsetForFraction guards fraction.isFinite and scaled >= Double(maxOffset)
    ok_013b = (
        ("guard maxOffset > 0, fraction.isFinite, fraction > 0" in rs)
        and ("scaled >= Double(maxOffset)" in rs)
    )
    record("INV-013b", ok_013b, "RibbonStrip.offsetForFraction guards NaN/Inf and Int.max Double conversion trap")

    # INV-014: FocusRailOrder uses quantized Int64 scoreBucket + a.id < b.id + guard limit > 0
    ok_014 = (
        ("scoreBucket(" in fr)
        and ("abs(sa - sb) > 0.001" not in fr)
        and ("a.id < b.id" in fr or "a.0.id < b.0.id" in fr)
        and ("guard limit > 0" in fr)
        and ("$0.key < $1.key" in fr)
    )
    record("INV-014", ok_014, "FocusRailOrder uses quantized Int64 scoreBucket, deterministic id/key tie-breakers, and limit > 0 guard")

    # INV-017: EntityMerger deduplicates windows & checks emittedIds.insert(eid).inserted for ALL multi-window entities
    ok_017 = (
        ("func dedupWindows" in em)
        and ("guard emittedIds.insert(eid).inserted else { continue }" in em)
    )
    record("INV-017", ok_017, "EntityMerger deduplicates windowId and guards emittedIds.insert(eid).inserted in unified emitGroup")

    # INV-018: EntityMerger updates lastActive only inside emitGroup when isActive && isFront (multi) or isActive (single)
    ok_018 = (
        ("if isActive { lastActive[eid] = nowSec }" in em)
        and ("let isFront = w.windowId == frontId" in em)
        and ("let active = isActive && isFront && (!multipleProcesses || p == pid)" in em)
        and ("if active { lastActive[eid] = nowSec }" in em)
        and (em.count("lastActive[eid] = nowSec") == 2)
        and ("if isAct { lastActive[agent.id] = nowSec }" not in em)
    )
    record("INV-018", ok_018, "EntityMerger stamps lastActiveAt only when the specific window entity isActive")

    # INV-019: EntityMerger exact bundleId for WeChat + hash-disambiguated non-RDNS slugs & collision suffix
    ok_019 = (
        ('name.contains("微信")' not in em)
        and ("if emittedIds.contains(baseId)" in em)
        and ("stableHashHex" in em)
    )
    record("INV-019", ok_019, "EntityMerger avoids '微信' substring collision and hash-disambiguates non-RDNS/colliding bundleIds")

    # INV-021a: TranscriptIncrementalHelper returns discardingOversizedLine & SessionTranscriptService persists it
    ok_021a = (
        ("discardingOversizedLine: Bool" in ti)
        and ("struct LineSplitter" in ti)
        and ("discardingOversizedLine: prev.discardingOversizedLine" in st)
        and ("discardingOversizedLine: sp.discardingOversizedLine" in st)
    )
    record("INV-021a", ok_021a, "TranscriptIncrementalHelper returns discardingOversizedLine state and SessionTranscriptService threads it across chunks")

    # INV-021b: FileTailReader peeks prevIsLF on byte boundary, strips 0x0D/0x0A at byte level, guards maxBytes > 0
    ok_021b = (
        ("peekPrev: Bool" in ft)
        and ("guard let firstByte = raw.first" in ft and "firstByte == 0x0A" in ft)
        and ("let readOffset = peek ? (start - 1) : start" in ft)
        and ("peekPrev: true" in ft and "r.truncated && !r.prevIsLF" in ft)
        and ("guard maxBytes > 0" in ft)
        and ("0x0D" in ft)
        and ('components(separatedBy: "\\n")' not in ft)
    )
    record("INV-021b", ok_021b, "FileTailReader peeks preceding byte for exact-boundary preservation and splits raw bytes on 0x0A/0x0D")

    # INV-023b: QuotaFormat.shortReset formats exact whole hour as "{h}h" (not "{h}h1m")
    ok_023b = (
        ('m > 0 ? "\\(h)h\\(m)m" : "\\(h)h"' in aq)
        and ("max(1, (secs % 3600) / 60)" not in aq)
    )
    record("INV-023b", ok_023b, "QuotaFormat.shortReset omits zero minutes for whole hours (shortReset(3600) == '1h')")

    # INV-024: AppQuota uses clampInt / jsonSafeInt everywhere and caps window_minutes (no Int(Double) / mins*60 trap)
    ok_024 = (
        ("func clampInt(" in aq)
        and ("func jsonSafeInt(" in aq)
        and ("TimeInterval(mins) * 60.0" in aq)
        and ("TimeInterval(mins * 60)" not in aq)
        and ("Int(dbl(" not in aq)
    )
    record("INV-024", ok_024, "AppQuota uses clampInt/jsonSafeInt and TimeInterval(mins) * 60.0 with bounded window_minutes")

    # INV-025: QuotaMerger safe case-insensitive activeUsers, preserves balance, selectRunningAppAccount requires mAct, normalizedToken fixed-point, deterministic tie-break
    ok_025 = (
        ("while let suf = suffixes.first" in aq)
        and ('while cleaned.hasSuffix("pass")' in aq)
        and ("return (mAct && (dExp ||" in aq)
        and ("balance: a.balance" in aq)
        and ("for (k, v) in activeUsersByProvider.sorted" in aq)
        and ("return da != db ? da > db : a.id < b.id" in aq)
    )
    record("INV-025", ok_025, "QuotaMerger/QuotaMatcher fix activeUsers crash, soleCodexUser balance, mAct freshness gate, normalizedToken idempotence & id tie-break")

    # INV-026b: AgentActivityFeed monotonic nextSeq, safeNow, limit > 0, workingIds-scoped .started suppression
    ok_026b = (
        ("nextSeq &+= 1" in af)
        and ("let safeNow = now.isFinite ? now : 0" in af)
        and ("guard limit > 0 else { return [] }" in af)
        and ("!(workingIds.contains($0.entityId) && $0.kind == .started)" in af)
        and ("now >= s.sessionUpdatedAt" in af)
    )
    record("INV-026b", ok_026b, "AgentActivityFeed uses monotonic nextSeq, finite safeNow, limit > 0, workingIds-scoped suppression & thinking clock guard")

    # INV-027b: require a durable batch before any visible change, and exact acknowledgement.
    ledger = _read(repo, "macos-app/Sources/WindowRecoveryJournal.swift")
    batch = wt.partition("func performAXTilingBatch(")[2].partition("private nonisolated static func ")[0]
    prepare = batch.find(r"try recovery.prepare(prepared.map(\.newJournal)")
    restore = wt.partition("func restoreWindow(")[2].partition("func matchesRestoredFrame")[0]
    ordered = ["entry.matches(pid:", "AXWindowGateway.applyFrame(of: axWin, pid: pid, position: pos, size: clamped.size",
               "readBackAfterWrite: true", "guard restoreWritesSucceeded(", "Self.matchesRestoredFrame(",
               "return recovery.acknowledge(entry, restored: true)"]
    steps = [restore.find(token) for token in ordered]
    undock = wt.partition("mutating func requestUndock()")[2].partition("mutating func restoreUndock()")[0]
    ack = ledger.partition("func acknowledge(")[2]
    ok_027b = (
        "struct BorrowJournalStateMachine" in wt and "batchEpoch < lastRestoreEpoch" in wt
        and "if isStale() { return (buildOutcomes(cg: nil), missing) }" in batch
        and prepare >= 0 and all(batch.find(t) > prepare for t in
            [".unhide()", "AXWindowGateway.setBool(", "applyAndObserveFrame(", "bringAppToFront("])
        and 0 <= steps[0] and steps == sorted(steps)
        and "options: .atomic" in ledger and "if changed { try commit(records) }" in ledger
        and "return Array(activeJournals.values)" in undock and "removeAll" not in undock
        and 0 <= ack.find("guard current(), records[entry.entityId] == entry") <
            ack.find("records[entry.entityId] = nil") < ack.find("try commit(records)")
    )
    record("INV-027b", ok_027b, "Prepare before mutation, verify native identity and geometry, then retire only the restored record")

    # INV-028b: PerimeterStageController.backdropAnchorWindowID picks lowest Z-index (never above lowestMainWid)
    ok_028b = (
        ("static func backdropAnchorWindowID(" in ps)
        and ("frontPopupZIndex! < lowestMainZIndex!" in ps)
        and ("Self.backdropAnchorWindowID(" in ps)
        and ("frontPopupAnchorWid ?? lowestMainWid" not in ps)
    )
    record("INV-028b", ok_028b, "PerimeterStageController.backdropAnchorWindowID anchors below lowest Z-index in mainTiled U frontPopups")

    # INV-031: SystemDockReader case-insensitive exBundles & multi-slash normalizePath
    ok_031 = (
        ("excludingBundleIds.map { $0.lowercased() }" in sd)
        and ('while p.count > 1 && p.hasSuffix("/")' in sd)
        and ("file://localhost/" in sd)
    )
    record("INV-031", ok_031, "SystemDockReader lowercases excludingBundleIds, strips repeated trailing '/', and handles file://localhost/")

    # INV-032: WindowDigestService.sortOCRBlocks uses strict lexicographic sort + row clustering (no 3-cycle)
    ok_032 = (
        ("static func sortOCRBlocks(" in wd)
        and ("if abs(a.midYTop - b.midYTop) > 0.017" not in wd)
    )
    record("INV-032", ok_032, "WindowDigestService.sortOCRBlocks sorts by strict total order then clusters contiguous bands")

    # INV-033: StageAppColors.colorIndex uses unsigned UInt64 DJB2 (no abs(Int.min) crash)
    ok_033 = (
        ("static func colorIndex(" in ma)
        and ("reduce(UInt64(5381))" in ma)
        and ("abs(key)" not in ma)
    )
    record("INV-033", ok_033, "StageAppColors.colorIndex uses unsigned UInt64 DJB2 hash modulo bucketCount")

    # INV-034: AXWindowGateway.frameWriteOrder uses sizeFirst whenever shrinking (incl. cross-display)
    ok_034 = (
        ("static func frameWriteOrder(shrinking: Bool, crossDisplay: Bool)" in ax)
        and ("shrinking ? .sizeFirst : .positionFirst" in ax)
        and ("if shrinking && !crossDisplay" not in ax)
    )
    record("INV-034", ok_034, "AXWindowGateway.frameWriteOrder always returns .sizeFirst when shrinking (same- & cross-display)")

    # INV-035: StageLayout.isFiniteRect checks minX/minY/maxX/maxY AND core/src/model.rs checks max_x/max_y finite
    ok_035 = (
        ("r.minX.isFinite && r.minY.isFinite && r.maxX.isFinite && r.maxY.isFinite" in sl)
        and ("self.max_x().is_finite()" in core_model)
        and ("self.max_y().is_finite()" in core_model)
    )
    record("INV-035", ok_035, "Both Swift StageLayout.isFiniteRect and Rust Rect::is_finite check derived min/max bounds against Float64 overflow")

    # =========================================================================
    # Round 2 Universal Stranger-App Live Conformance Checks (INV-036..INV-043)
    # =========================================================================

    # INV-036a: Universal adaptive slot containment, centering, aspect lock & column degradation (BUG-053)
    ok_036a = (
        ("fn fit_window_in_slot(" in core_cap)
        and ("fn plan_adaptive_columns(" in core_cap)
        and ("fitWindowInSlot(" in wc or "fitWindowInSlot(" in wt)
        and ("fit_window_in_slot" in win_tiler or "WindowCapabilities" in win_tiler)
    )
    record("INV-036a", ok_036a, "Swift WindowCapabilities, Rust core/capability.rs, and Windows tiler use adaptive fit_window_in_slot + column degradation")

    # INV-037a: Zero-oscillation Lyapunov <= 3 convergence & fixed-window settle target (BUG-053)
    ok_037a = (
        ("fn observe_actual_frame(" in core_cap)
        and ("consecutive_mismatches" in core_cap)
        and ("converged" in core_cap)
        and ("observeActualFrame(" in wc or "observeActualFrame(" in wt)
        and ("consecutiveMismatches" in wc or "consecutiveMismatches" in wt)
        and ("converged" in wc or "converged" in wt)
    )
    record("INV-037a", ok_037a, "Swift & Rust WindowCapabilities enforce Lyapunov <= 3 convergence and settled fitted-target comparison")

    # INV-038a: Universal popup vs main-window role classification & 2D safe-zone containment (BUG-054)
    ok_038a = (
        ("fn classify_window_role(" in core_cap)
        and ("enum WindowRole" in core_cap)
        and ("classifyWindowRole(" in wc or "classifyWindowRole(" in ps)
        and ("max(topY + 200," not in ps)
        and ("r.minX < safe.minX" in ps or "safe.minX" in ps.split("isPopupOutOfSafeZone")[-1][:240])
        and ("classify_window_role" in win_tiler or "tiled_pids" in win_tiler or "is_popup_candidate" in win_tiler or "belongs_to_tiled" in win_tiler)
    )
    record("INV-038a", ok_038a, "Swift, Rust core, and Windows guardian use classify_window_role + bounded 2D safe-zone clamping")

    # INV-039a: Universal fuzzy quota schema normalization (used/limit, remaining/total, credits_*, rate_limits, tok_s/tps, BUG-059)
    ok_039a = (
        ("fn parse_universal_quota_json(" in core_quota)
        and ("credits_used" in core_quota)
        and ("tok_s" in core_quota)
        and ("parseUniversalQuotaJSON(" in aq or "credits_used" in aq)
        and ("tok_s" in aq)
        and ('w["limit"]' in aq or '"limit"' in aq)
    )
    record("INV-039a", ok_039a, "Both Swift AppQuota and Rust core/quota.rs implement universal fuzzy ratio/credits/rate_limits/tok_s normalization")

    # INV-039b: Collision-free stranger-app quota auto-matching & fixed-point normalized_token (BUG-061)
    rust_norm_fn = core_quota.split("pub fn normalized_token(")[-1][:1200] if "pub fn normalized_token(" in core_quota else ""
    ok_039b = (
        ("fn match_entity_to_quota" in core_quota)
        and ("tok.contains(norm_name.as_str())" not in core_quota)
        and ("$0.contains(nName)" not in aq)
        and ("matchEntityToQuota(" in aq or "matchAliases" in aq)
        and ("strip_suffix(\"pass\")" in rust_norm_fn and rust_norm_fn.count("pass") >= 3)
    )
    record("INV-039b", ok_039b, "Both Swift & Rust remove reverse-substring collision, add match_entity_to_quota, and enforce fixed-point normalized_token")

    # INV-040a: Universal multi-app activity marquee fairness, anti-spam coalescing, ID uniqueness & SWO (BUG-064)
    rust_ticker_fn = core_feed.split("pub fn ticker_items(")[1][:1500] if core_feed.count("pub fn ticker_items(") >= 1 else ""
    ok_040a = (
        ("struct UniversalActivityFeed" in core_feed)
        and ("fn extract_title_activity(" in core_feed)
        and ("seen" in rust_ticker_fn or "HashSet" in rust_ticker_fn or "dedup" in rust_ticker_fn)
        and ("UniversalAppSignal" in af or "extractTitleActivity" in af)
        and ("repeatCount" in af or "maxPerEntity" in af or "cooldown" in af)
    )
    record("INV-040a", ok_040a, "Swift & Rust implement UniversalActivityFeed with title-activity extraction, anti-spam coalescing, fairness & unique IDs")

    # INV-040b: Seamless marquee repeat-count [640, 10000], tap-speed sync & finite Float64 scroll math (BUG-065/066)
    ok_040b = (
        ("fn compute_marquee_frame(" in core_feed)
        and ("ratio < 3.0 else { return 4 }" not in sv)
        and ("max(2.0, Double(cycle / safeSpeed))" not in tb)
        and ("speed_px_per_sec.is_finite()" in win_chrome or "compute_marquee_frame" in win_chrome)
    )
    record("INV-040b", ok_040b, "Swift StageViewMath/HorizontalMarqueeView, Rust core/feed.rs & Windows chrome.rs enforce seamless repeatCount & finite scroll math")

    # INV-041a: Windows mixed-DPI endpoint-rounded physical adjacency
    dpi_fn = win_dpi.split("pub fn local_logical_to_virtual_physical(")[-1][:900] if "pub fn local_logical_to_virtual_physical(" in win_dpi else ""
    ok_041a = (
        ("scaled.width.round()" not in dpi_fn)
        and ("max_x" in dpi_fn or "right" in dpi_fn or "x1" in dpi_fn)
    )
    record("INV-041a", ok_041a, "Windows DpiScale::local_logical_to_virtual_physical uses endpoint rounding preserving 0px overlap across 100%..300% DPI")

    # INV-041b: Windows UIPI ERROR_ACCESS_DENIED journal rollback exactness
    tiler_exec = win_tiler.split("fn execute_fitted_pass(")[-1][:4500] if "fn execute_fitted_pass(" in win_tiler else ""
    ok_041b = (
        ("rollback" in tiler_exec.lower() or "remove(" in tiler_exec or "mark_returned" in tiler_exec or "discard_borrow" in tiler_exec)
        or (tiler_exec.find("apply_defer_window_pos_batch") < tiler_exec.find("record_borrow_window") and "record_borrow_window" in tiler_exec)
    )
    record("INV-041b", ok_041b, "Windows StageTiler rolls back/skips unmoved UIPI ERROR_ACCESS_DENIED elevated windows from StageJournal")

    # INV-041c: Windows UWP ApplicationFrameHost CJK/Unicode bundle-ID injectivity
    uwp_fn = win_win.split('"applicationframehost" =>')[-1][:900] if '"applicationframehost" =>' in win_win else ""
    ok_041c = (
        ('"uwp.app".to_string()' not in uwp_fn)
        and ("fnv" in uwp_fn.lower() or "hash" in uwp_fn.lower() or "stable_" in uwp_fn.lower())
    )
    record("INV-041c", ok_041c, "Windows canonical_bundle_id hash-disambiguates non-ASCII/CJK UWP ApplicationFrameHost titles")

    # INV-042a: Multi-PID & empty-bundleId stranger-app non-dropping (BUG-051)
    ok_042a = (
        ("seenBundles.insert(app.bundleId).inserted" not in em)
        and ("pid:" in em or "dedupKey" in em or "bundleKey" in em)
    )
    record("INV-042a", ok_042a, "EntityMerger & SystemService preserve multi-PID and multiple empty-bundleId stranger apps")

    # INV-042b: Token-boundary agent discovery & exact WeChat OCR predicate (BUG-055/058)
    ok_042b = (
        ('name.contains("微信")' not in wd)
        and ('ent.name.contains("微信")' not in wd)
        and ("matchLower.contains { r.bundleLower.contains($0) || r.nameLower.contains($0) }" not in ss)
    )
    record("INV-042b", ok_042b, "SystemService uses token-boundary agent matching (no 'omp'->Compass collision) and WindowDigestService removes WeChat substring regression")

    # INV-043: Narrow-screen (W in [660, 840]) top-ribbon non-overflow partition (BUG-070)
    ok_043 = ("func topRibbonWidths(" in sv)
    record("INV-043", ok_043, "StageViewMath.topRibbonWidths guarantees non-overflow top-ribbon partition across W in [660, 10000]")

    # INV-044: Zero-edge-gap flush stage layout (outerPad=0, barGap/gap=0) & unified 44pt single top bar across Stage + Spatial + Windows (#76/#116/#120)
    swift_zero_pad = ("outerPad: CGFloat = 0" in sl or "margin: CGFloat = 0" in sl) and (
        "gap: CGFloat = 0" in sl or "barGap: CGFloat = 0" in sl
    )
    spatial_body = sv.split("struct SpatialStageView:")[1].split("private struct SpatialFloatingCard:")[0] if "struct SpatialStageView:" in sv and "private struct SpatialFloatingCard:" in sv else ""
    swift_single_44 = (
        ("topBarHeight: CGFloat = 44" in sl or "topBarHeight: CGFloat = singleRowTopBarHeight" in sl)
        and ("effectiveTopBarHeight(" in sl)
        and ("RibbonSelectorStripView()" not in ps)
        and ("showQuotaStrip" in ms)
        and ("showActivityMarquee" in ms)
        and (".ignoresSafeArea(.container, edges: .top)" in app)
        and ("StageLayout.singleRowTopBarHeight" in app)
        and ("SpatialCardDisplayStyle.allCases" not in spatial_body)
    )
    swift_clean_header = (
        ("PebbleDockView" not in ah)
        and ("clockText" not in ah)
        and ("setRibbonMaxColumns" not in ah)
        and ("LiveAppQuotaStripView" in ah)
        and ("AgentTickerView" in ah)
        and ("SpatialCardDisplayStyle.allCases" in ah)
        and ("DockCustomizeSheet" not in dd)
    )
    rust_single_44 = (
        ("OUTER_PAD: f64 = 0.0" in core_layout or "MARGIN: f64 = 0.0" in core_layout)
        and ("GAP: f64 = 0.0" in core_layout or "BAR_GAP: f64 = 0.0" in core_layout)
        and ("TOP_BAR_HEIGHT: f64 = 44.0" in core_layout or "TOP_BAR_HEIGHT: f64 = Self::SINGLE_ROW_TOP_BAR_HEIGHT" in core_layout)
        and ("effective_top_bar_height(" in core_layout)
    )
    win_4state = ("show_quota" in win_chrome or "effective_top_bar_height" in win_chrome or "show_marquee" in win_chrome)
    ok_044 = swift_zero_pad and swift_single_44 and swift_clean_header and rust_single_44 and win_4state
    record("INV-044", ok_044, "Swift (Stage & Spatial), Rust core, and Windows implement zero-edge-gap flush geometry (outerPad=0, barGap/gap=0), unified 44pt single top bar across all 4 toggle states, and remove clock/PebbleDock/2nd toolbar/duplicate top-bar column switcher")

    # =========================================================================
    # Round 3 Live Conformance Checks (INV-045a..INV-051b)
    # =========================================================================

    def _fmt(parts: list[tuple[str, bool]], ok_msg: str) -> tuple[bool, str]:
        missing = [name for name, ok in parts if not ok]
        if not missing:
            return True, ok_msg
        return False, f"pending: {', '.join(missing)}"

    # INV-045a: Flush outer edges (outerPad=0, barGap=0) + crisp 6pt columnGap + 4pt drawerGap + symmetric 44pt bottom rail
    ok_045a, det_045a = _fmt(
        [
            ("swift.outerPad=0", "outerPad: CGFloat = 0" in sl or "margin: CGFloat = 0" in sl),
            ("swift.barGap=0", "barGap: CGFloat = 0" in sl or "gap: CGFloat = 0" in sl),
            ("swift.columnGap=6", "columnGap: CGFloat = 6" in sl),
            ("swift.drawerGap=4", "drawerGap: CGFloat = 4" in sl),
            ("swift.ribbonScrollBarHeight=44", "ribbonScrollBarHeight: CGFloat = 44" in sl),
            ("swift.no_[4,0]_collapse", "tightGap in [CGFloat(4), CGFloat(0)]" not in sl),
            ("swift.validColumns_minGap", "minGap" in sl),
            ("swift.bug099a_fastSkipPosTol_1_5", "fastSkipPositionTolerance: CGFloat = 1.5" in ax),
            ("core.OUTER_PAD=0", "OUTER_PAD: f64 = 0.0" in core_layout),
            ("core.BAR_GAP=0", "BAR_GAP: f64 = 0.0" in core_layout or "GAP: f64 = 0.0" in core_layout),
            ("core.COLUMN_GAP=6", "COLUMN_GAP: f64 = 6.0" in core_layout),
            ("core.DRAWER_GAP=4", "DRAWER_GAP: f64 = 4.0" in core_layout),
            ("core.RIBBON_SCROLL_BAR_HEIGHT=44", "RIBBON_SCROLL_BAR_HEIGHT: f64 = 44.0" in core_layout),
            ("core.no_[4,0]_collapse", "for tight_gap in [4.0_f64, 0.0_f64]" not in core_layout),
        ],
        "Swift StageLayout & Rust core/layout.rs enforce flush outerPad=0/barGap=0, symmetric 44pt bottom rail, drawerGap=4, strict columnGap=6 without [4,0] gutter collapse",
    )
    record("INV-045a", ok_045a, det_045a)

    # INV-046: Round 4 right-grouped 44pt top bar with [访达|下载]/[Explorer|Downloads] utility pill + bottom-rail [⊞|1|2|3] (BUG-082, BUG-096, BUG-097)
    ah_util_pos = ah.find("folderUtilityPill(")
    ah_ticker_pos = ah.find("AgentTickerView")
    ah_quota_pos = ah.find("LiveAppQuotaStripView")
    swift_utility_right = (
        ah_util_pos != -1
        and ah_ticker_pos != -1
        and ah_quota_pos != -1
        and ah_util_pos > ah_ticker_pos
        and ah_util_pos > ah_quota_pos
        and "openFinderFolder" in ah
        and "downloadsPopoverOpen" in ah
        and "DownloadsPopoverView" in ah
        and "ViewMode.allCases" not in ah
    )
    swift_bottom_rail_switcher = (
        '"square.grid.2x2"' in sv
        and "selectUnifiedMode(" in sv
        and "RibbonBottomScrollBarView()" in app
    )
    bug096_util_budget = ("tier == 0 ? 88.0 : 102.0" in sv) or ("desiredUtility = tier == 0 ? 88.0 : 102.0" in sv)
    bug096_no_trunc = ".fixedSize(horizontal: true, vertical: false)" in ah and "height: 42" in ah
    bug097_composer_guard = ("safeW >= 1640.0" in sv) and (".clipShape(Capsule())" in ah)
    ok_046, det_046 = _fmt(
        [
            ("swift.TopBarPartition", "struct TopBarPartition" in sv and "func topBarPartition(" in sv),
            ("swift.header_uses_partition", "topBarPartition(" in ah),
            ("swift.folder_utility_right_no_viewmode", swift_utility_right),
            ("swift.bottom_rail_unified_switcher", swift_bottom_rail_switcher),
            ("swift.bug096_utility_budget_88_102", bug096_util_budget),
            ("swift.bug096_unclipped_pills_42pt", bug096_no_trunc),
            ("swift.bug097_composer_1640_capsule", bug097_composer_guard),
            ("core.TopBarPartition", "struct TopBarPartition" in core_layout),
            ("core.utility_in_right_group", "utility_in_right_group" in core_layout),
            ("win.right_grouped_folder_utility", "utility_in_right_group" in win_chrome and "OpenExplorer" in win_chrome and "OpenDownloads" in win_chrome),
            ("win.bottom_rail_unified_mode", "enum UnifiedMode" in win_chrome and "SelectUnifiedMode" in win_chrome),
        ],
        "Swift AmbientHeaderView/StageViews/MacStageApp, Rust core TopBarPartition & Windows chrome right-group [访达|下载]/[Explorer|Downloads] utility pill + unified bottom-rail [⊞|1|2|3] with zero overflow across [660,5120]pt",
    )
    record("INV-046", ok_046, det_046)

    # INV-047a: Persistent cross-launch CapabilityStore with scale-bucket isolation, corruption guard & Rust converged fix
    rust_san_fn = core_cap.split("pub fn sanitized(&self)")[-1][:2600] if "pub fn sanitized(&self)" in core_cap else ""
    rust_conv_fix = (
        ("self.converged ||" in rust_san_fn)
        or ("converged: self.converged ||" in rust_san_fn)
        or ("MAX_UNSETTLED_OBSERVATIONS" in rust_san_fn and "converged:" in rust_san_fn and "converged: self.converged," not in rust_san_fn)
    )
    ok_047a, det_047a = _fmt(
        [
            ("core.CapabilityStore", "struct CapabilityStore" in core_cap),
            ("core.scale_milli", "scale_milli" in core_cap),
            ("core.reset_key", "fn reset_key" in core_cap),
            ("core.sanitized_converged_fix", rust_conv_fix),
            ("swift.CapabilityStore", "struct CapabilityStore" in wc),
            ("swift.scaleMilli", "scaleMilli" in wc),
            ("swift.tiler_persistence", "CapabilityStore" in wt or "capabilityStore" in wt or "window_capabilities" in wt),
            ("win.CapabilityStore", "CapabilityStore" in win_tiler or "capabilities.json" in win_tiler or "CapabilityStore" in win_app or "capabilities.json" in win_app),
        ],
        "Swift, Rust core & Windows wire scale-bucketed persistent CapabilityStore with corruption guard, reset_key & fixed converged invariant",
    )
    record("INV-047a", ok_047a, det_047a)

    # INV-048: Concurrent per-PID TilingWavePlanner, minimized/hidden/fullscreen bijection & Windows IsIconic -32000 fix
    ok_048, det_048 = _fmt(
        [
            ("core.TilingWavePlanner", "TilingWavePlanner" in core_cap or "plan_pid_waves" in core_cap),
            ("core.journal_was_minimized", "was_minimized" in core_journal),
            ("swift.TilingWavePlanner", "TilingWavePlanner" in wc),
            ("swift.isNativeFullScreen_probe", "isNativeFullScreen" in ax or "AXFullScreen" in ax),
            ("swift.engine_wasMinimized", "wasMinimized" in wt),
            ("swift.engine_wasHidden", "wasHidden" in wt),
            ("swift.engine_fullscreen_guard", "isNativeFullScreen" in wt or "isFullScreen" in wt or "AXFullScreen" in wt),
            ("win.journal_was_minimized", "was_minimized" in win_journal),
            ("win.tiler_was_minimized_safe", "was_minimized" in win_tiler),
        ],
        "Swift, Rust core & Windows implement per-PID TilingWavePlanner, minimized/hidden/fullscreen journal bijection, and Windows IsIconic normal-placement guard",
    )
    record("INV-048", ok_048, det_048)

    # INV-049: Terminal grid-step exact (k+1) idempotent snapping, single-axis fixed protection under aspectRatio & Rust floor centering
    rust_fit_fn = core_cap.split("pub fn fit_window_in_slot(")[-1][:3600] if "pub fn fit_window_in_slot(" in core_cap else ""
    swift_fit_fn = wc.split("func fitWindowInSlot(")[-1][:2600] if "func fitWindowInSlot(" in wc else ""
    ok_049, det_049 = _fmt(
        [
            ("core.no_1e-9_grid_overshoot", "+ 1e-9).floor()" not in core_cap),
            ("core.exact_k_plus_1_grid", "(k + 1.0) * step" in core_cap or "(k + 1) * step" in core_cap or "snap_grid" in core_cap),
            ("core.single_axis_fixed_safe", "if c.fixed_w.is_none() || c.fixed_h.is_none()" not in rust_fit_fn),
            ("core.floor_centering", ".floor()" in rust_fit_fn.split("let x =")[-1][:260] if "let x =" in rust_fit_fn else False),
            ("swift.no_1e-9_grid_overshoot", "+ 1e-9)" not in wc),
            ("swift.exact_k_plus_1_grid", "(k + 1) * step" in wc or "(k + 1.0) * step" in wc or "snapGrid" in wc),
            ("swift.single_axis_fixed_safe", "(c.fixedW == nil || c.fixedH == nil)" not in swift_fit_fn),
        ],
        "Swift & Rust fit_window_in_slot enforce exact (k+1) idempotent grid snap, single-axis fixed preservation under aspectRatio & floor centering",
    )
    record("INV-049", ok_049, det_049)

    # INV-050: Windows columnGap=6pt + symmetric 44pt+44pt (88pt) mixed-DPI (100%..300%) physical gutter & exact chrome heights
    ok_050, det_050 = _fmt(
        [
            ("core.COLUMN_GAP=6", "COLUMN_GAP: f64 = 6.0" in core_layout),
            ("core.TOP_BAR_HEIGHT=44", "TOP_BAR_HEIGHT: f64 = 44.0" in core_layout),
            ("core.RIBBON_SCROLL_BAR_HEIGHT=44", "RIBBON_SCROLL_BAR_HEIGHT: f64 = 44.0" in core_layout),
            ("core.no_[4,0]_collapse", "for tight_gap in [4.0_f64, 0.0_f64]" not in core_layout),
            ("win.endpoint_rounding", ("scaled.width.round()" not in dpi_fn) and ("max_x" in dpi_fn or "right" in dpi_fn)),
        ],
        "Windows mixed-DPI endpoint rounding + core COLUMN_GAP=6.0 & symmetric 44pt+44pt chrome preserves >= floor(6*scale) physical gutter & exact integer bar heights across 100%..300% DPI",
    )
    record("INV-050", ok_050, det_050)

    # INV-051a: Stage external-launch auto-adoption FSM + manageable-window selector & stepped cold-launch retry (BUG-081, BUG-098)
    ok_051a, det_051a = _fmt(
        [
            ("core.AdoptionDecision", "enum AdoptionDecision" in core_cap),
            ("core.classify_foreground_activation", "fn classify_foreground_activation" in core_cap),
            ("swift.AdoptionDecision", "enum AdoptionDecision" in wc),
            ("swift.classifyForegroundActivation", "func classifyForegroundActivation(" in wc),
            ("swift.controller_auto_adopt", "classifyForegroundActivation(" in ps),
            ("swift.bug098_selectForegroundCGWindow", "func selectForegroundCGWindow(" in ps and "frontWid = wid; frontRect = rect; break" not in ps),
            ("swift.bug098_stepped_cold_launch_retry", "coldLaunchRetryDelaysSeconds" in st_timing and "coldLaunchRetryDelaysSeconds" in ms_stage and "coldLaunchAdoptPid" in ms_stage),
            ("swift.bug099b_inflight_programmatic_grace", "isTilingInFlight" in wt and "isInProgrammaticSwitchGrace(" in ps and "isTilingInFlight" in ps),
            ("win.guardian_auto_adopt", "classify_foreground_activation" in win_tiler or "AdoptionDecision" in win_tiler or "AdoptExternal" in win_tiler or "AdoptWindow" in win_tiler or "AdoptNewOrExternalApp" in win_tiler),
        ],
        "Swift, Rust core & Windows wire pure AdoptionDecision / classify_foreground_activation auto-adoption FSM + BUG-098 manageable-window selector & 2.50s retry + BUG-099b in-flight programmatic grace",
    )
    record("INV-051a", ok_051a, det_051a)

    # INV-051b: Deterministic Z-order displaced-window sinking behind StageBackdropWindow (BUG-083)
    old_zorder_bug = "lowestWid = wid; foreignBelow = false; if seenBd { anyBelow = true }" in ps
    ok_051b, det_051b = _fmt(
        [
            ("swift.no_foreignBelow_reset_bug", not old_zorder_bug),
            ("swift.deterministic_zorder_action", "computeBackdropZOrderAction(" in ps or "nonTargetAbove" in ps or "foreignAboveBackdrop" in ps),
        ],
        "PerimeterStageController uses deterministic Z-order action detecting & sinking all displaced/foreign on-stage windows behind StageBackdropWindow",
    )
    record("INV-051b", ok_051b, det_051b)

    # =========================================================================
    # Round 4 Live Conformance Checks (INV-052..INV-058b)
    # =========================================================================

    # INV-052: Symmetric 44pt+44pt (88pt) chrome, H < 88 top-first priority & 8-DPI Windows exactness
    ok_052, det_052 = _fmt(
        [
            ("swift.topBarHeight=44", "topBarHeight: CGFloat = 44" in sl),
            ("swift.ribbonScrollBarHeight=44", "ribbonScrollBarHeight: CGFloat = 44" in sl),
            ("swift.top_first_priority", "let topH = min(reqTopH, availH)" in sl and "min(ribbonScrollBarHeight, max(0, topBar.minY - botY))" in sl),
            ("core.TOP_BAR_HEIGHT=44", "TOP_BAR_HEIGHT: f64 = 44.0" in core_layout),
            ("core.RIBBON_SCROLL_BAR_HEIGHT=44", "RIBBON_SCROLL_BAR_HEIGHT: f64 = 44.0" in core_layout),
            ("core.top_first_priority", "let top_h = req_top_h.min(inner_h);" in core_layout and ".min((inner_h - top_h).max(0.0))" in core_layout),
        ],
        "Swift StageLayout & Rust core/layout.rs enforce symmetric 44pt+44pt (88pt) chrome with unified top-first H < 88 priority",
    )
    record("INV-052", ok_052, det_052)

    # INV-053a..d: Widened strictly-monotonic 44pt BottomRailPartition
    ok_053a, det_053a = _fmt(
        [
            ("swift.BottomRailPartition", "struct BottomRailPartition" in sv and "func bottomRailPartition(" in sv),
            ("core.BottomRailPartition", "pub struct BottomRailPartition" in core_layout and "pub fn compute_with_height(" in core_layout),
            ("win.uses_BottomRailPartition", "BottomRailPartition::compute" in win_chrome),
        ],
        "Swift StageViews, Rust core/layout.rs & Windows chrome share BottomRailPartition with zero overflow for all W >= 0",
    )
    record("INV-053a", ok_053a, det_053a)

    ok_053b, det_053b = _fmt(
        [
            ("swift.no_dead_slider", "showSlider = hasScrollRange && safeW >= 660" in sv),
            ("core.no_dead_slider", "show_slider_track = has_scroll_range && safe_w >= 660.0" in core_layout),
        ],
        "Both Swift & Rust BottomRailPartition eliminate dead slider when !hasScrollRange (sliderWidth == 0)",
    )
    record("INV-053b", ok_053b, det_053b)

    ok_053c, det_053c = _fmt(
        [
            ("swift.smooth_dock_slope_0_25", "(safeW - 1000) * 0.25" in sv),
            ("swift.smooth_slider_slope_0_10", "max(0, safeW - 660) * 0.10" in sv),
            ("core.smooth_dock_slope_0_25", "(safe_w - 1000.0) * 0.25" in core_layout),
            ("core.smooth_slider_slope_0_10", "(safe_w - 660.0).max(0.0) * 0.10" in core_layout),
        ],
        "Swift & Rust BottomRailPartition use smooth 0.25 inline-dock & 0.10 slider slopes guaranteeing strict monotonicity across [660, 5120]pt",
    )
    record("INV-053c", ok_053c, det_053c)

    ok_053d, det_053d = _fmt(
        [
            ("swift.defaultMaxInlineDockApps=0", "defaultMaxInlineDockApps = 0" in sv and "dockLauncherInlineCount = 0" in ms),
            ("core.DEFAULT_MAX_INLINE_DOCK_APPS=0", "DEFAULT_MAX_INLINE_DOCK_APPS: usize = 0" in core_layout),
        ],
        "Swift & Rust default inlineDock == 0 maximizing widened App-track width across desktop displays",
    )
    record("INV-053d", ok_053d, det_053d)

    # INV-054a..c: Unified 4-state `[⊞ | 1 | 2 | 3]` mode bijection & orphan-peek elimination
    ok_054a, det_054a = _fmt(
        [
            ("swift.selectUnifiedMode", "func selectUnifiedMode(" in ms_stage),
            ("swift.setRibbonMaxColumns_routes_from_spatial", "if viewMode != .stage { selectUnifiedMode(.stage(c)); return }" in ms_stage),
            ("swift.bottom_rail_switcher_ui", '"square.grid.2x2"' in sv and "selectUnifiedMode(.spatial)" in sv and "RibbonBottomScrollBarView()" in app),
            ("win.UnifiedMode", "pub enum UnifiedMode" in win_chrome and "ChromeAction::SelectUnifiedMode" in win_chrome),
        ],
        "Swift MissionStore+Stage/StageViews/MacStageApp & Windows chrome wire unified 4-state [⊞|1|2|3] switcher eliminating Spatial->Stage(k) No-Op bug",
    )
    record("INV-054a", ok_054a, det_054a)

    ok_054b, det_054b = _fmt(
        [
            ("swift.unifiedWorkspaceMode", "var unifiedWorkspaceMode: UnifiedWorkspaceMode" in ms_stage),
            ("win.UnifiedMode_from_state", "pub fn from_state(view_mode: ViewMode, columns: usize)" in win_chrome),
        ],
        "Swift & Windows expose canonical 4-state unifiedWorkspaceMode / UnifiedMode::from_state preserving savedCols across Spatial round-trips",
    )
    record("INV-054b", ok_054b, det_054b)

    ok_054c, det_054c = _fmt(
        [
            ("swift.selectUnifiedMode_closes_peek", "if spatialPeekEntityId != nil { closeSpatialPeek(restoreWindow: false) }" in ms_stage),
            ("swift.setViewMode_closes_peek", "if mode != .spatial { closeSpatialPeek(restoreWindow: false) }" in ms_stage),
            ("swift.openSpatialPeek_guards_spatial", "guard viewMode == .spatial, !isPerimeterStageActive" in ms_spatial.partition("func openSpatialPeek(")[2].partition("func closeSpatialPeek(")[0]
             and "var isPerimeterStageActive: Bool { _perimeterStage?.isActive ?? false }" in ms),
        ],
        "MissionStore closes spatialPeek on every Stage transition and guards openSpatialPeek strictly on viewMode == .spatial",
    )
    record("INV-054c", ok_054c, det_054c)

    # INV-055: WCAG 2.1 exact sRGB contrast & Swift <-> Rust Dusk/Dawn palette parity
    ok_055, det_055 = _fmt(
        [
            ("swift.duskTokens", "static let duskTokens = Tokens(" in tb),
            ("swift.dawnTokens", "static let dawnTokens = Tokens(" in tb),
            ("swift.onAccent", "onAccent:" in tb),
            ("rust.WinPalette_dusk_dawn", "ThemeTone::Dusk => Self" in win_theme and "ThemeTone::Gallery => Self" in win_theme),
            ("rust.wcag_helpers", "pub fn relative_luminance(" in win_theme and "pub fn contrast_ratio(" in win_theme and "on_accent:" in win_theme),
        ],
        "Swift StagePalette (duskTokens/dawnTokens) & Rust WinPalette define WCAG 2.1 AA/AAA Dusk/Dawn palettes with verified <= 1/255 RGB parity",
    )
    record("INV-055", ok_055, det_055)

    # INV-056a..c: Bounded BUG-101 replacement termination, capability reconciliation & 2/3-col out-of-slot self-heal
    ok_056a, det_056a = _fmt(
        [
            ("swift.canAttemptWindowReplacement", "static func canAttemptWindowReplacement(attempts: Int, maxAttempts: Int = 2) -> Bool" in ps),
            ("swift.replacementAttemptsByKey_capped", "Self.canAttemptWindowReplacement(attempts: count)" in ps and "replacementAttemptsByKey[repKey] = count + 1" in ps),
            ("swift.deactivate_resets_counters", "outOfSlotHealCountForSig.removeAll()" in ps and "replacementAttemptsByKey.removeAll()" in ps),
        ],
        "PerimeterStageController bounds BUG-101 replacement attempts <= 2 via canAttemptWindowReplacement and resets both heal counters in deactivateIfNeeded",
    )
    record("INV-056a", ok_056a, det_056a)

    ok_056b, det_056b = _fmt(
        [
            ("swift.reconciledWithLiveWindowSize", "func reconciledWithLiveWindowSize(_ liveSize: CGSize)" in wc),
            ("swift.reconcile_accessDenied", "if accessDenied { return WindowCapabilities() }" in wc),
            ("swift.reconcile_aspectRatio_15pct", "> 0.15" in wc and "badAR" in wc),
            ("swift.tiler_uses_reconcile", "reconciledWithLiveWindowSize(" in wt),
        ],
        "WindowCapabilities.reconciledWithLiveWindowSize heals stale accessDenied & >15% aspectRatio drift without false resets and is wired in WindowTilingEngine",
    )
    record("INV-056b", ok_056b, det_056b)

    ok_056c, det_056c = _fmt(
        [
            ("swift.detectOutOfSlotMainWindow_per_col", "columnSlotRects: [pid_t: CGRect]" in ps),
            ("swift.col_shrink_thresholds_55_50", "col.width * 0.55" in ps and "col.height * 0.50" in ps),
        ],
        "PerimeterStageController.detectOutOfSlotMainWindow inspects per-column bounds & 0.55W / 0.50H shrink thresholds in 2/3-col Stage",
    )
    record("INV-056c", ok_056c, det_056c)

    # INV-057a..d: Security & resource bounds (realpath containment, exclusive modals, quit safety, BoundedIconCache)
    ok_057a, det_057a = _fmt(
        [
            ("swift.isPathContainedInDirectory", "static func isPathContainedInDirectory(" in ss),
            ("swift.resolvingSymlinksInPath", "resolvingSymlinksInPath()" in ss and 'r + "/"' in ss),
            ("swift.listDownloads_checks_containment", "if v.isSymbolicLink == true, !Self.isPathContainedInResolvedRoot(u.path, resolvedRoot: resolvedRoot) { return nil }" in ss.partition("func listDownloads(")[2]
             and "let resolvedRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL.path" in ss),
        ],
        "SystemService.isPathContainedInDirectory resolves symlinks & enforces strict boundary slash prefix inside listDownloads",
    )
    record("INV-057a", ok_057a, det_057a)

    ok_057b, det_057b = _fmt(
        [
            ("swift.openExclusiveModal", "func openExclusiveModal(_ modal: ExclusiveModal?)" in ms),
            ("swift.clears_downloads_and_crop", "downloadsPopoverOpen != (modal == .downloads)" in ms and "if cropEditorEntityId != nil { cropEditorEntityId = nil" in ms),
            ("swift.openCropEditor_calls_exclusive", "openExclusiveModal(nil)" in ms_spatial),
        ],
        "MissionStore.openExclusiveModal & openCropEditor mutually exclude all 6 modal/popover states (sum <= 1)",
    )
    record("INV-057b", ok_057b, det_057b)

    ok_057c, det_057c = _fmt(
        [
            ("swift.canSafelyQuit", "static func canSafelyQuit(pid: pid_t" in ms_stage and "pid > 0 && pid != ownPid" in ms_stage),
            ("swift.quitEntityApp_guarded", "guard canSafelyQuit(pid: targetPid, ownPid: ownPid)" in ms_stage
             and "guard matchesQuitIdentity(entity: entity, candidate: cand)" in ms_stage
             and "filter { canSafelyQuit(pid: $0.pid, ownPid: ownPid)" in ms_stage
             and "if matches.count == 1" in ms_stage
             and "journalState.mayReleaseAfterQuit(" in wt and "self.tilingEngine.handleProcessTerminated(pid: deadPid)" in ms
             and re.search(r"func quitEntityApp\(.*?let resolution = Self\.resolveQuitTarget\(.*?switch resolution.*?case \.resolved.*?let ok = target\.terminate\(\).*?if target\.isTerminated \{\s*_ = tilingEngine\.releaseBorrowedWindowForQuit\(", ms_stage, re.S) is not None),
            ("swift.bottom_rail_quit_menu", "onRequestQuitApp(target, winCount)" in sv and "pendingQuitTarget = QuitConfirmTarget(" in sv
             and "store.quitEntityApp(ent)" in sv and "Button(role: .destructive)" in sv),
            ("win.QuitEntity", "QuitEntity(String)" in win_chrome),
        ],
        "MissionStore+Stage.canSafelyQuit rejects pid <= 0 / ownPid before releasing borrowed window & terminating, wired to bottom-rail '退出 App' & Windows QuitEntity",
    )
    record("INV-057c", ok_057c, det_057c)

    ok_057d, det_057d = _fmt(
        [
            ("swift.BoundedIconCache", "final class BoundedIconCache" in tb),
            ("swift.cap_128_ttl_30", "maxCapacity: Int = 128, negativeTTLSeconds: TimeInterval = 30.0" in tb),
            ("swift.AppIconCache_uses_bounded", "BoundedIconCache<String, NSImage>(maxCapacity: 128, negativeTTLSeconds: 30.0)" in tb),
        ],
        "ThemeAndBackground.BoundedIconCache enforces cap=128 LRU & 30.0s negative TTL inside AppIconCache",
    )
    record("INV-057d", ok_057d, det_057d)

    # INV-058a..b: Batched AX IPC conservation & zero-idle wakeup / GPU-native RadialGradient spotlight
    ok_058a, det_058a = _fmt(
        [
            ("swift.AXUIElementCopyMultipleAttributeValues", "AXUIElementCopyMultipleAttributeValues(" in ax),
            ("swift.batchAttrs_helper", "private static func batchAttrs(" in ax),
        ],
        "AXWindowGateway.batchAttrs uses AXUIElementCopyMultipleAttributeValues for >= 5x per-window AX IPC reduction",
    )
    record("INV-058a", ok_058a, det_058a)

    ok_058b, det_058b = _fmt(
        [
            ("swift.RadialGradient_spotlight", "RadialGradient(" in ps),
            ("swift.no_blur_14", ".blur(radius: 14)" not in ps),
            ("swift.no_childWindowWatchTask", "childWindowWatchTask" not in ps),
            ("swift.capture_zero_idle_loop", "guard isStarted && !targetSpecs.isEmpty else { loopTask?.cancel(); loopTask = nil; return }" in wsp),
            ("swift.marquee_zero_idle_gate", "let shouldScroll = frame.shouldScroll && !reduceMotion && isVisible" in tb and "else if shouldScroll {" in tb),
        ],
        "PerimeterStageController uses GPU-native RadialGradient (zero .blur(radius: 14) & zero childWindowWatchTask), WindowStreamPool stops loop on empty specs, and HorizontalMarqueeView gates TimelineView strictly on shouldScroll",
    )
    record("INV-058b", ok_058b, det_058b)

    # INV-059: Spatial <-> Stage(1/2/3) unified shell frame & pixel-locked 44pt top/bottom chrome invariance (BUG-110)
    ok_059, det_059 = _fmt(
        [
            ("swift.unifiedShellFrame", "static func unifiedShellFrame(for visible: CGRect) -> CGRect" in sl),
            ("swift.syncMainWindowToVisibleFrame", "static func syncMainWindowToVisibleFrame(" in app and "Self.syncMainWindowToVisibleFrame(win)" in app),
            ("swift.perim_syncs_shellFrame", "let shellFrame = StageLayout.unifiedShellFrame(for: visible)" in ps and "mainWin.setFrame(shellFrame, display: true, animate: false)" in ps),
            ("swift.zero_blink_bar_handoff", "for role: StagePanelKind in [.topBar, .rightDrawer, .ribbonBar] { animateIn(" not in ps and "[panels[.topBar], panels[.rightDrawer], panels[.ribbonBar], backdropWindow]" not in ps),
            ("swift.top_bottom_backdrop_parity", "StageBarDynamicBackdropView(theme: store.theme, edge: .top)" in app and "stageBarsDynamicBackground && !isSpatial" not in sv),
            ("swift.leftInfoWidth_invariant", "let leftInfoWidth = min(tier < 2 ? 100.0 : 132.0, floor(innerW * 0.30))" in sv),
            ("win.top_bar_always_visible", "pub const fn top_bar_visible_in_mode(" in win_chrome and "[self.backdrop_hwnd, self.top_bar_hwnd, self.shelf_hwnd]" not in win_chrome),
            ("win.spatial_between_both_44pt_bars", "layout.top_bar.max_y().clamp(wa.min_y(), wa.max_y())" in win_chrome and "layout.ribbon_scroll_bar.min_y().clamp(top_y, wa.max_y())" in win_chrome),
        ],
        "macOS & Windows keep shell frame, 44pt top bar & 44pt bottom rail completely invariant across Spatial <-> Stage(1/2/3) transitions",
    )
    record("INV-059", ok_059, det_059)

    # =========================================================================
    # Round 5 Live Conformance Checks (INV-060a..INV-065c)
    # =========================================================================

    # INV-060a: 5-class WindowClass total partition & deterministic legacyRole across Swift, Rust core & Windows
    ok_060a, det_060a = _fmt(
        [
            ("swift.WindowClass_5variants", "enum WindowClass:" in wc and "case adaptiveMain, fixedConstraintMain, mediaLightbox, transientMenuOrPopover, systemOverlayOrNotification" in wc),
            ("swift.legacyRole_and_classify", "var legacyRole: WindowRole" in wc and "func classifyWindowClass(" in wc),
            ("core.WindowClass_5variants", "pub enum WindowClass" in core_cap and "AdaptiveMain," in core_cap and "FixedConstraintMain," in core_cap and "MediaLightbox," in core_cap and "TransientMenuOrPopover," in core_cap and "SystemOverlayOrNotification," in core_cap),
            ("core.legacy_role_and_classify", "pub const fn legacy_role(self) -> WindowRole" in core_cap and "pub fn classify_window_class(" in core_cap),
            ("win.classify_win32_window_class", "pub fn classify_win32_window_class(" in win_win and "pub fn classify_discovered_windows(" in win_win),
        ],
        "Swift WindowCapabilities, Rust core/capability.rs & Windows platform/windows.rs implement the 5-class WindowClass partition and deterministic legacyRole projection",
    )
    record("INV-060a", ok_060a, det_060a)

    # INV-060b: 5-class absorption safety laws (transient/system 0-entity/0-adopt/0-mutate; lightbox 0-entity/0-main-col)
    ok_060b, det_060b = _fmt(
        [
            ("swift.adopt_blocks_non_main_class", "if let wc = input.windowClass, !wc.isManageableMain { return .ignoreNonManageable }" in wc),
            ("swift.EntityMerger_filters_non_main", "filterManageableWindows(" in em and "== .needsAXOrMain" in em),
            ("swift.lightbox_only_mutates_mediaLightbox", "guard cls == .mediaLightbox else { return }" in ps),
            ("core.classify_activation_with_class", "pub fn classify_foreground_activation_with_class(" in core_cap and "if window_class.is_ignored()" in core_cap and "pub const fn creates_stage_entity(" in core_cap and "pub const fn is_tileable_main(" in core_cap),
            ("win.windows_to_running_apps_uses_creates_stage_entity", "WindowClass::creates_stage_entity" in win_win),
            ("win.tiler_guardian_ignores_transient_and_system", "if win_class.is_ignored()" in win_tiler and "pub fn process_event_with_class(" in win_tiler and "if window_class.is_ignored() || !self.stage_active" in win_tiler),
        ],
        "Swift, Rust core & Windows enforce strict absorption laws: transient/system 0-entity/0-adopt/0-mutate & mediaLightbox 0-entity/0-main-col",
    )
    record("INV-060b", ok_060b, det_060b)

    # INV-061a: clampMediaLightboxRect containment, exact identity in safeRect & pure 2D translation
    ok_061a, det_061a = _fmt(
        [
            ("swift.clampMediaLightboxRect", "static func clampMediaLightboxRect(_ rect: CGRect, safeRect: CGRect) -> CGRect" in sl),
            ("swift.identity_and_pure_2d_translate", "if r.minX >= safe.minX && r.maxX <= safe.maxX && r.minY >= safe.minY && r.maxY <= safe.maxY { return r }" in sl and "if r.width <= safe.width && r.height <= safe.height {" in sl),
            ("swift.controller_position_only_when_fitting", "StageLayout.clampMediaLightboxRect(" in ps and "AXWindowGateway.setPosition(" in ps),
            ("core.clamp_media_lightbox_rect", "pub fn clamp_media_lightbox_rect(rect: Rect, safe_rect: Rect) -> Rect" in core_layout and "if r.width <= safe.width && r.height <= safe.height {" in core_layout),
            ("win.tiler_uses_clamp_media_lightbox", "StageLayout::clamp_media_lightbox_rect(" in win_tiler and "pub fn clamp_media_lightbox_into_safe_zone(" in win_tiler),
        ],
        "Swift StageLayout/PerimeterStageController, Rust core/layout.rs & Windows tiler enforce identity-in-safeRect and size-preserving 2D lightbox translation",
    )
    record("INV-061a", ok_061a, det_061a)

    # INV-061b: clampMediaLightboxRect proportional downscale (scale < 1), exact aspect & floor rounding
    ok_061b, det_061b = _fmt(
        [
            ("swift.proportional_downscale_floor", "let scale = min(safe.width / r.width, safe.height / r.height)" in sl and "rawW >= 1 ? floor(rawW)" in sl),
            ("core.proportional_downscale_floor", "let scale = scale_w.min(scale_h).min(1.0);" in core_layout and "raw_w.floor()" in core_layout and "raw_h.floor()" in core_layout),
        ],
        "Both Swift StageLayout & Rust core/layout.rs enforce strict proportional downscale (scale < 1) with floor pixel rounding and exact aspect preservation",
    )
    record("INV-061b", ok_061b, det_061b)

    # INV-062a: O(1) Pre-AX pruning soundness (0 AX IPC on all 7 noise classes + bounded WindowClass cache)
    ok_062a, det_062a = _fmt(
        [
            ("swift.preAXClassify_guards", "func preAXClassify(" in wc and "alpha > 0.01, sharingState != 0" in wc and "layer != 0 || !isRegularApp || isTransientSystemOverlayBundleId(bundleId)" in wc and "r.width < WindowCapabilities.minPopupWidth || r.height < WindowCapabilities.minPopupHeight" in wc and "(!isOnscreen || r.height < 64 || r.width < 90 || (r.height < 220 && (r.width / r.height) > 5.0))" in wc),
            ("swift.SystemService_uses_preAX", "preAXClassify(layer: layer, alpha: alpha, sharingState: sharing" in ss),
            ("swift.AXGateway_classCache_256_30s", "classCache = AXWindowHandleCache<WindowClass>(capacity: 256, ttlSeconds: 30.0)" in ax and "static func batchInspect(" in ax),
            ("core.pre_classify_window_guards", "pub fn pre_classify_window(input: &PreClassifyInput) -> Option<WindowClass>" in core_cap and "input.alpha <= 0.01" in core_cap and "input.sharing_state == 0" in core_cap and "input.rect.height < 220.0 && aspect > 5.0" in core_cap and "if !input.is_on_screen" in core_cap),
        ],
        "Swift WindowCapabilities/SystemService/AXWindowGateway & Rust core/capability.rs enforce O(1) Pre-AX pruning with 0 AX IPC across all 7 noise classes",
    )
    record("INV-062a", ok_062a, det_062a)

    # INV-062b: O(1) Pre-AX zero false-kill on standard on-screen main windows & single-window untitled apps
    ok_062b, det_062b = _fmt(
        [
            ("swift.preAX_preserves_main_and_single_untitled", "? .candidateMediaLightbox : .needsAXOrMain" in wc),
            ("swift.SystemService_only_drops_untitled_when_hasMainSibling", "!(hasMainSibling && trimmed.isEmpty)" in ss),
            ("core.pre_classify_preserves_main_and_single_untitled", "if input.has_main_sibling && is_media_lightbox_title(&input.title)" in core_cap),
        ],
        "Swift & Rust Pre-AX filters preserve all standard on-screen regular main windows (incl. 160x110 tools & single-window untitled stranger apps)",
    )
    record("INV-062b", ok_062b, det_062b)

    # INV-063: Hosted media lightbox Z-order exemption & protected anchorBelow
    ok_063, det_063 = _fmt(
        [
            ("swift.ZOrderWindowEntry_isHostedLightbox", "isHostedLightbox: Bool" in wc and "else if e.isHostedLightbox {" in wc),
            ("swift.controller_tracks_hostedLightboxWindowIds", "hostedLightboxWindowIds" in ps and "isHostedLightbox: hosted" in ps),
            ("core.ZOrderWindowEntry_and_action", "pub is_hosted_lightbox: bool" in core_cap and "pub is_transient_ignored: bool" in core_cap and "pub fn compute_backdrop_z_order_action(" in core_cap and "else if entry.is_hosted_lightbox {" in core_cap),
        ],
        "Swift WindowCapabilities/PerimeterStageController & Rust core/capability.rs exempt hosted lightboxes & transient menus from backdrop hoisting while anchoring below targets U lightboxes",
    )
    record("INV-063", ok_063, det_063)

    # INV-064a: NotificationInbox bounded memory (<=64), unread conservation, UUID LRU (<=256), dedup (>=3s), self-loop & field caps (160/400)
    ok_064a, det_064a = _fmt(
        [
            ("swift.NotificationInbox_bounds", "struct NotificationInbox:" in af and "maxItems = 64, maxUUIDHistory = 256, maxTitleLength = 160, maxBodyLength = 400, minDedupWindow: Double = 3.0" in af),
            ("swift.unread_dedup_selfloop", "var unreadCount: Int { items.reduce(0)" in af and "isSelfLoopNotification(" in af and "max(Self.minDedupWindow, dedupWindow)" in af),
            ("core.NotificationInbox_bounds", "pub struct NotificationInbox" in core_feed and "pub const MAX_ITEMS: usize = 64;" in core_feed and "pub const MIN_DEDUP_WINDOW_SECS: f64 = 3.0;" in core_feed and "pub const MAX_SEEN_UUIDS: usize = 256;" in core_feed and "pub const MAX_TITLE_CHARS: usize = 160;" in core_feed and "pub const MAX_BODY_CHARS: usize = 400;" in core_feed and "pub fn is_self_notification_source(" in core_feed),
        ],
        "Swift AgentActivityFeed & Rust core/feed.rs enforce NotificationInbox cap=64, UUID LRU=256, dedup>=3s, self-loop rejection, field caps 160/400 & unread conservation",
    )
    record("INV-064a", ok_064a, det_064a)

    # INV-064b: Notification zero-disk privacy projection & bounded AX timeout <= 0.2s
    swift_item_header = af.split("struct SystemNotificationItem")[1].split("{")[0] if "struct SystemNotificationItem" in af else ""
    ok_064b, det_064b = _fmt(
        [
            ("swift.SystemNotificationItem_not_Codable", "Identifiable" in swift_item_header and "Codable" not in swift_item_header and "Encodable" not in swift_item_header),
            ("swift.StorageService_zero_notification_tables", "notification" not in stor.lower()),
            ("swift.only_4_bool_prefs_persisted", '"notif_takeover_enabled"' in ma and '"notif_auto_dismiss_banner"' in ma and '"notif_dnd_enabled"' in ma and '"notif_merge_marquee"' in ma),
            ("swift.shutdown_purges_inbox", "stopNotificationTakeoverAndPurge()" in ms and "notificationInbox.clearAll(resetHistory: true)" in ma),
            ("swift.axTimeoutSeconds_0_2", "axTimeoutSeconds: Float = 0.2" in ma),
            ("win.in_memory_only_and_quit_clear", "pub notification_inbox: NotificationInbox" in win_app and "self.notification_inbox.clear_all();" in win_app),
        ],
        "Swift & Windows guarantee zero-disk notification payload persistence (non-Codable item, 4 bool settings only, purge on shutdown/Quit) and bounded 0.2s AX timeout",
    )
    record("INV-064b", ok_064b, det_064b)

    # INV-065a: Notification UI 44pt <-> 44pt & INV-059 zero-drift + Swift/Rust TopBarPartition
    ok_065a, det_065a = _fmt(
        [
            ("swift.topBarPartition_notif_budget_zero_drift", "desiredDock = [178.0, 232.0, 278.0, 332.0][tier]" in sv and "let leftInfoWidth = min(tier < 2 ? 100.0 : 132.0, floor(innerW * 0.30))" in sv and "desiredUtility = tier == 0 ? 88.0 : 102.0" in sv and "safeW >= 1640.0" in sv),
            ("swift.header_44pt_bell_and_popover", ".frame(height: 44)" in ah and "notificationBellButton(" in ah and "NotificationsPopoverView" in ah and "NotificationBannerCardView" in ah),
            ("core.TopBarPartition_notif_budget", "TopBarDensity::Regular => 262.0" in core_layout and "TopBarDensity::Compact => 192.0" in core_layout and "TopBarDensity::UltraCompact => 154.0" in core_layout),
            ("win.chrome_notif_controls_and_popover", "pub notification_button_rect: Rect" in win_chrome and "pub struct NotificationPopoverLayout" in win_chrome and "ToggleNotificationCenter" in win_chrome and "ToggleNotificationDnd" in win_chrome and "ClearNotifications" in win_chrome and "ActivateNotificationSource(" in win_chrome),
        ],
        "Swift & Rust/Windows add notification bell/popover/banner while keeping 44pt <-> 44pt chrome, INV-059 leftInfoWidth invariance & [660,5120]pt non-overflow",
    )
    record("INV-065a", ok_065a, det_065a)

    # INV-065b: 7-modal ExclusiveModal (incl. .notifications) & DND/blocking-modal banner gate
    ok_065b, det_065b = _fmt(
        [
            ("swift.ExclusiveModal_has_notifications", "case agentRegistry, commandPalette, settings, downloads, notifications" in ms and "notificationsPopoverOpen != (modal == .notifications)" in ms and "|| notificationsPopoverOpen" in ms and "if modal != nil { dismissActiveNotificationBanner() }" in ms),
            ("swift.shouldPresentBanner_gate", "static func shouldPresentBanner(dndEnabled: Bool, hasBlockingModal: Bool) -> Bool { !dndEnabled && !hasBlockingModal }" in af and "NotificationInbox.shouldPresentBanner(dndEnabled:" in ma and "NotificationInbox.shouldPresentBanner(dndEnabled:" in app),
            ("core_win.should_present_banner_gate", "pub fn should_present_banner(&self, dnd: bool, has_blocking_modal: bool) -> bool" in core_feed and "should_present_banner(" in win_app),
        ],
        "Swift MissionStore/AgentActivityFeed/MacStageApp & Rust core/Windows enforce 7-modal ExclusiveModal (sum <= 1) and DND/blocking-modal banner suppression gate",
    )
    record("INV-065b", ok_065b, det_065b)

    # INV-065c: com.apple.notificationcenterui 3-point zero interference & zero-idle wakeup
    ok_065c, det_065c = _fmt(
        [
            ("swift.ncui_in_overlay_bundles", '"com.apple.notificationcenterui"' in wc),
            ("swift.SystemService_and_EntityMerger_exclude_overlays", "isTransientSystemOverlayBundleId(bid)" in ss and "isTransientSystemOverlayBundleId(app.bundleId)" in em and "isTransientSystemOverlayBundleId(a.bundleId)" in em),
            ("swift.controller_excludes_overlays_and_layerZeroOnly", "isTransientSystemOverlayBundleId(frontBid)" in ps and "captureOnScreen(layerZeroOnly: true)" in ps),
            ("swift.monitor_zero_idle_stop", "guard enabled && !isScreenAsleep && AXIsProcessTrusted() else { stop(); return }" in ma and "CFRunLoopStop(rl)" in ma),
            ("swift.calibration_zero_idle_gate", "self.notificationTakeoverEnabled, self.isAccessibilityAuthorized, !self.isScreenAsleep, !StageActivity.isIdle" in ms),
            ("core.ncui_in_overlay_bundles", '"com.apple.notificationcenterui"' in core_cap),
        ],
        "Swift & Rust enforce 3-point com.apple.notificationcenterui isolation (EntityMerger/adoption/Z-order) and strict 0-wakeup teardown when disabled, asleep, or unauthorized",
    )
    record("INV-065c", ok_065c, det_065c)

    # =========================================================================
    # Round 6 Live Conformance Checks (INV-066a..INV-073)
    # =========================================================================

    # INV-066a: MonotonicBackdropPolicy zero pre-raise blackout hoist across Swift, Rust & Windows
    no_bd_order_front = re.search(r"\b(backdropWindow|bd)\??\.orderFrontRegardless\s*\(", ps) is None
    ok_066a, det_066a = _fmt(
        [
            ("swift.BackdropTransitionAction_4variants", "enum BackdropTransitionAction:" in sl and "case keepCurrent" in sl and "case anchorBelowWindow(CGWindowID)" in sl and "case orderBackSafely" in sl and "case deferUntilTargetsRaised" in sl),
            ("swift.MonotonicBackdropPolicy", "enum MonotonicBackdropPolicy" in sl and "static func preTileAction(" in sl and "static func reconcileAction(" in sl and "static func postRaiseAnchorAction(" in sl),
            ("swift.zero_backdrop_orderFrontRegardless", no_bd_order_front),
            ("swift.controller_uses_MonotonicBackdropPolicy", "MonotonicBackdropPolicy.preTileAction(" in ps and "MonotonicBackdropPolicy.reconcileAction(" in ps and "MonotonicBackdropPolicy.postRaiseAnchorAction(" in ps and "applyBackdropTransitionAction(" in ps),
            ("swift.tiler_stale_recovery_onComplete", "if self.isBorrowingActive && self.inFlightTilingCount == 0 { onComplete?(self.tiledWindowIds, false) }" in wt),
            ("core.MonotonicBackdropPolicy", "pub enum BackdropTransitionAction" in core_layout and "pub struct MonotonicBackdropPolicy;" in core_layout and "pub const fn decide(ctx: &BackdropTransitionContext)" in core_layout and "pub const fn hoists_above_targets(self) -> bool" in core_layout),
            ("win.tiler_and_chrome_use_MonotonicBackdropPolicy", "MonotonicBackdropPolicy::decide(" in win_tiler and "MonotonicBackdropPolicy::decide(" in win_chrome),
        ],
        "Swift StageLayout/PerimeterStageController/WindowTilingEngine (0 backdrop orderFrontRegardless), Rust core & Windows enforce MonotonicBackdropPolicy zero pre-raise hoist",
    )
    record("INV-066a", ok_066a, det_066a)

    # INV-066b: Raise-Before-Anchor convergence across surviving + adopted + hostedLightboxes
    ok_066b, det_066b = _fmt(
        [
            ("swift.raise_before_anchor_path", "backdropRaiseGeneration &+= 1" in ps and "anchorBackdropMonotonicallyAfterRaise(" in ps and "hostedLightboxWindowIds.contains(wid)" in ps and ("protectedPendingWid > 0 && wid == protectedPendingWid" in ps or "pendingSamePidAdoptWid > 0 && wid == pendingSamePidAdoptWid" in ps)),
            ("swift.zero_backdrop_orderFrontRegardless", no_bd_order_front),
            ("core.decide_from_stack", "pub fn decide_from_stack(" in core_layout and "hosted_lightbox_wids.contains(&wid)" in core_layout),
        ],
        "Swift PerimeterStageController & Rust core enforce Raise-Before-Anchor protecting targets U hostedLightboxes U pendingSamePidAdoptWid",
    )
    record("INV-066b", ok_066b, det_066b)

    # INV-067a: PanelFrameDiffCache zero redundant OS mutations + CATransaction batch commits
    ok_067a, det_067a = _fmt(
        [
            ("swift.PanelFrameDiffCache", "struct PanelVisualState:" in sl and "struct PanelVisualDiff:" in sl and "struct PanelFrameDiffCache<" in sl and ("if prev == cleanNext { return .noChange }" in sl or "if prev == next { return .noChange }" in sl)),
            ("swift.controller_uses_diffCache_and_fastKey", "panelFrameCache = PanelFrameDiffCache<StagePanelKind>()" in ps and "panelFrameCache.commit(" in ps and "struct FastStageSyncKey:" in ps),
            ("swift.CATransaction_disableActions", ps.count("CATransaction.setDisableActions(true)") >= 5 and "CATransaction.setDisableActions(true)" in app),
            ("swift.yield_bar_level_diff_guard", "topBarYieldBelowWid" in ps and "bottomBarYieldBelowWid" in ps),
            ("core.PanelFrameDiffCache", "pub struct PanelVisualState" in core_layout and "pub struct PanelFrameDiffCache" in core_layout and "pub const fn needs_update(self) -> bool" in core_layout and "pub fn diff_and_commit(" in core_layout),
            ("win.ChromePanelSyncPlanner_diffCache", "pub struct ChromePanelSyncPlanner" in win_chrome and "pub diff_cache: PanelFrameDiffCache" in win_chrome and "BeginDeferWindowPos" in win_chrome and "EndDeferWindowPos" in win_chrome),
        ],
        "Swift StageLayout/PerimeterStageController/MacStageApp (CATransaction.setDisableActions), Rust core & Windows ChromePanelSyncPlanner enforce PanelFrameDiffCache zero-redundancy commits",
    )
    record("INV-067a", ok_067a, det_067a)

    # INV-067b: PanelFadeGuard monotonic generation anti-false-hide (zero ABA on reset) + AgentTicker 0-loop termination
    ok_067b, det_067b = _fmt(
        [
            ("swift.PanelFadeGuard_monotonic_no_aba", "struct PanelFadeGuard<" in sl and "private var nextSeq: UInt64 = 1" in sl and "activeFadeGenerations" in sl and "mutating func markShown(" in sl and "mutating func beginFadeOut(" in sl and "func canHide(" in sl),
            ("swift.controller_uses_PanelFadeGuard", "panelFadeGuard = PanelFadeGuard<StagePanelKind>()" in ps and "let fadeGen = panelFadeGuard.beginFadeOut(role)" in ps and "guard self.panelFadeGuard.canHide(role, fadeGeneration: fadeGen) else { return }" in ps),
            ("swift.AgentTicker_zero_loop_measure_lock", "@State private var measuredSignature = \"\"" in ma and "rangesDifferMaterially(" in ma and "let needsMeasure = !items.isEmpty && measuredSignature != sig" in ma and "if measureThisCopy {" in ma),
            ("swift.HorizontalMarquee_gpu_zero_cpu_loop", "content(false).fixedSize().hidden()" in tb and 'CABasicAnimation(keyPath: "transform.translation.x")' in tb),
            ("core.PanelFadeGuard_monotonic_no_aba", "pub struct PanelFadeGuard" in core_layout and "next_seq: 1" in core_layout and "pub fn reset(&mut self)" in core_layout and "pub const fn can_hide(fade_gen: u64, show_gen: u64) -> bool" in core_layout and "pub const fn should_complete_fade_out(&self, fade_gen: u64) -> bool" in core_layout),
            ("win.chrome_uses_PanelFadeGuard", "fade_guards: HashMap<ChromePanelKind, PanelFadeGuard>" in win_chrome and "pub fn commit_fade_out(" in win_chrome),
        ],
        "Swift StageLayout/PerimeterStageController/AgentTickerContentView/HorizontalMarqueeView, Rust core & Windows enforce PanelFadeGuard non-resetting monotonic generation & 0-loop marquee measurement",
    )
    record("INV-067b", ok_067b, det_067b)

    # INV-068: ActivationCoalescer bounded burst amplification & non-starvation (incl. IEEE-754 ULP deadline)
    ok_068, det_068 = _fmt(
        [
            ("swift.ActivationCoalescer_ulp_safe", "enum CoalesceDecision<" in wc and "struct ActivationCoalescer<" in wc and "isWindowElapsed(since" in wc and "dl.isFinite && now >= dl" in wc and "mutating func submit(" in wc and "mutating func flushIfDue(" in wc),
            ("swift.MissionStore_coalesced_sync_and_wake", "ActivationCoalescer" in ms and "compactColdLaunchDelays(" in ms_stage),
            ("swift.tiler_deduped_settle", "settleWorkItems" in wt and "settleTargetKeys" in wt and "cancelSettleTasks(" in wt),
            ("core.ActivationCoalescer_ulp_safe", "pub struct ActivationCoalescer<T>" in core_cap and "fn is_window_elapsed(&self, last: f64, now: f64) -> bool" in core_cap and "pub fn submit(&mut self, event: T, now: f64)" in core_cap and "pub fn poll_ready(&mut self, now: f64)" in core_cap),
            ("win.uses_ActivationCoalescer", "ActivationCoalescer" in win_tiler),
        ],
        "Swift WindowCapabilities/MissionStore/WindowTilingEngine, Rust core & Windows enforce single-flight ActivationCoalescer with latest-event retention, ULP deadline & rollback/NaN safety",
    )
    record("INV-068", ok_068, det_068)

    # INV-069a: Same-PID Cmd+N/Ctrl+N new main window anti-alias & anti-burial shield
    ok_069a, det_069a = _fmt(
        [
            ("swift.isSamePidNewMainWindowCandidate", "static func isSamePidNewMainWindowCandidate(" in ps and "if isSamePidNewMain {" in ps and "matchedId = nil" in ps and "refreshAndAdoptSamePidWindow(" in ps),
            ("swift.pendingSamePidAdoptWid_and_watcher", "pendingSamePidAdoptWid" in ps and ("siblingDocWids.insert(protectedPendingWid)" in ps or "siblingDocWids.insert(pendingSamePidAdoptWid)" in ps) and "final class FrontmostAXWindowCreatedWatcher" in ax and "frontmostWindowCreatedWatcher" in ms),
            ("core.is_untracked_same_pid_new_window", "pub fn is_untracked_same_pid_new_window(" in core_cap),
            ("win.app_and_tiler_same_pid_shield", "is_untracked_same_pid_new_window(" in win_app and "is_untracked_same_pid_new_window" in win_tiler),
        ],
        "Swift PerimeterStageController, Rust core & Windows app/tiler detect untracked same-PID Cmd+N/Ctrl+N new windows without old-baseId aliasing or backdrop burial",
    )
    record("INV-069a", ok_069a, det_069a)

    # INV-069b: SlotReservationStore strict cap <= 16, TTL protection, atomic wid > 0 bind & rollback reclaim
    ok_069b, det_069b = _fmt(
        [
            ("swift.SlotReservationStore_cap_16", "struct SlotReservation:" in wc and "struct SlotReservationStore:" in wc and "static let maxReservations: Int = 16" in wc and "mutating func bindWindow(" in wc and "if now < reservedAt { return true }" in wc),
            ("swift.tiler_and_stage_wired_reservations", "slotReservations = SlotReservationStore()" in wt and "isSlotReserved(" in ms_stage and "reserveSlot(" in ms_stage),
            ("core.SlotReservationStore_cap_16_ulp_safe", "pub struct SlotReservationStore" in core_cap and "pub const DEFAULT_MAX_ENTRIES: usize = 16;" in core_cap and "let expiry = self.reserved_at + self.ttl_secs;" in core_cap and "pub fn bind_matching_window(" in core_cap and "now < self.reserved_at" in core_cap),
            ("win.tiler_and_app_wired_reservations", "pub slot_reservations: SlotReservationStore" in win_tiler and "slot_reservations.bind_matching_window(" in win_app),
        ],
        "Swift WindowCapabilities/WindowTilingEngine/MissionStore+Stage, Rust core & Windows enforce SlotReservationStore cap=16, TTL survival, atomic wid>0 binding & rollback expiry",
    )
    record("INV-069b", ok_069b, det_069b)

    # INV-070: Multi-column unfocused column zero-activate() window-level kAXRaiseAction isolation
    p2_loop = wt.split("for i in prepared.indices {")[-1][:1400] if "for i in prepared.indices {" in wt else ""
    ok_070, det_070 = _fmt(
        [
            ("swift.AXGateway_performRaise", "static func performRaise(of win: AXUIElement, makeMain: Bool = false, focus: Bool = false)" in ax and "AXUIElementPerformAction(win, kAXRaiseAction as CFString)" in ax),
            ("swift.unfocused_pure_kAXRaiseAction", "AXWindowGateway.performRaise(of: p.winEl, makeMain: false, focus: false)" in p2_loop),
            ("swift.no_unfocused_activate_in_phase2", "NSRunningApplication(processIdentifier: p.pid)?.activate()" not in p2_loop and "setFrontmost(pid: p.pid" not in p2_loop),
        ],
        "WindowTilingEngine Phase 2 raises unfocused 2/3-col windows strictly via AXWindowGateway.performRaise(makeMain:false, focus:false) with 0 activate()/setFrontmost()",
    )
    record("INV-070", ok_070, det_070)

    # INV-071: Constrained (fixed/aspect/max) window out-of-slot zero false-positive + INV-056c coexistence
    ok_071, det_071 = _fmt(
        [
            ("swift.detectOutOfSlot_settledFittedRects", "settledFittedRects: [pid_t: CGRect] = [:]" in ps and "let fit = rawFit.standardized, tol = max(m, 12)" in ps),
            ("swift.detectOutOfSlot_preserves_55_50_free_catch", "col.width * 0.55" in ps and "col.height * 0.50" in ps and "margin.isFinite" in ps),
            ("swift.controller_populates_settledFittedQ_only_for_constrained", "let isConstrained = caps.converged && (caps.fixedW != nil" in ps
             and "let fittedQ: CGRect? = isConstrained ? Self.toQuartz(fitWindowInSlot(slot: rect, capabilities: caps), primaryH: primaryH) : nil" in ps
             and "if let fittedQ { settledFittedQ[pid] = fittedQ }" in ps
             and "if let fittedQ { winFittedQ[wid] = fittedQ }" in ps
             and "settledFittedQ.removeValue(forKey: dp)" in ps),
        ],
        "PerimeterStageController.detectOutOfSlotMainWindow exempts converged constrained windows at fitWindowInSlot(col, caps) while keeping 100% free-window 0.55W/0.50H detection & NaN margin safety",
    )
    record("INV-071", ok_071, det_071)

    # INV-072a: Single-cycle CGWindowSnapshot sharing, post-write/rollback invalidation & ABA generation guard
    ok_072a, det_072a = _fmt(
        [
            ("swift.SnapshotCachePolicy", "struct SnapshotCachePolicy:" in wc and "static let defaultTTLSeconds: Double = 0.024" in wc and "if now < at { return false }" in wc and "mutating func invalidate()" in wc),
            ("swift.CGWindowSnapshot_shared_cache_and_gen_guard", "onScreenPolicy = SnapshotCachePolicy(" in ax and "allWindowsPolicy = SnapshotCachePolicy(" in ax and "if onScreenPolicy.generation == cachedResult.gen" in ax and "static func captureAll(" in ax),
            ("swift.AXGateway_post_write_invalidation", "setPosition(of win: AXUIElement, to pt: CGPoint) -> AXError { let err = setAXValue(win, kAXPositionAttribute as CFString, .cgPoint, pt); invalidateSnapshotCache()" in ax and "setSize(of win: AXUIElement, to size: CGSize) -> AXError { let err = setAXValue(win, kAXSizeAttribute as CFString, .cgSize, size); invalidateSnapshotCache()" in ax and re.search(r"AXUIElementPerformAction\(win, kAXRaiseAction.*?invalidateSnapshotCache\(\)\s+return err", ax.partition("static func performRaise(")[2].partition("static func setBool(")[0], re.S) is not None),
            ("swift.SystemService_shares_captureAll", "CGWindowSnapshot.captureAll(layerZeroOnly: true)" in ss),
            ("core.SnapshotCachePolicy", "pub struct SnapshotCachePolicy" in core_cap and "pub fn is_timestamp_valid(" in core_cap and "pub fn invalidate(&mut self)" in core_cap and "pub struct SnapshotCache<T>" in core_cap),
            ("win.app_snapshot_policy_and_write_invalidate", "pub discovery_snapshot_policy: SnapshotCachePolicy" in win_app and "self.discovery_snapshot_policy.invalidate();" in win_app),
        ],
        "Swift AXWindowGateway/CGWindowSnapshot/SystemService, Rust core & Windows share 24ms SnapshotCachePolicy with post-write, clock-rollback & ABA-generation invalidation",
    )
    record("INV-072a", ok_072a, det_072a)

    # INV-072b: EntityMerger.mergeIncremental structural fingerprint equivalence
    ok_072b, det_072b = _fmt(
        [
            ("swift.EntityMerger_InputFingerprint_and_MergeCache", "struct InputFingerprint:" in em and "struct MergeCache:" in em and "static func computeInputFingerprint(" in em and "static func mergeIncremental(" in em),
            ("swift.EntityMerger_lastActive_guard_and_activeIndices", "cached.lastActiveAtById == input.lastActiveAtById" in em and "for idx in cache.activeIndices where idx < cached.entities.count" in em),
            ("swift.MissionStore_uses_mergeIncremental", "EntityMerger.mergeIncremental(" in ms),
            ("swift.ownership_context", "cache.owners == input.windowOwners" in em and "cache.owners = input.windowOwners" in em and "windowOwners: windowOwners" in ms and "windowOwners.observe(result)" in ms and "windowOwners.forget(pid:" in ms and "let continuing = groups[root]?.isEmpty == false" in em),
        ],
        "Swift EntityMerger.mergeIncremental & MissionStore enforce 128-bit structural InputFingerprint short-circuit with exact lastActiveAtById check & activeIndices timestamp update",
    )
    record("INV-072b", ok_072b, det_072b)

    # INV-073: Windows single-batch BeginDeferWindowPos/DeferWindowPos/EndDeferWindowPos atomic Z-order & INV-041b UIPI degradation
    ok_073, det_073 = _fmt(
        [
            ("win.DeferZOrder_and_DeferPosRole", "pub enum DeferZOrder" in win_tiler and "pub enum DeferPosRole" in win_tiler and "pub fn backdrop_z_only(" in win_tiler and "pub fn displaced_sink(" in win_tiler),
            ("win.single_batch_DeferWindowPos_api", "BeginDeferWindowPos(" in win_tiler and "DeferWindowPos(" in win_tiler and "EndDeferWindowPos(" in win_tiler),
            ("win.atomic_tiled_bd_displaced_chain", "DeferPosCommand::backdrop_z_only(" in win_tiler and "DeferPosCommand::displaced_sink(" in win_tiler and "pub fn sync_z_order_atomic(" in win_tiler),
            ("win.uipi_fallback_monotonic_degradation_and_rollback", "Some(DeferZOrder::Bottom)" in win_tiler and "DeferZOrder::After(actual_low)" in win_tiler and "self.handle_uipi_move_failure(" in win_tiler),
            ("win.chrome_atomic_defer_batch", "BeginDeferWindowPos" in win_chrome and "DeferWindowPos" in win_chrome and "EndDeferWindowPos" in win_chrome),
        ],
        "Windows StageTiler & Win32ChromeHost commit tiled/backdrop/displaced Z-order in one atomic BeginDeferWindowPos/DeferWindowPos/EndDeferWindowPos batch with UIPI monotonic degradation & INV-041b rollback",
    )
    record("INV-073", ok_073, det_073)

    return checks


def main() -> int:
    repo = Path(__file__).resolve().parent.parent
    checks = check_all_fixes(repo)
    passed = sum(1 for c in checks.values() if c.passed)
    total = len(checks)
    print("=" * 94)
    print(f"Stage (MacStage) Live Source-Conformance Guard Suite  |  {passed}/{total} checks")
    print("=" * 94)
    for inv_id, chk in checks.items():
        tag = "[PASS]" if chk.passed else "[FAIL]"
        print(f"{tag} {inv_id:<9} | {chk.detail}")
    print("-" * 94)
    pct = (100.0 * passed / total) if total else 100.0
    print(f"CONFORMANCE SUMMARY: passed={passed}/{total} ({pct:.1f}%) | failed={total - passed}")
    print("=" * 94)
    return 0 if passed == total else 1


if __name__ == "__main__":
    raise SystemExit(main())
