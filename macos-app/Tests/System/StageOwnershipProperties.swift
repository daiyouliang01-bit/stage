import Cocoa

@MainActor enum StageOwnershipProperties {
  static func run() {
    PBT.forAll("PROP-OWN-01", "Release follows a physical document, never its label, sibling or recycled PID",
      adversarialSeeds: [0,1,2,3,4,5], generate: { $0.nextInt(in: 0...20000) }, shrink: PBTShrink.int) { n in
      var state = ManualReturns()
      let key = StageWindowKey(pid: n + 3, window: n + 1)
      state.mark("a", key: key)
      guard state.contains("different", pid: key.pid, window: key.window),
            !state.contains("a", pid: key.pid, window: key.window+1),
            !state.contains("a", pid: key.pid+1, window: key.window) else { return "wrong owner" }
      state.select("a", key: StageWindowKey(pid:key.pid, window:key.window+1))
      guard state.contains("a", pid:key.pid, window:key.window) else { return "reselected sibling" }
      if n % 2 == 0 {
        guard state.select("different", key:key) == "a" else { return "move ticket lost on rename" }
      } else { state.forget(pid:key.pid) }
      return state.contains("a", pid:key.pid, window:key.window) ? "stuck exclusion" : nil
    }
    PBT.forAll("PROP-OWN-02", "Tear off to a different usable screen including negative origins, or stay behind on one screen",
      adversarialSeeds: [0,1,2,3,4,5,9000], generate: { $0.nextInt(in: 0...12000) }, shrink: PBTShrink.int) { n in
      let stage = CGRect(x:0,y:0,width:1440,height:900)
      let left = CGRect(x:-1920,y:-120,width:1920,height:1080)
      let right = CGRect(x:1440,y:10,width:1600,height:900)
      let drop = n % 2 == 0 ? CGPoint(x:100,y:100) : CGPoint(x:1500,y:300)
      guard StageHandoff.destination(stage:stage, screens:[stage], drop:drop) == nil,
            StageHandoff.destination(stage:stage, screens:[stage,left,right], drop:drop) == (n % 2 == 0 ? left : right) else { return "wrong screen" }
      let old = CGRect(x: n-5500, y: -n, width:n+300, height:n+200)
      let next = StageHandoff.fit(old, in:left)
      return left.contains(next) && next.width == min(old.width,left.width) && next.height == min(old.height,left.height) ? nil : "stranded window"
    }
    PBT.forAll("PROP-OWN-03", "Only an actual cross-display window drag can rejoin automatically",
      adversarialSeeds: Array(0..<16), generate: { $0.nextInt(in: 0...5000) }, shrink: PBTShrink.int) { n in
      let stage = CGRect(x: -1600,y: 0,width:1600,height:1000)
      let start = CGRect(x: 100,y: 100,width:800,height:650)
      let end = CGRect(x: -1200,y: 100,width:800,height:650)
      let down = CGPoint(x:300,y:120)
      let up = CGPoint(x:-1000,y:120)
      let to = n & 1 == 0 ? end : start
      let from = n & 2 == 0 ? start : end
      let p = n & 4 == 0 ? up : down
      let count = n & 8 == 0 ? 2 : 1
      let join = StageHandoff.didDragIn(from:from, to:to, mouseDown:down, mouseUp:p, stage:stage, screenCount:count)
      return join == (n % 16 == 0) ? nil : "a Dock click, same-screen move or partial drag changed ownership"
    }
    PBT.forAll("PROP-OWN-04", "Swiping never selects released or minimized windows and cannot overshoot an edge",
      adversarialSeeds: [0,1,2,3,4,5,6], generate: { $0.nextInt(in: 0...20000) }, shrink: PBTShrink.int) { n in
      let ids = (0..<(n % 31)).map(String.init).filter { $0 != "3" }
      let index = ids.isEmpty ? 0 : n % ids.count
      let delta = n % 2 == 0 ? 1 : -1
      let next = StageHandoff.neighbor(of: String(index < 3 ? index : index+1), in: ids, direction:delta)
      return next == (ids.indices.contains(index+delta) ? ids[index+delta] : nil) ? nil : "incorrect gesture target"
    }
    PBT.forAll("PROP-OWN-05", "A partially dropped window must stay free even one point over the edge",
      adversarialSeeds: [-1,0,1,2,160,800], generate: { $0.nextInt(in: -400...400) }, shrink: PBTShrink.int) { n in
      let stage = CGRect(x:-1600,y:0,width:1600,height:1000)
      let end = CGRect(x:-800+n,y:100,width:800,height:650)
      let joined = StageHandoff.didDragIn(from:CGRect(x:100,y:100,width:800,height:650), to:end,
        mouseDown:CGPoint(x:300,y:120), mouseUp:CGPoint(x:end.minX+200,y:120), stage:stage, screenCount:2)
      return joined == (n <= 0) ? nil : "wrong edge at \(n)"
    }
    PBT.forAll("PROP-OWN-07", "Finish a partial drag in a second stroke, even from inside Stage",
      adversarialSeeds:[1,2,4,11,12,84], generate:{ $0.nextInt(in:1...180) }, shrink:PBTShrink.int) { n in
      let stage = CGRect(x:0,y:0,width:1440,height:900)
      let start = CGRect(x:1020+n,y:100,width:420,height:190)
      let press = CGPoint(x:start.minX+85,y:120)
      for distance in [0,n-1,n,n+46] {
        let move = CGFloat(distance)
        let accepted = StageHandoff.didDragIn(from:start, to:start.offsetBy(dx:-move,dy:0),
          mouseDown:press, mouseUp:CGPoint(x:press.x-move,y:120), stage:stage, screenCount:2)
        if accepted != (distance >= n) { return "partial reentry at \(n) by \(distance)" }
      }
      return nil
    }
    let store = MissionStore()
    let dock = [SystemDockAppItem(id:"test", name:"Test", bundleId:"test", appPath:"/test.app")]
    PBT.forAll("PROP-OWN-06", "Default Stage never overwrites a saved view or legacy column preference",
      adversarialSeeds: Array(0...14), generate: { $0.nextInt(in: 0...999) }, shrink: PBTShrink.int) { n in
      let modes: [String?] = [nil,"spatial","stage","focus","ribbon"]
      let mode = modes[n % modes.count], columns = 1 + (n / modes.count) % 3
      var values = ["dock_launcher_apps":try! JSONEncoder().encode(dock), "ribbon_max_columns":Data(String(columns).utf8)]
      values["view_mode"] = mode.map { try! JSONEncoder().encode($0) }
      store.viewMode = mode == "spatial" ? .stage : .spatial
      store.applyPersistedSettings(values)
      guard store.viewMode == (mode == "spatial" ? .spatial : .stage),
            store.ribbonMaxColumns == (mode == "focus" ? 1 : columns) else { return "lost startup preference" }
      return nil
    }
  }
}
