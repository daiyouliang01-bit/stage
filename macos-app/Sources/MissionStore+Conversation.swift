import Cocoa
import Foundation
import os
import SwiftUI
import Observation

enum DeliveryPhase: String {
  case notStarted, needsAuthorization, unsafeClipboard, interrupted
  case pastePosted, interruptedAfterPaste, shortcutPosted, noteInterrupted

  var dispatched: Bool { self == .pastePosted || self == .shortcutPosted }
  var legacyResult: (ok: Bool, needsAuth: Bool) { (dispatched, self == .needsAuthorization) }
}

@MainActor @Observable
final class DeliveryCoordinator {
  struct Target: Hashable {
    let id, subId, bundle: String
    let pid: Int
    let window: Int?
    init(_ entity: StageEntity) {
      id = entity.id; subId = entity.activeSubId; bundle = entity.bundleId
      pid = entity.pid; window = entity.windowId
    }
  }
  final class Request {
    let target: Target
    var task: Task<Void, Never>?
    var onCancel: (() -> Void)?
    init(_ target: Target) { self.target = target }
  }
  private var active: [String: Request] = [:]
  struct DraftKey: Hashable {
    let target: Target
    let attachment: String?
  }
  private var drafts: [DraftKey: String] = [:]
  @ObservationIgnored private var draftOrder: [DraftKey] = []
  @ObservationIgnored var finderTask: Task<Void, Never>?
  @ObservationIgnored var refreshTasks: [String: Task<Void, Never>] = [:]

  func draft(_ target: Target, attachment: String? = nil) -> Binding<String> {
    let key = DraftKey(target: target, attachment: attachment)
    return Binding(get: { self.drafts[key] ?? "" }, set: { value in
      self.draftOrder.removeAll { $0 == key }
      if !value.isEmpty { self.draftOrder.append(key) }
      while self.draftOrder.count > 64 { self.drafts[self.draftOrder.removeFirst()] = nil }
      self.drafts[key] = value.isEmpty ? nil : value
    })
  }

  func isBusy(_ id: String) -> Bool { active[id] != nil }
  func begin(_ target: Target) -> Request? {
    guard !isBusy(target.id) else { return nil }
    refreshTasks.removeValue(forKey: target.id)?.cancel()
    let request = Request(target)
    active[target.id] = request
    return request
  }
  func owns(_ request: Request) -> Bool { active[request.target.id] === request }
  @discardableResult
  func finish(_ request: Request) -> Bool {
    guard owns(request) else { return false }
    active[request.target.id] = nil
    request.task = nil; request.onCancel = nil
    return true
  }
  func cancelAll() {
    let pending = active
    active.removeAll()
    for request in pending.values {
      request.task?.cancel(); request.task = nil
      request.onCancel?(); request.onCancel = nil
    }
    finderTask?.cancel(); finderTask = nil
    refreshTasks.values.forEach { $0.cancel() }
    refreshTasks.removeAll()
    DirectInputInjector.restorePendingClipboard()
  }
}


