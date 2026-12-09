# Stage (MacStage) Formal Invariants & Machine-Checked Proofs

This document catalogs all **51 implicit invariant families (80 machine-checked formal verification obligations)** across the Stage (`macos-app/`, `core/`, `windows-app/`) geometry, multi-display coordinates, popup safe-zone clamping, ribbon/focus ordering, entity merging, incremental JSONL/UTF-8 tailing, quota aggregation, activity feed, borrow-and-return window restoration, Z-order/non-activation state machines, Windows DWM border-compensation geometry, **Round 2 Universal Stranger-App Workspace + Zero-Edge-Gap Unified 44pt Chrome invariants (`INV-001d`, `INV-036`..`INV-044`)**, and **Round 3 1000x Fluidity, Crisp `6pt` Inter-Column Gutter, Right-Grouped Unified `44pt` Top Bar, Persistent Scale-Bucketed Capability Cache, Concurrent Per-PID Waves, Optimal Grid/Aspect Fitting & External-Launch Auto-Adoption invariants (`INV-045`..`INV-051`)**.

Every invariant below is machine-checked by executing the Z3 SMT + exhaustive bounded model checking + live source-conformance suite in [`formal/verify_invariants.py`](../formal/verify_invariants.py).

## How to Run the Formal Verification Suite

```bash
# 1) One-time venv setup (already installed at formal/.venv with Z3 5.5.0)
cd formal && uv venv .venv && uv pip install --python .venv/bin/python z3-solver && cd ..

# 2) Run all 80 formal proofs + live Swift/Rust/Windows fix-conformance checks (~12s wall time)
formal/.venv/bin/python formal/verify_invariants.py

# 3) Strict zero-counterexample CI gate (exits 0 iff all 80 obligations are PROVED / PROVED_FIXED)
formal/.venv/bin/python formal/verify_invariants.py --require-zero-counterexamples

# 4) Re-run baseline witness report only (skips live conformance check)
formal/.venv/bin/python formal/verify_invariants.py --baseline-only
```

Machine-readable output is written to [`formal/verification_report.json`](../formal/verification_report.json).

---

## Verification Summary (Round 1 `INV-001`..`035` + Round 2 `INV-001d`, `INV-036`..`044` + Round 3 `INV-045`..`051`)

| Metric | Round 1 (`ab88a7e`, `INV-001`..`035`) | Round 2 (`9a30fc2`, `INV-001`..`044`) | Round 3 (`INV-001`..`051`) |
| :--- | ---: | ---: | ---: |
| Total formal obligations | 53 | 70 (+17 R2) | **80 (+10 R3)** |
| **PROVED** directly on baseline & fixed spec | 31 | 34 | **36** (+2 direct: `INV-045b`, `INV-047b`) |
| **COUNTEREXAMPLE FOUND** in pre-fix code | 22 | 36 (all fixed) | **0 unresolved** (all 44 R1+R2+R3 witnesses fixed) |
| **Fixed Spec Proved (`UNSAT` / Exhaustive BMC)** | 22 / 22 (100%) | 36 / 36 (100%) | **44 / 44 (100%)** |
| **Live Swift/Rust/Windows Conformance Verified** | 22 / 22 | 36 / 36 (70/70) | **44 / 44 (`80 / 80`, `--require-zero-counterexamples` exit `0`)** |
| Solver & Runtime | Z3 5.5.0 + Python 3.12 BMC | Z3 5.5.0 + Python 3.12 BMC | Z3 5.5.0 + Python 3.12 BMC (`formal/verification_report.json`) |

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

### `INV-001d` — Zero-Edge-Gap Flush Containment (`outerPad = 0, gap = 0`), Exact Area Conservation & Unified `44pt` Top Bar
- **Source**: `macos-app/Sources/StageLayout.swift` & `core/src/layout.rs` & `windows-app/`
- **Formal Specification**: For ALL $(v_x, v_y, v_w, v_h)$ with $v_w \ge 0, v_h \ge 0$, `hasRightDrawer` $\in \{\top,\bot\}$, and all 4 `(showQuota, showMarquee)` states (unified single-row $\text{topBarH} = 44\text{pt}$, bottom rail $40\text{pt}$), in BOTH AppKit Y-up and Windows Top-Down coordinates:
  1. Zero outer margins & zero inner seams (`topBar`, `ribbonScrollBar`, `stageSlot`, `rightDrawer` flush edge-to-edge).
  2. Exact height conservation $h_{\text{top}} + h_{\text{slot}} + h_{\text{bot}} = v_h$, exact width conservation $w_{\text{slot}} + w_{\text{drawer}} = v_w$, and **exact 2D area conservation** $\sum \text{area}_i = v_w \cdot v_h$.
  3. Exact `stageSlot.height == v_h - 84` for all $v_h \ge 84$ across all 4 toggle states (a uniform $+40\text{pt}$ vertical gain over a 2-row `84pt` top bar, and $+100\text{pt}$ over the Round 1 `102pt`+margins layout).
- **Proof Method**: Z3 SMT (`QF_LRA` + `QF_NRA`, `UNSAT`)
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

---

## 6. Round 2 Universal Stranger-App Workspace Invariants (`formal/proof_universal.py`)

