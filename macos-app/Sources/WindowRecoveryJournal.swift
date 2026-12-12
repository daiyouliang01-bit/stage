import Foundation

/// The recovery file is the authority for pending returns. All read/modify/write
/// operations run off the main thread. Never replace it with a UI snapshot.
final class WindowRecoveryJournal: @unchecked Sendable {
  typealias Records = [String: BorrowJournalEntry]
  enum Failure: Error { case conflictingIdentity, invalidRecord, superseded }
  private let path: URL
  private let lock = NSLock()
  private let replace: (Data, URL) throws -> Void

  init(path: String, replace: @escaping (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }) {
    self.path = URL(fileURLWithPath: path)
    self.replace = replace
  }

  private func validate(_ entry: BorrowJournalEntry, legacy: Bool = false) throws {
    guard !entry.entityId.isEmpty, entry.pid > 0, Int32(exactly: entry.pid) != nil,
          [entry.x, entry.y, entry.width, entry.height].allSatisfy(\.isFinite),
          entry.width > 0, entry.height > 0,
          entry.processLaunchEpoch.map({ $0.isFinite && $0 > 0 }) ?? true,
          entry.windowId.map({ $0 > 0 && UInt32(exactly: $0) != nil }) ?? legacy
    else { throw Failure.invalidRecord }
  }

  private func validateUnion(_ rows: Records) throws {
    var windows = Set<UInt64>()
    for (id, entry) in rows {
      guard id == entry.entityId else { throw Failure.invalidRecord }
      try validate(entry, legacy: true)
      if let window = entry.windowId {
        let key = (UInt64(entry.pid) << 32) | UInt64(window)
        guard windows.insert(key).inserted else { throw Failure.conflictingIdentity }
      }
    }
  }

  private func read(_ url: URL) throws -> Records {
    let data: Data
    do { data = try Data(contentsOf: url) }
    catch CocoaError.fileReadNoSuchFile { return [:] }
    let decoder = JSONDecoder()
    if let old = try? decoder.decode(BorrowJournalEntry.self, from: data) {
      try validate(old, legacy: true)
      return [old.entityId: old]
    }
    let rows = try decoder.decode(Records.self, from: data)
    try validateUnion(rows)
    return rows
  }

  private func commit(_ records: Records) throws {
    let fm = FileManager.default
    if records.isEmpty {
      do { try fm.removeItem(at: path) } catch CocoaError.fileNoSuchFile { }
      return
    }
    try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
    try replace(JSONEncoder().encode(records), path)
  }

  func snapshot() throws -> Records { try lock.withLock { try read(path) } }

  /// Copy the complete union before retiring either predecessor. An unreadable
  /// or conflicting file is left untouched for manual reconciliation.
  func importPending(from paths: [String]) throws -> Records {
    try lock.withLock {
      var records = try read(path)
      var imported: [URL] = []
      for source in paths {
        let url = URL(fileURLWithPath: source)
        guard url != path, FileManager.default.fileExists(atPath: source) else { continue }
        for (id, entry) in try read(url) {
          if let old = records[id], old != entry { throw Failure.conflictingIdentity }
          records[id] = entry
        }
        imported.append(url)
      }
      if !imported.isEmpty {
        try validateUnion(records)
        try commit(records)
        for url in imported { try FileManager.default.removeItem(at: url) }
      }
      return records
    }
  }

  /// A later pass may arrive before the main-queue callback from the first.
  /// For the same physical window the first saved frame wins.
  func prepare(_ proposed: [BorrowJournalEntry], current: () -> Bool) throws -> Records {
    try lock.withLock {
      guard current() else { throw Failure.superseded }
      var records = try read(path)
      var result: Records = [:]
      var changed = false
      for entry in proposed {
        try validate(entry)
        guard let wid = entry.windowId else { throw Failure.invalidRecord }
        let id = entry.entityId
        if let old = records[id] {
          guard old.bundleId == entry.bundleId,
                old.matches(pid: entry.pid, windowId: wid, launch: entry.processLaunchEpoch) else {
            throw Failure.conflictingIdentity
          }
          result[id] = old
        } else {
          guard !records.values.contains(where: { $0.pid == entry.pid && $0.windowId == wid }) else {
            throw Failure.conflictingIdentity
          }
          records[id] = entry
          result[id] = entry
          changed = true
        }
      }
      if changed { try commit(records) }
      return result
    }
  }

  /// Compare and remove exactly the entry the worker restored. Never clear
  /// an unrelated window, a replacement, a failed write, or a cancelled return.
  func acknowledge(_ entry: BorrowJournalEntry, restored: Bool, current: () -> Bool) -> Bool {
    guard restored else { return false }
    return lock.withLock {
      do {
        var records = try read(path)
        guard current(), records[entry.entityId] == entry else { return false }
        records[entry.entityId] = nil
        try commit(records)
        return true
      } catch { return false }
    }
  }
}
