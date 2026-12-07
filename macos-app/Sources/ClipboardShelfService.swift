import Cocoa
import Foundation

struct ShelfEntry: Identifiable, Equatable {
  enum Kind: String {
    case image
    case file
    case text
  }

  let id: String
  let kind: Kind
  var title: String
  var subtitle: String
  var filePath: String?
  var textPayload: String?
  var image: NSImage?
  var isPinned: Bool
  let timestamp: String

  static func == (lhs: ShelfEntry, rhs: ShelfEntry) -> Bool {
    lhs.id == rhs.id && lhs.isPinned == rhs.isPinned && lhs.title == rhs.title
  }
}

@MainActor
final class ClipboardShelfService: ObservableObject {
  @Published var items: [ShelfEntry] = []

  private let shelfDir: String = {
    let fm = FileManager.default
    let baseSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
    return baseSupport.appendingPathComponent("MacStage/shelf", isDirectory: true).path
  }()
  private var lastChangeCount: Int = NSPasteboard.general.changeCount
  private var pollTask: Task<Void, Never>?

  var pinnedItems: [ShelfEntry] {
    items.filter { $0.isPinned }
  }

  var historyItems: [ShelfEntry] {
    items.filter { !$0.isPinned }
  }

  init() {
    try? FileManager.default.createDirectory(
      atPath: shelfDir,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shelfDir)
  }

  func start() {
    guard pollTask == nil else { return }
    lastChangeCount = NSPasteboard.general.changeCount
    pollTask = Task { [weak self] in
      while !Task.isCancelled {
        self?.checkPasteboard()
        try? await Task.sleep(nanoseconds: 850_000_000)
      }
    }
  }

  func stop() {
    pollTask?.cancel()
    pollTask = nil
  }

  func markInternalClipboardWrite() {
    lastChangeCount = NSPasteboard.general.changeCount
  }

  func togglePin(_ id: String) {
    if let idx = items.firstIndex(where: { $0.id == id }) {
      items[idx].isPinned.toggle()
    }
  }

  private func deleteManagedFileIfNeeded(_ path: String?) {
    guard let p = path, p.hasPrefix(shelfDir + "/") else { return }
    try? FileManager.default.removeItem(atPath: p)
  }

  func remove(_ id: String) {
    for entry in items where entry.id == id {
      deleteManagedFileIfNeeded(entry.filePath)
    }
    items.removeAll { $0.id == id }
  }

  func clearHistory() {
    for entry in items where !entry.isPinned {
      deleteManagedFileIfNeeded(entry.filePath)
    }
    items.removeAll { !$0.isPinned }
  }

  @discardableResult
  func addFileToShelf(path: String, pin: Bool = true) -> ShelfEntry? {
    guard FileManager.default.fileExists(atPath: path) else { return nil }
    let url = URL(fileURLWithPath: path)
    let ext = url.pathExtension.lowercased()
    let isImage = ["png", "jpg", "jpeg", "webp", "gif"].contains(ext)
    let img = isImage ? NSImage(contentsOfFile: path) : nil

    if let existingIdx = items.firstIndex(where: { $0.filePath == path }) {
      items[existingIdx].isPinned = items[existingIdx].isPinned || pin
      return items[existingIdx]
    }

    let entry = ShelfEntry(
      id: "shelf-\(Int(Date().timeIntervalSince1970 * 1000))-\(Int.random(in: 100...999))",
      kind: isImage ? .image : .file,
      title: url.lastPathComponent,
      subtitle: path,
      filePath: path,
      textPayload: path,
      image: img,
      isPinned: pin,
      timestamp: nowHHMM()
    )
    items.insert(entry, at: 0)
    trimHistory()
    return entry
  }

  private func checkPasteboard() {
    let pb = NSPasteboard.general
    let current = pb.changeCount
    guard current != lastChangeCount else { return }
    lastChangeCount = current

    // 1. Check copied file URLs
    if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
       let first = urls.first, FileManager.default.fileExists(atPath: first.path) {
      let path = first.path
      if items.first?.filePath == path { return }
      _ = addFileToShelf(path: path, pin: false)
      return
    }

    // 2. Check copied image
    if let imgs = pb.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
       let img = imgs.first {
      let ts = Int(Date().timeIntervalSince1970 * 1000)
      let filePath = "\(shelfDir)/clip_\(ts).png"
      if savePNG(image: img, to: filePath) {
        let entry = ShelfEntry(
          id: "clip-img-\(ts)",
          kind: .image,
          title: "剪贴板图片",
          subtitle: "\(Int(img.size.width))x\(Int(img.size.height))",
          filePath: filePath,
          textPayload: filePath,
          image: img,
          isPinned: false,
          timestamp: nowHHMM()
        )
        items.insert(entry, at: 0)
        trimHistory()
        return
      }
    }

    // 3. Check copied plain text
    if let str = pb.string(forType: .string) {
      let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return }
      if items.first?.textPayload == trimmed { return }

      // If text is an existing local file path, treat as file
      if trimmed.hasPrefix("/"), FileManager.default.fileExists(atPath: trimmed) {
        _ = addFileToShelf(path: trimmed, pin: false)
        return
      }

      let entry = ShelfEntry(
        id: "clip-txt-\(Int(Date().timeIntervalSince1970 * 1000))",
        kind: .text,
        title: String(trimmed.prefix(36)),
        subtitle: "\(trimmed.count) 字符",
        filePath: nil,
        textPayload: trimmed,
        image: nil,
        isPinned: false,
        timestamp: nowHHMM()
      )
      items.insert(entry, at: 0)
      trimHistory()
    }
  }

  private func trimHistory() {
    var unpinnedSeen = 0
    items.removeAll { entry in
      if entry.isPinned { return false }
      unpinnedSeen += 1
      let shouldRemove = unpinnedSeen > 24
      if shouldRemove {
        deleteManagedFileIfNeeded(entry.filePath)
      }
      return shouldRemove
    }
  }

  private func savePNG(image: NSImage, to path: String) -> Bool {
    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else {
      return false
    }
    do {
      try png.write(to: URL(fileURLWithPath: path))
      return true
    } catch {
      return false
    }
  }

  private func nowHHMM() -> String {
    let df = DateFormatter()
    df.dateFormat = "HH:mm"
    return df.string(from: Date())
  }
}
