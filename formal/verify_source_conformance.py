"""
Live Source-Conformance Verification against `macos-app/Sources/` and `core/src/`.

For every Phase-1 counterexample (`INV-001b`, `INV-002d`, `INV-004b`, `INV-011b`, `INV-013b`,
`INV-014`, `INV-017`, `INV-018`, `INV-019`, `INV-021a`, `INV-021b`, `INV-023b`, `INV-024`,
`INV-025`, `INV-026b`, `INV-027b`, `INV-028b`, `INV-031`, `INV-032`, `INV-033`, `INV-034`,
`INV-035`), checks that the live production source files actually implement the proved
fixed specification (and do not contain the pre-fix defect pattern).
"""
from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
import re


@dataclass
class ConformanceCheck:
    inv_id: str
    passed: bool
    detail: str


def _read(repo: Path, rel: str) -> str:
    p = repo / rel
    return p.read_text(encoding="utf-8") if p.exists() else ""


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

    checks: dict[str, ConformanceCheck] = {}

    def record(inv_id: str, ok: bool, detail: str):
        checks[inv_id] = ConformanceCheck(inv_id=inv_id, passed=ok, detail=detail)

    # INV-001b: PerimeterStageController width guard >= 660 AND StageLayout.compute no forced minSlotWidth overlap
    ok_001b = (
        ("visible.width >= 660" in ps)
        and ("max(0, rightDrawer.minX - gap - slotX)" in sl)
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
        ("if isActive && isFront { lastActive[eid] = nowSec }" in em)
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
        and ("raw.first == 0x0A" in ft)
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

    # INV-027b: WindowTilingEngine BorrowJournalStateMachine, stale-abort returns moved journals, applyFrame restore, epoch-guarded unlink
    ok_027b = (
        ("struct BorrowJournalStateMachine" in wt)
        and ("if isStale() { return (buildOutcomes(cg: nil), missing) }" in wt)
        and ("batchEpoch < lastRestoreEpoch" in wt)
        and ("AXWindowGateway.applyFrame(of: axWin, pid: pid, position: pos, size: CGSize(width: entry.width, height: entry.height)" in wt)
        and ("if epochLock.withLock({ $0 }) == restoreEpoch" in wt)
    )
    record("INV-027b", ok_027b, "WindowTilingEngine uses BorrowJournalStateMachine with epoch-guarded unlink, preserves moved journals on stale abort, and restores via applyFrame")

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

    return checks