### `INV-036a` & `INV-036b` — Universal Stranger-App Adaptive Slot Containment, Centering, Aspect Lock, Grid Snap & Column Degradation (`BUG-053`)
- **Source**: `macos-app/Sources/WindowCapabilities.swift`, `WindowTilingEngine.swift:73,120,192,257,277-279`, `core/src/capability.rs`, `core/src/layout.rs:742`, `windows-app/src/engine/tiler.rs`
- **Formal Specification**:
  - For arbitrary finite slot $(s_x, s_y, s_w, s_h)$ ($s_w, s_h > 0$) and learned capabilities $(\text{minW}, \text{maxW}, \text{minH}, \text{maxH}, \text{fixedW}, \text{fixedH}, r, \text{stepW}, \text{stepH}, \text{resW}, \text{resH})$:
    1. **Strict Containment & Zero Neighbor Overlap**: $\text{fit}(\text{slot}, \text{caps}) \subseteq \text{slot}$, and for any disjoint adjacent columns $C_i.\max_x \le C_j.\min_x$, $\text{fit}(C_i).\max_x \le \text{fit}(C_j).\min_x$.
    2. **Centering Symmetry**: $0 \le \text{rightMargin} - \text{leftMargin} < 2$ (exact $\le 1\text{pt}$ on integers).
    3. **Feasible Bounds & Aspect-Ratio Maximality**: Whenever constraints are feasible inside $\text{slot}$, fitted $(w, h)$ satisfies $[\text{minW}, \text{maxW}] \times [\text{minH}, \text{maxH}]$ and exact $w = r \cdot h$ (maximal inscribed aspect box).
    4. **Character-Grid Snapping (`INV-036b`)**: Downward snap $w' = b + \lfloor(w - b)/\Delta\rfloor \Delta$ satisfies $b \le w' \le w$, $w - w' < \Delta$, and strict idempotence over all cell widths $\Delta \in \{6..24\}$ and arbitrary real $\Delta > 0$.
    5. **Exact Idempotence & Float64 Safety**: $\text{fit}(\text{fit}(\text{slot}, \text{caps}), \text{caps}) = \text{fit}(\text{slot}, \text{caps})$; IEEE-754 `QF_FP` proves `NaN`/`Inf`/subnormal/negative capabilities never escape $[0, s_w]$.
    6. **Column Degradation Completeness**: `plan_adaptive_columns` uses `effectiveMinWidth` (including `fixedW` and wide pro apps $> 860\text{pt}$) so $n$-col degrades whenever any window exceeds $\lfloor W/n \rfloor$.
- **Pre-Fix (`ab88a7e`) Counterexamples**:
  1. Non-resizable fixed-size `600pt` stranger window (`sizeSettable = false`) in 3-col `1400pt` slot (`colW = 460pt`): `WindowTilingEngine` skips `recordVerifiedMinWidth`, never degrades, and overflows **+130pt** onto column 1.
  2. Wide pro stranger app (`hardMinW = 900pt > 860pt` cap) in 2-col `1410pt` slot (`colW = 700pt`): rejected by both Swift & Rust `maxCredibleMinWidth = 860`, overflowing **+190pt** onto column 1.
- **Proof Method**: Z3 SMT (`QF_LIRA` + `QF_NRA` + `QF_FP` IEEE-754 Float64, `SAT` witnesses + fixed `UNSAT`)
- **Status**: `INV-036a` **PROVED / FIXED** (live Swift/Rust/Windows conformance verified); `INV-036b` **PROVED**.

### `INV-037a` & `INV-037b` — Zero-Oscillation Resize Feedback Termination (Lyapunov Convergence $\le 3$ Steps, `BUG-053`)
- **Source**: `macos-app/Sources/WindowTilingEngine.swift:119-137,245-270,333-340`, `WindowCapabilities.swift`, `core/src/capability.rs`, `core/src/layout.rs:733-788`
- **Formal Specification**:
  - Define nonnegative Lyapunov potential $V(S) = \mathbf{1}[\neg S.\text{converged}] \cdot \max(0, K - S.\text{consecutiveMismatches})$ with $K = 3$.
  - On every resize observation $(\text{req}, \text{actual})$ for ANY adversarial OS response $\text{actual} \in \mathbb{R}^2$:
    - $\neg S.\text{converged} \implies 0 \le V(S') \le V(S) - 1$;
    - $S.\text{converged} \implies S'.\text{converged} \land V(S') = 0$ (absorbing, zero further resize writes);
    - Monotonic lower bound: $S'.\text{minW} \ge S.\text{minW}$;
    - **Universal $K$-Step Termination**: $\forall (\text{actual}_1, \text{actual}_2, \text{actual}_3)$, `converged == true` after $\le 3$ steps (`UNSAT` for $\neg \text{converged}$ at step 3).
- **Pre-Fix (`ab88a7e`) Counterexamples**:
  1. `Calculator` (`232×322`) in `1400×800` slot: `t=0` centers to `x=596`, `t=0.28s` `settleFramesLater` compares `596` against top-left `targetQ.x=12` (`jump = 584pt > 8pt`) dragging back to `x=12`, then `t=1.10s` snaps back to `x=596` (visible 3-stage jump).
  2. Same-bundle 2-window ping-pong: `w1` (`minW=540`) sets `verified[B]=540` (`changed=true`), `w2` (`actualW=480`) calls `heal_if_narrower` deleting `verified[B]` (`changed=true`) $\to$ infinite `syncStageLayout(forceRetile: true)` loop!
  3. Alternating 5pt jitter (`500 <-> 505`) flips `changed=true` forever.
