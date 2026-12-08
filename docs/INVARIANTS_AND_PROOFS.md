# Stage (MacStage) Formal Invariants & Machine-Checked Proofs

This document catalogs all **35 implicit invariant families (53 machine-checked formal verification obligations)** across the Stage (`macos-app/`, `core/`, `windows-app/`) geometry, multi-display coordinates, popup safe-zone clamping, ribbon/focus ordering, entity merging, incremental JSONL/UTF-8 tailing, quota aggregation, activity feed, borrow-and-return window restoration, Z-order/non-activation state machines, and Windows DWM border-compensation geometry.

Every invariant below is machine-checked by executing the Z3 SMT + exhaustive bounded model checking + live source-conformance suite in [`formal/verify_invariants.py`](../formal/verify_invariants.py).

## How to Run the Formal Verification Suite

```bash
# 1) One-time venv setup (already installed at formal/.venv with Z3 5.5.0)
cd formal && uv venv .venv && uv pip install --python .venv/bin/python z3-solver && cd ..

# 2) Run all 53 formal proofs + live Swift/Rust fix-conformance checks (~9.7s wall time)
formal/.venv/bin/python formal/verify_invariants.py

# 3) Strict zero-counterexample CI gate (exits 0 iff all 53 obligations are PROVED / PROVED_FIXED)
formal/.venv/bin/python formal/verify_invariants.py --require-zero-counterexamples

# 4) Re-run Phase-1 baseline witness report only (skips live conformance check)
formal/.venv/bin/python formal/verify_invariants.py --baseline-only
```

Machine-readable output is written to [`formal/verification_report.json`](../formal/verification_report.json).

---

## Verification Summary (Phase 1 Baseline $\to$ Phase 2 Post-Fix)

| Metric | Phase 1 (Pre-Fix Baseline) | Phase 2 (Post-Fix Live Verification) |
| :--- | ---: | ---: |
| Total formal obligations (`INV-001`..`INV-035`) | 53 | **53** |
| **PROVED** directly on baseline & fixed code | 31 | **31** |
| **COUNTEREXAMPLE FOUND** in pre-fix Swift | 22 | **0 unresolved** |
| **PROVED / FIXED** (fixed spec proved UNSAT/0-violation + live Swift & Rust conformance verified) | 0 (22/22 specs proved) | **22 / 22 (100%)** |
| **Total PROVED** | 31 / 53 | **53 / 53 (100%)** |
| Solver & Runtime | Z3 5.5.0 + Python 3.12 BMC | Z3 5.5.0 + Python 3.12 BMC (`~9.8s`, exit `0`) |

---

## 1. Geometry, Multi-Display Coordinates, Popups, IEEE-754 Rect Bounds & Windows DWM (`formal/proof_geometry.py`)

### `INV-001a` — StageLayout Perimeter Disjointness & Containment (`W >= 660, H >= 424`)
- **Source**: `macos-app/Sources/StageLayout.swift:21-49`
- **Formal Specification**:
  $$\forall v_x, v_y, v_w, v_h \in \mathbb{R},\; d \in \{\top,\bot\}:\quad (v_w \ge 660 \land v_h \ge 424) \implies \begin{cases} \text{topBar}, \text{ribbonScrollBar}, \text{stageSlot}, \text{rightDrawer} \subseteq \text{visible} \\ \text{stageSlot}.\min_y - \text{ribbonScrollBar}.\max_y = 8 \\ \text{topBar}.\min_y - \text{stageSlot}.\max_y = 10 \\ d \implies \text{rightDrawer}.\min_x - \text{stageSlot}.\max_x = 10 \\ \text{all dimensions} > 0 \end{cases}$$
- **Proof Method**: Z3 SMT (`QF_LRA`, `UNSAT`)
- **Status**: **PROVED**

