import Cocoa
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Round 4 Full-Module System PBTs (PROP-BUG-102, 104 .. 109)

enum SystemRound4PropertyTests {
  private static let repoRoot: String = {
    let thisFile = URL(fileURLWithPath: #filePath)
    // macos-app/Tests/System/SystemRound4PropertyTests.swift -> repo root
    return thisFile
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .path
  }()

  private static func readRepoFile(_ relPath: String) -> String {
    (try? String(contentsOfFile: "\(repoRoot)/\(relPath)", encoding: .utf8)) ?? ""
  }

  @MainActor
  static func run() async {
    print("SystemRound4PropertyTests (PBT_SEED=\(PBT.baseSeed), defaultIterations=\(PBT.defaultIterations))")
    propBug102_UnifiedFourStateModeAndAlwaysVisibleBottomRail()
    propBug104_WidenedStrictlyMonotonicBottomRailPartition()
    propBug105_LiquidGlassWCAGContrastProof()
    propBug106_TopBarFinderDownloadsSymlinkAndExclusiveModalSafety()
    propBug107_RuntimeSmoothnessBoundedCacheNonBlockingTodoAndPerfGuards()
    propBug108_BoundedReplacementTerminationAndMultiColumnSelfHeal()
    propBug109_BottomRailDestructiveQuitAppSafety()
    propBug110_SpatialStageShellFrameAndChromeInvariance()
  }

  // MARK: - PROP-BUG-102 (Unified 4-State [⊞ | 1 | 2 | 3] Mode Switching & Always-Visible Bottom Rail)

  private enum ModeAction: Equatable, CustomStringConvertible {
    case selectUnified(UnifiedWorkspaceMode)
    case setRibbonMaxColumns(Int)
    case openSpatialPeek(String)
    case closeSpatialPeek

    var description: String {
      switch self {
      case .selectUnified(.spatial): return "select(.spatial)"
      case .selectUnified(.stage(let k)): return "select(.stage(\(k)))"
      case .setRibbonMaxColumns(let k): return "setCols(\(k))"
      case .openSpatialPeek(let id): return "openPeek(\(id))"
      case .closeSpatialPeek: return "closePeek"
      }
    }
  }

  private struct UnifiedModeState {
    var viewMode: ViewMode = .spatial
    var ribbonMaxColumns: Int = 2
    var spatialPeekEntityId: String? = nil

    var unifiedWorkspaceMode: UnifiedWorkspaceMode {
      UnifiedWorkspaceMode.from(mode: viewMode, columns: ribbonMaxColumns)
    }

    mutating func apply(_ action: ModeAction) {
      switch action {
      case .selectUnified(.spatial):
        // Stage(k) -> Spatial preserves ribbonMaxColumns == k!
        if viewMode != .spatial {
          viewMode = .spatial
        }
      case .selectUnified(.stage(let rawCols)):
        let c = max(1, min(3, rawCols))
        if spatialPeekEntityId != nil {
          spatialPeekEntityId = nil
        }
        if ribbonMaxColumns != c {
          ribbonMaxColumns = c
        }
        if viewMode != .stage {
          viewMode = .stage
        }
      case .setRibbonMaxColumns(let rawCols):
        let c = max(1, min(3, rawCols))
        if viewMode != .stage {
          apply(.selectUnified(.stage(c)))
          return
        }
        if ribbonMaxColumns != c {
          ribbonMaxColumns = c
        }
      case .openSpatialPeek(let id):
        if viewMode == .spatial {
          spatialPeekEntityId = id
        }
      case .closeSpatialPeek:
        spatialPeekEntityId = nil
      }
    }
  }

  @MainActor
  private static func propBug102_UnifiedFourStateModeAndAlwaysVisibleBottomRail() {
    let appSrc = readRepoFile("macos-app/Sources/MacStageApp.swift")
    let perimSrc = readRepoFile("macos-app/Sources/PerimeterStageController.swift")
    let stageViewsSrc = readRepoFile("macos-app/Sources/StageViews.swift")
    let stageStoreSrc = readRepoFile("macos-app/Sources/MissionStore+Stage.swift")

    let adversarialSeqs: [[ModeAction]] = [
      // Spatial with ribbonMaxColumns==2 clicking "2" MUST switch to .stage(2)!
      [.selectUnified(.stage(2)), .selectUnified(.spatial), .setRibbonMaxColumns(2)],
      [.selectUnified(.stage(1)), .selectUnified(.spatial), .selectUnified(.stage(1))],
      [.selectUnified(.stage(3)), .selectUnified(.spatial), .setRibbonMaxColumns(3)],
      // Active SpatialPeek MUST be cleared immediately when entering Stage(k)!
      [.openSpatialPeek("app-safari"), .selectUnified(.stage(2))],
      [.selectUnified(.stage(3)), .selectUnified(.spatial), .openSpatialPeek("app-notes"), .setRibbonMaxColumns(3)],
      // Out-of-range column clamping
      [.selectUnified(.stage(0)), .selectUnified(.stage(99)), .selectUnified(.spatial)],
    ]

    let store = MissionStore()
    store.storage.close()
    defer { store.storage.close() }

    PBT.forAll(
      "PROP-BUG-102",
      "Unified 4-state [⊞|1|2|3] mode switching preserves ribbonMaxColumns across Spatial, switches Spatial->Stage(k) even when ribbonMaxColumns==k, clears SpatialPeek & mounts always-visible bottom rail",
      adversarialSeeds: adversarialSeqs,
      generate: { rng in
        rng.actionSequence(length: 1...24) { r in
          switch r.nextInt(in: 0...6) {
          case 0: return .selectUnified(.spatial)
          case 1: return .selectUnified(.stage(r.nextInt(in: 1...3)))
          case 2: return .setRibbonMaxColumns(r.nextInt(in: 1...3))
          case 3: return .openSpatialPeek("ent-\(r.nextInt(in: 1...4))")
          case 4: return .closeSpatialPeek
          case 5: return .selectUnified(.stage(r.choose([-1, 0, 1, 2, 3, 4])))
          default: return .setRibbonMaxColumns(r.choose([1, 2, 3]))
          }
        }
      },
      shrink: { seq in PBTShrink.array(seq) },
      property: { seq in
        var state = UnifiedModeState(viewMode: .spatial, ribbonMaxColumns: 2, spatialPeekEntityId: nil)

        for (stepIdx, action) in seq.enumerated() {
          let prevCols = state.ribbonMaxColumns
          let prevMode = state.viewMode
          state.apply(action)

          // Sync live MissionStore properties & verify unifiedWorkspaceMode bijection
          store.viewMode = state.viewMode
          store.ribbonMaxColumns = state.ribbonMaxColumns
          if store.unifiedWorkspaceMode != state.unifiedWorkspaceMode {
            return "step \(stepIdx): MissionStore.unifiedWorkspaceMode=\(store.unifiedWorkspaceMode) != \(state.unifiedWorkspaceMode)"
          }
          if state.unifiedWorkspaceMode.viewMode != state.viewMode {
            return "step \(stepIdx): UnifiedWorkspaceMode.viewMode diverged"
          }
          if state.viewMode == .stage && state.unifiedWorkspaceMode.columns != state.ribbonMaxColumns {
            return "step \(stepIdx): UnifiedWorkspaceMode.columns diverged in stage mode"
          }
          if state.viewMode == .spatial && state.unifiedWorkspaceMode.columns != nil {
            return "step \(stepIdx): UnifiedWorkspaceMode.columns must be nil in spatial mode"
          }
          if !(1...3).contains(state.ribbonMaxColumns) {
            return "step \(stepIdx): ribbonMaxColumns=\(state.ribbonMaxColumns) escaped [1, 3]"
          }

          switch action {
          case .selectUnified(.spatial):
            if state.viewMode != .spatial {
              return "step \(stepIdx): selectUnified(.spatial) did not enter .spatial"
            }
            if prevMode == .stage && state.ribbonMaxColumns != prevCols {
              return "step \(stepIdx): Stage(\(prevCols)) -> Spatial clobbered ribbonMaxColumns to \(state.ribbonMaxColumns)"
            }
          case .selectUnified(.stage(let rawK)), .setRibbonMaxColumns(let rawK):
            let k = max(1, min(3, rawK))
            if state.viewMode != .stage {
              return "step \(stepIdx): \(action) from \(prevMode) (prevCols=\(prevCols)) failed to enter .stage!"
            }
            if state.ribbonMaxColumns != k {
              return "step \(stepIdx): \(action) failed to set ribbonMaxColumns=\(k) (got \(state.ribbonMaxColumns))"
            }
            if state.spatialPeekEntityId != nil {
              return "step \(stepIdx): entering .stage(\(k)) leaked active spatialPeekEntityId=\(state.spatialPeekEntityId!)"
            }
          case .openSpatialPeek(let id):
            if prevMode == .spatial && state.spatialPeekEntityId != id {
              return "step \(stepIdx): openSpatialPeek did not record \(id)"
            }
          case .closeSpatialPeek:
            if state.spatialPeekEntityId != nil {
              return "step \(stepIdx): closeSpatialPeek left spatialPeekEntityId set"
            }
          }
        }

        // Live MissionStore.closeSpatialPeek(restoreWindow: false) clears spatialPeekEntityId cleanly
        store.viewMode = .spatial
        store.spatialPeekEntityId = "ent-live-peek"
        store.tilingEngine.isSpatialPeekActive = true
        store.closeSpatialPeek(restoreWindow: false)
        if store.spatialPeekEntityId != nil || store.tilingEngine.isSpatialPeekActive {
          return "MissionStore.closeSpatialPeek(restoreWindow: false) failed to clear peek state"
        }

        // Source-conformance guards for Round 4 unified 4-state switcher & always-visible bottom rail
        if !appSrc.contains("RibbonBottomScrollBarView()") {
          return "BUG-102 regression: MacStageApp.swift (Spatial mode) missing always-visible RibbonBottomScrollBarView()"
        }
        if !perimSrc.contains("RibbonBottomScrollBarView()") {
          return "BUG-102 regression: PerimeterStageController.swift (Stage mode) missing RibbonBottomScrollBarView()"
        }
        if !stageViewsSrc.contains("square.grid.2x2")
            || !stageViewsSrc.contains("store.selectUnifiedMode(.spatial)")
            || !stageViewsSrc.contains("store.setRibbonMaxColumns(cols)") {
          return "BUG-102 regression: StageViews.swift unifiedModeSwitcher missing square.grid.2x2 / selectUnifiedMode(.spatial) / setRibbonMaxColumns"
        }
        guard let setColsRange = stageStoreSrc.range(of: "func setRibbonMaxColumns("),
              let viewModeCheck = stageStoreSrc.range(of: "if viewMode != .stage { selectUnifiedMode(.stage(c)); return }", range: setColsRange.upperBound..<stageStoreSrc.endIndex),
              let sameColsGuard = stageStoreSrc.range(of: "guard ribbonMaxColumns != c else { return }", range: setColsRange.upperBound..<stageStoreSrc.endIndex),
              viewModeCheck.lowerBound < sameColsGuard.lowerBound else {
          return "BUG-102 regression: setRibbonMaxColumns must switch Spatial -> Stage(k) BEFORE guard ribbonMaxColumns != c"
        }
        guard let selectRange = stageStoreSrc.range(of: "func selectUnifiedMode("),
              let peekClear = stageStoreSrc.range(of: "closeSpatialPeek(restoreWindow: false)", range: selectRange.upperBound..<stageStoreSrc.endIndex) else {
          return "BUG-102 regression: selectUnifiedMode(.stage) must clear active spatialPeekEntityId via closeSpatialPeek(restoreWindow: false)"
        }
        _ = peekClear
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-104 (Widened Strictly-Monotonic BottomRailPartition)

  private struct BottomRailMonoCase: CustomStringConvertible {
    let w1: Double
    let w2: Double
    let hasScrollRange: Bool
    let hasReturnFront: Bool
    let maxInlineDockApps: Int
    let availableDockApps: Int
    var description: String {
      "w1=\(w1) w2=\(w2) scroll=\(hasScrollRange) ret=\(hasReturnFront) maxInline=\(maxInlineDockApps) availDock=\(availableDockApps)"
    }
  }

  private static func propBug104_WidenedStrictlyMonotonicBottomRailPartition() {
    let storeSrc = readRepoFile("macos-app/Sources/MissionStore.swift")
    let seeds: [BottomRailMonoCase] = [
      // Exact 1440pt widened track checks (default maxInlineDockApps = 0)
      BottomRailMonoCase(w1: 1440, w2: 1440, hasScrollRange: false, hasReturnFront: false, maxInlineDockApps: 0, availableDockApps: 0),
      BottomRailMonoCase(w1: 1440, w2: 1440, hasScrollRange: false, hasReturnFront: false, maxInlineDockApps: 0, availableDockApps: 8),
      BottomRailMonoCase(w1: 1440, w2: 1440, hasScrollRange: true, hasReturnFront: true, maxInlineDockApps: 0, availableDockApps: 8),
      BottomRailMonoCase(w1: 1440, w2: 1440, hasScrollRange: true, hasReturnFront: false, maxInlineDockApps: 0, availableDockApps: 0),
      // Inline dock ramp boundary around 1000pt (old step-collapse cliff!)
      BottomRailMonoCase(w1: 999, w2: 1000, hasScrollRange: true, hasReturnFront: true, maxInlineDockApps: 6, availableDockApps: 12),
      BottomRailMonoCase(w1: 1000, w2: 1112, hasScrollRange: true, hasReturnFront: true, maxInlineDockApps: 6, availableDockApps: 12),
      BottomRailMonoCase(w1: 1111.5, w2: 1112.5, hasScrollRange: true, hasReturnFront: true, maxInlineDockApps: 6, availableDockApps: 12),
      // Narrow/degenerate & extreme widths
      BottomRailMonoCase(w1: 0, w2: 660, hasScrollRange: true, hasReturnFront: true, maxInlineDockApps: 4, availableDockApps: 6),
      BottomRailMonoCase(w1: 320, w2: 659, hasScrollRange: true, hasReturnFront: true, maxInlineDockApps: 4, availableDockApps: 6),
      BottomRailMonoCase(w1: 660, w2: 5120, hasScrollRange: true, hasReturnFront: true, maxInlineDockApps: 6, availableDockApps: 12),
      BottomRailMonoCase(w1: .nan, w2: 1440, hasScrollRange: false, hasReturnFront: false, maxInlineDockApps: 0, availableDockApps: 0),
    ]

    PBT.forAll(
      "PROP-BUG-104",
      "BottomRailPartition is strictly non-decreasing across [660,5120]pt (zero step collapse), zero overflow [0,5120]pt, hides dead slider when !hasScrollRange, widens 1440pt track & defaults dockLauncherInlineCount==0",
      adversarialSeeds: seeds,
      generate: { rng in
        let w1: Double
        let w2: Double
        if rng.nextInt(in: 0...5) == 0 {
          w1 = rng.nextDouble(in: 0...659)
          w2 = rng.nextDouble(in: 660...5120)
        } else {
          let a = rng.nextDouble(in: 660...5120)
          let b = rng.nextDouble(in: 660...5120)
          w1 = min(a, b)
          w2 = max(a, b)
        }
        return BottomRailMonoCase(
          w1: w1, w2: w2,
          hasScrollRange: rng.nextBool(),
          hasReturnFront: rng.nextBool(),
          maxInlineDockApps: rng.nextInt(in: 0...6),
          availableDockApps: rng.nextInt(in: 0...12)
        )
      },
      shrink: { c in
        var out: [BottomRailMonoCase] = []
        if c.w1.isFinite && c.w2.isFinite && c.w2 > c.w1 + 1.0 && c.w1 >= 660 {
          out.append(BottomRailMonoCase(
            w1: c.w1, w2: (c.w1 + c.w2) * 0.5,
            hasScrollRange: c.hasScrollRange, hasReturnFront: c.hasReturnFront,
            maxInlineDockApps: c.maxInlineDockApps, availableDockApps: c.availableDockApps
          ))
        }
        if c.maxInlineDockApps > 0 {
          out.append(BottomRailMonoCase(
            w1: c.w1, w2: c.w2,
            hasScrollRange: c.hasScrollRange, hasReturnFront: c.hasReturnFront,
            maxInlineDockApps: c.maxInlineDockApps - 1, availableDockApps: c.availableDockApps
          ))
        }
        return out
      },
      property: { c in
        let dockEnabled = c.availableDockApps > 0
        let effMaxInline = min(c.maxInlineDockApps, c.availableDockApps)
        let p1 = StageViewMath.bottomRailPartition(
          totalWidth: c.w1, dockEnabled: dockEnabled, maxInlineDockApps: effMaxInline,
          hasScrollRange: c.hasScrollRange, hasReturnFront: c.hasReturnFront
        )
        let p2 = StageViewMath.bottomRailPartition(
          totalWidth: c.w2, dockEnabled: dockEnabled, maxInlineDockApps: effMaxInline,
          hasScrollRange: c.hasScrollRange, hasReturnFront: c.hasReturnFront
        )
        // Convenience overload parity when hasReturnFront == hasScrollRange
        if c.hasReturnFront == c.hasScrollRange {
          let pConv = StageViewMath.bottomRailPartition(
            barWidth: c.w1, hasScrollRange: c.hasScrollRange,
            maxInlineDockApps: c.maxInlineDockApps, availableDockApps: c.availableDockApps
          )
          if pConv != p1 {
            return "bottomRailPartition(barWidth:...) diverged from totalWidth overload: \(pConv) vs \(p1)"
          }
        }

        // 1. Finite, non-negative, 44pt height, zero horizontal overflow across ALL W in [0, 5120]
        for p in [p1, p2] {
          let scalars = [p.totalWidth, p.height, p.padX, p.itemSpacing, p.switcherX, p.switcherWidth, p.appTrackX, p.appTrackWidth, p.dockClusterWidth, p.sliderWidth, p.fixedChromeWidth]
          if scalars.contains(where: { !$0.isFinite || $0 < 0 }) {
            return "BUG-104 regression: non-finite/negative scalar in \(p)"
          }
          if p.height != 44.0 {
            return "BUG-104 regression: bottomRail height=\(p.height) != 44"
          }
          if p.fixedChromeWidth + p.appTrackWidth > p.totalWidth + 1e-6 {
            return "BUG-104 regression: horizontal overflow fixed=\(p.fixedChromeWidth) + track=\(p.appTrackWidth) > \(p.totalWidth)"
          }
          if p.switcherX + p.switcherWidth > p.appTrackX + 1e-6 || p.appTrackX + p.appTrackWidth > p.totalWidth + 1e-6 {
            return "BUG-104 regression: switcher/track ordering violated: \(p)"
          }
          if !c.hasScrollRange && (p.showSliderTrack || p.sliderWidth != 0) {
            return "BUG-104 regression: dead slider shown when !hasScrollRange: \(p)"
          }
        }

        // 2. Strictly non-decreasing monotonicity across [660, 5120] (NO step collapse!)
        if c.w1.isFinite && c.w2.isFinite && c.w1 >= 660 && c.w2 >= c.w1 && c.w2 <= 5120 {
          if p2.appTrackWidth + 1e-9 < p1.appTrackWidth {
            return "BUG-104 regression: appTrackWidth collapsed from \(p1.appTrackWidth) at W=\(c.w1) to \(p2.appTrackWidth) at W=\(c.w2) (\(c))"
          }
          if p1.appTrackWidth < 240.0 - 1e-6 {
            return "BUG-104 regression: appTrackWidth=\(p1.appTrackWidth) < 240pt at W=\(c.w1)"
          }
          if c.w1 >= 1000.0 && p1.appTrackWidth + 1e-6 < max(240.0, 0.55 * c.w1) {
            return "BUG-104 regression: appTrackWidth=\(p1.appTrackWidth) < 55% of W=\(c.w1)"
          }
        }

        // 3. Widened 1440pt MacBook default (maxInlineDockApps == 0):
        //    No-scroll default >= 1080pt (>=75% of 1440pt, actual 1253pt with dock / 1287pt without dock);
        //    with full scroll+slider+return-front chrome active, matches Rust core >= 1020pt (>70.8% of 1440pt)!
        let w1440NoScroll = StageViewMath.bottomRailPartition(barWidth: 1440, hasScrollRange: false, maxInlineDockApps: 0, availableDockApps: c.availableDockApps)
        if w1440NoScroll.appTrackWidth < 1080.0 {
          return "BUG-104 regression: 1440pt default appTrackWidth=\(w1440NoScroll.appTrackWidth) < 1080pt (75%)"
        }
        let w1440Scroll = StageViewMath.bottomRailPartition(barWidth: 1440, hasScrollRange: true, maxInlineDockApps: 0, availableDockApps: c.availableDockApps)
        if w1440Scroll.appTrackWidth < 1020.0 {
          return "BUG-104 regression: 1440pt scrolled appTrackWidth=\(w1440Scroll.appTrackWidth) < 1020pt"
        }

        // 4. Default dockLauncherInlineCount == 0 in MissionStore.swift & BottomRailPartition
        if StageViewMath.BottomRailPartition.defaultMaxInlineDockApps != 0
            || !storeSrc.contains("@Published var dockLauncherInlineCount = 0") {
          return "BUG-104 regression: default dockLauncherInlineCount must be 0 in MissionStore.swift"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-105 (Apple Liquid Glass WCAG 2.1 AA/AAA Contrast Proof)

  private static func srgbToLinear(_ channel: Double) -> Double {
    let c = max(0.0, min(1.0, channel))
    return c <= 0.04045 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
  }

  private static func relativeLuminance(_ color: StagePalette.RGBA) -> Double {
    0.2126 * srgbToLinear(color.r) + 0.7152 * srgbToLinear(color.g) + 0.0722 * srgbToLinear(color.b)
  }

  private static func compositeOver(_ fg: StagePalette.RGBA, bg: StagePalette.RGBA) -> StagePalette.RGBA {
    let a = max(0.0, min(1.0, fg.a))
    return StagePalette.RGBA(
      fg.r * a + bg.r * (1.0 - a),
      fg.g * a + bg.g * (1.0 - a),
      fg.b * a + bg.b * (1.0 - a),
      1.0
    )
  }

  private static func lerpRGBA(_ a: StagePalette.RGBA, _ b: StagePalette.RGBA, t: Double) -> StagePalette.RGBA {
    let u = max(0.0, min(1.0, t))
    return StagePalette.RGBA(
      a.r + (b.r - a.r) * u,
      a.g + (b.g - a.g) * u,
      a.b + (b.b - a.b) * u,
      1.0
    )
  }

  private static func wcagContrast(_ fg: StagePalette.RGBA, over bg: StagePalette.RGBA) -> Double {
    let flatFg = fg.a < 1.0 ? compositeOver(fg, bg: bg) : fg
    let l1 = relativeLuminance(flatFg)
    let l2 = relativeLuminance(bg)
    return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
  }

  private struct ContrastCase: CustomStringConvertible {
    let isDusk: Bool
    let canvasT: Double
    let surfaceKind: Int
    var description: String { "theme=\(isDusk ? "dusk" : "dawn") t=\(String(format: "%.3f", canvasT)) surface=\(surfaceKind)" }
  }

  private static func propBug105_LiquidGlassWCAGContrastProof() {
    // Exhaustive adversarial grid: both themes x {canvasTop(0), mid(0.5), canvasBottom(1)} x all 7 surface stacks
    var seeds: [ContrastCase] = []
    for isDusk in [true, false] {
      for t in [0.0, 0.5, 1.0] {
        for s in 0...6 {
          seeds.append(ContrastCase(isDusk: isDusk, canvasT: t, surfaceKind: s))
        }
      }
    }

    PBT.forAll(
      "PROP-BUG-105",
      "Apple Liquid Glass Dusk & Dawn tokens satisfy exact IEC 61966-2-1 WCAG 2.1 contrast (primary >=14.0:1, secondary/muted/semantic & onAccent/accent >=4.5:1) across composited surfaces",
      adversarialSeeds: seeds,
      generate: { rng in
        ContrastCase(
          isDusk: rng.nextBool(),
          canvasT: rng.nextDouble(in: 0.0...1.0),
          surfaceKind: rng.nextInt(in: 0...6)
        )
      },
      shrink: { c in
        var out: [ContrastCase] = []
        if c.canvasT > 0.0 && c.canvasT < 1.0 {
          out.append(ContrastCase(isDusk: c.isDusk, canvasT: 0.0, surfaceKind: c.surfaceKind))
          out.append(ContrastCase(isDusk: c.isDusk, canvasT: 1.0, surfaceKind: c.surfaceKind))
        }
        return out
      },
      property: { c in
        let tokens = c.isDusk ? StagePalette.duskTokens : StagePalette.dawnTokens
        if StagePalette.tokens(for: .dusk) != StagePalette.duskTokens || StagePalette.tokens(for: .gallery) != StagePalette.dawnTokens {
          return "StagePalette.tokens(for:) mapping drifted!"
        }
        let baseCanvas = lerpRGBA(tokens.canvasTop, tokens.canvasBottom, t: c.canvasT)
        let panelComp = compositeOver(tokens.panelBg, bg: baseCanvas)
        let cardComp = compositeOver(tokens.cardBg, bg: baseCanvas)
        let elevComp = compositeOver(tokens.cardElevatedBg, bg: baseCanvas)
        let surface: (name: String, color: StagePalette.RGBA)
        switch c.surfaceKind {
        case 0: surface = ("canvas", baseCanvas)
        case 1: surface = ("panelBg@canvas", panelComp)
        case 2: surface = ("cardBg@canvas", cardComp)
        case 3: surface = ("cardElevatedBg@canvas", elevComp)
        case 4: surface = ("inputBg@panelBg", compositeOver(tokens.inputBg, bg: panelComp))
        case 5: surface = ("inputBg@cardBg", compositeOver(tokens.inputBg, bg: cardComp))
        default: surface = ("inputBg@cardElevatedBg", compositeOver(tokens.inputBg, bg: elevComp))
        }

        // 1. Primary text >= 14.0:1 (AAA++)
        let priCR = wcagContrast(tokens.textPrimary, over: surface.color)
        if priCR < 14.0 {
          return "BUG-105 WCAG failure: \(c.isDusk ? "dusk" : "dawn") textPrimary over \(surface.name) contrast=\(String(format: "%.2f", priCR)) < 14.0"
        }

        // 2. Secondary, muted, accent & all semantic/ribbon tints >= 4.5:1 (AA)
        let aaPairs: [(String, StagePalette.RGBA)] = [
          ("textSecondary", tokens.textSecondary),
          ("textMuted", tokens.textMuted),
          ("accent", tokens.accent),
          ("liveGreen", tokens.liveGreen),
          ("urgentAmber", tokens.urgentAmber),
          ("dangerRed", tokens.dangerRed),
          ("ribbonSelectTint", tokens.ribbonSelectTint),
          ("ribbonPinTint", tokens.ribbonPinTint),
        ]
        for (fgName, fgColor) in aaPairs {
          let cr = wcagContrast(fgColor, over: surface.color)
          if cr < 4.5 {
            return "BUG-105 WCAG failure: \(c.isDusk ? "dusk" : "dawn") \(fgName) over \(surface.name) contrast=\(String(format: "%.2f", cr)) < 4.5"
          }
        }

        // 3. onAccent over accent >= 4.5:1
        let onAccentCR = wcagContrast(tokens.onAccent, over: tokens.accent)
        if onAccentCR < 4.5 {
          return "BUG-105 WCAG failure: \(c.isDusk ? "dusk" : "dawn") onAccent over accent contrast=\(String(format: "%.2f", onAccentCR)) < 4.5"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-106 (Top-Bar [访达 | 下载] Symlink Containment & Exclusive Modal Safety)

  private enum PathCaseKind: Equatable, CustomStringConvertible {
    case descendant([String])
    case trailingSlash([String])
    case siblingPrefix(String, String)
    case parentTraversal(Int, String)
    case emptyCandidate
    case emptyRoot

    var description: String {
      switch self {
      case .descendant(let parts): return "desc(\(parts.joined(separator: "/")))"
      case .trailingSlash(let parts): return "trail(\(parts.joined(separator: "/")))"
      case .siblingPrefix(let sfx, let file): return "sibling(Downloads\(sfx)/\(file))"
      case .parentTraversal(let up, let file): return "traversal(up=\(up),\(file))"
      case .emptyCandidate: return "emptyCandidate"
      case .emptyRoot: return "emptyRoot"
      }
    }
  }

  private struct ModalAndPathCase: CustomStringConvertible {
    let pathKind: PathCaseKind
    let modalSeq: [Int] // 0=nil, 1=agentRegistry, 2=commandPalette, 3=settings, 4=downloads
    let dirtyCropBeforeEach: Bool
    let dirtyDockBeforeEach: Bool
    var description: String { "path=\(pathKind) modals=\(modalSeq) crop=\(dirtyCropBeforeEach) dock=\(dirtyDockBeforeEach)" }
  }

  @MainActor
  private static func propBug106_TopBarFinderDownloadsSymlinkAndExclusiveModalSafety() {
    let headerSrc = readRepoFile("macos-app/Sources/AmbientHeaderView.swift")
    let fm = FileManager.default
    let tempBase = fm.temporaryDirectory.appendingPathComponent("macstage-pbt-106-\(UUID().uuidString)", isDirectory: true)
    let dlDir = tempBase.appendingPathComponent("Downloads", isDirectory: true)
    let dlSubDir = dlDir.appendingPathComponent("sub/nested", isDirectory: true)
    let outsideDir = tempBase.appendingPathComponent("Outside", isDirectory: true)
    let siblingDir = tempBase.appendingPathComponent("Downloads2", isDirectory: true)
    defer { try? fm.removeItem(at: tempBase) }

    try? fm.createDirectory(at: dlSubDir, withIntermediateDirectories: true)
    try? fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
    try? fm.createDirectory(at: siblingDir, withIntermediateDirectories: true)

    let safeFile = dlSubDir.appendingPathComponent("report.pdf")
    let outsideSecret = outsideDir.appendingPathComponent("secret.txt")
    let siblingFile = siblingDir.appendingPathComponent("sneaky.txt")
    fm.createFile(atPath: safeFile.path, contents: Data("ok".utf8))
    fm.createFile(atPath: outsideSecret.path, contents: Data("secret".utf8))
    fm.createFile(atPath: siblingFile.path, contents: Data("sibling".utf8))

    let escapeFileLink = dlDir.appendingPathComponent("escape_file_link.txt")
    let escapeDirLink = dlDir.appendingPathComponent("escape_dir_link")
    let safeInRootLink = dlDir.appendingPathComponent("safe_link.pdf")
    try? fm.createSymbolicLink(atPath: escapeFileLink.path, withDestinationPath: outsideSecret.path)
    try? fm.createSymbolicLink(atPath: escapeDirLink.path, withDestinationPath: outsideDir.path)
    try? fm.createSymbolicLink(atPath: safeInRootLink.path, withDestinationPath: safeFile.path)

    let store = MissionStore()
    store.storage.close()
    defer { store.storage.close() }

    let seeds: [ModalAndPathCase] = [
      ModalAndPathCase(pathKind: .siblingPrefix("2", "a"), modalSeq: [4, 1, 2, 3, 4, 0], dirtyCropBeforeEach: true, dirtyDockBeforeEach: true),
      ModalAndPathCase(pathKind: .parentTraversal(1, "etc/passwd"), modalSeq: [3, 4, 0], dirtyCropBeforeEach: true, dirtyDockBeforeEach: false),
      ModalAndPathCase(pathKind: .parentTraversal(2, "secret.txt"), modalSeq: [4], dirtyCropBeforeEach: true, dirtyDockBeforeEach: true),
      ModalAndPathCase(pathKind: .descendant(["sub", "nested", "report.pdf"]), modalSeq: [1, 4, 2, 0], dirtyCropBeforeEach: false, dirtyDockBeforeEach: true),
      ModalAndPathCase(pathKind: .trailingSlash(["sub"]), modalSeq: [4, 0], dirtyCropBeforeEach: true, dirtyDockBeforeEach: true),
      ModalAndPathCase(pathKind: .emptyCandidate, modalSeq: [0], dirtyCropBeforeEach: true, dirtyDockBeforeEach: true),
      ModalAndPathCase(pathKind: .emptyRoot, modalSeq: [4], dirtyCropBeforeEach: false, dirtyDockBeforeEach: false),
    ]

    let safeSegments = ["docs", "img", "2026", "sub", "report.pdf", "clip.png", "中文文件.txt", "a b"]

    PBT.forAll(
      "PROP-BUG-106",
      "SystemService.isPathContainedInDirectory rejects sibling prefixes, traversals & symlink escapes; MissionStore.openExclusiveModal enforces <=1 modal clearing cropEditor/downloads; AmbientHeaderView has [访达|下载] and no ViewMode.allCases",
      adversarialSeeds: seeds,
      generate: { rng in
        let kind: PathCaseKind
        switch rng.nextInt(in: 0...5) {
        case 0:
          let depth = rng.nextInt(in: 1...4)
          kind = .descendant((0..<depth).map { _ in rng.choose(safeSegments) })
        case 1:
          let depth = rng.nextInt(in: 0...3)
          kind = .trailingSlash((0..<depth).map { _ in rng.choose(safeSegments) })
        case 2:
          kind = .siblingPrefix(rng.choose(["2", "_bak", ".evil", "-extra"]), rng.choose(safeSegments))
        case 3:
          kind = .parentTraversal(rng.nextInt(in: 1...4), rng.choose(["etc/passwd", "secret.txt", "Outside/secret.txt"]))
        case 4:
          kind = .emptyCandidate
        default:
          kind = .emptyRoot
        }
        let seq = rng.actionSequence(length: 1...12) { r in r.nextInt(in: 0...4) }
        return ModalAndPathCase(
          pathKind: kind, modalSeq: seq,
          dirtyCropBeforeEach: rng.nextBool(), dirtyDockBeforeEach: rng.nextBool()
        )
      },
      shrink: { c in
        var out: [ModalAndPathCase] = []
        if c.modalSeq.count > 1 {
          out.append(ModalAndPathCase(
            pathKind: c.pathKind, modalSeq: Array(c.modalSeq.prefix(c.modalSeq.count / 2)),
            dirtyCropBeforeEach: c.dirtyCropBeforeEach, dirtyDockBeforeEach: c.dirtyDockBeforeEach
          ))
        }
        return out
      },
      property: { c in
        // 1. Real filesystem symlink-escape & sibling containment invariants
        if SystemService.isPathContainedInDirectory(escapeFileLink.path, rootPath: dlDir.path) {
          return "BUG-106 regression: symlink escape file accepted inside Downloads!"
        }
        if SystemService.isPathContainedInDirectory(escapeDirLink.appendingPathComponent("secret.txt").path, rootPath: dlDir.path) {
          return "BUG-106 regression: symlink escape directory child accepted inside Downloads!"
        }
        if SystemService.isPathContainedInDirectory(siblingFile.path, rootPath: dlDir.path) {
          return "BUG-106 regression: sibling prefix Downloads2/sneaky.txt accepted inside Downloads!"
        }
        if !SystemService.isPathContainedInDirectory(safeFile.path, rootPath: dlDir.path) {
          return "BUG-106 regression: genuine descendant file rejected!"
        }
        if !SystemService.isPathContainedInDirectory(safeInRootLink.path, rootPath: dlDir.path) {
          return "BUG-106 regression: genuine in-root symlink rejected!"
        }

        // 2. Randomized virtual path containment invariants
        let virtRoot = "/Users/tester/Downloads"
        switch c.pathKind {
        case .descendant(let parts):
          let cand = virtRoot + "/" + parts.joined(separator: "/")
          if !SystemService.isPathContainedInDirectory(cand, rootPath: virtRoot) {
            return "genuine descendant rejected: \(cand)"
          }
        case .trailingSlash(let parts):
          let body = parts.isEmpty ? "" : "/" + parts.joined(separator: "/")
          let cand = virtRoot + body + "///"
          if !SystemService.isPathContainedInDirectory(cand, rootPath: virtRoot + "/") {
            return "trailing-slash descendant rejected: \(cand)"
          }
        case .siblingPrefix(let sfx, let file):
          let cand = virtRoot + sfx + "/" + file
          if SystemService.isPathContainedInDirectory(cand, rootPath: virtRoot) {
            return "BUG-106 regression: sibling prefix accepted: \(cand)"
          }
        case .parentTraversal(let up, let file):
          let dots = Array(repeating: "..", count: up).joined(separator: "/")
          let cand = virtRoot + "/" + dots + "/" + file
          if SystemService.isPathContainedInDirectory(cand, rootPath: virtRoot) {
            return "BUG-106 regression: parent traversal accepted: \(cand)"
          }
        case .emptyCandidate:
          if SystemService.isPathContainedInDirectory("", rootPath: virtRoot) {
            return "empty candidate path accepted!"
          }
        case .emptyRoot:
          if SystemService.isPathContainedInDirectory(virtRoot + "/a.txt", rootPath: "") {
            return "empty root path accepted!"
          }
        }

        // 3. Exclusive modal invariant on live MissionStore (<= 1 modal open, always clears cropEditor & downloadsPopover)
        store.viewMode = .spatial
        for code in c.modalSeq {
          if c.dirtyCropBeforeEach { store.cropEditorEntityId = "ent-crop-dirty" }
          if c.dirtyDockBeforeEach { store.dockCustomizeOpen = true }
          let modal: MissionStore.ExclusiveModal?
          switch code {
          case 1: modal = .agentRegistry
          case 2: modal = .commandPalette
          case 3: modal = .settings
          case 4: modal = .downloads
          default: modal = nil
          }
          store.openExclusiveModal(modal)

          if store.cropEditorEntityId != nil {
            return "BUG-106 regression: openExclusiveModal(\(String(describing: modal))) did not clear cropEditorEntityId!"
          }
          if store.dockCustomizeOpen {
            return "BUG-106 regression: openExclusiveModal(\(String(describing: modal))) did not clear dockCustomizeOpen!"
          }
          let openCount = [
            store.agentRegistryOpen,
            store.commandPaletteOpen,
            store.settingsOpen,
            store.downloadsPopoverOpen,
            store.dockCustomizeOpen,
            store.cropEditorEntityId != nil,
          ].filter { $0 }.count
          let expectedCount = modal == nil ? 0 : 1
          if openCount != expectedCount {
            return "BUG-106 regression: openExclusiveModal(\(String(describing: modal))) left \(openCount) open modals (expected \(expectedCount))"
          }
          if store.hasBlockingModal != (modal != nil) {
            return "BUG-106 regression: hasBlockingModal=\(store.hasBlockingModal) != \(modal != nil)"
          }
        }
        store.setDownloadsPopoverOpen(false)
        if store.downloadsPopoverOpen {
          return "setDownloadsPopoverOpen(false) failed to close popover"
        }

        // 4. Source guards on AmbientHeaderView.swift
        if !headerSrc.contains("openFinderFolder")
            || !headerSrc.contains("DownloadsPopoverView")
            || !headerSrc.contains("downloadsPopoverOpen")
            || !headerSrc.contains("\"访达\"")
            || !headerSrc.contains("\"下载\"") {
          return "BUG-106 regression: AmbientHeaderView.swift missing [访达|下载] / openFinderFolder / DownloadsPopoverView"
        }
        if headerSrc.contains("ViewMode.allCases") {
          return "BUG-106 regression: AmbientHeaderView.swift must not contain legacy ViewMode.allCases!"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-107 (Runtime Smoothness & Bounded Resource Invariants)

  private enum CacheOp: Equatable, CustomStringConvertible {
    case insert(Int, Int)
    case lookup(Int)
    case recordMissing(Int)
    case advance(Double)
    case removeAll

    var description: String {
      switch self {
      case .insert(let k, let v): return "ins(\(k),\(v))"
      case .lookup(let k): return "get(\(k))"
      case .recordMissing(let k): return "miss(\(k))"
      case .advance(let dt): return "adv(\(dt))"
      case .removeAll: return "clear"
      }
    }
  }

  private struct CacheSeqCase: CustomStringConvertible {
    let capacity: Int
    let ops: [CacheOp]
    var description: String { "cap=\(capacity) ops=\(ops)" }
  }

  private enum TodoOp: Equatable, CustomStringConvertible {
    case upsert(Int, String)
    case toggle(Int)
    case delete(Int)

    var description: String {
      switch self {
      case .upsert(let id, let title): return "upsert(\(id),\(title))"
      case .toggle(let id): return "toggle(\(id))"
      case .delete(let id): return "del(\(id))"
      }
    }
  }

  private static func propBug107_RuntimeSmoothnessBoundedCacheNonBlockingTodoAndPerfGuards() {
    let gwSrc = readRepoFile("macos-app/Sources/AXWindowGateway.swift")
    let perimSrc = readRepoFile("macos-app/Sources/PerimeterStageController.swift")
    let stageViewsSrc = readRepoFile("macos-app/Sources/StageViews.swift")
    let themeSrc = readRepoFile("macos-app/Sources/ThemeAndBackground.swift")

    // 1. BoundedIconCache shrinking PBT (LRU eviction, capacity <= maxCapacity, negative TTL == 30s)
    let defaultCache = BoundedIconCache<Int, Int>()
    let cacheSeeds: [CacheSeqCase] = [
      // Exact LRU eviction check: cap=3, insert 1,2,3 -> lookup 1 -> insert 4 -> victim MUST be 2 (1,3,4 survive)
      CacheSeqCase(capacity: 3, ops: [.insert(1, 10), .insert(2, 20), .insert(3, 30), .lookup(1), .insert(4, 40), .lookup(2), .lookup(1), .lookup(3), .lookup(4)]),
      // Exact negative TTL expiry at 30.0s boundary: hit at +29.5s, miss at +30.0s
      CacheSeqCase(capacity: 4, ops: [.recordMissing(7), .advance(29.5), .lookup(7), .advance(0.5), .lookup(7)]),
      // Insert overrides negative cache entry immediately
      CacheSeqCase(capacity: 4, ops: [.recordMissing(5), .lookup(5), .insert(5, 55), .lookup(5)]),
      // Default capacity 128 overflow stress
      CacheSeqCase(capacity: 128, ops: (0..<180).map { .insert($0, $0 * 2) } + [.lookup(0), .lookup(179)]),
    ]

    PBT.forAll(
      "PROP-BUG-107",
      "BoundedIconCache enforces LRU capacity <=128 & 30s negative TTL; StorageService Todo CRUD is non-blocking FIFO & SQLite-durable; AX batching & zero offscreen blur/infinite anim perf guards hold",
      adversarialSeeds: cacheSeeds,
      generate: { rng in
        let cap = rng.choose([1, 2, 4, 8, 16, 128])
        let keyUpper = max(4, min(cap * 2 - 1, 24))
        let ops: [CacheOp] = rng.actionSequence(length: 4...40) { r -> CacheOp in
          switch r.nextInt(in: 0...11) {
          case 0, 1, 2, 3: return .insert(r.nextInt(in: 0...keyUpper), r.nextInt(in: 0...9999))
          case 4, 5, 6: return .lookup(r.nextInt(in: 0...keyUpper))
          case 7, 8: return .recordMissing(r.nextInt(in: 0...keyUpper))
          case 9, 10: return .advance(r.choose([0.5, 5.0, 15.0, 29.9, 30.0, 31.0]))
          default: return .removeAll
          }
        }
        return CacheSeqCase(capacity: cap, ops: ops)
      },
      shrink: { c in
        PBTShrink.array(c.ops).map { CacheSeqCase(capacity: c.capacity, ops: $0) }
      },
      property: { c in
        if defaultCache.maxCapacity != 128 || abs(defaultCache.negativeTTLSeconds - 30.0) > 1e-9 {
          return "BUG-107 regression: BoundedIconCache defaults drifted (cap=\(defaultCache.maxCapacity), ttl=\(defaultCache.negativeTTLSeconds))"
        }

        let cache = BoundedIconCache<Int, Int>(maxCapacity: c.capacity, negativeTTLSeconds: 30.0)
        var oracleValues: [Int: Int] = [:]
        var oracleLru: [Int] = []
        var oracleMissingExp: [Int: TimeInterval] = [:]
        var negativeEverOverflowed = false
        var now: TimeInterval = 1000.0

        for (idx, op) in c.ops.enumerated() {
          switch op {
          case .insert(let k, let v):
            cache.insert(v, forKey: k)
            oracleMissingExp.removeValue(forKey: k)
            oracleValues[k] = v
            if let i = oracleLru.firstIndex(of: k) { oracleLru.remove(at: i) }
            oracleLru.append(k)
            while oracleValues.count > c.capacity, let victim = oracleLru.first {
              oracleLru.removeFirst()
              oracleValues.removeValue(forKey: victim)
            }
          case .lookup(let k):
            let res = cache.lookup(k, now: now)
            if let expectedV = oracleValues[k] {
              if let i = oracleLru.firstIndex(of: k) { oracleLru.remove(at: i) }
              oracleLru.append(k)
              guard case .hit(let gotV) = res, gotV == expectedV else {
                return "step \(idx): LRU cache missed live key \(k) (expected \(expectedV), got \(res))"
              }
            } else if let exp = oracleMissingExp[k] {
              if now < exp {
                // Only assert strict negativeHit if negative map never needed arbitrary eviction at 2*maxCapacity
                if !negativeEverOverflowed {
                  guard case .negativeHit = res else {
                    return "step \(idx): negative cache did not return .negativeHit for key \(k) at now=\(now) < exp=\(exp) (got \(res))"
                  }
                }
              } else {
                oracleMissingExp.removeValue(forKey: k)
                guard case .miss = res else {
                  return "step \(idx): negative entry failed to expire after 30s for key \(k) at now=\(now) >= exp=\(exp)"
                }
              }
            } else {
              guard case .miss = res else {
                return "step \(idx): unexpected hit for evicted/absent key \(k): \(res)"
              }
            }
          case .recordMissing(let k):
            cache.recordMissing(forKey: k, now: now)
            if oracleMissingExp.count >= c.capacity * 2 {
              oracleMissingExp = oracleMissingExp.filter { $0.value > now }
            }
            if oracleMissingExp.count >= c.capacity * 2 {
              negativeEverOverflowed = true
            }
            oracleMissingExp[k] = now + 30.0
          case .advance(let dt):
            now += dt
          case .removeAll:
            cache.removeAll()
            oracleValues.removeAll()
            oracleLru.removeAll()
            oracleMissingExp.removeAll()
            negativeEverOverflowed = false
          }

          if cache.count > c.capacity {
            return "step \(idx): cache.count=\(cache.count) exceeded maxCapacity=\(c.capacity)"
          }
          if cache.count != oracleValues.count {
            return "step \(idx): cache.count=\(cache.count) != oracle count \(oracleValues.count)"
          }
          if cache.negativeCount > c.capacity * 2 {
            return "step \(idx): cache.negativeCount=\(cache.negativeCount) exceeded 2*maxCapacity=\(c.capacity * 2)"
          }
        }

        // Source performance guards (BUG-107)
        if !gwSrc.contains("AXUIElementCopyMultipleAttributeValues") {
          return "BUG-107 regression: AXWindowGateway.swift missing batched AXUIElementCopyMultipleAttributeValues!"
        }
        if perimSrc.contains("childWindowWatchTask") {
          return "BUG-107 regression: legacy polling childWindowWatchTask re-introduced in PerimeterStageController.swift!"
        }
        if perimSrc.contains(".blur(radius: 14)") || !perimSrc.contains("RadialGradient(") {
          return "BUG-107 regression: PerimeterStageController.swift must use GPU-native RadialGradient with zero .blur(radius: 14)!"
        }
        if stageViewsSrc.contains("repeatCount = .infinity") || themeSrc.contains("repeatCount = .infinity") {
          return "BUG-107 regression: infinite repeatCount = .infinity animation re-introduced!"
        }
        return nil
      }
    )

    // 2. StorageService non-blocking Todo CRUD FIFO visibility + SQLite reload durability PBT (24 temp DB runs)
    let todoSeeds: [[TodoOp]] = [
      [.upsert(1, "Ship Round 4"), .toggle(1), .toggle(1), .upsert(2, "Verify WCAG"), .delete(1)],
      [.upsert(1, "A"), .upsert(2, "B"), .upsert(1, "A-updated"), .toggle(2), .delete(99)],
    ]

    PBT.forAll(
      "PROP-BUG-107-todo",
      "StorageService non-blocking upsertTodo/toggleTodo/deleteTodo preserves immediate FIFO visibility & survives SQLite close/reload",
      iterations: 22,
      adversarialSeeds: todoSeeds,
      generate: { rng in
        rng.actionSequence(length: 4...18) { r in
          let id = r.nextInt(in: 1...6)
          switch r.nextInt(in: 0...4) {
          case 0, 1: return .upsert(id, "Task-\(id)-\(r.nextInt(in: 0...999))")
          case 2, 3: return .toggle(id)
          default: return .delete(id)
          }
        }
      },
      shrink: { seq in PBTShrink.array(seq) },
      property: { ops in
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("macstage-pbt-107-todo-\(UUID().uuidString)", isDirectory: true)
        let dbPath = dir.appendingPathComponent("test.db").path
        defer { try? fm.removeItem(at: dir) }

        let storage = StorageService(dbPath: dbPath)
        _ = storage.loadTodos() // ensure schema initialized on serial queue before testing async CRUD

        var oracle: [String: TodoTask] = [:]
        var lastReturn: [TodoTask] = []
        // Use strictly monotonic base timestamps below current epoch so toggleTodo's Date() is strictly distinct
        var fakeMs: Double = 1_600_000_000_000.0

        for (stepIdx, op) in ops.enumerated() {
          fakeMs += 1000.0
          switch op {
          case .upsert(let rawId, let title):
            let id = "td-\(rawId)"
            let task = TodoTask(
              id: id, title: title, projectDir: "/tmp/proj",
              assigneeId: "agent-claude", assigneeName: "Claude",
              status: "queued", createdAt: "10:00", updatedAt: fakeMs
            )
            lastReturn = storage.upsertTodo(task)
            oracle[id] = task
          case .toggle(let rawId):
            let id = "td-\(rawId)"
            lastReturn = storage.toggleTodo(id: id)
            if let existing = oracle[id] {
              guard let updated = lastReturn.first(where: { $0.id == id }) else {
                storage.close()
                return "step \(stepIdx): toggleTodo dropped existing id \(id)"
              }
              let expectedStatus = existing.status == "done" ? "queued" : "done"
              if updated.status != expectedStatus {
                storage.close()
                return "step \(stepIdx): toggleTodo status=\(updated.status) != expected \(expectedStatus)"
              }
              oracle[id] = updated
            }
          case .delete(let rawId):
            let id = "td-\(rawId)"
            lastReturn = storage.deleteTodo(id: id)
            oracle.removeValue(forKey: id)
          }

          // Immediate non-blocking FIFO visibility check
          let gotById = Dictionary(uniqueKeysWithValues: lastReturn.map { ($0.id, $0) })
          if gotById.count != lastReturn.count || gotById != oracle {
            storage.close()
            return "step \(stepIdx): immediate todo cache mismatch after \(op)"
          }
          // Sorted descending by updatedAt
          for (a, b) in zip(lastReturn, lastReturn.dropFirst()) {
            if a.updatedAt < b.updatedAt {
              storage.close()
              return "step \(stepIdx): immediate todo list not sorted DESC by updatedAt"
            }
          }
        }

        storage.flush()
        storage.close()

        // Reopen from disk and verify exact SQLite persistence!
        let reloadedStorage = StorageService(dbPath: dbPath)
        defer { reloadedStorage.close() }
        let reloaded = reloadedStorage.loadTodos()
        let reloadedById = Dictionary(uniqueKeysWithValues: reloaded.map { ($0.id, $0) })
        if reloaded.count != oracle.count || reloadedById != oracle {
          return "SQLite reload mismatch: persisted \(reloaded.count) rows vs expected \(oracle.count)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-108 (Bounded BUG-101 Replacement Termination & Multi-Column Self-Heal)

  private struct SelfHealCase: CustomStringConvertible {
    let attempts: Int
    let liveW: CGFloat
    let liveH: CGFloat
    let cachedAR: CGFloat
    let cols: Int
    let slotW: CGFloat
    let slotH: CGFloat
    let multiColMode: Int // 0=shrunk login inside col 1, 1=escaped across gutter into col 0, 2=properly fitted
    var description: String {
      "att=\(attempts) live=\(Int(liveW))x\(Int(liveH)) ar=\(String(format: "%.2f", cachedAR)) cols=\(cols) slot=\(Int(slotW))x\(Int(slotH)) mode=\(multiColMode)"
    }
  }

  private static func propBug108_BoundedReplacementTerminationAndMultiColumnSelfHeal() {
    let perimSrc = readRepoFile("macos-app/Sources/PerimeterStageController.swift")
    let deactivateSlice: String = {
      guard let start = perimSrc.range(of: "func deactivateIfNeeded("),
            let end = perimSrc.range(of: "func shutdown(", range: start.upperBound..<perimSrc.endIndex) else {
        return ""
      }
      return String(perimSrc[start.lowerBound..<end.lowerBound])
    }()

    let seeds: [SelfHealCase] = [
      SelfHealCase(attempts: 0, liveW: 820, liveH: 580, cachedAR: 0.71, cols: 2, slotW: 1440, slotH: 812, multiColMode: 0),
      SelfHealCase(attempts: 1, liveW: 1200, liveH: 600, cachedAR: 1.0, cols: 3, slotW: 1920, slotH: 962, multiColMode: 1),
      SelfHealCase(attempts: 2, liveW: 230, liveH: 408, cachedAR: 230.0 / 408.0, cols: 2, slotW: 1440, slotH: 812, multiColMode: 2),
      SelfHealCase(attempts: 3, liveW: 740, liveH: 786, cachedAR: 1.77, cols: 3, slotW: 2560, slotH: 1352, multiColMode: 0),
      SelfHealCase(attempts: 50, liveW: 160, liveH: 110, cachedAR: 4.0, cols: 2, slotW: 960, slotH: 640, multiColMode: 1),
    ]

    PBT.forAll(
      "PROP-BUG-108",
      "BUG-101 replacement attempts terminate <=2, deactivateIfNeeded clears heal maps, reconciledWithLiveWindowSize heals accessDenied & >15% aspectRatio contradictions & multi-col detectOutOfSlotMainWindow catches per-column shrinks/escapes",
      adversarialSeeds: seeds,
      generate: { rng in
        SelfHealCase(
          attempts: rng.nextInt(in: 0...50),
          liveW: rng.nextCGFloat(in: 160...2400).rounded(),
          liveH: rng.nextCGFloat(in: 110...1600).rounded(),
          cachedAR: rng.nextCGFloat(in: 0.25...4.0),
          cols: rng.choose([2, 3]),
          slotW: rng.nextCGFloat(in: 960...3840).rounded(),
          slotH: rng.nextCGFloat(in: 600...1600).rounded(),
          multiColMode: rng.nextInt(in: 0...2)
        )
      },
      shrink: { c in
        var out: [SelfHealCase] = []
        if c.attempts > 2 {
          out.append(SelfHealCase(attempts: 2, liveW: c.liveW, liveH: c.liveH, cachedAR: c.cachedAR, cols: c.cols, slotW: c.slotW, slotH: c.slotH, multiColMode: c.multiColMode))
        }
        return out
      },
      property: { c in
        // 1. Bounded window replacement termination: canAttemptWindowReplacement(a, maxAttempts: 2) == (a < 2)
        let allowed = PerimeterStageController.canAttemptWindowReplacement(attempts: c.attempts, maxAttempts: 2)
        if allowed != (c.attempts < 2) {
          return "BUG-108 regression: canAttemptWindowReplacement(attempts: \(c.attempts), maxAttempts: 2) == \(allowed), expected \(c.attempts < 2)"
        }
        var iterAttempts = 0
        while PerimeterStageController.canAttemptWindowReplacement(attempts: iterAttempts, maxAttempts: 2) {
          iterAttempts += 1
          if iterAttempts > 10 { return "BUG-108 regression: replacement loop did not terminate!" }
        }
        if iterAttempts != 2 {
          return "BUG-108 regression: replacement loop ran \(iterAttempts) times instead of 2"
        }

        // 2. Source guards inside deactivateIfNeeded(): clear outOfSlotHealCountForSig & replacementAttemptsByKey
        if deactivateSlice.isEmpty
            || !deactivateSlice.contains("outOfSlotHealCountForSig.removeAll()")
            || !deactivateSlice.contains("replacementAttemptsByKey.removeAll()") {
          return "BUG-108 regression: deactivateIfNeeded() missing outOfSlotHealCountForSig.removeAll() or replacementAttemptsByKey.removeAll()"
        }

        // 3. WindowCapabilities.reconciledWithLiveWindowSize heals accessDenied & >15% aspectRatio contradictions while preserving genuine fixed/minW windows
        let liveSize = CGSize(width: c.liveW, height: c.liveH)
        let deniedCaps = WindowCapabilities(
          resizableW: false, resizableH: false,
          minW: c.liveW, minH: c.liveH, maxW: c.liveW, maxH: c.liveH,
          fixedW: c.liveW, fixedH: c.liveH, converged: true, observationCount: 1, accessDenied: true
        )
        let healedDenied = deniedCaps.reconciledWithLiveWindowSize(liveSize)
        if healedDenied.accessDenied || healedDenied != WindowCapabilities() {
          return "BUG-108 regression: accessDenied==true did NOT heal to fresh WindowCapabilities() for live \(liveSize)"
        }

        let arCaps = WindowCapabilities(resizableW: true, resizableH: true, aspectRatio: c.cachedAR, converged: true, observationCount: 2)
        let liveAR = c.liveW / c.liveH
        let arDelta = abs(liveAR - c.cachedAR) / max(c.cachedAR, 0.05)
        let recAR = arCaps.reconciledWithLiveWindowSize(liveSize)
        if arDelta > 0.15 + 1e-9 {
          if recAR != WindowCapabilities() {
            return "BUG-108 regression: >15% aspectRatio contradiction (cached=\(c.cachedAR), live=\(liveAR)) was NOT healed!"
          }
        } else if arDelta < 0.15 - 1e-9 {
          if recAR.aspectRatio != c.cachedAR {
            return "BUG-108 regression: valid aspectRatio \(c.cachedAR) (delta=\(arDelta) <= 0.15) was falsely invalidated!"
          }
        }

        // Preserve genuine Calculator 230x408 fixed & System Settings 740 minW
        let calc = WindowCapabilities(resizableW: false, resizableH: false, minW: 230, minH: 408, maxW: 230, maxH: 408, fixedW: 230, fixedH: 408, converged: true, observationCount: 2)
        if calc.reconciledWithLiveWindowSize(CGSize(width: 230, height: 408)) != calc {
          return "BUG-108 regression: genuine fixed 230x408 Calculator capability falsely reset!"
        }
        let settings = WindowCapabilities(resizableW: true, resizableH: true, minW: 740, converged: true, observationCount: 2)
        if settings.reconciledWithLiveWindowSize(CGSize(width: 740, height: 786)) != settings {
          return "BUG-108 regression: genuine minW=740 System Settings capability falsely reset!"
        }
        // Sub-manageable / NaN live sizes never clobber valid capabilities
        if calc.reconciledWithLiveWindowSize(CGSize(width: 100, height: 80)) != calc
            || calc.reconciledWithLiveWindowSize(CGSize(width: CGFloat.nan, height: 400)) != calc {
          return "BUG-108 regression: sub-manageable or NaN live size reset cached capabilities!"
        }

        // 4. Multi-column (2/3-col) detectOutOfSlotMainWindow(..., columnSlotRects:) catches col-1 login/shrunk & cross-gutter windows inside union stageSlotQuartz!
        let stageSlotQ = CGRect(x: 0, y: 44, width: c.slotW, height: c.slotH)
        let colRects = StageLayout.ribbonColumns(in: stageSlotQ, count: c.cols)
        guard colRects.count == c.cols else {
          return "ribbonColumns failed for cols=\(c.cols) slotW=\(c.slotW)"
        }
        var colSlotMap: [pid_t: CGRect] = [:]
        var cgWindows: [(wid: Int, pid: pid_t, rect: CGRect)] = []
        var tiledIds: Set<Int> = []
        for idx in 0..<c.cols {
          let pid = pid_t(4000 + idx)
          let wid = 9000 + idx
          let col = colRects[idx]
          colSlotMap[pid] = col
          tiledIds.insert(wid)
          let rect: CGRect
          if idx == 1 && c.multiColMode == 0 {
            // Shrunk login/splash window sitting inside column 1 (and strictly inside union stageSlotQ!)
            let sw = max(160, floor(col.width * 0.40))
            let sh = max(120, floor(col.height * 0.38))
            rect = CGRect(x: col.minX + floor((col.width - sw) * 0.5), y: col.minY + floor((col.height - sh) * 0.5), width: sw, height: sh)
          } else if idx == 1 && c.multiColMode == 1 {
            // Escaped horizontally left across the 6pt gutter into col 0 while remaining strictly inside union stageSlotQ!
            let shift = min(col.minX - stageSlotQ.minX, max(24, floor(col.width * 0.25)))
            rect = CGRect(x: col.minX - shift, y: col.minY, width: col.width, height: col.height)
          } else {
            rect = col
          }
          cgWindows.append((wid: wid, pid: pid, rect: rect))
        }

        let unionOnly = PerimeterStageController.detectOutOfSlotMainWindow(
          cgWindows: cgWindows, tiledWindowIds: tiledIds, stageSlotQuartz: stageSlotQ
        )
        let perCol = PerimeterStageController.detectOutOfSlotMainWindow(
          cgWindows: cgWindows, tiledWindowIds: tiledIds, stageSlotQuartz: stageSlotQ, columnSlotRects: colSlotMap
        )

        if c.multiColMode == 0 || c.multiColMode == 1 {
          // Union check alone misses it because the window is strictly inside stageSlotQ; per-column check MUST catch col 1!
          if unionOnly != nil {
            return "test setup anomaly: expected window inside union stageSlotQ, got unionOnly=\(String(describing: unionOnly))"
          }
          guard let hit = perCol, hit.wid == 9001 && hit.pid == 4001 else {
            return "BUG-108 regression: multi-col detectOutOfSlotMainWindow missed col-1 anomaly (mode=\(c.multiColMode), got \(String(describing: perCol)))"
          }
        } else {
          if perCol != nil {
            return "BUG-108 regression: false out-of-slot trigger on properly fitted \(c.cols)-col windows: \(String(describing: perCol))"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-109 (Bottom-Rail Destructive Quit App Safety)

  private struct QuitSafetyCase: CustomStringConvertible {
    let pid: pid_t
    let ownPid: pid_t
    let borrowedCount: Int
    let targetIndex: Int
    var description: String { "pid=\(pid) ownPid=\(ownPid) borrowed=\(borrowedCount) target=\(targetIndex)" }
  }

  @MainActor
  private static func propBug109_BottomRailDestructiveQuitAppSafety() {
    let stageViewsSrc = readRepoFile("macos-app/Sources/StageViews.swift")
    let stageStoreSrc = readRepoFile("macos-app/Sources/MissionStore+Stage.swift")
    let realOwnPid = ProcessInfo.processInfo.processIdentifier

    let seeds: [QuitSafetyCase] = [
      QuitSafetyCase(pid: 0, ownPid: 1234, borrowedCount: 3, targetIndex: 0),
      QuitSafetyCase(pid: -1, ownPid: 1234, borrowedCount: 3, targetIndex: 1),
      QuitSafetyCase(pid: -1000, ownPid: 1234, borrowedCount: 2, targetIndex: 0),
      QuitSafetyCase(pid: 1234, ownPid: 1234, borrowedCount: 4, targetIndex: 2),
      QuitSafetyCase(pid: realOwnPid, ownPid: realOwnPid, borrowedCount: 5, targetIndex: 4),
      QuitSafetyCase(pid: 5678, ownPid: 1234, borrowedCount: 6, targetIndex: 3),
    ]

    let engine = WindowTilingEngine()

    PBT.forAll(
      "PROP-BUG-109",
      "MissionStore.canSafelyQuit blocks pid<=0 & ownPid, BorrowJournalStateMachine.popJournal drops strictly target without disturbing siblings & bottom-rail contextMenu wires destructive Quit App",
      adversarialSeeds: seeds,
      generate: { rng in
        let own = pid_t(rng.nextInt(in: 1...100_000))
        let pid: pid_t
        switch rng.nextInt(in: 0...4) {
        case 0: pid = own // self-quit attempt
        case 1: pid = pid_t(rng.nextInt(in: -1000...0)) // invalid/non-positive PID
        default: pid = pid_t(rng.nextInt(in: -1000...100_000))
        }
        let n = rng.nextInt(in: 2...12)
        return QuitSafetyCase(pid: pid, ownPid: own, borrowedCount: n, targetIndex: rng.nextInt(in: 0...(n - 1)))
      },
      shrink: { c in
        var out: [QuitSafetyCase] = []
        if c.borrowedCount > 2 {
          let nb = c.borrowedCount - 1
          out.append(QuitSafetyCase(pid: c.pid, ownPid: c.ownPid, borrowedCount: nb, targetIndex: min(c.targetIndex, nb - 1)))
        }
        return out
      },
      property: { c in
        // 1. Exact canSafelyQuit guard across random PIDs & ownPid (plus real current PID)
        let got = MissionStore.canSafelyQuit(pid: c.pid, ownPid: c.ownPid)
        let expected = (c.pid > 0 && c.pid != c.ownPid)
        if got != expected {
          return "BUG-109 regression: canSafelyQuit(pid: \(c.pid), ownPid: \(c.ownPid)) == \(got), expected \(expected)"
        }
        if MissionStore.canSafelyQuit(pid: realOwnPid) || MissionStore.canSafelyQuit(pid: 0) || MissionStore.canSafelyQuit(pid: -1) {
          return "BUG-109 regression: default ownPid guard allowed quitting self or pid<=0!"
        }

        // 2. BorrowJournalStateMachine.popJournal drops strictly target without disturbing sibling entries
        var sm = BorrowJournalStateMachine()
        var originals: [String: BorrowJournalEntry] = [:]
        for i in 0..<c.borrowedCount {
          let eid = "ent-\(i)"
          let entry = BorrowJournalEntry(
            entityId: eid, pid: 7000 + i, bundleId: "com.example.app\(i)", windowTitle: "Win \(i)",
            x: Double(i * 120), y: 80, width: 800, height: 600, windowId: 8000 + i
          )
          sm.recordBorrow(entry)
          originals[eid] = entry
        }
        let targetId = "ent-\(c.targetIndex)"
        let epochBefore = sm.journalEpoch
        let popped = sm.popJournal(entityId: targetId)
        if popped != originals[targetId] {
          return "BUG-109 regression: popJournal(\(targetId)) returned \(String(describing: popped)), expected \(String(describing: originals[targetId]))"
        }
        if sm.activeJournals[targetId] != nil {
          return "BUG-109 regression: popped target \(targetId) still present in activeJournals!"
        }
        if sm.journalEpoch == epochBefore {
          return "BUG-109 regression: popJournal did not advance journalEpoch"
        }
        if sm.activeJournals.count != c.borrowedCount - 1 {
          return "BUG-109 regression: expected \(c.borrowedCount - 1) sibling journals, got \(sm.activeJournals.count)"
        }
        for (eid, orig) in originals where eid != targetId {
          if sm.activeJournals[eid] != orig {
            return "BUG-109 regression: sibling journal \(eid) disturbed after popping \(targetId)!"
          }
        }
        // Idempotent second pop returns nil without advancing epoch or altering siblings
        let epochAfterFirst = sm.journalEpoch
        if sm.popJournal(entityId: targetId) != nil || sm.journalEpoch != epochAfterFirst {
          return "BUG-109 regression: repeated popJournal(\(targetId)) was not an idempotent no-op!"
        }

        // Unknown entity on live WindowTilingEngine.releaseBorrowedWindowForQuit is a safe no-op returning false
        if engine.releaseBorrowedWindowForQuit(entityId: "nonexistent-\(c.targetIndex)", pid: 0) {
          return "releaseBorrowedWindowForQuit unexpectedly returned true for nonexistent entity"
        }

        // 3. Source guards: bottom-rail right-click uses exact-target native menu + destructive quit confirmation -> store.quitEntityApp(
        if !stageViewsSrc.contains("Button(role: .destructive)")
            || !stageViewsSrc.contains("RibbonRightClickMenuOverlay")
            || !stageViewsSrc.contains("quitConfirmPopover")
            || !stageViewsSrc.contains("store.quitEntityApp(") {
          return "BUG-109 regression: StageViews.swift bottom-rail right-click missing RibbonRightClickMenuOverlay / quitConfirmPopover / Button(role: .destructive) / store.quitEntityApp("
        }
        if !stageStoreSrc.contains("func quitEntityApp(")
            || !stageStoreSrc.contains("canSafelyQuit(pid:")
            || !stageStoreSrc.contains("resolveQuitTarget(")
            || !stageStoreSrc.contains("releaseBorrowedWindowForQuit(") {
          return "BUG-109 regression: MissionStore+Stage.swift quitEntityApp missing canSafelyQuit / resolveQuitTarget / releaseBorrowedWindowForQuit"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-110 (Spatial <-> Stage Shell Frame & Top/Bottom Chrome Invariance)

  private struct ShellInvarianceCase: CustomStringConvertible {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let showQuota: Bool
    let showMarquee: Bool
    let isOneCol: Bool
    let hasMultiDisplay: Bool
    var description: String {
      "rect=(\(Int(x)),\(Int(y)),\(Int(width))x\(Int(height))) q=\(showQuota) m=\(showMarquee) 1col=\(isOneCol) md=\(hasMultiDisplay)"
    }
  }

  private static func propBug110_SpatialStageShellFrameAndChromeInvariance() {
    let appSrc = readRepoFile("macos-app/Sources/MacStageApp.swift")
    let perimSrc = readRepoFile("macos-app/Sources/PerimeterStageController.swift")
    let stageViewsSrc = readRepoFile("macos-app/Sources/StageViews.swift")
    let headerSrc = readRepoFile("macos-app/Sources/AmbientHeaderView.swift")
    let winChromeSrc = readRepoFile("windows-app/src/ui/chrome.rs")

    let seeds: [ShellInvarianceCase] = [
      // Exact live dual-monitor regression witness: primary 1440x870 vs secondary 1920x1050 at x=1440, y=-180
      ShellInvarianceCase(x: 1440, y: -180, width: 1920, height: 1050, showQuota: true, showMarquee: true, isOneCol: false, hasMultiDisplay: true),
      ShellInvarianceCase(x: 0, y: 0, width: 1440, height: 870, showQuota: true, showMarquee: true, isOneCol: true, hasMultiDisplay: false),
      ShellInvarianceCase(x: -2560, y: 0, width: 2560, height: 1410, showQuota: false, showMarquee: false, isOneCol: false, hasMultiDisplay: true),
      ShellInvarianceCase(x: 0, y: 25, width: 660, height: 440, showQuota: true, showMarquee: false, isOneCol: true, hasMultiDisplay: false),
      ShellInvarianceCase(x: 0, y: 0, width: 5120, height: 2850, showQuota: true, showMarquee: true, isOneCol: false, hasMultiDisplay: true),
    ]

    PBT.forAll(
      "PROP-BUG-110",
      "Spatial <-> Stage(1/2/3) preserves identical shell frame (visibleFrame), exact 44pt top/bottom chrome coordinates, identical leftInfoWidth & zero bar fade-blink across macOS & Windows",
      adversarialSeeds: seeds,
      generate: { rng in
        ShellInvarianceCase(
          x: rng.nextDouble(in: -3840...3840).rounded(),
          y: rng.nextDouble(in: -2160...2160).rounded(),
          width: rng.nextDouble(in: 660...5120).rounded(),
          height: rng.nextDouble(in: 440...2880).rounded(),
          showQuota: rng.nextBool(),
          showMarquee: rng.nextBool(),
          isOneCol: rng.nextBool(),
          hasMultiDisplay: rng.nextBool()
        )
      },
      shrink: { c in
        var out: [ShellInvarianceCase] = []
        if c.width > 660 { out.append(ShellInvarianceCase(x: c.x, y: c.y, width: max(660, (c.width / 2).rounded()), height: c.height, showQuota: c.showQuota, showMarquee: c.showMarquee, isOneCol: c.isOneCol, hasMultiDisplay: c.hasMultiDisplay)) }
        if c.height > 440 { out.append(ShellInvarianceCase(x: c.x, y: c.y, width: c.width, height: max(440, (c.height / 2).rounded()), showQuota: c.showQuota, showMarquee: c.showMarquee, isOneCol: c.isOneCol, hasMultiDisplay: c.hasMultiDisplay)) }
        return out
      },
      property: { c in
        // 1. Unified shell frame matches Stage outer bounds identically (0pt drift in X, Y, W, H)
        let vis = CGRect(x: c.x, y: c.y, width: c.width, height: c.height)
        let shell = StageLayout.unifiedShellFrame(for: vis)
        let stageLayout = StageLayout.compute(visible: vis, hasRightDrawer: c.isOneCol)
        if shell != vis {
          return "BUG-110 regression: unifiedShellFrame(\(vis)) == \(shell) != \(vis)"
        }
        // Spatial top & bottom 44pt bars derived from shell must match Stage topBar & ribbonScrollBar bit-for-bit
        let spatialTop = CGRect(x: shell.minX, y: shell.maxY - StageLayout.singleRowTopBarHeight, width: shell.width, height: StageLayout.singleRowTopBarHeight)
        let spatialBot = CGRect(x: shell.minX, y: shell.minY, width: shell.width, height: StageLayout.ribbonScrollBarHeight)
        if spatialTop != stageLayout.topBar {
          return "BUG-110 regression: Spatial topBar \(spatialTop) != Stage topBar \(stageLayout.topBar)"
        }
        if spatialBot != stageLayout.ribbonScrollBar {
          return "BUG-110 regression: Spatial bottomBar \(spatialBot) != Stage ribbonScrollBar \(stageLayout.ribbonScrollBar)"
        }
        // Non-finite or non-positive visible rects degrade safely to .zero
        if StageLayout.unifiedShellFrame(for: CGRect(x: CGFloat.nan, y: 0, width: 1000, height: 800)) != .zero
            || StageLayout.unifiedShellFrame(for: CGRect(x: 0, y: 0, width: 0, height: 800)) != .zero {
          return "BUG-110 regression: unifiedShellFrame failed to sanitize invalid rect"
        }

        // 2. TopBarPartition leftInfoWidth is invariant across Spatial <-> Stage (0pt horizontal shift)
        let pStage = StageViewMath.topBarPartition(totalWidth: c.width, isStage: true, isOneCol: c.isOneCol, showQuota: c.showQuota, showMarquee: c.showMarquee, hasMultiDisplay: c.hasMultiDisplay)
        let pSpatial = StageViewMath.topBarPartition(totalWidth: c.width, isStage: false, isOneCol: c.isOneCol, showQuota: c.showQuota, showMarquee: c.showMarquee, hasMultiDisplay: c.hasMultiDisplay)
        if pStage.leftInfoWidth != pSpatial.leftInfoWidth || pStage.padX != pSpatial.padX {
          return "BUG-110 regression: leftInfoWidth/padX shifted between Stage (\(pStage.leftInfoWidth), \(pStage.padX)) and Spatial (\(pSpatial.leftInfoWidth), \(pSpatial.padX))"
        }

        // 3. Source guards: shell-frame sync on macOS & zero fade-blink on topBar/ribbonBar + Windows always-visible top+bottom bars
        if !appSrc.contains("static func syncMainWindowToVisibleFrame(")
            || !appSrc.contains("AppDelegate.syncMainWindowToVisibleFrame(win)")
            || !appSrc.contains("StageBarDynamicBackdropView(theme: store.theme, edge: .top)") {
          return "BUG-110 regression: MacStageApp.swift missing syncMainWindowToVisibleFrame or top-bar backdrop parity"
        }
        if !perimSrc.contains("let shellFrame = StageLayout.unifiedShellFrame(for: visible)")
            || !perimSrc.contains("mainWin.setFrame(shellFrame, display: true, animate: false)")
            || perimSrc.contains("for role: StagePanelKind in [.topBar, .rightDrawer, .ribbonBar] { animateIn(")
            || perimSrc.contains("[panels[.topBar], panels[.rightDrawer], panels[.ribbonBar], backdropWindow]") {
          return "BUG-110 regression: PerimeterStageController.swift missing shellFrame sync or still fades topBar/ribbonBar on mode switch"
        }
        if stageViewsSrc.contains("stageBarsDynamicBackground && !isSpatial") {
          return "BUG-110 regression: StageViews.swift bottom bar background diverges in Spatial mode"
        }
        if !headerSrc.contains("let tlSlotW = max(0, 68 - CGFloat(part.padX))") {
          return "BUG-110 regression: AmbientHeaderView.swift missing unified traffic-light slot width across Stage/Spatial"
        }
        if !winChromeSrc.contains("pub const fn top_bar_visible_in_mode(")
            || winChromeSrc.contains("[self.backdrop_hwnd, self.top_bar_hwnd, self.shelf_hwnd]") {
          return "BUG-110 regression: windows-app/src/ui/chrome.rs still hides top_bar_hwnd in Spatial mode"
        }
        return nil
      }
    )
  }
}