- **Proof Method**: Z3 SMT (`QF_LIRA` Lyapunov induction + 3-step unrolled termination, `UNSAT`) + Exhaustive BMC (`INV-037b`: 28 runs across 7 stranger-app archetypes + per-entity `CapabilityRegistry` isolation)
- **Status**: `INV-037a` **PROVED / FIXED** (live Swift/Rust conformance verified, incl. `#85`/`#86` absorbing-state clamp); `INV-037b` **PROVED**.

### `INV-038a` — Universal Stranger Popup vs Main-Window Role Classification & 2D Safe-Zone Containment (`BUG-054`)
- **Source**: `macos-app/Sources/PerimeterStageController.swift:86-89,332-334,373-404,436-439`, `WindowCapabilities.swift`, `core/src/capability.rs`, `windows-app/src/engine/tiler.rs:951-964`
- **Formal Specification**:
  - Total role partition `classifyWindowRole` $\to \{\text{Main}, \text{Sheet}, \text{Popup}, \text{Utility}\}$: main tiled candidates (including frameless Electron `AXUnknown`) NEVER classify as `Popup`; explicit `AXSheet` NEVER classifies as `Main`; dialogs/floating/owned non-main windows NEVER classify as `Main`.
  - Quartz safe rect stays strictly within `[topBarBottom, bottomBarTop]` with positive height; 2D `isPopupOutOfSafeZone` checks both X and Y against `safeRect`, and `clampPopupRect` guarantees full 2D containment + idempotence.
- **Pre-Fix (`ab88a7e`) Counterexamples**:
  1. `popupSafeQuartzRect` forces `max(topY + 200, ...)` $\to$ overflows **22pt** into bottom ribbon bar when `slotHeight = 180pt`.
  2. `isPopupOutOfSafeZone` ignores horizontal `safe.minX/maxX` $\to$ allows **150pt** popup overlap into `rightDrawer`.
  3. `isMainWindowCandidate` misclassifies full-rect `AXSheet` as `Main`, while `keepFrontTiledAppAboveBackdrop` hijacks a multi-window stranger app's 2nd document window as a `Popup`.
  4. Windows `WinEventGuardian` emits `ClampPopup` on unrelated foreign foreground main windows.
- **Proof Method**: Z3 SMT (`QF_LRA`, `SAT` witnesses + fixed `UNSAT`) + Exhaustive Role BMC (96 combinations)
- **Status**: **PROVED / FIXED** (live Swift/Rust/Windows conformance verified).

### `INV-039a` & `INV-039b` — Universal Fuzzy Quota Schema Normalization & Collision-Free Auto-Matching (`BUG-059`, `BUG-061`)
- **Source**: `macos-app/Sources/AppQuota.swift:174-189,352-389`, `core/src/quota.rs:615-637,700-715,1353-1536`
- **Formal Specification**:
  - `INV-039a`: Across all schema variants (`used/limit`, `remaining/total`, `credits_used/credits_limit`, `usedPercent`, `remainingPercent`, `remainingFraction`, `windows[]`, `rate_limits`, `tok_s/tps`), pre-clamped ratio normalization guarantees $u, r \in [0, 100]$, $u + r = 100$, equivalence between $(u, L)$ and $(L - u, L)$, strict idempotence, and IEEE-754 `QF_FP` immunity to `0/0`, negative denominators, and `1e308 / 1e-308` overflow.
  - `INV-039b`: Boundary-safe tiered matcher (`boundProvider > bundleIds > processNames > matchAliases > discrete normalized token equality`) prevents cross-app collisions (`VS Code` vs `opencode`/`zcode`/`codex`/`cursor`, `WeChat` vs `WeCom`/`WeChat DevTools`, `Wind` vs `Windsurf`), is permutation-invariant across all 24 orderings, and `normalizedToken` satisfies $f(f(x)) = f(x)$ over all punctuation/suffix strings.
- **Pre-Fix (`ab88a7e`) Counterexamples**:
  1. `{"used": 350, "limit": 1000}` parsed as `usedPercent = 100.0%` (`0%` remaining instead of `65%`); `{"remaining": 750, "total": 1000}` parsed as `usedPercent = 0.0%` (`100%` remaining instead of `75%`).
  2. Reverse substring `tok.contains(nName)` binds `VS Code` (`"Code"`) to BOTH `opencode` and `zcode`.
  3. Rust `QuotaMatcher::normalized_token("acme-pass!") == "acmepass"` $\ne$ `"acme"` $= f(f(x))$ (non-idempotent).
- **Proof Method**: Z3 SMT (`QF_NRA` + `QF_FP` + 169 extreme Float64 edge pairs) + Exhaustive Token/Alias BMC (288 idempotence cases, 9 collision pairs, 24 permutations)
- **Status**: **PROVED / FIXED** (live Swift/Rust conformance verified).

### `INV-040a` & `INV-040b` — Universal Multi-App Activity Marquee Fairness, Anti-Spam & Seamless Scroll Math (`BUG-064`, `BUG-065`, `BUG-066`)
- **Source**: `macos-app/Sources/AgentActivityFeed.swift`, `StageViews.swift:17-23`, `ThemeAndBackground.swift:302,328`, `core/src/feed.rs:204,220-250`, `windows-app/src/ui/chrome.rs:155-191`
- **Formal Specification**:
  - `INV-040a`: Per-entity coalescing + 2-pass round-robin fairness guarantees `len(out) <= limit`, unique IDs, strict weak ordering on `(priority DESC, isLive DESC, at DESC, seq DESC, entityId ASC, id ASC)`, and **zero starvation** ($\forall M \le L$, every active app receives $\ge 1$ slot regardless of noisy burst size $B$).
  - `INV-040b`: Dynamic `repeatCount = max(2, ceil(viewW / cycle) + 1)` guarantees `(repeatCount - 1) * cycle >= viewW` for all $W \in [640, 10000]$ and $\text{cycle} \ge 40$; tap hit-test uses identical continuous speed; IEEE-754 `QF_FP` proves sanitized scroll offset stays finite and $\ge 0$ for all `Float64` `(offset, speed, dt, cycle)`.