### `INV-001b` — StageLayout Non-Overlap Under Controller Guard (`W > 640, H > 440`, `BUG-002`)
- **Source**: `macos-app/Sources/PerimeterStageController.swift:196` & `StageLayout.swift:21-49` & `core/src/layout.rs`
- **Proof Method**: Z3 SMT (`QF_LRA`, pre-fix `SAT` witness + fixed `UNSAT` + live conformance)
- **Pre-Fix Counterexample**: `visible = (0, 0, 649, 441), hasRightDrawer = true` $\implies$ `stageSlot.maxX = 372.0 > 371.0 = rightDrawer.minX` (**1.0pt overlap**; up to 9pt overlap for `w = 641`, and 10pt gap violated across `(640, 660)`).
- **Phase 2 Fix Verified**: `PerimeterStageController` raised admission guard to `visible.width >= 660`, `StageLayout.compute` clamps `slotW = hasRightDrawer ? max(0, rightDrawer.minX - gap - slotX) : availW` with ULP-safe loop, and `core/src/layout.rs` guards `can_show_drawer`.
- **Status**: **PROVED / FIXED**

### `INV-001c` — Fixed `StageLayout.compute` Universal Pairwise Disjointness ($\forall W \ge 0, H \ge 0$)
- **Source**: `macos-app/Sources/StageLayout.swift:21-49` & `core/src/layout.rs:117-155`
- **Formal Specification**: Over ALL non-negative screen dimensions $(W \ge 0, H \ge 0)$ (even sub-minimum screens $< 660 \times 424$): all computed dimensions are $\ge 0$, `topBar` and `ribbonScrollBar` never overlap whenever both have positive height (or $H \ge 24$), positive-height `stageSlot` keeps $\ge 8\text{pt}$ bottom and $\ge 10\text{pt}$ top clearance, and positive-width `stageSlot` keeps $\ge 10\text{pt}$ clearance from `rightDrawer`.
- **Proof Method**: Z3 SMT (`QF_LRA`, `UNSAT`)
- **Status**: **PROVED**

### `INV-002a` — Strict Equal-Width, Zero-Overlap, Min-Width & Containment (`ribbonColumns(minWidths:)`)
- **Source**: `macos-app/Sources/StageLayout.swift:66-73`
- **Formal Specification**: For $n \in \{1..5\}$, $\text{slot}.w > 0$, $\text{gap} \ge 0$, $\forall i: m_i \ge 0$, whenever $\text{colW} = \lfloor(\text{slot}.w - \text{gap}(n-1))/n\rfloor \ge \max(\max(1, w_{\min}), \max_i \lceil m_i \rceil)$:
  1. $\forall i, j: C_i.w = C_j.w = \text{colW} \ge \max(1, w_{\min}, m_i)$
  2. $\forall i < n-1: C_{i+1}.\min_x - C_i.\max_x = \text{gap} \ge 0$
  3. $C_0.\min_x = \text{slot}.\min_x \land C_{n-1}.\max_x \le \text{slot}.\max_x$
- **Proof Method**: Z3 SMT (`QF_LIRA`, `UNSAT` for $n = 1..5$)
- **Status**: **PROVED**

### `INV-002b` — `fitRibbonColumnsZeroOverlap` 3-Tier (10pt / 4pt / 0pt) Zero-Overlap & Right-Edge Pinning
- **Source**: `macos-app/Sources/StageLayout.swift:75-91`
- **Proof Method**: Z3 SMT (`QF_LIRA`, `UNSAT` for $n = 2..4 \times 3$ tiers)
- **Status**: **PROVED**

### `INV-002c` — Auto-Degradation Completeness
- **Source**: `macos-app/Sources/StageLayout.swift:75-91`
- **Formal Specification**: For $n \in \{2..4\}$ and $m_i \ge 0$:
  $$\text{fitRibbonColumnsZeroOverlap}(\text{slot}, m) = \text{nil} \iff \lfloor \text{slot}.w / n \rfloor < \max(240, \max_i \lceil m_i \rceil)$$
- **Proof Method**: Z3 SMT (`QF_LIRA`, `UNSAT`)
- **Status**: **PROVED**

