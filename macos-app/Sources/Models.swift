import Cocoa
import Foundation

enum ViewMode: String, Codable, CaseIterable {
  case spatial
  case stage

  var title: String {
    switch self {
    case .spatial: return "空间"
    case .stage: return "舞台"
    }
  }

  /// 兼容旧配置中已持久化的 `"focus"` / `"ribbon"` 模式值。
  static func fromPersisted(_ raw: String) -> (mode: ViewMode, preferredColumns: Int?)? {
    switch raw {
    case "spatial":
      return (.spatial, nil)
    case "focus":
      return (.stage, 1)
    case "ribbon", "stage":
      return (.stage, nil)
    default:
      return nil
    }
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    let raw = try container.decode(String.self)
    if let resolved = Self.fromPersisted(raw) {
      self = resolved.mode
    } else {
      throw DecodingError.dataCorruptedError(
        in: container,
        debugDescription: "Unknown ViewMode: \(raw)"
      )
    }
  }
}

enum ThemeTone: String, Codable, CaseIterable {
  case dusk
  case gallery

  var title: String {
    switch self {
    case .dusk: return "暗夜"
    case .gallery: return "晨光"
    }
  }
}

enum ThemePreference: String, Codable, CaseIterable {
  case system
  case gallery
  case dusk

  var title: String {
    switch self {
    case .system: return "跟随电脑"
    case .gallery: return "白天"
    case .dusk: return "黑夜"
    }
  }

  var icon: String {
    switch self {
    case .system: return "circle.lefthalf.filled"
    case .gallery: return "sun.max.fill"
    case .dusk: return "moon.stars.fill"
    }
  }

  var subtitle: String {
    switch self {
    case .system: return "随 macOS 外观自动切换"
    case .gallery: return "浅色外观"
    case .dusk: return "深色外观"
    }
  }
}

enum SpatialCardDisplayStyle: String, Codable, CaseIterable {
  case nativeDigest
  case livePreview

  var title: String {
    switch self {
    case .nativeDigest: return "原生会话流"
    case .livePreview: return "实景画面"
    }
  }
}

struct DigestLineItem: Identifiable, Equatable {
  enum Role: String, Equatable {
    case header
    case incoming
    case outgoing
    case status
    case body
    case timestamp
  }

  let id: String
  let role: Role
  let text: String
  var inlineImage: NSImage? = nil

  static func == (lhs: DigestLineItem, rhs: DigestLineItem) -> Bool {
    lhs.id == rhs.id &&
      lhs.role == rhs.role &&
      lhs.text == rhs.text &&
      (lhs.inlineImage != nil) == (rhs.inlineImage != nil)
  }
}

struct WindowDigestSnapshot: Equatable {
  let entityId: String
  let headerTitle: String
  let items: [DigestLineItem]
  let hasVisualMediaHint: Bool
  let previewThumbnail: NSImage?
  let updatedAt: Date
}

struct SpatialRect: Codable, Equatable {
  var x: Double
  var y: Double
  var width: Double
  var height: Double
}

struct CropROI: Codable, Equatable {
  var x: Double
  var y: Double
  var width: Double
  var height: Double

  static let full = CropROI(x: 0.0, y: 0.0, width: 1.0, height: 1.0)
  static let wechatChat = CropROI(x: 0.34, y: 0.0, width: 0.66, height: 0.86)
  static let antigravityMain = CropROI(x: 0.245, y: 0.07, width: 0.505, height: 0.81)
  static let claudeMain = CropROI(x: 0.265, y: 0.06, width: 0.705, height: 0.80)
  static let ideSession = CropROI(x: 0.54, y: 0.03, width: 0.46, height: 0.97)
  static let assistantMain = CropROI(x: 0.24, y: 0.0, width: 0.76, height: 1.0)
  static let centerFocus = CropROI(x: 0.16, y: 0.04, width: 0.68, height: 0.94)

  func clamped() -> CropROI {
    let w = min(1.0, max(0.18, width))
    let h = min(1.0, max(0.18, height))
    let cx = min(1.0 - w, max(0.0, x))
    let cy = min(1.0 - h, max(0.0, y))
    return CropROI(x: cx, y: cy, width: w, height: h)
  }
}

struct WindowBounds: Codable, Equatable {
  let x: Double
  let y: Double
  let width: Double
  let height: Double
}

struct AppWindowInfo: Codable, Equatable {
  let windowId: Int
  let title: String
  let bounds: WindowBounds
}