- **Pre-Fix (`ab88a7e`) Counterexamples**:
  1. 1 noisy app bursting 12 events starves all 4 quiet apps (`0` quiet slots); Rust `ticker_items` emits duplicate `"claude-working"` IDs on duplicate input signals.
  2. `marqueeRepeatCount(960, 184) == 4` leaves **408pt** blank cutoff even on 1440p; `HorizontalMarqueeView` clamps `duration = max(2.0, cycle/speed)` (20pt/s rendered vs 28pt/s tap speed on `cycle=40`); Windows `MarqueeState::new(NaN)` & `advance(dt=1e308)` poison `scroll_offset_px = NaN`.
- **Proof Method**: Z3 SMT (`QF_LIA` fairness & SWO + `QF_LIRA`/`QF_NRA` repeat coverage + `QF_FP` scroll math) + Burst Storm BMC (80 cases)
- **Status**: **PROVED / FIXED** (live Swift/Rust conformance verified).

### `INV-041a`, `INV-041b` & `INV-041c` — Windows Universal Stranger-App Mixed-DPI, UIPI Journal & UWP Injectivity Safety
- **Source**: `windows-app/src/platform/dpi.rs:155-178`, `windows-app/src/engine/tiler.rs:689-749`, `windows-app/src/platform/windows.rs:133-146`
- **Pre-Fix (`ab88a7e`) Counterexamples**:
  1. `INV-041a`: Independent `round(ox + x*s)` & `round(w*s)` at **150% DPI** maps adjacent integer columns `col1=(429, 417)` & `col2=(846, 417)` to `phys_max_x1 = 1270 > 1269 = phys_x2` (**1px physical overlap**). Fixed endpoint rounding (`left = round(ox + min_x*s)`, `right = round(ox + max_x*s)`) proved `UNSAT` for overlap/seam-gap/containment across ALL 8 DPI scales (`100%..300%`) and arbitrary negative/positive origins, composing cleanly with DWM shadow compensation.
  2. `INV-041b`: `StageTiler::execute_fitted_pass` inserts into `StageJournal` BEFORE `DeferWindowPos` fails with UIPI `ERROR_ACCESS_DENIED`, leaving unmoved elevated windows permanently orphaned in `journal.json`. Fixed pre-skip + rollback proved exact (`in_journal <=> actually_moved`) across 80 pair-tick states covering `{Normal, ElevatedKnown, ElevatedRuntimeDenied, FixedMinMax}`.
  3. `INV-041c`: `canonical_bundle_id("ApplicationFrameHost", title)` strips all non-ASCII characters, colliding `"设置"` and `"计算器"` to identical `"uwp.app"`. Fixed FNV-1a-64 hash disambiguation proved injective across 16 ASCII/CJK UWP titles.
- **Proof Method**: Z3 SMT (`QF_LIRA` across 8 DPI scales) + Exhaustive State-Machine & Unicode BMC
- **Status**: **PROVED / FIXED** (live Swift/Rust conformance verified).

### `INV-042a` & `INV-042b` — Multi-PID / Empty-`bundleId` Stranger-App Non-Dropping & Boundary-Safe Agent Discovery (`BUG-051`, `BUG-055`, `BUG-058`)
- **Source**: `macos-app/Sources/SystemService.swift:34-46,119-121`, `EntityMerger.swift:22,81`, `WindowDigestService.swift:72`
- **Pre-Fix (`ab88a7e`) Counterexamples**:
  1. `INV-042a`: Two stranger apps `(pid: 101, bundleId: "")` and `(pid: 202, bundleId: "")` collide on `seenBundles.insert("")` -> 2nd app silently dropped; multi-PID instances overwrite `deduped[bid]`. Fixed PID-keyed fallback & multi-PID window merge proved zero-loss & ID-unique across 16 configurations.
  2. `INV-042b`: Greedy `.contains("omp")` falsely matches `com.mongodb.compass` (MongoDB Compass) and `com.apple.Compressor`; `WindowDigestService.swift:72` regresses `BUG-005` (`name.contains("微信")` matching `企业微信`/`微信开发者工具`). Fixed token-boundary matcher & exact bundleId check proved 0 false positives.
- **Proof Method**: Exhaustive Multi-PID & Boundary-Token BMC
- **Status**: **PROVED / FIXED** (live Swift/Rust conformance verified).

### `INV-043` — Narrow-Screen (`W ∈ [660, 840]`) Top-Ribbon Sub-Region Non-Overflow Partition (`BUG-070`)
- **Source**: `macos-app/Sources/StageViews.swift:614-656`
- **Pre-Fix (`ab88a7e`) Counterexample**: At `visible.width = 700pt` (`avail = 676pt`, admitted by `visible.width >= 660`), hardcoded minimum sub-widths sum to `870pt` (**194pt overflow**).
- **Fixed Spec Proved**: `StageViewMath.topRibbonWidths` partitions available width monotonically with all sub-widths $\ge 0$, total $\le W$ for all $W \ge 0$, and guarantees $\ge 120\text{pt}$ ticker width on all $W \ge 660\text{pt}$.
- **Proof Method**: Z3 SMT (`QF_LRA`, `SAT` witness + fixed `UNSAT`)
- **Status**: **PROVED / FIXED** (live Swift/Rust/Windows conformance verified).

