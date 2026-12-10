import Cocoa
import Foundation
import os
import SwiftUI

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
    let nowMsInt = Int64(Date().timeIntervalSince1970 * 1000), nowMs = Double(nowMsInt)
    appendAndPersist(StoredMessage(id: Self.makeUniqueId(prefix: "msg", nowMs: nowMsInt), entityId: entity.id, subId: entity.activeSubId, role: entity.kind == .agent ? "user" : "me", author: "我", text: trimmed, timeLabel: nowHHMM(), status: "final", progress: nil, attachments: attachments.isEmpty ? nil : attachments, createdAt: nowMs))
    if entity.kind == .agent && entity.windowCount == 0 && entity.hasCliRunner {
      if let att = attachments.first, systemService.copyFileToPasteboard(filePath: att, targetBundleId: entity.bundleId, autoActivate: autoActivate) {
        shelfService.markInternalClipboardWrite()
      }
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
          guard let self, !self.hasShutDown else { return }; done = true
          let capped = StorageService.capMessageText(finalTxt), st = ok ? "final" : "error"
          if let i = self.messages.firstIndex(where: { $0.id == replyId }) { self.messages[i].text = capped; self.messages[i].status = st; self.messages[i].progress = 100 }
          self.storage.updateMessage(id: replyId, text: capped, status: st, progress: 100); self.runningAgentIds = self.agentRunner.runningEntityIds; self.recomputeEntities()
        }
      )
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
    let style = sendKeyStyle(for: entity.id), onStage = isPerimeterStageActive
    let targetPid: Int? = entity.pid > 0 ? entity.pid : nil
    Task { [weak self] in
      guard let self, !self.hasShutDown else { return }
      let res = await DirectInputInjector.injectAndSend(text: trimmed, bundleId: entity.bundleId, keyStyle: style, shelf: self.shelfService, windowTitle: entity.windowTitle, windowBounds: entity.windowBounds, returnFocusToMacStage: !onStage, elevateMacStage: !onStage, pid: targetPid, windowId: entity.windowId)
      guard !self.hasShutDown else { return }
      if onStage && self.isPerimeterStageActive { self.perimeterStage.keepFrontTiledAppAboveBackdrop() }
      if res.needsAuth { self.showToast("已复制到剪贴板！请在系统设置 → 辅助功能勾选 MacStage 以启用无弹窗直发") }
      else if res.ok {
        self.showToast(style == .pasteOnly ? "已自动填入 \(entity.name) 对话框" : "已直发到 \(entity.name) 对话框")
        try? await Task.sleep(nanoseconds: 350_000_000); guard !self.hasShutDown else { return }
        await self.captureService.captureImmediate(for: entity.id); self.digestService.refreshImmediate(for: entity.id)
        try? await Task.sleep(nanoseconds: 850_000_000); guard !self.hasShutDown else { return }
        self.digestService.refreshImmediate(for: entity.id)
      } else { self.showToast("已写入剪贴板，正幕后发送至 \(entity.name)") }
    }
    return true
  }

  func addTodo(title: String, projectDir: String, assignee: StageEntity, dispatchNow: Bool) {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines); guard !trimmed.isEmpty else { return }
    let dir = projectDir.trimmingCharacters(in: .whitespacesAndNewlines), target = dir.isEmpty ? projectRoot : dir, nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    todos = storage.upsertTodo(TodoTask(id: Self.makeUniqueId(prefix: "td", nowMs: nowMs), title: trimmed, projectDir: target, assigneeId: assignee.id, assigneeName: assignee.name, status: dispatchNow ? "running" : "queued", createdAt: nowHHMM(), updatedAt: Double(nowMs)))
    if dispatchNow { sendMessage(to: assignee, text: "【待办派发】\(trimmed)\n工作目录：\(target)"); showToast("已派发待办给 \(assignee.name)") } else { showToast("已保存待办任务") }
  }

  func registerCustomAgent(name: String, bundleId: String, appPath: String, cliCommand: String, modeLabel: String, cwd: String) {
    systemService.registerCustomAgent(name: name, bundleId: bundleId, appPath: appPath, cliCommand: cliCommand, modeLabel: modeLabel, cwd: cwd)
    discoveredAgents = systemService.discoverAllAgents(runningApps: runningApps); recomputeEntities(); showToast("已登记新 Agent：\(name)")
  }

  func deliverPayloadToEntity(entity: StageEntity, filePath: String?, image: NSImage?, text: String?, note: String = "") {
    guard !hasShutDown else { return }
    let style = sendKeyStyle(for: entity.id), noteText = note.trimmingCharacters(in: .whitespacesAndNewlines); lastSendTargetId = entity.id
    let withNote: (String) -> String = { noteText.isEmpty ? $0 : "\(noteText)\n\n\($0)" }
    if entity.kind == .agent && entity.windowCount == 0 && entity.hasCliRunner {
      let prompt = filePath ?? text ?? ""; guard !prompt.isEmpty || !noteText.isEmpty else { return }
      sendMessage(to: entity, text: filePath != nil ? withNote("请处理文件：\(filePath!)") : withNote(prompt), attachments: filePath.map { [$0] } ?? []); return
    }
    let onStage = isPerimeterStageActive
    let targetPid: Int? = entity.pid > 0 ? entity.pid : nil
    Task { [weak self] in
      guard let self, !self.hasShutDown else { return }
      let sendImg: (NSImage, String, String) async -> Void = { img, authMsg, okMsg in
        let res = await DirectInputInjector.sendImage(img, bundleId: entity.bundleId, keyStyle: style, shelf: self.shelfService, windowTitle: entity.windowTitle, windowBounds: entity.windowBounds, returnFocusToMacStage: !onStage, elevateMacStage: !onStage, pid: targetPid, windowId: entity.windowId)
        await self.finishDirectDelivery(entity, onStage, res, authMsg, okMsg, noteText)
      }
      if let img = image, filePath == nil || entity.kind == .desktopApp { await sendImg(img, "已复制图片到剪贴板！请先开启「辅助功能」权限以自动直发", "已将图片直发到 \(entity.name) 对话框") }
      else if let path = filePath {
        if entity.kind == .agent { self.sendMessage(to: entity, text: withNote(path)) }
        else if ["png", "jpg", "jpeg", "webp", "gif"].contains(URL(fileURLWithPath: path).pathExtension.lowercased()), let loaded = NSImage(contentsOfFile: path) { await sendImg(loaded, "已复制图片！请先开启「辅助功能」权限以自动发出", "已向 \(entity.name) 对话框发送图片") }
        else {
          let res = await DirectInputInjector.sendFileURL(URL(fileURLWithPath: path), bundleId: entity.bundleId, keyStyle: style, shelf: self.shelfService, windowTitle: entity.windowTitle, windowBounds: entity.windowBounds, returnFocusToMacStage: !onStage, elevateMacStage: !onStage, pid: targetPid, windowId: entity.windowId)
          await self.finishDirectDelivery(entity, onStage, res, "文件已进剪贴板！开启辅助功能即可自动发出", "已向 \(entity.name) 对话框发送文件", noteText)
        }
      } else if let txt = text, !txt.isEmpty { self.sendMessage(to: entity, text: withNote(txt)) } else if !noteText.isEmpty { self.sendMessage(to: entity, text: noteText) }
    }
  }

  private func finishDirectDelivery(_ entity: StageEntity, _ onStage: Bool, _ res: (ok: Bool, needsAuth: Bool), _ authMsg: String, _ okMsg: String, _ note: String) async {
    guard !hasShutDown else { return }
    if onStage && isPerimeterStageActive { perimeterStage.keepFrontTiledAppAboveBackdrop() }
    if res.needsAuth { showToast(authMsg); return }; guard res.ok else { return }
    showToast(okMsg)
    if !note.isEmpty { try? await Task.sleep(nanoseconds: 450_000_000); guard !hasShutDown else { return }; sendMessage(to: entity, text: note) }
    try? await Task.sleep(nanoseconds: 180_000_000); guard !hasShutDown else { return }; await captureService.captureImmediate(for: entity.id)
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
    let sys = systemService
    Task { [weak self] in
      let ps = await Task.detached(priority: .utility) { sys.getFinderSelectionPaths() }.value
      guard let self, !self.hasShutDown else { return }
      self.finderSelectedPaths = ps
      ps.forEach { _ = self.shelfService.addFileToShelf(path: $0, pin: true) }
      self.showToast(ps.isEmpty ? "当前访达未选中文件" : "已采集 \(ps.count) 个访达选中项至中转篮")
    }
  }
}