### `INV-002d` — Positive Width & IEEE-754 `NaN` Permutation Invariance in `ribbonColumns` (`BUG-002`)
- **Source**: `macos-app/Sources/StageLayout.swift:58-91`
- **Proof Method**: Z3 SMT (`QF_LIRA` + `QF_FP` IEEE-754 `Float64`, pre-fix `SAT` + fixed `UNSAT` + live conformance)
- **Pre-Fix Counterexamples**: `ribbonColumns(in: slot(w=20), count: 3)` gave `colW <= 0`; `ribbonColumns(minWidths: [.nan, 400])` reduced via Swift `Sequence.max()` to `NaN`, then `max(240, NaN) == 240 < 400`, ignoring `400` and breaking permutation invariance.
- **Phase 2 Fix Verified**: `guard colW.isFinite, colW > 0`, `minWidths.allSatisfy(\.isFinite)`, `reduce(0)` max, and `validColumns(_:in:)` postcondition check.
- **Status**: **PROVED / FIXED**

### `INV-003a` — AppKit $\leftrightarrow$ Quartz Multi-Display Coordinate Bijection (ADR-0005)
- **Source**: `docs/decisions/0005-multi-display-coordinates.md`, `WindowTilingEngine.swift`
- **Formal Specification**: With primary screen height $H > 0$, $\Phi(x,y,w,h) = (x, H - y - h, w, h)$ satisfies $\Phi \circ \Phi = \text{id}$ over all $(x,y) \in \mathbb{R}^2$ (including negative secondary-monitor coordinates) and strictly reverses vertical order: $y_1 \ge y_2 + h_2 \iff q_{y1} + h_1 \le q_{y2}$.
- **Proof Method**: Z3 SMT (`QF_LRA`, `UNSAT`)
- **Status**: **PROVED**

### `INV-003b` — `backdropLocalRects` Dock-Extension Invariance
- **Source**: `macos-app/Sources/StageLayout.swift:93-97`
- **Proof Method**: Z3 SMT (`QF_LRA`, `UNSAT`)
- **Status**: **PROVED**

### `INV-003c` — `isForeignWindowInStage` 12pt Inter-Display Shadow Immunity
- **Source**: `macos-app/Sources/StageLayout.swift:144-149`
- **Proof Method**: Z3 SMT (`QF_LRA`, `UNSAT`)
- **Status**: **PROVED**

### `INV-004a` — `clampPopupRect` Containment, Size-Capping, Fixed-Point & Idempotence (Finite Reals)
- **Source**: `macos-app/Sources/StageLayout.swift:99-113`
- **Proof Method**: Z3 SMT (`QF_LIRA`, `UNSAT`)
- **Status**: **PROVED**

### `INV-004b` — `clampPopupRect` IEEE-754 `NaN` Safety (`BUG-002`)
- **Source**: `macos-app/Sources/StageLayout.swift:99-113`
- **Proof Method**: Z3 SMT (`QF_FP` IEEE-754 `Float64`, pre-fix `SAT` + fixed `UNSAT` + live conformance)
- **Pre-Fix Counterexample**: `rect = CGRect(x: 0, y: 0, width: .nan, height: 500)`: Swift `min(rect.width, safeRect.width)` propagated `NaN` into returned `CGRect.width`.
- **Phase 2 Fix Verified**: `isFiniteRect` guards `rect`, `safeRect`, and `stageBounds` before clamping.
- **Status**: **PROVED / FIXED**

### `INV-005` — `CropROI.clamped()` Containment, Idempotence & IEEE-754 `NaN`/`Inf` Immunity
- **Source**: `macos-app/Sources/Models.swift`
- **Proof Method**: Z3 SMT (`QF_LRA` + `QF_FP`, `UNSAT`)
- **Status**: **PROVED**

