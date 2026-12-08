import ApplicationServices
import Cocoa

/// 全项目唯一一份 AX 窗口读写封装（Quartz 坐标，见 docs/decisions/0005）。
enum AXWindowGateway {
  enum FrameWriteOrder: Equatable, Sendable { case sizeFirst, positionFirst }

  struct FrameApplyResult {
    let sizeBefore: CGSize?; let actualPos: CGPoint?; let actualSize: CGSize?
    let sizeSettable: Bool; let posErr: AXError; let sizeErr: AXError
  }

  private static let chromiumExactBundleIds: Set<String> = [
    "com.google.chrome", "com.google.antigravity", "com.anthropic.claudefordesktop", "com.microsoft.vscode", "com.microsoft.vscodeinsiders",
    "com.vscodium", "company.thebrowser.browser", "com.brave.browser", "com.microsoft.edgemac", "com.openai.atlas",
  ]
  private static let chromiumSubstrings = ["chrome", "chromium", "antigravity", "claude", "cursor", "electron", "vscode", "trae", "opencode", "zcode"]
  static func applyTimeout(_ elem: AXUIElement, seconds: Float = 1.0) { _ = AXUIElementSetMessagingTimeout(elem, seconds) }
  static func asAXElement(_ ref: CFTypeRef?) -> AXUIElement? {
    guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
    return unsafeBitCast(ref, to: AXUIElement.self)
  }
  static func readFrame(of element: AXUIElement) -> CGRect? {
    guard let pos = position(of: element), let sz = size(of: element) else { return nil }
    return CGRect(origin: pos, size: sz)
  }
  static func frameWriteOrder(shrinking: Bool, crossDisplay: Bool) -> FrameWriteOrder { _ = crossDisplay; return shrinking ? .sizeFirst : .positionFirst }
  static func displayID(containing point: CGPoint) -> UInt32? {
    var did: CGDirectDisplayID = 0, count: UInt32 = 0
    return (CGGetDisplaysWithPoint(point, 1, &did, &count) == .success && count > 0) ? did : nil
  }