extension MissionStore {
  private static let maxInMemoryMessagesGlobal = 2000
  private static let maxInMemoryMessagesPerEntity = 200
  private nonisolated static let uniqueIdSeq = OSAllocatedUnfairLock<UInt64>(initialState: 0)
  nonisolated static func makeUniqueId(prefix: String, nowMs: Int64) -> String { "\(prefix)-\(nowMs)-\(uniqueIdSeq.withLock { $0 &+= 1; return $0 })" }
  func sendKeyStyle(for entityId: String) -> SendKeyStyle { sendKeyStyles[entityId] ?? .enter }
  func cycleSendKeyStyle(for entityId: String) { sendKeyStyles[entityId] = sendKeyStyle(for: entityId).next; storage.saveSetting(key: "send_key_styles", value: sendKeyStyles) }
  func messages(for entity: StageEntity) -> [StoredMessage] { messages.filter { $0.entityId == entity.id && $0.subId == entity.activeSubId } }
  func cancelAgentRun(_ entityId: String) { agentRunner.cancel(entityId: entityId); runningAgentIds = agentRunner.runningEntityIds; showToast("已请求中断当前执行") }
  func toggleTodo(_ id: String) { todos = storage.toggleTodo(id: id) }
  func deleteTodo(_ id: String) { todos = storage.deleteTodo(id: id) }
  func seedInitialWorkbenches() { workbenches = Self.universalInitialWorkbenches() }
  func seedDefaultShortcuts(includeInstalledOptional: Bool = false) { shortcuts = Self.universalDefaultShortcuts { bid, _ in includeInstalledOptional ? AppBundleLocator.appPath(bundleId: bid) : nil } }
  func toggleWorkbench(_ id: String? = nil) { activeWorkbenchId = (activeWorkbenchId == nil) ? (id ?? workbenches.first?.id ?? "wb-code") : nil; if activeWorkbenchId != nil { todosOpen = false } }
  func toggleTodosDrawer() { todosOpen.toggle(); if todosOpen { activeWorkbenchId = nil } }
  func bindCompanionHost(_ entityId: String) { if companionHostId != entityId { companionHostId = entityId }; storage.saveSetting(key: "companion_host_id", value: entityId) }
  private func pruneInMemoryMessagesIfNeeded(entityId: String, subId: String) {
    var perCount = 0
    for m in messages where m.entityId == entityId && m.subId == subId { perCount += 1 }
    if perCount > Self.maxInMemoryMessagesPerEntity {
      var toDrop = perCount - Self.maxInMemoryMessagesPerEntity
      messages.removeAll { m in
        guard toDrop > 0, m.entityId == entityId, m.subId == subId else { return false }
        toDrop -= 1; return true
      }
    }
    if messages.count > Self.maxInMemoryMessagesGlobal {
      messages.removeFirst(messages.count - Self.maxInMemoryMessagesGlobal)
    }
  }
  private func appendAndPersist(_ msg: StoredMessage) {
    let capped = StoredMessage(id: msg.id, entityId: msg.entityId, subId: msg.subId, role: msg.role, author: msg.author, text: StorageService.capMessageText(msg.text), timeLabel: msg.timeLabel, status: msg.status, progress: msg.progress, attachments: msg.attachments, createdAt: msg.createdAt)
    if let i = messages.firstIndex(where: { $0.id == capped.id }) { messages[i] = capped } else { messages.append(capped); pruneInMemoryMessagesIfNeeded(entityId: capped.entityId, subId: capped.subId) }
    storage.insertMessage(capped); recomputeEntities()
  }

