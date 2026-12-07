import ApplicationServices
import Cocoa

/// 全项目唯一一份 AX（辅助功能 API）窗口读写封装。
///
/// - 全部是无状态的静态函数，可在任意线程调用（WindowTilingEngine 在后台 axTilerQueue 上同步调用）。
/// - 坐标为 Quartz 坐标（原点在主屏左上角、y 向下），与 AppKit 坐标的换算见 docs/decisions/0005。
/// - 调用前需要辅助功能授权（`AXIsProcessTrusted()`），否则读取返回 nil、写入静默失败。
enum AXWindowGateway {
  /// 为 AXUIElement 设置单次 Mach IPC 超时（默认 1.0s，防止无响应 App 拖死默认 6s×N 超时）。
  static func applyTimeout(_ elem: AXUIElement, seconds: Float = 1.0) {
    _ = AXUIElementSetMessagingTimeout(elem, seconds)
  }

  /// 找到 pid 对应 App 的「真实」主窗口：过滤掉尺寸过小的辅助窗口，以及屏幕共享时系统注入的指示器窗口；
  /// 有标题时优先精确匹配标题。
  static func findWindow(pid: pid_t, windowTitle: String) -> AXUIElement? {
    let appElem = AXUIElementCreateApplication(pid)
    applyTimeout(appElem, seconds: 1.0)
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &val) == .success,
          let wins = val as? [AXUIElement], !wins.isEmpty else {
      return nil
    }
    let realWins = wins.filter { win in
      // 排除 Finder 跨多屏桌面窗口（AXDesktop / 不可移动缩放）
      if string(of: win, attribute: kAXSubroleAttribute as CFString) == "AXDesktop" { return false }
      guard let sz = size(of: win),
            sz.width >= StageLayout.minManageableWindowWidth,
            sz.height >= StageLayout.minManageableWindowHeight else { return false }
      let t = title(of: win) ?? ""
      if t == "Window" && hasSharingIndicatorChild(win) { return false }
      return true
    }
    if !windowTitle.isEmpty,
       let exact = realWins.first(where: { title(of: $0) == windowTitle }) {
      return exact
    }
    return realWins.first
  }

  /// 屏幕共享期间 macOS 会给 App 注入一个标题为 "Window"、只含共享按钮的小窗口，需要排除。
  private static func hasSharingIndicatorChild(_ win: AXUIElement) -> Bool {
    var chRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(win, kAXChildrenAttribute as CFString, &chRef) == .success,
          let kids = chRef as? [AXUIElement], kids.count <= 2 else {
      return false
    }
    return kids.contains { title(of: $0) == "WindowSharingSessionButton" }
  }

  /// 诊断用：直接读 kAXWindowsAttribute 的错误码与窗口数（findWindow 返回 nil 时定位是权限、超时还是被过滤）。
  static func windowsDiagnostic(pid: pid_t) -> String {
    var val: CFTypeRef?
    let appElem = AXUIElementCreateApplication(pid)
    applyTimeout(appElem, seconds: 0.8)
    let err = AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &val)
    return "ax=\(err.rawValue) n=\((val as? [AXUIElement])?.count ?? -1)"
  }

  static func title(of win: AXUIElement) -> String? {
    string(of: win, attribute: kAXTitleAttribute as CFString)
  }

  static func string(of elem: AXUIElement, attribute: CFString) -> String? {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(elem, attribute, &val) == .success else { return nil }
    return val as? String
  }

  static func isSizeSettable(of win: AXUIElement) -> Bool {
    var settable: DarwinBoolean = false
    guard AXUIElementIsAttributeSettable(win, kAXSizeAttribute as CFString, &settable) == .success else {
      return false
    }
    return settable.boolValue
  }

  private static let chromiumExactBundleIds: Set<String> = [
    "com.google.chrome",
    "com.google.antigravity",
    "com.anthropic.claudefordesktop",
    "com.microsoft.vscode",
    "com.microsoft.vscodeinsiders",
    "com.vscodium",
    "company.thebrowser.browser",
    "com.brave.browser",
    "com.microsoft.edgemac",
    "com.openai.atlas",
  ]

  private static let chromiumSubstrings: [String] = [
    "chrome", "chromium", "antigravity", "claude", "cursor",
    "electron", "vscode", "trae", "opencode", "zcode",
  ]

  /// 仅对 Chromium/Electron 进程开启 AXManualAccessibility / 临时 AXEnhancedUserInterface；
  /// 微信（Qt6）等自绘/原生 App 不支持该属性，且 Qt6 一旦被写入 AXEnhancedUserInterface=true
  /// 会在进程内永久激活 QAccessible（重启前不撤销），可能干扰看图/视频子窗弹出。
  static func supportsChromiumAXFlags(pid: pid_t, bundleId: String? = nil) -> Bool {
    let bid = (bundleId?.isEmpty == false ? bundleId : NSRunningApplication(processIdentifier: pid)?.bundleIdentifier) ?? ""
    let lower = bid.lowercased()
    guard !lower.isEmpty else { return false }
    if lower.contains("wechat") || lower.contains("tencent") { return false }
    if chromiumExactBundleIds.contains(lower) { return true }
    return chromiumSubstrings.contains { lower.contains($0) }
  }

  /// Rectangle / AeroSpace 经典规避：AXEnhancedUserInterface == true 时，macOS / Electron
  /// 会把 AXPosition/AXSize 拖慢、变成动画、静默丢弃或弹回原位。执行改 frame 前临时关闭，结束后恢复。
  @discardableResult
  static func withEnhancedUIDisabled<T>(pid: pid_t, _ body: () -> T) -> T {
    let appElem = AXUIElementCreateApplication(pid)
    applyTimeout(appElem, seconds: 1.0)
    let attr = "AXEnhancedUserInterface" as CFString
    let wasEnabled = bool(of: appElem, attribute: attr) == true
    if wasEnabled {
      _ = AXUIElementSetAttributeValue(appElem, attr, kCFBooleanFalse)
    }
    defer {
      if wasEnabled {
        _ = AXUIElementSetAttributeValue(appElem, attr, kCFBooleanTrue)
      }
    }
    return body()
  }

  /// 仅在一次性需要遍历深层 Chromium/Electron AX 树（如定位发送框）时临时开启，用完立即恢复，不污染目标 App。
  @discardableResult
  static func withEnhancedUIEnabled<T>(pid: pid_t, bundleId: String? = nil, _ body: () -> T) -> T {
    guard supportsChromiumAXFlags(pid: pid, bundleId: bundleId) else {
      return body()
    }
    let appElem = AXUIElementCreateApplication(pid)
    applyTimeout(appElem, seconds: 1.0)
    let attr = "AXEnhancedUserInterface" as CFString
    let wasEnabled = bool(of: appElem, attribute: attr) == true
    if !wasEnabled {
      _ = AXUIElementSetAttributeValue(appElem, attr, kCFBooleanTrue)
    }
    defer {
      if !wasEnabled {
        _ = AXUIElementSetAttributeValue(appElem, attr, kCFBooleanFalse)
      }
    }
    return body()
  }

  struct FrameApplyResult {
    let sizeBefore: CGSize?
    let actualPos: CGPoint?
    let actualSize: CGSize?
    let sizeSettable: Bool
    let posErr: AXError
    let sizeErr: AXError
  }

  /// macOS 跨屏/异步 AX 窗口几何收敛（Quartz 坐标）：
  /// - 缩小：先 setSize 再 setPosition（避免移到小屏时先被边缘推偏）；
  /// - 放大或跨屏：先 setPosition 再 setSize（避免被旧屏最大可见区 clamp）；
  /// - 若第一次写入后仍偏离目标 > 6pt，短暂等待后补写一次 setSize + setPosition。
  static func applyFrame(
    of win: AXUIElement,
    pid: pid_t,
    position targetPos: CGPoint,
    size targetSize: CGSize,
    retryDelayMicros: useconds_t = 35_000,
    timeoutSeconds: Float = 1.2
  ) -> FrameApplyResult {
    applyTimeout(win, seconds: timeoutSeconds)
    return withEnhancedUIDisabled(pid: pid) {
      let curPos = position(of: win)
      let curSize = size(of: win)
      let settable = isSizeSettable(of: win)
      let shrinking = curSize.map { targetSize.width < $0.width - 4 || targetSize.height < $0.height - 4 } ?? false
      let crossDisplay: Bool = {
        guard let curPos, let curSize else { return false }
        let curMidX = curPos.x + curSize.width * 0.5
        let dstMidX = targetPos.x + targetSize.width * 0.5
        return abs(curMidX - dstMidX) > 700
      }()

      var posErr: AXError = .success
      var sizeErr: AXError = .success

      let needPos = curPos.map { hypot($0.x - targetPos.x, $0.y - targetPos.y) > 3 } ?? true
      let needSize = settable && (curSize.map { max(abs($0.width - targetSize.width), abs($0.height - targetSize.height)) > 3 } ?? true)

      if shrinking && !crossDisplay {
        if needSize { sizeErr = setSize(of: win, to: targetSize) }
        if needPos { posErr = setPosition(of: win, to: targetPos) }
      } else {
        if needPos { posErr = setPosition(of: win, to: targetPos) }
        if needSize { sizeErr = setSize(of: win, to: targetSize) }
      }

      var afterPos = position(of: win)
      var afterSize = size(of: win)

      let posOff = afterPos.map { hypot($0.x - targetPos.x, $0.y - targetPos.y) > 6 } ?? false
      let sizeOff = settable && (afterSize.map { max(abs($0.width - targetSize.width), abs($0.height - targetSize.height)) > 6 } ?? false)
      if (posOff || sizeOff) && retryDelayMicros > 0 {
        usleep(retryDelayMicros)
        if sizeOff { sizeErr = setSize(of: win, to: targetSize) }
        if posOff || sizeOff { posErr = setPosition(of: win, to: targetPos) }
        afterPos = position(of: win)
        afterSize = size(of: win)
      }

      return FrameApplyResult(
        sizeBefore: curSize,
        actualPos: afterPos,
        actualSize: afterSize,
        sizeSettable: settable,
        posErr: posErr,
        sizeErr: sizeErr
      )
    }
  }

  static func position(of win: AXUIElement) -> CGPoint? {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &val) == .success,
          let axVal = val,
          CFGetTypeID(axVal) == AXValueGetTypeID() else { return nil }
    var pt = CGPoint.zero
    return AXValueGetValue(unsafeBitCast(axVal, to: AXValue.self), .cgPoint, &pt) ? pt : nil
  }

  static func size(of win: AXUIElement) -> CGSize? {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &val) == .success,
          let axVal = val,
          CFGetTypeID(axVal) == AXValueGetTypeID() else { return nil }
    var sz = CGSize.zero
    return AXValueGetValue(unsafeBitCast(axVal, to: AXValue.self), .cgSize, &sz) ? sz : nil
  }

  static func bool(of elem: AXUIElement, attribute: CFString) -> Bool? {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(elem, attribute, &val) == .success,
          let num = val as? NSNumber else { return nil }
    return num.boolValue
  }

  @discardableResult
  static func setPosition(of win: AXUIElement, to pt: CGPoint) -> AXError {
    var mutablePt = pt
    guard let axVal = AXValueCreate(.cgPoint, &mutablePt) else { return .failure }
    return AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, axVal)
  }

  @discardableResult
  static func setSize(of win: AXUIElement, to size: CGSize) -> AXError {
    var mutableSize = size
    guard let axVal = AXValueCreate(.cgSize, &mutableSize) else { return .failure }
    return AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, axVal)
  }

  static func setBool(_ elem: AXUIElement, attribute: CFString, value: Bool) {
    _ = AXUIElementSetAttributeValue(elem, attribute, value ? kCFBooleanTrue : kCFBooleanFalse)
  }
}