  static func findWindow(pid: pid_t, windowTitle: String? = nil, boundsHint: CGRect? = nil) -> AXUIElement? {
    let app = AXUIElementCreateApplication(pid); applyTimeout(app, seconds: 1.0)
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &val) == .success,
          let wins = val as? [AXUIElement], !wins.isEmpty else { return nil }
    let real: [(win: AXUIElement, frame: CGRect)] = wins.compactMap { win in
      guard string(of: win, attribute: kAXSubroleAttribute as CFString) != "AXDesktop",
            let sz = size(of: win), sz.width >= StageLayout.minManageableWindowWidth, sz.height >= StageLayout.minManageableWindowHeight,
            !(title(of: win) == "Window" && hasSharingIndicatorChild(win)) else { return nil }
      return (win, CGRect(origin: boundsHint != nil ? (position(of: win) ?? .zero) : .zero, size: sz))
    }
    let pool = !real.isEmpty ? real : (boundsHint == nil ? [] : wins.compactMap {
      string(of: $0, attribute: kAXSubroleAttribute as CFString) == "AXDesktop" ? nil : ($0, readFrame(of: $0) ?? .zero)
    })
    if let raw = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
       let exact = pool.first(where: { title(of: $0.win) == raw }) { return exact.win }
    if let bh = boundsHint {
      return pool.min {
        abs($0.frame.minX - bh.minX) + abs($0.frame.minY - bh.minY) + abs($0.frame.width - bh.width)
          < abs($1.frame.minX - bh.minX) + abs($1.frame.minY - bh.minY) + abs($1.frame.width - bh.width)
      }?.win
    }
    return pool.first?.win
  }

  static func findMenuItem(root: AXUIElement, maxDepth: Int = 8, predicate: (AXUIElement) -> Bool) -> AXUIElement? {
    func walk(_ el: AXUIElement, depth: Int) -> AXUIElement? {
      guard depth <= maxDepth else { return nil }
      var ref: CFTypeRef?
      guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success, let kids = ref as? [AXUIElement] else { return nil }
      for child in kids { if predicate(child) { return child }; if let hit = walk(child, depth: depth + 1) { return hit } }
      return nil
    }
    return walk(root, depth: 0)
  }

  private static func hasSharingIndicatorChild(_ win: AXUIElement) -> Bool {
    var ref: CFTypeRef?
    guard AXUIElementCopyAttributeValue(win, kAXChildrenAttribute as CFString, &ref) == .success,
          let kids = ref as? [AXUIElement], kids.count <= 2 else { return false }
    return kids.contains { title(of: $0) == "WindowSharingSessionButton" }
  }

  static func windowsDiagnostic(pid: pid_t) -> String {
    var val: CFTypeRef?
    let app = AXUIElementCreateApplication(pid); applyTimeout(app, seconds: 0.8)
    let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &val)
    return "ax=\(err.rawValue) n=\((val as? [AXUIElement])?.count ?? -1)"
  }

  static func title(of win: AXUIElement) -> String? { string(of: win, attribute: kAXTitleAttribute as CFString) }
  static func string(of elem: AXUIElement, attribute: CFString) -> String? {
    var val: CFTypeRef?; return AXUIElementCopyAttributeValue(elem, attribute, &val) == .success ? (val as? String) : nil
  }
  static func isSizeSettable(of win: AXUIElement) -> Bool {
    var ok: DarwinBoolean = false; return AXUIElementIsAttributeSettable(win, kAXSizeAttribute as CFString, &ok) == .success && ok.boolValue
  }

  static func supportsChromiumAXFlags(pid: pid_t, bundleId: String? = nil) -> Bool {
    let lower = ((bundleId?.isEmpty == false ? bundleId : NSRunningApplication(processIdentifier: pid)?.bundleIdentifier) ?? "").lowercased()
    guard !lower.isEmpty, !lower.contains("wechat"), !lower.contains("tencent") else { return false }
    return chromiumExactBundleIds.contains(lower) || chromiumSubstrings.contains { lower.contains($0) }
  }

  @discardableResult static func withEnhancedUIDisabled<T>(pid: pid_t, _ body: () -> T) -> T { withEnhancedUIState(pid: pid, desired: false, body) }
  @discardableResult static func withEnhancedUIEnabled<T>(pid: pid_t, bundleId: String? = nil, _ body: () -> T) -> T {
    supportsChromiumAXFlags(pid: pid, bundleId: bundleId) ? withEnhancedUIState(pid: pid, desired: true, body) : body()
  }

  private static func withEnhancedUIState<T>(pid: pid_t, desired: Bool, _ body: () -> T) -> T {
    let app = AXUIElementCreateApplication(pid); applyTimeout(app, seconds: 1.0)
    let attr = "AXEnhancedUserInterface" as CFString, was = bool(of: app, attribute: attr) == true
    if was != desired { setBool(app, attribute: attr, value: desired) }
    defer { if was != desired { setBool(app, attribute: attr, value: was) } }
    return body()
  }

  static func applyFrame(
    of win: AXUIElement, pid: pid_t, position targetPos: CGPoint, size targetSize: CGSize,
    knownPos: CGPoint? = nil, knownSize: CGSize? = nil,
    retryDelayMicros: useconds_t = 35_000, timeoutSeconds: Float = 1.2
  ) -> FrameApplyResult {
    applyTimeout(win, seconds: timeoutSeconds)
    return withEnhancedUIDisabled(pid: pid) {
      let curPos = knownPos ?? position(of: win), curSize = knownSize ?? size(of: win), settable = isSizeSettable(of: win)
      let needPos = curPos.map { hypot($0.x - targetPos.x, $0.y - targetPos.y) > 3 } ?? true
      let needSize = settable && (curSize.map { max(abs($0.width - targetSize.width), abs($0.height - targetSize.height)) > 3 } ?? true)
      if !needPos && !needSize {
        return FrameApplyResult(sizeBefore: curSize, actualPos: curPos, actualSize: curSize, sizeSettable: settable, posErr: .success, sizeErr: .success)
      }
      let shrinking = curSize.map { targetSize.width < $0.width - 4 || targetSize.height < $0.height - 4 } ?? false
      let crossDisplay: Bool = {
        guard let p = curPos, let s = curSize else { return false }
        let c = CGPoint(x: p.x + s.width * 0.5, y: p.y + s.height * 0.5), d = CGPoint(x: targetPos.x + targetSize.width * 0.5, y: targetPos.y + targetSize.height * 0.5)
        return StageLayout.isCrossDisplayMove(fromDisplayID: displayID(containing: c), toDisplayID: displayID(containing: d), fromCenter: c, toCenter: d)
      }()
      let order = frameWriteOrder(shrinking: shrinking, crossDisplay: crossDisplay)
      var posErr: AXError = .success, sizeErr: AXError = .success
      func write(pos: Bool, sz: Bool) {
        if order == .sizeFirst { if sz { sizeErr = setSize(of: win, to: targetSize) }; if pos { posErr = setPosition(of: win, to: targetPos) } }
        else { if pos { posErr = setPosition(of: win, to: targetPos) }; if sz { sizeErr = setSize(of: win, to: targetSize) } }
      }
      write(pos: needPos, sz: needSize)
      var afterPos = position(of: win), afterSize = size(of: win)
      let posOff = afterPos.map { hypot($0.x - targetPos.x, $0.y - targetPos.y) > 6 } ?? false
      let sizeOff = settable && (afterSize.map { max(abs($0.width - targetSize.width), abs($0.height - targetSize.height)) > 6 } ?? false)
      if (posOff || sizeOff) && retryDelayMicros > 0 {
        usleep(retryDelayMicros); write(pos: posOff || sizeOff, sz: sizeOff)
        afterPos = position(of: win); afterSize = size(of: win)
      }
      return FrameApplyResult(sizeBefore: curSize, actualPos: afterPos, actualSize: afterSize, sizeSettable: settable, posErr: posErr, sizeErr: sizeErr)
    }
  }

  static func position(of win: AXUIElement) -> CGPoint? {
    var pt = CGPoint.zero; return readAXValue(of: win, attr: kAXPositionAttribute as CFString, type: .cgPoint, into: &pt) ? pt : nil
  }
  static func size(of win: AXUIElement) -> CGSize? {
    var sz = CGSize.zero; return readAXValue(of: win, attr: kAXSizeAttribute as CFString, type: .cgSize, into: &sz) ? sz : nil
  }
  private static func readAXValue<T>(of win: AXUIElement, attr: CFString, type: AXValueType, into out: inout T) -> Bool {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(win, attr, &val) == .success, let axVal = val, CFGetTypeID(axVal) == AXValueGetTypeID() else { return false }
    return withUnsafeMutableBytes(of: &out) { AXValueGetValue(unsafeBitCast(axVal, to: AXValue.self), type, $0.baseAddress!) }
  }
  static func bool(of elem: AXUIElement, attribute: CFString) -> Bool? {
    var val: CFTypeRef?; return AXUIElementCopyAttributeValue(elem, attribute, &val) == .success ? (val as? NSNumber)?.boolValue : nil
  }
  @discardableResult static func setPosition(of win: AXUIElement, to pt: CGPoint) -> AXError {
    var v = pt; return AXValueCreate(.cgPoint, &v).map { AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, $0) } ?? .failure
  }
  @discardableResult static func setSize(of win: AXUIElement, to size: CGSize) -> AXError {
    var v = size; return AXValueCreate(.cgSize, &v).map { AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, $0) } ?? .failure
  }
  static func setBool(_ elem: AXUIElement, attribute: CFString, value: Bool) {
    _ = AXUIElementSetAttributeValue(elem, attribute, value ? kCFBooleanTrue : kCFBooleanFalse)
  }
}
