import Foundation

enum QuotaSnapshotProperties {
  @MainActor static func run() {
    let store = MissionStore()
    defer { store.storage.close() }
    let now = Date(timeIntervalSince1970: 120)
    func snapshot(_ value: Int) -> QuotaAccountInfo {
      let window = QuotaWindowInfo(id: "7d", label: "7d", pool: nil, usedPercent: Double(value),
                                   display: nil, resetsAt: nil)
      return QuotaAccountInfo(id: "custom-drop/a", provider: "a", name: "Fixture", user: "",
                              plan: nil, updatedAt: now, windows: [window], source: "local",
                              isActiveAccount: true)
    }
    PBT.forAll("PROP-QUOTA-01", "A revised value in the same second must immediately replace the visible quota",
               adversarialSeeds: [0, 1, 99, 100], generate: { $0.nextInt(in: 0...10100) },
               shrink: PBTShrink.int) { n in
      let first = n / 101
      let next = (first + 1 + n % 100) % 101
      store.directQuotaAccounts = []
      guard store.runningDirectQuotaChips(now: now).isEmpty else { return "ghost provider" }
      for value in [first, next] {
        store.directQuotaAccounts = [snapshot(value)]
        let rows = store.runningDirectQuotaChips(now: now)
        guard rows.count == 1, rows.first?.primaryWindow.usedPercent == Double(value) else {
          return "expected \(value), got \(String(describing: rows.first?.primaryWindow.usedPercent))"
        }
      }
      return nil
    }
  }
}