### `INV-044` — Zero-Edge-Gap Flush Stage Layout (`outerPad = 0, gap = 0`) & Unified `44pt` Single Top Bar Across Stage, Spatial & Windows
- **Source**: `macos-app/Sources/StageLayout.swift`, `AmbientHeaderView.swift`, `MacStageApp.swift`, `StageViews.swift`, `PerimeterStageController.swift`, `MissionStore.swift`, `DockAndDrawers.swift`, `core/src/layout.rs`, `windows-app/src/ui/chrome.rs`
- **Pre-Fix (`ab88a7e`) Counterexample**: Hardcoded `margin = 12, gap = 10, ribbonScrollBarGap = 8, topBarHeight = 102` wastes **81,072 pt²** of dead outer-border & seam area on a `1440×900` display and sacrifices **+100pt** of vertical `stageSlot` height compared to the unified single `44pt` flush bar.
- **Fixed Spec Proved**: Flush zero-edge-gap 1/2/3-column partition (`cw >= 220`, `0 <= W - n*cw < n`, zero outer/inner seam waste) + Z3 `QF_LRA` non-overlapping center partition of Quota & Marquee inside the unified single `44pt` bar across all 4 `(showQuota, showMarquee)` states (`(T,T)` side-by-side, `(T,F)` full Quota, `(F,T)` full Marquee, `(F,F)` clean Spacer; no clock, no PebbleDock, no redundant 2nd toolbar in Spatial mode, no duplicate top-bar 1/2/3-col switcher) + exact 2D area conservation (`INV-001d`).
- **Proof Method**: Z3 SMT (`QF_LRA` + `QF_LIRA`, `SAT` witness + fixed `UNSAT`) + Exhaustive 4-State Center Partition BMC
- **Status**: **PROVED / FIXED** (live Swift/Rust/Windows conformance verified).

---

## 7. Round 3 1000x Fluidity, `6pt` Column Gutter, Right-Grouped `44pt` Top Bar & Auto-Adoption Invariants (`formal/proof_round3.py`)

### `INV-045a` & `INV-045b` — Flush Outer Edges (`outerPad = 0, barGap = 0`), `4pt` Drawer Gap & Strict `6pt` Inter-Column Visual Gutter (`BUG-084`, `BUG-094`)
- **Source**: `macos-app/Sources/StageLayout.swift`, `PerimeterStageController.swift`, `core/src/layout.rs`
- **Formal Specification**:
  - **Outer Flush & Drawer Seam (`QF_LRA` + `QF_NRA`, AppKit Y-up & Windows Top-Down)**:
    For all $(v_x, v_y, v_w \ge 0, v_h \ge 0)$ and `hasRightDrawer` $\in \{\top, \bot\}$ with `outerPad = 0, barGap = 0, drawerGap = 4, topBarH = 44, botBarH = 40`:
    1. Outer edges strictly flush: `topBar`, `ribbonScrollBar`, `stageSlot`, `rightDrawer` touch `visible` borders with `0pt` outer gap and `0pt` vertical bar seams (`slotH == v_h - 84` for $v_h \ge 84$).
    2. When `hasRightDrawer` and $v_w \ge 270$: `rightDrawer.minX - stageSlot.maxX == 4`, `rightDrawer.maxX == v_x + v_w`, and exact 2D area conservation $\text{area}(\text{top}) + \text{area}(\text{bot}) + \text{area}(\text{slot}) + \text{area}(\text{drawer}) + 4 \cdot h_{\text{slot}} = v_w \cdot v_h$.
  - **Strict `6pt` Inter-Column Gutter (`QF_LIRA`, $k \in \{1..4\}$)**:
    For both left-packed and right-edge-pinned splits with `columnGap = 6` and $\text{colW} = \lfloor (\text{slot}.w - 6(k-1))/k \rfloor$:
    1. $\forall i, j: C_i.w = C_j.w = \text{colW} \ge \max(240, m_i) > 0$.
    2. $\forall i < k - 1: C_{i+1}.\min_x - C_i.\max_x \ge 6$ (zero overlap; exact $6$ left-packed, $[6, 6+k-1]$ right-pinned).
    3. Exact floor pixel bound: $0 \le \text{slot}.w - (k \cdot \text{colW} + 6(k-1)) < k$.
    4. Degradation completeness: $k$-col fits iff $\lfloor (\text{slot}.w - 6(k-1))/k \rfloor \ge \max(240, \max_i \lceil m_i \rceil)$ (no `[4, 0]` gutter collapse!).
  - **`INV-045b` (Direct Proof)**: Centering/fitting any constrained window inside `6pt`-separated columns monotonically preserves or widens the $\ge 6\text{pt}$ gutter (`QF_LIRA`); `BUG-099a` `fastSkipPositionTolerance = 1.5pt` strictly preserves $\ge 4.5\text{pt}$ one-sided and $\ge 3.0\text{pt}$ worst-case two-sided visual gutter (`QF_LRA`, zero overlap); IEEE-754 `QF_FP` (`Float64`, `k=2` + `k=3` exact arithmetic + 33,329 1-ULP boundary checks) guarantees zero overflow/NaN.