### `INV-006a` & `INV-006b` — Multi-Display Resolution Lattice & Cycling
- **Source**: `macos-app/Sources/StageLayout.swift:115-142`
- **Status**:
  - `INV-006a`: Strict priority `preferred > pinned > mainWindow > activeMain > first`, total iff `available != []`, duplicate-`rawName` ambiguity safety. (**PROVED**, exhaustive BMC 1,834 states.)
  - `INV-006b`: `nextStageDisplayID` is a fixed-point-free cyclic permutation of period $k$ for all $k \ge 2$, and returns `nil` for $k \le 1$. (**PROVED**, Z3 `QF_NIA`, `UNSAT`.)

### `INV-007a` & `INV-007b` — Windows DWM Shadow-Border Compensation & Per-Monitor V2 DPI Geometry
- **Source**: `docs/MULTIPLATFORM_ROADMAP.md`, `core/src/layout.rs`, `windows-app/src/platform/dpi.rs`
- **Status**:
  - `INV-007a`: Exact algebraic inverse $\text{visible}(\text{compensate}(C_i, \text{insets}_i), \text{insets}_i) = C_i$ and zero visible overlap across adjacent columns even when outer Win32 shadow rects overlap. (**PROVED**, Z3 `QF_LRA`, `UNSAT`.)
  - `INV-007b`: Monotonicity and $|\text{phys}(l)/s - l| \le 0.5/s$ across all 8 Windows DPI scales $\{1.0..3.0\}$. (**PROVED**, Z3 `QF_LIRA`, `UNSAT`.)

### `INV-035` — IEEE-754 Float64 `CGRect.standardized` / `Rect` Bounds Overflow Safety
- **Source**: `macos-app/Sources/StageLayout.swift:15-19` & `core/src/model.rs:114-164`
- **Proof Method**: Z3 SMT (`QF_FP` IEEE-754 `Float64`, pre-fix `SAT` + fixed `UNSAT` + live conformance)
- **Pre-Fix Counterexample**: `CGRect(x: -3047, y: -1e308, width: 3044, height: -1e308)` has all 4 fields finite, yet `y + height = -2e308 = -Inf` overflows inside `.standardized`.
- **Phase 2 Fix Verified**: Both Swift `StageLayout.isFiniteRect` (`minX/minY/maxX/maxY.isFinite`) and Rust `Rect::is_finite` / `Rect::sanitized` check derived endpoint bounds against Float64 overflow.
- **Status**: **PROVED / FIXED**

---

## 2. Ribbon Selection, Pin-Zone Boundaries & Focus Rail (`formal/proof_ribbon_focus.py`)

### `INV-008` — `RibbonStrip.reconcileBaseOrder` Stability & Idempotence
- **Source**: `macos-app/Sources/RibbonSelection.swift:25-31`
- **Proof Method**: Exhaustive BMC (8,744 permutation/duplicate states)
- **Status**: **PROVED**

### `INV-009` — `RibbonStrip.viewport` Partition, Freeze-Zone, Non-Starvation & Reachability
- **Source**: `macos-app/Sources/RibbonSelection.swift:33-51`
- **Proof Method**: Z3 SMT (`QF_LIA`, `UNSAT`) + Exhaustive BMC (810 states)
- **Status**: **PROVED**

### `INV-010` — `RibbonStrip.offsetToInclude` Bounds & $L_1$-Minimal Scroll Optimality
- **Source**: `macos-app/Sources/RibbonSelection.swift:64-71`
- **Proof Method**: Z3 SMT (`QF_LIA`, `UNSAT`)
- **Status**: **PROVED**

### `INV-011a` & `INV-011b` — `RibbonStrip.reorder` Drag Bijection & No-Snap-Back (`BUG-003`)
- **Source**: `macos-app/Sources/RibbonSelection.swift:94-109`
- **Status**:
  - `INV-011a` (aligned inputs): **PROVED** (exhaustive BMC, 4,965 transitions across `cap = 1, 2, 3`).
  - `INV-011b` (arbitrary unaligned `(orderedIds, pinnedIds)`): **PROVED / FIXED** (fixed spec proved across 29,280 unaligned states; live `RibbonSelection.swift:96` aligns `alivePinned = uniquePinned.filter { orderSet.contains($0) }` matching `viewport()`).