struct RunningApp: Codable, Equatable {
  let pid: Int
  let name: String
  let bundleId: String
  let appPath: String
  let isActive: Bool
  let windowCount: Int
  let primaryWindowId: Int?
  let windowTitle: String
  let bounds: WindowBounds?
  let windows: [AppWindowInfo]?
}

struct InstalledApp: Codable, Identifiable, Equatable {
  var id: String { "\(bundleId)-\(appPath)" }
  let name: String
  let bundleId: String
  let appPath: String
}

struct GatewayStatus: Codable, Equatable {
  let port: Int
  let online: Bool
  let latencyMs: Int
  let engineLabel: String
}

struct DownloadFile: Codable, Identifiable, Equatable {
  let id: String
  let name: String
  let path: String
  let sizeBytes: Int
  let modifiedMs: Double
  let ext: String
  let isImage: Bool
  let previewUrl: String?
}

struct DiscoveredAgent: Codable, Identifiable, Equatable {
  let id: String
  let name: String
  let bundleId: String
  let appPath: String?
  let modeLabel: String
  let cwd: String?
  let cliCommand: String?
  let source: String
  let running: Bool
}

struct StoredMessage: Codable, Identifiable, Equatable {
  let id: String
  let entityId: String
  let subId: String
  let role: String
  let author: String
  var text: String
  let timeLabel: String
  var status: String
  var progress: Int?
  let attachments: [String]?
  let createdAt: Double
}

struct TodoTask: Codable, Identifiable, Equatable {
  let id: String
  let title: String
  let projectDir: String
  let assigneeId: String
  let assigneeName: String
  var status: String
  let createdAt: String
  let updatedAt: Double
}

enum AnyCodableValue: Codable, Equatable {
  case string(String)
  case number(Double)
  case bool(Bool)
  case array([AnyCodableValue])
  case object([String: AnyCodableValue])
  case null

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let b = try? container.decode(Bool.self) {
      self = .bool(b)
    } else if let n = try? container.decode(Double.self) {
      self = .number(n)
    } else if let s = try? container.decode(String.self) {
      self = .s(s)
    } else if let arr = try? container.decode([AnyCodableValue].self) {
      self = .array(arr)
    } else if let obj = try? container.decode([String: AnyCodableValue].self) {
      self = .object(obj)
    } else {
      self = .null
    }
  }

  private static func s(_ val: String) -> AnyCodableValue { .string(val) }

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .string(let v): try container.encode(v)
    case .number(let v): try container.encode(v)
    case .bool(let v): try container.encode(v)
    case .array(let v): try container.encode(v)
    case .object(let v): try container.encode(v)
    case .null: try container.encodeNil()
    }
  }
}

struct StageEntity: Identifiable, Equatable {
  enum Kind: String {
    case agent
    case desktopApp
  }

  let id: String
  let baseId: String
  let pid: Int
  let name: String
  let kind: Kind
  let bundleId: String
  let appPath: String?
  let cliCommand: String?
  let cwd: String?
  let modeLabel: String
  var windowId: Int?
  var windowTitle: String
  var windowBounds: WindowBounds?
  var windowBadge: String?
  var windowCount: Int
  var isActive: Bool
  var lastActiveAt: Double
  var isRunning: Bool
  var isStreaming: Bool
  var unreadCount: Int
  var summary: String
  /// 消息分组键：写入 StoredMessage.subId 并用于 messages(for:) 过滤。目前恒为 ""（未实现子会话）。
  var activeSubId: String

  var hasCliRunner: Bool {
    if bundleId == BundleID.ompCLI || bundleId == BundleID.codexCLI { return true }
    if let cmd = cliCommand?.trimmingCharacters(in: .whitespacesAndNewlines), !cmd.isEmpty {
      return true
    }
    return false
  }

  /// 忽略高频跳变的 `lastActiveAt`，判断界面可见字段是否一致，避免每轮无意义 `@Published` 广播。
  func isVisuallyEquivalent(to other: StageEntity) -> Bool {
    id == other.id
      && baseId == other.baseId
      && pid == other.pid
      && name == other.name
      && kind == other.kind
      && bundleId == other.bundleId
      && appPath == other.appPath
      && cliCommand == other.cliCommand
      && cwd == other.cwd
      && modeLabel == other.modeLabel
      && windowId == other.windowId
      && windowTitle == other.windowTitle
      && windowBounds == other.windowBounds
      && windowBadge == other.windowBadge
      && windowCount == other.windowCount
      && isActive == other.isActive
      && isRunning == other.isRunning
      && isStreaming == other.isStreaming
      && unreadCount == other.unreadCount
      && summary == other.summary
      && activeSubId == other.activeSubId
  }
}