- **Pre-Fix (`9a30fc2`) Counterexamples**:
  1. Single `gap = 0` yields `0pt` inter-column gutter on `1440×900` (`actual_gutter = 0.0 < 6.0`) and `0pt` drawer gap.
  2. Legacy `tightGap in [4, 0]` fallback collapses `slotW = 1204, minWidths = [600, 600]` from `6pt` (`colW = 599`) to `4pt` (`colW = 600`).
- **Proof Method**: Z3 SMT (`QF_LRA` + `QF_LIRA` + `QF_NRA` + `QF_FP` IEEE-754 Float64, `SAT` witnesses + fixed `UNSAT`)
- **Status**: `INV-045a` **PROVED / FIXED** (live Swift/Rust conformance verified); `INV-045b` **PROVED**.

### `INV-046` — Right-Grouped Unified `44pt` Top Bar Non-Overflow, Disjoint Ordering & `[空间|舞台]` Right-Group Containment (`BUG-082`, `BUG-096`, `BUG-097`)
- **Source**: `macos-app/Sources/AmbientHeaderView.swift`, `StageViews.swift`, `core/src/layout.rs`, `windows-app/src/ui/chrome.rs`
- **Formal Specification**: Across all $W \ge 0$, all 4 `(showQuota, showMarquee)` states, Stage (1/2/3-col) & Spatial modes, and single/multi-display (`8 × 4 = 32` configurations):
  1. Strict horizontal ordering & non-overflow: $0 \le \text{pad}_x \le \text{leftStatus}.\min_x \le \text{leftStatus}.\max_x \le \text{infoZone}.\min_x \le \text{infoZone}.\max_x \le \text{rightGroup}.\min_x \le \text{rightGroup}.\max_x \le W - \text{pad}_x \le W$.
  2. Strict disjointness: `leftInfo.maxX <= rightGroup.minX` (with exact `gap` clearance across $W \in [660, 5120]\text{pt}$).
  3. `[空间|舞台]` strictly inside `rightGroup`: `rightGroup.minX <= modeSwitch.minX < modeSwitch.maxX <= rightGroup.maxX` and `infoZone.maxX <= modeSwitch.minX`.
  4. Across all admitted widths $W \in [660, 5120]\text{pt}$: zero clipping of `TrafficLights` or `[空间|舞台]`, `infoZone.width >= 160pt`, and exact 4-state Quota/Marquee non-overlap (`quota >= 60pt, marquee >= 80pt` when both on).
- **Pre-Fix (`9a30fc2`) Counterexamples**:
  1. `AmbientHeaderView.swift:48-129` places `[空间|舞台]` and contextual actions in the LEFT `.fixedSize()` cluster (`modeSwitch.maxX < infoZone.minX`), and overflows `660pt` screens by `+67pt` (pushing left TrafficLights off-screen, `BUG-082`).
  2. `windows-app/src/ui/chrome.rs:178-278` omits right-grouped `[Spatial | Stage]` controls.
- **Proof Method**: Z3 SMT (`QF_LRA`, `SAT` witness + fixed `UNSAT` across all 8 mode configs × 4 toggle states)
- **Status**: **PROVED / FIXED** (live Swift/Rust/Windows conformance verified).

### `INV-047a` & `INV-047b` — Persistent Capability Cache Corruption Immunity, Scale-Bucket Isolation & 1-Shot Warm Convergence (`BUG-085`, `BUG-091`)
- **Source**: `core/src/capability.rs`, `macos-app/Sources/WindowCapabilities.swift`, `WindowTilingEngine.swift`, `windows-app/src/engine/tiler.rs`
- **Formal Specification**:
  - `INV-047a`:
    1. **IEEE-754 Corruption Immunity (`QF_FP`)**: Arbitrary corrupt persisted records (`NaN`, `±Inf`, negative, inverted `min > max`, extreme `1e308`, out-of-range `settleTolerance`) sanitize into strictly finite valid bounds (`min <= max`, `cm >= 3 ==> converged == true`) and `fit_window_in_slot` stays strictly inside `slot`.
    2. **Scale-Bucket Isolation & TTL/LRU Safety (`QF_LIA` + BMC)**: Keyed by `(key, scale_milli)` so querying at `scale_2 != scale_1` across all 8 DPI scales (`1000..3000`) NEVER returns stale-scale pixel bounds; clock-skew (`now < updated_at`) and expired (`now - updated_at > ttl`) entries invalidate cleanly; `len <= max_entries` under arbitrary insert/evict; `reset_key(key)` clears all scale buckets.
  - `INV-047b` (**Direct Proof**): Warm scale-matched cache hit satisfies `actual_1 == fit(slot, warm_caps)` on Frame 1 (`QF_LIRA` + 6 stranger-app archetypes × 4 slots) $\implies$ **`Settled` in $\le 1$ frame with zero bounce**.
- **Pre-Fix (`9a30fc2`) Counterexamples**:
  1. macOS only persists `verifiedMinWidthByBundleId` (no `fixed/aspect/grid`, no `scaleMilli`); Windows persists nothing.
  2. `core/src/capability.rs:319` clamps `consecutive_mismatches = min(3)` while leaving `converged = false` on corrupt `{consecutiveMismatches: 99, converged: false}`.
- **Proof Method**: Z3 SMT (`QF_FP` + `QF_LIA` + `QF_LIRA`, `UNSAT`) + Exhaustive 8-Scale/TTL/LRU & 6-Archetype Warm-Hit BMC
- **Status**: `INV-047a` **PROVED / FIXED** (live Swift/Rust/Windows conformance verified); `INV-047b` **PROVED**.