- **Pre-Fix Counterexample**: `orderedIds = ["A", "B", "C"], pinnedIds = ["B", "A"], fromId = "A", toIndex = 0` snapped `"A"` back to index 1 in `viewport()`.

### `INV-012` — `RibbonStrip.fitViewport` Degradation Convergence & Anchor Preservation
- **Source**: `macos-app/Sources/RibbonSelection.swift:120-152`
- **Proof Method**: Exhaustive BMC (146,160 configurations)
- **Status**: **PROVED**

### `INV-013a` & `INV-013b` — `RibbonStrip.offsetForFraction` Monotonicity & NaN/Overflow Safety (`BUG-004`)
- **Source**: `macos-app/Sources/RibbonSelection.swift:73-81`
- **Status**:
  - `INV-013a` (finite reals): **PROVED** (Z3 `QF_LIRA`, `UNSAT`).
  - `INV-013b` (`NaN` & `Int.max`): **PROVED / FIXED** (Z3 `QF_FP` fixed `UNSAT` + live `guard maxOffset > 0, fraction.isFinite, fraction > 0` and `scaled >= Double(maxOffset)`).
- **Pre-Fix Counterexamples**: `offsetForFraction(.nan, maxOffset: 5) == 5`; `offsetForFraction(1.0, maxOffset: Int.max)` trapped `Int(2^63)`.

### `INV-014` — `FocusRailOrder.order` Strict Weak Ordering (Cycle-Freedom, `BUG-001`)
- **Source**: `macos-app/Sources/FocusRailOrder.swift:28-61`
- **Proof Method**: Z3 SMT (`QF_LRA`, pre-fix 3-cycle `SAT` witness + fixed quantized total-order `UNSAT` + live conformance)
- **Pre-Fix Counterexample**: $A(\text{score}=1.0000, \text{last}=100) \prec B(\text{score}=1.0008, \text{last}=50) \prec C(\text{score}=1.0016, \text{last}=10) \prec A$ (3-cycle); plus `pruned(limit: <0)` trap & randomized Dictionary tie-break.
- **Phase 2 Fix Verified**: Quantized `Int64` `scoreBucket`, finite `lastActiveAt`, `a.id < b.id` tie-breaker, `guard limit > 0`, and `$0.key < $1.key` in `pruned`.
- **Status**: **PROVED / FIXED**

### `INV-015` — `FocusRailOrder` Frecency Decay Monotonicity & Half-Life
- **Source**: `macos-app/Sources/FocusRailOrder.swift:13-22`
- **Proof Method**: Z3 SMT (`QF_NRA`, `UNSAT`)
- **Status**: **PROVED**

---

## 3. Entity Merger & Incremental UTF-8/JSONL Tailing (`formal/proof_merger_tail.py`)

### `INV-016` — `EntityMerger` Self-Exclusion & Agent-Priority Partition
- **Source**: `macos-app/Sources/EntityMerger.swift:67-90`
- **Proof Method**: Exhaustive BMC (256 combinations)
- **Status**: **PROVED**

### `INV-017` — `EntityMerger` Global `StageEntity.id` Uniqueness (`BUG-006`)
- **Source**: `macos-app/Sources/EntityMerger.swift:24-55`
- **Pre-Fix Counterexamples**: Duplicate `windowId` `[5, 5, 5]` or cross-agent `"agent-a#win-10"` collision emitted duplicate `StageEntity.id` values.
- **Phase 2 Fix Verified**: `dedupWindows` + `guard emittedIds.insert(eid).inserted else { continue }` in unified `emitGroup`.
- **Status**: **PROVED / FIXED**

### `INV-018` — `EntityMerger` Multi-Window Agent `lastActiveAt` Consistency
- **Source**: `macos-app/Sources/EntityMerger.swift:41,55`
- **Pre-Fix Counterexample**: Active multi-window Agent `[win 20 front, win 10 back]` stamped `lastActiveAt = nowSec` on the INACTIVE window 10.
- **Phase 2 Fix Verified**: `lastActive[eid] = nowSec` executes only when `isActive && isFront` (multi-window) or `isActive` (single-window).
- **Status**: **PROVED / FIXED**

