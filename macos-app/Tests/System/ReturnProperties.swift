import Cocoa
import SwiftUI

enum ReturnProperties {
  @MainActor static func run() {
    PBT.forAll("PROP-RETURN-01", "Replaced tickets never revive and unrelated requests cannot cancel a restore",
               iterations: 100, adversarialSeeds: [0, 510, 511, 512, 513, 1024],
               generate: { $0.nextInt(in: 0...2048) }, shrink: PBTShrink.int) { n in
      let pending = RestoreTickets()
      let old = pending.start("a"), other = pending.start("b")
      for i in 0..<n { _ = pending.start(String(i)) }
      let next = pending.start("a")
      guard !pending.finish("a", old), pending.isCurrent("a", next),
            pending.finish("b", other), !pending.isCurrent("b", other) else { return "stale or evicted ticket" }
      pending.cancel("a")
      return pending.finish("a", next) ? "cancelled ticket is still current" : nil
    }
    PBT.forAll("PROP-RETURN-02", "Failed, stale and replaced returns preserve the retryable original",
               adversarialSeeds: Array(0..<8), generate: { $0.nextInt(in: 0...65535) },
               shrink: PBTShrink.int) { n in
      var state = BorrowJournalStateMachine()
      let entry = BorrowJournalEntry(entityId: "a", pid: 7, bundleId: nil, windowTitle: "",
                                     x: Double(n), y: 2, width: 400, height: 500, windowId: 1)
      _ = state.recordBorrow(entry)
      var request = entry
      if n & 4 != 0 { request.windowId = 2 }
      let ack = state.acknowledgeRestore(request, succeeded: n & 1 != 0, current: n & 2 != 0)
      guard ack == (n % 8 == 3), state.commitDiskSync(expectedEpoch: state.journalEpoch) else { return "wrong acknowledgement" }
      return state.crashRecover() == (ack ? [] : [entry]) ? nil : "lost the original on retry"
    }
    PBT.forAll("PROP-RETURN-03", "Failure of either AX frame write is not success",
               adversarialSeeds: Array(0..<9), generate: { $0.nextInt(in: 0...80) },
               shrink: PBTShrink.int) { n in
      let errors: [AXError] = [.success, .cannotComplete, .invalidUIElement, .apiDisabled, .failure]
      let pos = errors[n % errors.count], size = errors[(n / errors.count) % errors.count]
      let ok = WindowTilingEngine.restoreWritesSucceeded(position: pos, size: size, skippedFullScreen: false)
      return ok == ([pos, size].filter { $0 != .success }.isEmpty) ? nil : "partial write reported success"
    }
    PBT.forAll("PROP-IDENTITY-03", "A journal can authorize only its matching PID, native window and recorded launch",
               adversarialSeeds: Array(0..<32), generate: { $0.nextInt(in: 0...100000) },
               shrink: PBTShrink.int) { n in
      let entry = BorrowJournalEntry(entityId: "same-label", pid: 42, bundleId: "editor", windowTitle: "Doc",
        x: 1, y: 2, width: 700, height: 500, windowId: n+1, processLaunchEpoch: 1700000000)
      let pid = n & 1 == 0 ? 42 : 43
      let wid: Int? = n & 2 == 0 ? n + 1 : (n & 4 == 0 ? n + 2 : nil)
      let epoch: Double? = n & 8 == 0 ? 1700000000 : (n & 16 == 0 ? 1700000001 : nil)
      let match = entry.matches(pid: pid, windowId: wid, launch: epoch)
      return match == (n & 11 == 0) ? nil : "incorrect restore authorization"
    }
    PBT.forAll("PROP-IDENTITY-04", "Closing A retains B's saved geometry across refusal, stale return and retry",
               adversarialSeeds: [0,1,2,3], generate: { $0.nextInt(in: 0...100000) },
               shrink: PBTShrink.int) { n in
      let bounds = WindowBounds(x: 0, y: 0, width: 800, height: 600)
      func entities(_ ids: [Int], previous: [StageEntity]) -> [StageEntity] {
        let wins = ids.map { AppWindowInfo(windowId:$0, title:"Doc", bounds:bounds, pid:42) }
        let app = RunningApp(pid:42, name:"Editor", bundleId:"example.editor", appPath:"", isActive:true,
          windowCount:wins.count, primaryWindowId:ids.first, windowTitle:"Doc", bounds:bounds, windows:wins)
        return EntityMerger.merge(.init(agents:[],runningApps:[app],messages:[],runningAgentIds:[],
          windowAliases:[:],lastActiveAtById:[:],projectRoot:"/",now:1,
          windowOwners:EntityMerger.WindowOwners(previous))).entities
      }
      let first = entities([n+1,n+2],previous:[])
      var state = BorrowJournalStateMachine()
      for e in first {
        let x = e.windowId == n+1 ? -700.0 : 750.0
        let entry = BorrowJournalEntry(entityId:e.id,pid:42,bundleId:e.bundleId,windowTitle:"Doc",
          x:x,y:0,width:700,height:500,windowId:e.windowId)
        guard state.recordBorrow(entry) else { return "duplicate journal" }
      }
      guard let b = entities([n+2],previous:first).first, let entry = state.activeJournals[b.id],
            entry.x == 750, entry.matches(pid:b.pid, windowId:b.windowId, launch:nil) else { return "wrong original" }
      guard !state.acknowledgeRestore(entry, succeeded:false, current:true),
            !state.acknowledgeRestore(entry, succeeded:true, current:false),
            state.commitDiskSync(expectedEpoch:state.journalEpoch), state.diskSnapshot[b.id] == entry,
            state.acknowledgeRestore(entry, succeeded:true, current:true),
            !state.acknowledgeRestore(entry, succeeded:true, current:true),
            state.activeJournals.count == 1, state.activeJournals.values.first?.x == -700 else {
        return "retry not isolated"
      }
      return nil
    }
    PBT.forAll("PROP-DELIVERY-01", "Any failed write, clipboard replacement, focus loss or cancellation blocks dispatch",
               adversarialSeeds: Array(0..<16), generate: { $0.nextInt(in: 0...100000) },
               shrink: PBTShrink.int) { n in
      let allowed = DirectInputInjector.mayPostKey(wrotePayload: n & 1 == 0, expected: n,
        observed: n + (n & 2), front: n & 4 == 0, cancelled: n & 8 != 0)
      return allowed == (n % 16 == 0) ? nil : "dispatch violated a precondition"
    }
    PBT.forAll("PROP-DELIVERY-02", "No promise of receipt or clipboard fallback on failed dispatch",
               adversarialSeeds: Array(0..<12), generate: { $0.nextInt(in: 0...10000) },
               shrink: PBTShrink.int) { n in
      let style = SendKeyStyle.allCases[n % 3]
      let auth = n & 1 != 0
      let ok = !auth && n & 2 != 0
      let text = MissionStore.deliveryNotice((ok, auth), style: style, target: "应用")
      if text.contains("已复制") || text.contains("已直发") { return "unverified receipt" }
      if !ok { return text.hasPrefix(auth ? "未投递" : "投递中断") ? nil : "wrong failure state" }
      return text.contains(style == .pasteOnly ? "粘贴" : "快捷键") ? nil : "wrong dispatch kind"
    }
    let store = MissionStore()
    store.messages = [StoredMessage(id:"m", entityId:"a", subId:"", role:"assistant", author:"A",
      text:"one\ntwo", timeLabel:"", status:"done", progress:nil, attachments:nil, createdAt:1)]
    PBT.forAll("PROP-HEADER-01", "The inline composer fits the 42pt rail for CLI and desktop targets",
               iterations: 30, adversarialSeeds: [0, 1, 2, 3],
               generate: { $0.nextInt(in: 0...480) }, shrink: PBTShrink.int) { n in
      let cli = n % 2 == 1
      store.isAccessibilityAuthorized = n % 4 >= 2
      let entity = StageEntity(id:"a",baseId:"a",pid:42,name:"示例 App",kind:cli ? .agent : .desktopApp,
        bundleId:cli ? BundleID.ompCLI : BundleID.chrome,appPath:nil,cliCommand:nil,cwd:nil,modeLabel:"",
        windowId:nil,windowTitle:"",windowBounds:nil,windowBadge:nil,windowCount:cli ? 0 : 1,
        isActive:true,lastActiveAt:0,isRunning:true,isStreaming:cli,unreadCount:0,summary:"",activeSubId:"")
      let view = FloatingHUDComposer(entity: entity, compact: true, shortPlaceholder: true)
        .environmentObject(store).frame(width: CGFloat(220 + n / 4))
      let host = NSHostingView(rootView: view)
      host.layoutSubtreeIfNeeded()
      let h = host.fittingSize.height
      return h > 0 && h <= 42 ? nil : "height outside inline budget: \(h)"
    }
  }
}