### `INV-048` — Concurrent Per-PID Tiling Wave Race-Freedom, Stale-Abort Safety & Minimized/Hidden/Fullscreen Borrow-Return Bijection (`BUG-086`, `BUG-087`)
- **Source**: `macos-app/Sources/WindowTilingEngine.swift`, `AXWindowGateway.swift`, `core/src/capability.rs`, `core/src/journal.rs`, `windows-app/src/engine/tiler.rs`, `windows-app/src/engine/journal.rs`
- **Formal Specification**:
  1. **Per-PID Serialization & Distinct-PID Confluence**: `TilingWavePlanner` groups jobs by `pid` (same-PID strictly serialized to prevent process-wide `AXEnhancedUserInterface` races; distinct-PID groups execute concurrently). Every interleaving across all 27 3-job PID assignments produces the EXACT same final `(frames, EnhancedUI, journals)` as sequential execution (0 races across 11,000+ checked schedules).
  2. **Stale-Generation Abort & State-Flag Bijection**: Across all `{normal, minimized, maximized, hidden, native_fullscreen}² × {complete, stale_after_w0, stale_before_move, crash_recover}` traces (100 traces):
     - Every moved window retains its pre-stage normal rect (NEVER `-32000`) and exact `(was_minimized, was_maximized, was_hidden)` flags even on stale abort;
     - Undock/restore reproduces exact `(orig_normal_rect, orig_state)` (bijection);
     - `native_fullscreen` windows are strictly guarded/skipped (zero AX resize fight, zero journal entry, zero capability pollution).
- **Pre-Fix (`9a30fc2`) Counterexamples**:
  1. **Windows `-32000` minimized banishment (`tiler.rs:933,1039-1054`)**: Captures `GetWindowRect = (-32000, -32000, 160, 28)` on `IsIconic` window BEFORE `SW_RESTORE`, omits `was_minimized`, and banishes restored window off-screen.
  2. **macOS (`WindowTilingEngine.swift:7-14,351-356`)**: Drops `wasMinimized`/`wasHidden`, never guards `AXFullScreen`, and runs Phase-1 serially.
  3. Unserialized same-PID `AXEnhancedUserInterface` toggle races (`A.disable -> B.disable -> A.restore(true) -> B.setFrame` with `EnhancedUI = true`).
- **Proof Method**: Exhaustive Interleaving & Bijection BMC (concurrent schedules + 100 state-abort traces)
- **Status**: **PROVED / FIXED** (live Swift/Rust/Windows conformance verified).

### `INV-049` — Terminal Grid-Step & Aspect-Ratio Locked Enclosed Optimality + IEEE-754 Bitwise Idempotence (`BUG-088`)
- **Source**: `core/src/capability.rs:785-835`, `macos-app/Sources/WindowCapabilities.swift:170-180`
- **Formal Specification**:
  1. **Terminal Grid-Step Optimality (`QF_LIRA`, steps `6..32`)**: Exact $k^* = \max\{k \in \mathbb{Z}_{\ge 0} : b + k\Delta \le w\}$ satisfies $b \le b + k^*\Delta \le w < b + (k^*+1)\Delta$, dominates every feasible grid point $g \in [\text{lb}, w]$, and is strictly idempotent.
  2. **Aspect-Ratio Global Enclosed Area Optimality (`QF_NRA`)**: When both axes are resizable, $(w^*, h^*) = (\min(\text{ub}_w, \text{ub}_h \cdot r), \min(\text{ub}_h, \text{ub}_w / r))$ strictly maximizes area $w \cdot h$ over ALL feasible aspect-locked rectangles inside $[0, \text{ub}_w] \times [0, \text{ub}_h]$ and preserves $[\text{lb}_w, \text{lb}_h]$ whenever feasible. When one axis is fixed (`fixedW` or `fixedH`), that fixed axis is NEVER mutated.
  3. **Bitwise Float64 Idempotence**: Exact `(k+1)` step-up / `while > ub` grid snap + floor centering satisfies `fit(fit(slot, c), c) == fit(slot, c)` bit-for-bit across all 276 adversarial Float64 test cases (including non-dyadic `base = 0.1, step = 2.1` and irrational aspect ratios).
- **Pre-Fix (`9a30fc2`) Counterexamples**:
  1. Single-axis fixed violation: `slot = 800×300, fixedW = 400, fixedH = nil, aspectRatio = 1.0` shrinks `w` to `300 != 400`.
  2. `+1e-9` grid overshoot: `w = 799.999999995, base = 0, step = 8` computes `k = 100 -> min(w, 800) = w` (unaligned!).
  3. Pure floor non-idempotence: `base = 0.1, step = 2.1, k = 61 -> w1 = 128.2 -> floor((w1 - 0.1)/2.1) = 60` (loses 1 cell on re-fit!).
- **Proof Method**: Z3 SMT (`QF_LIRA` + `QF_NRA`, `SAT` witnesses + fixed `UNSAT`) + Exhaustive Float64 Bitwise Idempotence BMC (276 cases)
- **Status**: **PROVED / FIXED** (live Swift/Rust conformance verified).