### `INV-019` — `EntityMerger` Desktop App `entityId` Injectivity (`BUG-005`)
- **Source**: `macos-app/Sources/EntityMerger.swift:82-83,99-121`
- **Pre-Fix Counterexamples**: `"com.foo.bar"` vs `"com.foo_bar"` collided to `"app-com-foo-bar"`; `"微信开发者工具"` / `"企业微信"` collided with `"app-wechat"`, silently dropping the second running app.
- **Phase 2 Fix Verified**: Exact case-insensitive bundleId matching for WeChat/Chrome, FNV-1a hash suffix for non-RDNS slugs, plus collision disambiguation at line 83.
- **Status**: **PROVED / FIXED**

### `INV-020a` & `INV-020b` — UTF-8 `0x0A` Disjointness & Normal Incremental Chunk Equivalence
- **Source**: `macos-app/Sources/TranscriptIncrementalHelper.swift:29-59`
- **Status**:
  - `INV-020a`: Z3 SMT (`QF_BV` 8-bit, `UNSAT` that `0x0A` appears inside any valid 2-, 3-, or 4-byte UTF-8 character). **PROVED**.
  - `INV-020b`: Exhaustive byte-cut BMC (639 arbitrary 1-cut and 2-cut byte partitions including mid-emoji and mid-CRLF splits). **PROVED**.

### `INV-021a` — Incremental Equivalence Under `dropFirstPartialLine` & `maxPartialBytes` Overflow (`BUG-007`)
- **Source**: `macos-app/Sources/TranscriptIncrementalHelper.swift:4-59` & `SessionTranscriptService.swift:45,281-294,417`
- **Pre-Fix Counterexamples**: Chunk-split under `dropFirstPartialLine=true` (no `\n` in chunk 1) or `maxPartialBytes` overflow emitted the trailing half of a dropped line as a valid line.
- **Phase 2 Fix Verified**: Stateful overload returns `discardingOversizedLine: Bool` (+ `LineSplitter` struct), threaded across chunks by `SessionTranscriptService`.
- **Status**: **PROVED / FIXED**

### `INV-021b` — `FileTailReader` Exact-Boundary Line Preservation & CRLF Parity (`BUG-016`)
- **Source**: `macos-app/Sources/FileTailReader.swift:5-42`
- **Pre-Fix Counterexamples**: `"line1\nline2\n"` with `maxBytes=6` dropped complete `"line2"`; CRLF left trailing `\r` (and Swift `Character` grapheme cluster treated `"\r\n"` as one char).
- **Phase 2 Fix Verified**: Peeks preceding byte `start - 1` (`prevIsLF`), byte-splits raw `Data` on `0x0A`/`0x0D`, and guards `maxBytes > 0`.
- **Status**: **PROVED / FIXED**

### `INV-022` — FNV-1a 64-bit Standard Vector Determinism
- **Source**: `macos-app/Sources/TranscriptIncrementalHelper.swift:15-19`
- **Status**: **PROVED** (exact match on official IETF FNV-1a-64 vectors).

---

## 4. Quota Aggregation, Bounds, Formatting & Activity Feed (`formal/proof_quota_feed.py`)

### `INV-023a` — Quota `[0, 100]` Bounds, Complementarity & Health/Speed Monotonicity
- **Source**: `macos-app/Sources/AppQuota.swift:42-48,475-486`
- **Proof Method**: Z3 SMT (`QF_LRA`, `UNSAT`)
- **Status**: **PROVED**

### `INV-023b` — `QuotaFormat.shortReset` Exact-Hour Accuracy (`BUG-011`)
- **Source**: `macos-app/Sources/AppQuota.swift:451-455`
- **Pre-Fix Counterexample**: `secs = 3600` rendered `"1h1m"` instead of `"1h"`.
- **Phase 2 Fix Verified**: `h > 0 ? (m > 0 ? "\(h)h\(m)m" : "\(h)h") : "\(max(1, m))m"`.
- **Status**: **PROVED / FIXED**

