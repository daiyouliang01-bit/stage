import Foundation

enum WindowIdentityProperties {
  typealias Pair = (Int, Int)
  private static let root = "app-example-editor"
  static func frame(_ windows: [Pair], previous: [StageEntity] = []) -> EntityMerger.Input {
    let rect = WindowBounds(x: 20, y: 10, width: 1024, height: 768)
    let rows = windows.map { AppWindowInfo(windowId:$0.1, title:"Doc", bounds:rect, pid:$0.0) }
    let app = RunningApp(pid:windows[0].0, name:"Editor", bundleId:"example.editor", appPath:"",
      isActive:true, windowCount:rows.count, primaryWindowId:rows[0].windowId, windowTitle:"Doc",
      bounds:rect, windows:rows)
    return EntityMerger.Input(agents:[], runningApps:[app], messages:[], runningAgentIds:[],
      windowAliases:[root:"A"], lastActiveAtById:[:], projectRoot:"/", now:42,
      windowOwners:EntityMerger.WindowOwners(previous))
  }

  static func run() {
    PBT.forAll("PROP-DISPLAY-02", "Columns are contained vertically as well as horizontally at negative display origins",
               adversarialSeeds:[0,1,2,3], generate:{ $0.nextInt(in:0...100000) }, shrink:PBTShrink.int) { n in
      let slot = CGRect(x: -1200, y: CGFloat(n)-50000, width: 1100, height: 580)
      var cols = StageLayout.ribbonColumns(in: slot, count: 2)
      guard cols.count == 2 else { return "valid slot rejected" }
      let dy = CGFloat(n % 3 - 1)
      cols[n % 2].origin.y += dy
      let accepted = StageLayout.validColumns(cols, in: slot, minGap: StageLayout.columnGap) != nil
      return accepted == (dy == 0) ? nil : "slot vertical containment violated"
    }
    PBT.forAll("PROP-IDENTITY-01", "A live window retains its ID, alias and group when siblings appear, close or reorder",
               adversarialSeeds:[0,1,2,3], generate:{ $0.nextInt(in:0...100000) }, shrink:PBTShrink.int) { n in
      let a = (42,n+2), b = (n % 2 == 0 ? 42 : 84,n+3)
      let c = (n & 2 == 0 ? 14 : b.0,n+1)
      var cache = EntityMerger.MergeCache()
      let first = EntityMerger.mergeIncremental(frame([a,b]), cache:&cache).output
      guard let original = first.entities.first(where: { $0.windowId == b.1 }),
            original.id != root else { return "missing initial sibling" }
      var last = first
      let sequence: [[Pair]] = [[b,a], [c,b,a], [b,c], [b], [b,c], [b]]
      for (step,items) in sequence.enumerated() {
        var input = frame(items, previous:last.entities)
        input.windowAliases[original.id] = "B"
        input.lastActiveAtById = last.lastActiveAtById
        input.now = 50 + Double(step)
        let output = EntityMerger.mergeIncremental(input,cache:&cache).output
        guard output == EntityMerger.merge(input), output.entities.count == items.count,
              Set(output.entities.map(\.id)).count == items.count else { return "stale cache or missing window" }
        guard let live = output.entities.first(where: { $0.windowId == b.1 }),
              live.id == original.id && live.baseId == original.baseId && live.windowBadge == "B" else {
          return "a surviving sibling inherited another window's state"
        }
        if output.entities.contains(where: { $0.windowId != a.1 && ($0.id == root || $0.windowBadge == "A") }) {
          return "primary ID was transferred"
        }
        let active = output.entities.filter { $0.isActive }
        guard active.count == 1, active[0].windowId == items.first?.1 else { return "wrong front window" }
        for row in output.entities {
          let expected = row.isActive ? input.now : input.lastActiveAtById[row.id] ?? 0
          guard row.lastActiveAt == expected else { return "activity timestamp migrated" }
        }
        let representatives = EntityMerger.runningRepresentatives(output.entities)
        if Set(representatives.map(\.pid)) != Set(items.map { $0.0 }) ||
           representatives.count != Set(items.map { $0.0 }).count { return "lost or duplicated process" }
        last = output
      }
      return nil
    }
    PBT.forAll("PROP-IDENTITY-02", "Prior ownership participates in cache reuse without changing a fresh launch",
               adversarialSeeds:[0,1],generate:{ $0.nextInt(in:0...100000) }, shrink:PBTShrink.int) { n in
      let a = (7,n+1), b = (7,n+2)
      let two = EntityMerger.merge(frame([a,b]))
      let warm = frame([b], previous:two.entities), cold = frame([b])
      var cache = EntityMerger.MergeCache()
      for input in [cold,warm,cold,warm] {
        let result = EntityMerger.mergeIncremental(input,cache:&cache)
        guard !result.cacheHit && result.output == EntityMerger.merge(input) else { return "context collision" }
      }
      var repeated = warm
      repeated.lastActiveAtById = cache.output!.lastActiveAtById
      let hit = EntityMerger.mergeIncremental(repeated,cache:&cache)
      guard hit.cacheHit && hit.output == EntityMerger.merge(repeated) else { return "warm repeat changed" }
      return EntityMerger.merge(cold).entities.first?.id == root &&
        hit.output.entities.first?.id == "\(root)#win-\(b.1)" ? nil : "cold and live ownership confused"
    }
    PBT.forAll("PROP-IDENTITY-05", "Missing polls and transient siblings never transfer a live group's root",
               iterations:120, adversarialSeeds:[0,1,2,3],
               generate:{ $0.nextInt(in:0...100000) }, shrink:PBTShrink.int) { n in
      var history = EntityMerger.WindowOwners()
      let a = (42,n+1), b = (42,n+2), c = (14,n+3)
      func poll(_ windows: [Pair]) -> [Int:String] {
        if windows.isEmpty { history.observe([]); return [:] }
        var input = frame(windows)
        input.windowOwners = history
        let entities = EntityMerger.merge(input).entities
        history.observe(entities)
        return Dictionary(entities.compactMap { e in e.windowId.map { ($0,e.id) } },
                          uniquingKeysWith: { _,_ in "duplicate" })
      }
      let original = poll([a,b])
      for _ in 0...n % 4 { _ = poll([]) }
      if n % 2 == 0 { _ = poll([b]) }
      let third = poll([c])
      let all = poll([c,b,a])
      guard original[a.1] == root, third[c.1] != root, all.count == 3, all[c.1] == third[c.1],
            all[a.1] == root, all[b.1] == original[b.1] else { return "poll gap changed identity" }
      history.forget(pid:a.0)
      history.forget(pid:c.0)
      return poll([c])[c.1] == root ? nil : "confirmed termination left stale owners"
    }
  }
}