### `INV-050` — Windows `columnGap = 6pt` Mixed-DPI (`100%..300%`) Physical Gutter Preservation
- **Source**: `windows-app/src/platform/dpi.rs:156-180`, `core/src/layout.rs`, `windows-app/src/engine/tiler.rs`
- **Formal Specification**: Across ALL 8 standard Windows DPI scales (`100%, 125%, 150%, 175%, 200%, 225%, 250%, 300%`), arbitrary virtual-desktop physical origins $o_x \in [-16384, +16384]$, $k \in \{2, 3\}$ columns, and integer DWM shadow-border compensation, endpoint rounding (`local_logical_to_virtual_physical`) guarantees:
  $$\lfloor 6 \cdot s \rfloor \le \text{phys\_col}[i+1].\min_x - \text{phys\_col}[i].\max_x \le \lceil 6 \cdot s \rceil + 1$$
  with **strictly zero physical pixel overlap** (`phys_col[i].max_x < phys_col[i+1].min_x`), full containment inside `phys_slot`, and exact DWM visible-frame round-trip preservation!
- **Pre-Fix (`9a30fc2`) Counterexamples**:
  1. `GAP = 0.0` produces `0px` physical gutter at all DPIs.
  2. Width-rounding contrast at `150%` DPI (`s = 1.5`, expected $\ge 9\text{px}$): `(x = 1/3, w = 1, gap = 6)` yields `round(0.5) + round(1.5) = 3` vs `round(11.0) = 11` $\implies$ `8px < 9px`!
- **Proof Method**: Z3 SMT (`QF_LIRA` across 8 DPI scales × `k=2,3` × negative origins, `UNSAT`)
- **Status**: **PROVED / FIXED** (live Rust/Windows conformance verified).

### `INV-051a` & `INV-051b` — Stage External-Launch Auto-Adoption FSM (`BUG-081`, `BUG-098`, `BUG-099b`) & Deterministic Z-Order Displaced-Window Sinking (`BUG-083`)
- **Source**: `macos-app/Sources/PerimeterStageController.swift:97-116,530-590`, `MissionStore+Stage.swift:293-338`, `StageTiming.swift:21-22`, `WindowCapabilities.swift`, `core/src/capability.rs`, `windows-app/src/engine/tiler.rs`
- **Formal Specification**:
  - `INV-051a` (**Auto-Adoption, Manageable-Window Selection & Anti-Recursion FSM**): Pure `classifyForegroundActivation` + `selectForegroundCGWindow` exhaustively verified over `1,024` boolean truth-table states, `1,875` 4-step traces across 1/2/3-col modes, and `24` CGWindowList permutations:
    1. Any externally launched/activated manageable `Main` app on the Stage display (not already tiled, outside programmatic grace) ALWAYS returns `AdoptNewOrExternalApp` $\implies$ cleanly tiled inside `stageSlot` with zero `rightDrawer` overlap;
    2. For external/cold-launched apps (`!belongsToTiledApp`), `selectForegroundCGWindow` ALWAYS prefers an on-stage manageable-size (`>= 160x110`) Layer-0 window over any sub-manageable tooltip/popover (`BUG-098`, e.g. macOS 27 `Calculator`'s `328x101` L0 child above its `230x408` main window), and stepped cold-launch retry (`2.50s`, `coldLaunchAdoptPid` deduplicated) covers macOS 27 cold-launch latency;
    3. Already-tiled visible apps return `AlreadyTiledVisible` (`0ms` no-op); child popups/sheets (`>= 120x80`) of tiled apps return `ClampTransientPopup` (2D safe-zone clamped);
    4. Spotlight, Raycast, IME, menubar popovers, accessory apps, Stage chrome, and other-display apps ALWAYS return `IgnoreNonManageable`;
    5. Programmatic switch echo notifications NEVER trigger recursive adoption loops, and `BUG-099b` in-flight tiling grace (`isTilingInFlight` + `onComplete` `markProgrammaticSwitch()` refresh, Z3 `QF_LRA` `UNSAT`) guarantees slow programmatic activations ($> 0.85\text{s}$) NEVER retroactively hijack a newer Stage switch.
  - `INV-051b` (**Deterministic Z-Order Sinking**): Exhaustively verified over all `144 / 144` stack permutations (`4! = 24` 1-col + `5! = 120` 2-col): detects ANY non-target on-stage window above `StageBackdropWindow` (whether above all targets, sandwiched between two targets, or between lowest target and backdrop), deterministically sinks ALL displaced/foreign windows strictly below `StageBackdropWindow` while keeping all targets strictly above, and is strictly idempotent.
- **Pre-Fix Counterexamples**:
  1. `PerimeterStageController.swift:392` returns early on `!frontRelated` (and Windows `WinEventGuardian` returns `None`), letting newly opened `System Settings` float raw over `DeepSeek` and clip behind `rightDrawer` (`BUG-081`).
  2. `PerimeterStageController.swift:524` breaks on the first `>= 60x20` Layer-0 window (`328x101` tooltip), shadowing `Calculator`'s `230x408` main window into `.utility` / `.ignoreNonManageable` (`BUG-098`).
  3. `PerimeterStageController.swift:378` resets `foreignBelow = false` on every target, so stacks `[C, A_displaced, B, BD]` and `[A_displaced, C, B, BD]` NEVER trigger backdrop anchoring, leaving `A_displaced` peeking/sandwiched forever (`BUG-083`).
- **Proof Method**: Exhaustive Truth-Table (`1,024` states) + Anti-Recursion FSM (`1,875` traces) + `BUG-098` CGWindow BMC (`24` permutations) + Z-Order Permutation BMC (`144` permutations)
- **Status**: **PROVED / FIXED** (live Swift/Rust/Windows conformance verified).