### `INV-024` — Quota JSON Parser Panic-Freedom (`BUG-009`)
- **Source**: `macos-app/Sources/AppQuota.swift:12-19,334-338,383,523-565`
- **Pre-Fix Counterexamples**: `1e20` trapped `Int(Double)` at 3 sites; `mins = 153_722_867_280_912_931` overflowed `mins * 60`.
- **Phase 2 Fix Verified**: All numeric conversions go through `clampInt` / `jsonSafeInt`, `window_minutes` capped at `5_256_000` with `TimeInterval(mins) * 60.0`.
- **Status**: **PROVED / FIXED**

### `INV-025` — `QuotaMerger` & `QuotaMatcher` Safety, Freshness Monotonicity & Idempotence (`BUG-010`, `BUG-012`, `BUG-013`)
- **Source**: `macos-app/Sources/AppQuota.swift:161-168,202,398-426`
- **Pre-Fix Counterexamples**: Case-colliding `activeUsersByProvider` crashed `Dictionary(uniqueKeysWithValues:)`; `soleCodexUser` dropped `acc.balance`; `selectRunningAppAccount` upgraded active direct to expired Magpie on `mDate - dDate > 60`; `normalizedToken("acme-pass-app")` was non-idempotent; `updatedAt` ties broke in randomized Dictionary order.
- **Phase 2 Fix Verified**: Sorted case-insensitive merge, preserved `balance: a.balance`, gated upgrade on `mAct && (...)`, fixed-point `normalizedToken` loops, and `sortAccountsDesc` breaks ties by `a.id < b.id`.
- **Status**: **PROVED / FIXED**

### `INV-026a` & `INV-026b` — `AgentActivityFeed` Baseline, TTL/Cap Bounds & ID Uniqueness (`BUG-015`)
- **Source**: `macos-app/Sources/AgentActivityFeed.swift:13-64`
- **Status**:
  - `INV-026a` (baseline silence, `events.count <= 12`, `eventTTL = 900s`): **PROVED**.
  - `INV-026b` (ID uniqueness, NaN/negative-limit safety, `workingIds`-scoped `.started` suppression): **PROVED / FIXED** (monotonic `nextSeq: UInt64`, finite `safeNow`, `guard limit > 0`, `workingIds`, `now >= s.sessionUpdatedAt`).

---

## 5. Borrow-and-Return, Z-Order, Non-Activation Panels, AppProfile, Dock & Audit Cross-Checks (`formal/proof_state_machines.py`)

### `INV-027a` & `INV-027b` — Borrow-and-Return Window Journal Bijection & Atomicity (ADR-0006, `BUG-017`, `BUG-021`)
- **Source**: `macos-app/Sources/WindowTilingEngine.swift:11-59,172-198,313-358,444-497` & `core/src/journal.rs`
- **Status**:
  - `INV-027a` (atomic journal-before-move spec): **PROVED** (exhaustive BFS over 9 states / 45 transitions).
  - `INV-027b` (concurrent `WindowTilingEngine`): **PROVED / FIXED**.
- **Pre-Fix Counterexample Traces**:
  1. Phase-1 stale-abort after `applyWave(shrinkWave)` returned empty `results`, permanently losing `W1`'s original desktop rect.
  2. Quick re-enter reset `lastUndockRestoredWindows = false`, causing stale MainActor callbacks to orphan `W1`.
  3. `restoreWindow` called `setSize` before `setPosition`, getting clamped on cross-display restore.
- **Phase 2 Fix Verified**: Pure `BorrowJournalStateMachine` with `journalEpoch`/`lastRestoreEpoch`/`recentlyRestoredJournals`, stale-abort calls `buildOutcomes(cg: nil)` preserving every moved window's journal, epoch-guarded disk unlink (`journalEpochLock`), PID-recycling `shouldRestoreWindow`, and `AXWindowGateway.applyFrame` restore.