struct DockShortcutItem: Codable, Identifiable, Equatable {
  enum ItemType: String, Codable {
    case app
    case downloads
    case gateway
    case flclash
    case magpie
    case systemPulse
    case appLiveCrop
    case url
  }

  var id: String
  var type: ItemType
  var label: String
  var expanded: Bool
  var appPath: String?
  var bundleId: String?
  var entityId: String?
  var url: String?
  var cropROI: CropROI? = nil
}

struct MagpieQuotaItem: Codable, Identifiable, Equatable {
  let id: String
  let provider: String
  let name: String
  let user: String
  let windowLabel: String
  let usedPercent: Double
  let displayText: String
  let resetsAt: String?
  let isRateLimited: Bool
}

struct MagpieRouteEvent: Codable, Identifiable, Equatable {
  let id: String
  let timeLabel: String
  let agent: String
  let model: String
  let provider: String
  let status: Int
  let latencyMs: Int
  let totalTokens: Int
}

struct MagpieTelemetry: Codable, Equatable {
  let online: Bool
  let version: String
  let todayRequests: Int
  let rateLimitedCount: Int
  let inTokens: Int
  let outTokens: Int
  let cacheReadTokens: Int
  let avgLatencyMs: Int
  let quotas: [MagpieQuotaItem]
  let routes: [MagpieRouteEvent]

  static let empty = MagpieTelemetry(
    online: false,
    version: "",
    todayRequests: 0,
    rateLimitedCount: 0,
    inTokens: 0,
    outTokens: 0,
    cacheReadTokens: 0,
    avgLatencyMs: 0,
    quotas: [],
    routes: []
  )
}

struct FlClashGroup: Codable, Identifiable, Equatable {
  var id: String { name }
  let name: String
  let type: String
  let proxies: [String]
  let selected: String
}

struct FlClashTelemetry: Codable, Equatable {
  let running: Bool
  let mode: String
  let mixedPort: Int
  let tcpLatencyMs: Int
  let proxyDelayMs: Int?
  let systemProxy: Bool
  let tunEnabled: Bool
  let profileLabel: String
  let primaryGroup: String
  let primaryNode: String
  let externalController: String
  let groups: [FlClashGroup]

  static let empty = FlClashTelemetry(
    running: false,
    mode: "rule",
    mixedPort: 7890,
    tcpLatencyMs: 0,
    proxyDelayMs: nil,
    systemProxy: false,
    tunEnabled: false,
    profileLabel: "FlClash",
    primaryGroup: "节点选择",
    primaryNode: "未连接",
    externalController: "",
    groups: []
  )
}

struct SystemPulse: Codable, Equatable {
  let cpuPercent: Double
  let usedMemoryGB: Double
  let totalMemoryGB: Double
  let memoryPercent: Double
  let pressureLabel: String

  static let empty = SystemPulse(
    cpuPercent: 0,
    usedMemoryGB: 0,
    totalMemoryGB: 16,
    memoryPercent: 0,
    pressureLabel: "平稳"
  )
}

struct WidgetsTelemetry: Codable, Equatable {
  let magpie: MagpieTelemetry
  let flclash: FlClashTelemetry
  let systemPulse: SystemPulse
  let timestampMs: Double

  static let empty = WidgetsTelemetry(
    magpie: .empty,
    flclash: .empty,
    systemPulse: .empty,
    timestampMs: 0
  )

  /// 忽略 `timestampMs`，判断遥测内容是否发生变化。
  func hasSamePayload(as other: WidgetsTelemetry) -> Bool {
    magpie == other.magpie && flclash == other.flclash && systemPulse == other.systemPulse
  }
}

struct CompanionItem: Identifiable, Equatable {
  let id: String
  let title: String
  let subtitle: String
  let tag: String
  let payloadText: String
}

struct CompanionWorkbench: Identifiable, Equatable {
  let id: String
  let name: String
  let subtitle: String
  let items: [CompanionItem]
}

func formatByteSize(_ bytes: Int) -> String {
  if bytes < 1024 { return "\(bytes) B" }
  if bytes < 1024 * 1024 { return "\(bytes / 1024) KB" }
  return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
}