  @discardableResult
  func sendMessage(to entity: StageEntity, text: String, attachments: [String] = [], autoActivate: Bool = false) -> Bool {
    guard !hasShutDown else { return false }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines); guard !trimmed.isEmpty else { return false }
    if entity.kind == .agent && entity.windowCount == 0 && entity.hasCliRunner {
      guard !isScreenAsleep, !agentRunner.runningEntityIds.contains(entity.id) else {
        if !isScreenAsleep { showToast("已有任务运行中，请先等待或中断") }
        return false
      }
      let nowMsInt = Int64(Date().timeIntervalSince1970 * 1000), nowMs = Double(nowMsInt)
      let messageId = Self.makeUniqueId(prefix: "msg", nowMs: nowMsInt)
      // The CLI receives file paths in its prompt and does not need the system clipboard.
      appendAndPersist(StoredMessage(id: messageId, entityId: entity.id, subId: entity.activeSubId, role: entity.kind == .agent ? "user" : "me", author: "我", text: trimmed, timeLabel: nowHHMM(), status: "notStarted", progress: nil, attachments: attachments.isEmpty ? nil : attachments, createdAt: nowMs))
      let prompt = attachments.isEmpty ? trimmed : "\(trimmed)\n\n[附件文件]: \(attachments.joined(separator: ", "))", replyId = Self.makeUniqueId(prefix: "msg", nowMs: nowMsInt)
      appendAndPersist(StoredMessage(id: replyId, entityId: entity.id, subId: entity.activeSubId, role: "assistant", author: entity.name, text: "正在本机执行 CLI 任务…", timeLabel: nowHHMM(), status: "streaming", progress: 12, attachments: nil, createdAt: nowMs + 2))
      var done = false, lastPersist: TimeInterval = 0, lastUIUpdate: TimeInterval = 0
      let started = agentRunner.runPrompt(
        entityId: entity.id, bundleId: entity.bundleId, cliCommand: entity.cliCommand, prompt: prompt, cwd: entity.cwd ?? projectRoot,
        onChunk: { [weak self] chunk in
          guard let self, !self.hasShutDown, !done else { return }
          let now = ProcessInfo.processInfo.systemUptime
          let body = chunk.isEmpty ? "正在生成响应…" : StorageService.capMessageText(chunk)
          if now - lastUIUpdate >= 0.25 {
            lastUIUpdate = now
            if let i = self.messages.firstIndex(where: { $0.id == replyId }), self.messages[i].text != body {
              self.messages[i].text = body; self.messages[i].status = "streaming"; self.messages[i].progress = 60
            }
          }
          if now - lastPersist >= 1.5 { lastPersist = now; self.storage.updateMessage(id: replyId, text: body, status: "streaming", progress: 60) }
          if self.runningAgentIds != self.agentRunner.runningEntityIds { self.runningAgentIds = self.agentRunner.runningEntityIds }
        },
        onDone: { [weak self] finalTxt, ok, _ in
          guard let self, !self.hasShutDown, !done else { return }; done = true
          let capped = StorageService.capMessageText(finalTxt), st = ok ? "final" : "error"
          if let i = self.messages.firstIndex(where: { $0.id == replyId }) { self.messages[i].text = capped; self.messages[i].status = st; self.messages[i].progress = 100 }
          self.storage.updateMessage(id: replyId, text: capped, status: st, progress: 100); self.runningAgentIds = self.agentRunner.runningEntityIds; self.recomputeEntities()
        }
      )
      let status = started ? "final" : "error"
      if let i = messages.firstIndex(where: { $0.id == messageId }) { messages[i].status = status }
      storage.updateMessage(id: messageId, text: trimmed, status: status, progress: nil)
      if started {
        runningAgentIds = agentRunner.runningEntityIds; recomputeEntities()
        return true
      } else {
        done = true
        let errText = "未找到可执行 CLI，请检查命令配置"
        if let i = messages.firstIndex(where: { $0.id == replyId }) { messages[i].text = errText; messages[i].status = "error"; messages[i].progress = 100 }
        storage.updateMessage(id: replyId, text: errText, status: "error", progress: 100)
        runningAgentIds = agentRunner.runningEntityIds; recomputeEntities()
        showToast(errText)
        return false
      }
    }
    return enqueueDelivery(to: entity, payload: .text(trimmed), body: trimmed, attachments: attachments)
  }

  @discardableResult
  private func enqueueDelivery(to entity: StageEntity, payload: DirectInputInjector.Payload, body: String,
                               attachments: [String], note: String = "") -> Bool {
    guard !hasShutDown, !isScreenAsleep, let current = latestWindow(for: entity),
          current.activeSubId == entity.activeSubId, current.pid > 0, (current.windowId ?? 0) > 0 else {
      if !hasShutDown && !isScreenAsleep { showToast("未投递，请重新选择目标窗口") }
      return false
    }
    guard let request = delivery.begin(.init(current)) else {
      showToast("正在向「\(entity.name)」投递，请勿重复提交")
      return false
    }
    let style = sendKeyStyle(for: entity.id), onStage = isPerimeterStageActive
    let now = Int64(Date().timeIntervalSince1970 * 1000), id = Self.makeUniqueId(prefix: "msg", nowMs: now)
    appendAndPersist(StoredMessage(id: id, entityId: entity.id, subId: entity.activeSubId,
      role: entity.kind == .agent ? "user" : "me", author: "我", text: body, timeLabel: nowHHMM(),
      status: DeliveryPhase.notStarted.rawValue, progress: nil, attachments: attachments.isEmpty ? nil : attachments, createdAt: Double(now)))
    var lastPhase = DeliveryPhase.notStarted
    let record: (DeliveryPhase) -> Void = { [weak self] phase in
      guard let self, phase != lastPhase else { return }
      lastPhase = phase
      if let i = self.messages.firstIndex(where: { $0.id == id }) { self.messages[i].status = phase.rawValue }
      self.storage.updateMessage(id: id, text: body, status: phase.rawValue, progress: nil)
    }
    request.onCancel = { if lastPhase == .notStarted { record(.interrupted) } }
    request.task = Task { [weak self] in
      guard let self, self.delivery.owns(request) else { return }
      @MainActor func isCurrent() -> Bool {
        !self.hasShutDown && !self.isScreenAsleep && self.delivery.owns(request) &&
          self.latestWindow(for: current)?.activeSubId == current.activeSubId
      }
      let result = await DirectInputInjector.deliver(payload, bundleId: current.bundleId, keyStyle: style,
        shelf: self.shelfService, title: current.windowTitle, bounds: current.windowBounds,
        returnFocus: !onStage, elevate: !onStage, pid: current.pid, windowId: current.windowId,
        note: note, isCurrent: isCurrent, progress: record)
      let stillCurrent = isCurrent()
      guard self.delivery.finish(request), !self.hasShutDown else { return }
      record(result)
      guard !self.isScreenAsleep, !Task.isCancelled else { return }
      self.showToast(Self.deliveryNotice(result, target: entity.name))
      guard result.dispatched && stillCurrent else { return }
      if onStage && self.isPerimeterStageActive { self.perimeterStage.keepFrontTiledAppAboveBackdrop() }
      self.refreshAfterDelivery(current)
    }
    return true
  }

  private func refreshAfterDelivery(_ entity: StageEntity) {
    delivery.refreshTasks[entity.id] = Task { [weak self] in
      defer { if !Task.isCancelled { self?.delivery.refreshTasks[entity.id] = nil } }
      @MainActor func current() -> Bool {
        !Task.isCancelled && self?.hasShutDown == false && self?.isScreenAsleep == false &&
          self?.latestWindow(for: entity)?.activeSubId == entity.activeSubId
      }
      try? await Task.sleep(nanoseconds: 350_000_000)
      guard current() else { return }
      await self?.captureService.captureImmediate(for: entity.id)
      guard current() else { return }
      self?.digestService.refreshImmediate(for: entity.id)
      try? await Task.sleep(nanoseconds: 850_000_000)
      guard current() else { return }
      self?.digestService.refreshImmediate(for: entity.id)
    }
  }

  func addTodo(title: String, projectDir: String, assignee: StageEntity, dispatchNow: Bool) {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines); guard !trimmed.isEmpty else { return }
    let dir = projectDir.trimmingCharacters(in: .whitespacesAndNewlines), target = dir.isEmpty ? projectRoot : dir, nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    todos = storage.upsertTodo(TodoTask(id: Self.makeUniqueId(prefix: "td", nowMs: nowMs), title: trimmed, projectDir: target, assigneeId: assignee.id, assigneeName: assignee.name, status: "queued", createdAt: nowHHMM(), updatedAt: Double(nowMs)))
    if dispatchNow {
      if sendMessage(to: assignee, text: "【待办派发】\(trimmed)\n工作目录：\(target)") { showToast("已保存待办并请求派发给 \(assignee.name)") }
    } else { showToast("已保存待办任务") }
  }

  func registerCustomAgent(name: String, bundleId: String, appPath: String, cliCommand: String, modeLabel: String, cwd: String) {
    systemService.registerCustomAgent(name: name, bundleId: bundleId, appPath: appPath, cliCommand: cliCommand, modeLabel: modeLabel, cwd: cwd)
    discoveredAgents = systemService.discoverAllAgents(runningApps: runningApps); recomputeEntities(); showToast("已登记新 Agent：\(name)")
  }

  func deliverPayloadToEntity(entity: StageEntity, filePath: String?, image: NSImage?, text: String?, note: String = "") {
    guard !hasShutDown, !isScreenAsleep else { return }
    let noteText = note.trimmingCharacters(in: .whitespacesAndNewlines)
    lastSendTargetId = entity.id
    let withNote: (String) -> String = { noteText.isEmpty ? $0 : "\(noteText)\n\n\($0)" }
    if entity.kind == .agent && entity.windowCount == 0 && entity.hasCliRunner {
      let prompt = filePath.map { "请处理文件：\($0)" } ?? text ?? ""
      sendMessage(to: entity, text: withNote(prompt), attachments: filePath.map { [$0] } ?? [])
    } else if let path = filePath, entity.kind == .agent {
      sendMessage(to: entity, text: withNote(path))
    } else if let path = filePath {
      let url = URL(fileURLWithPath: path)
      // Clipboard shelf images are thumbnails. Always dispatch the original file or its full resolution image.
      let loaded = ["png", "jpg", "jpeg", "webp", "gif"].contains(url.pathExtension.lowercased()) ? NSImage(contentsOf: url) : nil
      enqueueDelivery(to: entity, payload: loaded.map(DirectInputInjector.Payload.image) ?? .file(url),
                      body: withNote(url.lastPathComponent), attachments: [path], note: noteText)
    } else if let image {
      enqueueDelivery(to: entity, payload: .image(image), body: withNote("[图片]"), attachments: [], note: noteText)
    } else {
      sendMessage(to: entity, text: withNote(text ?? ""))
    }
  }

  nonisolated static func deliveryNotice(_ result: (ok: Bool, needsAuth: Bool), style: SendKeyStyle, target: String) -> String {
    let phase: DeliveryPhase = result.needsAuth ? .needsAuthorization : (!result.ok ? .interrupted : (style == .pasteOnly ? .pastePosted : .shortcutPosted))
    return deliveryNotice(phase, target: target)
  }

  nonisolated static func deliveryNotice(_ phase: DeliveryPhase, target: String) -> String {
    switch phase {
    case .notStarted: return "未投递，请重新选择目标窗口"
    case .needsAuthorization: return "未投递，请在系统设置中开启辅助功能权限"
    case .unsafeClipboard: return "未投递，无法完整保存剪贴板内容"
    case .interrupted: return "投递中断，请检查「\(target)」的窗口和输入框"
    case .interruptedAfterPaste: return "已发出粘贴指令，未触发发送快捷键，请检查「\(target)」"
    case .noteInterrupted: return "已向「\(target)」发出附件指令，附言中断，请勿重复发送"
    case .pastePosted: return "已向「\(target)」发出粘贴指令，请在目标应用确认"
    case .shortcutPosted: return "已触发「\(target)」发送快捷键，请在目标应用确认"
    }
  }

  nonisolated static func universalInitialWorkbenches() -> [CompanionWorkbench] {
    [
      CompanionWorkbench(id: "wb-code", name: "开发工作台", subtitle: "通用工程快捷指令 · 手动触发", items: [
        CompanionItem(id: "cd-1", title: "代码审查与边界检查", subtitle: "定位潜在缺陷、空值与并发隐患", tag: "审查", payloadText: "请审查当前改动，重点检查边界条件、错误处理、并发安全与性能回归，并给出最小可行修复建议。"),
        CompanionItem(id: "cd-2", title: "补齐回归测试", subtitle: "围绕核心不变量编写自动化测试", tag: "测试", payloadText: "请为当前模块的关键路径与边界输入编写可重复执行的单元测试或属性测试。"),
      ]),
      CompanionWorkbench(id: "wb-writing", name: "写作与文档", subtitle: "通用文案与总结 · 手动触发", items: [
        CompanionItem(id: "wr-1", title: "精炼润色", subtitle: "保留原意，提升结构清晰度", tag: "润色", payloadText: "请在不改变核心含义与事实的前提下，精炼以下内容的表达结构并消除冗余。"),
        CompanionItem(id: "wr-2", title: "提炼行动清单", subtitle: "提炼结论、风险与下一步", tag: "摘要", payloadText: "请将当前上下文整理为简洁要点：核心结论、待确认风险与按优先级排列的下一步行动。"),
      ]),
      CompanionWorkbench(id: "wb-research", name: "调研与拆解", subtitle: "通用方案比选 · 手动触发", items: [
        CompanionItem(id: "rs-1", title: "多方案权衡矩阵", subtitle: "对比复杂度、成本与可维护性", tag: "分析", payloadText: "请针对当前问题列出 2–3 个可行方案，从实现复杂度、运行开销与长期维护成本做结构化对比。"),
        CompanionItem(id: "rs-2", title: "分步拆解执行计划", subtitle: "拆分为可独立验证的小步骤", tag: "规划", payloadText: "请将当前目标拆解为顺序清晰、每步均有明确验收标准的执行计划。"),
      ]),
    ]
  }
  nonisolated static func universalDefaultShortcuts(installedLookup: (String, String) -> String?) -> [DockShortcutItem] {
    var items: [DockShortcutItem] = [.init(id: "sc-finder", type: .app, label: "访达", expanded: false, appPath: "/System/Library/CoreServices/Finder.app", bundleId: BundleID.finder)]
    for s in [("sc-chrome", DockShortcutItem.ItemType.app, "Chrome", false, BundleID.chrome, Optional(EntityID.chrome)), ("sc-magpie", .magpie, "Magpie 路由·额度", true, BundleID.magpie, nil), ("sc-flclash", .flclash, "FlClash 节点", true, BundleID.flclash, nil)] {
      if let p = installedLookup(s.4, "") { items.append(.init(id: s.0, type: s.1, label: s.2, expanded: s.3, appPath: p, bundleId: s.4, entityId: s.5)) }
    }
    return items + [.init(id: "sc-pulse", type: .systemPulse, label: "算力·内存", expanded: true), .init(id: "sc-downloads", type: .downloads, label: "下载", expanded: true, appPath: "/System/Library/CoreServices/Finder.app")]
  }
  func fetchFinderSelectionToShelf() {
    guard !hasShutDown, !isScreenAsleep else { return }
    let sys = systemService
    delivery.finderTask?.cancel()
    delivery.finderTask = Task { [weak self] in
      guard !Task.isCancelled else { return }
      let ps = await Task.detached(priority: .utility) { sys.getFinderSelectionPaths() }.value
      guard let self, !Task.isCancelled, !self.hasShutDown, !self.isScreenAsleep else { return }
      self.delivery.finderTask = nil
      self.finderSelectedPaths = ps
      ps.forEach { _ = self.shelfService.addFileToShelf(path: $0, pin: true) }
      self.showToast(ps.isEmpty ? "当前访达未选中文件" : "已采集 \(ps.count) 个访达选中项至中转篮")
    }
  }
}