### `INV-028a` & `INV-028b` — Z-Order Backdrop & Popup Anchor State Machine (ADR-0003, `BUG-019`)
- **Source**: `macos-app/Sources/PerimeterStageController.swift:78-85,350-413`
- **Status**:
  - `INV-028a` (`anchorBackdropBelowTiledWindows`, 24/24 permutations): **PROVED**.
  - `INV-028b` (`keepFrontTiledAppAboveBackdrop`, 120/120 permutations): **PROVED / FIXED** (pre-fix failed 32/120 permutations with witness `["P", "M1", "BD", "M2", "F"] -> ["P", "BD", "M1", "M2", "F"]`; fixed `backdropAnchorWindowID` anchors below lowest Z-index in `mainTiled ∪ frontPopups` -> **0/120 violations**).

### `INV-029` — Non-Activating Panels & Bi-Stable Bar-Level Restoration (ADR-0004)
- **Source**: `macos-app/Sources/PerimeterStageController.swift`
- **Proof Method**: Exhaustive FSM model check (4 reachable states, 32 transitions)
- **Status**: **PROVED**

### `INV-030` — `AppProfile.cardSource` Priority & Determinism
- **Source**: `macos-app/Sources/AppProfile.swift`
- **Proof Method**: Exhaustive BMC (216 input triples)
- **Status**: **PROVED**

### `INV-031` — `SystemDockReader` Case-Insensitive Exclusion & Path Normalization (`BUG-008`)
- **Source**: `macos-app/Sources/SystemDockReader.swift:10-35`
- **Pre-Fix Counterexamples**: Mixed-case `excludingBundleIds` missed; `"//"` left trailing `"/"`.
- **Phase 2 Fix Verified**: Lowercases `excludingBundleIds`, strips repeated trailing `"/"`, handles `file://localhost/`.
- **Status**: **PROVED / FIXED**

### `INV-032` — `WindowDigestService` OCR TextBlock Sort Strict Weak Ordering (`BUG-035`)
- **Source**: `macos-app/Sources/WindowDigestService.swift:122-142`
- **Pre-Fix Counterexample**: Z3 3-cycle `A(y=0.02125, x=0.0) < C(y=0.00425, x=0.00425) < B(y=0.0, x=0.0085) < A`.
- **Phase 2 Fix Verified**: `sortOCRBlocks` sorts strictly by `(midYTop, minX, maxX, text)` with finite sanitization, then clusters contiguous `rowBand` rows and sorts each strictly by `(minX, midYTop, maxX, text)`.
- **Status**: **PROVED / FIXED**

### `INV-033` — `StageAppColors.color` DJB2 `abs(Int.min)` Crash-Freedom (`BUG-038`)
- **Source**: `macos-app/Sources/MissionStore+AgentFeed.swift:129-133`
- **Pre-Fix Counterexample**: Z3 BitVec64 synthesized exact ASCII crash string `entityId = "|\"3;k|q&(y{(`M"` $\implies$ `djb2 == 0x8000000000000000 == Int.min`, trapping `abs(key)`.
- **Phase 2 Fix Verified**: `StageAppColors.colorIndex` uses unsigned `UInt64` DJB2 modulo `UInt64(bucketCount)` — Z3 proved total in `[0, bucketCount)`.
- **Status**: **PROVED / FIXED**

### `INV-034` — `AXWindowGateway.applyFrame` Cross-Display Shrink Ordering (`BUG-018`)
- **Source**: `macos-app/Sources/AXWindowGateway.swift:27,129-134`
- **Pre-Fix Counterexample**: Shrinking a `2000pt` window from a 2560pt display into `(x=725, w=703)` on a 1440pt display used pos-first, pushing `x` to `0.0`.
- **Phase 2 Fix Verified**: `frameWriteOrder(shrinking:crossDisplay:)` always returns `.sizeFirst` when `shrinking == true`.
- **Status**: **PROVED / FIXED**
