import Cocoa
import Foundation
import os
import SwiftUI

extension MissionStore {
  private nonisolated static let uniqueIdSeq = OSAllocatedUnfairLock<UInt64>(initialState: 0)

  /// Monotonic collision-free ID generator (`BUG-041`).
  nonisolated static func makeUniqueId(prefix: String, nowMs: Int64) -> String {
    let seq = uniqueIdSeq.withLock { n -> UInt64 in n &+= 1; return n }
    return "\(prefix)-\(nowMs)-\(seq)"
  }

  func sendKeyStyle(for entityId: String) -> SendKeyStyle { sendKeyStyles[entityId] ?? .enter }

  func cycleSendKeyStyle(for entityId: String) {
    sendKeyStyles[entityId] = sendKeyStyle(for: entityId).next
    storage.saveSetting(key: "send_key_styles", value: sendKeyStyles)
  }

  func messages(for entity: StageEntity) -> [StoredMessage] {
    messages.filter { $0.entityId == entity.id && $0.subId == entity.activeSubId }
  }

  private func appendAndPersistMessage(_ msg: StoredMessage) {
    if let idx = messages.firstIndex(where: { $0.id == msg.id }) { messages[idx] = msg } else { messages.append(msg) }
    storage.insertMessage(msg)
    recomputeEntities()
  }

  func sendMessage(to entity: StageEntity, text: String, attachments: [String] = [], autoActivate: Bool = false) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    let nowMsInt = Int64(Date().timeIntervalSince1970 * 1000), nowMs = Double(nowMsInt)
    appendAndPersistMessage(StoredMessage(
      id: Self.makeUniqueId(prefix: "msg", nowMs: nowMsInt), entityId: entity.id, subId: entity.activeSubId,
      role: entity.kind == .agent ? "user" : "me", author: "我", text: trimmed, timeLabel: nowHHMM(),
      status: "final", progress: nil, attachments: attachments.isEmpty ? nil : attachments, createdAt: nowMs
    ))

    if entity.kind == .agent && entity.windowCount == 0 && entity.hasCliRunner {
      if let att = attachments.first { _ = systemService.copyFileToPasteboard(filePath: att, targetBundleId: entity.bundleId, autoActivate: autoActivate) }
      let prompt = attachments.isEmpty ? trimmed : "\(trimmed)\n\n[附件文件]: \(attachments.joined(separator: ", "))"
      let replyId = Self.makeUniqueId(prefix: "msg", nowMs: nowMsInt)
      appendAndPersistMessage(StoredMessage(
        id: replyId, entityId: entity.id, subId: entity.activeSubId, role: "assistant", author: entity.name,
        text: "正在本机执行 CLI 任务…", timeLabel: nowHHMM(), status: "streaming", progress: 12, attachments: nil, createdAt: nowMs + 2
      ))
      var done = false, lastPersist: CFAbsoluteTime = 0
      let started = agentRunner.runPrompt(
        entityId: entity.id, bundleId: entity.bundleId, cliCommand: entity.cliCommand, prompt: prompt, cwd: entity.cwd ?? projectRoot,
        onChunk: { [weak self] chunk in
          guard let self, !done else { return }
          let txt = (chunk.count > 1_000_000 ? String(chunk.suffix(1_000_000)) : chunk)
          let body = txt.isEmpty ? "正在生成响应…" : txt
          if let i = self.messages.firstIndex(where: { $0.id == replyId }) { self.messages[i].text = body; self.messages[i].status = "streaming"; self.messages[i].progress = 60 }
          let now = CFAbsoluteTimeGetCurrent()
          if now - lastPersist >= 1.5 { lastPersist = now; self.storage.updateMessage(id: replyId, text: body, status: "streaming", progress: 60) }
          if self.runningAgentIds != self.agentRunner.runningEntityIds { self.runningAgentIds = self.agentRunner.runningEntityIds }
        },
        onDone: { [weak self] finalTxt, ok, _ in
          guard let self else { return }
          done = true
          let capped = finalTxt.count > 1_000_000 ? String(finalTxt.suffix(1_000_000)) : finalTxt
          let st = ok ? "final" : "error"
          if let i = self.messages.firstIndex(where: { $0.id == replyId }) { self.messages[i].text = capped; self.messages[i].status = st; self.messages[i].progress = 100 }
          self.storage.updateMessage(id: replyId, text: capped, status: st, progress: 100)
          self.runningAgentIds = self.agentRunner.runningEntityIds; self.recomputeEntities()
        }
      )
      if started { runningAgentIds = agentRunner.runningEntityIds; recomputeEntities() } else { showToast("未找到可执行 CLI，请检查命令配置") }
      return
    }

    let style = sendKeyStyle(for: entity.id), onStage = perimeterStage.isActive
    Task {
      let res = await DirectInputInjector.injectAndSend(
        text: trimmed, bundleId: entity.bundleId, keyStyle: style, shelf: shelfService,
        windowTitle: entity.windowTitle, windowBounds: entity.windowBounds,
        returnFocusToMacStage: !onStage, elevateMacStage: !onStage
      )
      if onStage { perimeterStage.keepFrontTiledAppAboveBackdrop() }
      if res.needsAuth { showToast("已复制到剪贴板！请在系统设置 → 辅助功能勾选 MacStage 以启用无弹窗直发") }
      else if res.ok {
        showToast(style == .pasteOnly ? "已自动填入 \(entity.name) 对话框" : "已直发到 \(entity.name) 对话框")
        try? await Task.sleep(nanoseconds: 350_000_000)
        await captureService.captureImmediate(for: entity.id); digestService.refreshImmediate(for: entity.id)
        try? await Task.sleep(nanoseconds: 850_000_000); digestService.refreshImmediate(for: entity.id)
      } else { showToast("已写入剪贴板，正幕后发送至 \(entity.name)") }
    }
  }

  func cancelAgentRun(_ entityId: String) {
    agentRunner.cancel(entityId: entityId); runningAgentIds = agentRunner.runningEntityIds; showToast("已请求中断当前执行")
  }

  func addTodo(title: String, projectDir: String, assignee: StageEntity, dispatchNow: Bool) {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    let dir = projectDir.trimmingCharacters(in: .whitespacesAndNewlines), targetDir = dir.isEmpty ? projectRoot : dir
    let nowMsInt = Int64(Date().timeIntervalSince1970 * 1000)
    todos = storage.upsertTodo(TodoTask(
      id: Self.makeUniqueId(prefix: "td", nowMs: nowMsInt), title: trimmed, projectDir: targetDir,
      assigneeId: assignee.id, assigneeName: assignee.name, status: dispatchNow ? "running" : "queued",
      createdAt: nowHHMM(), updatedAt: Double(nowMsInt)
    ))
    if dispatchNow { sendMessage(to: assignee, text: "【待办派发】\(trimmed)\n工作目录：\(targetDir)"); showToast("已派发待办给 \(assignee.name)") }
    else { showToast("已保存待办任务") }
  }

  func toggleTodo(_ id: String) { todos = storage.toggleTodo(id: id) }
  func deleteTodo(_ id: String) { todos = storage.deleteTodo(id: id) }

  func registerCustomAgent(name: String, bundleId: String, appPath: String, cliCommand: String, modeLabel: String, cwd: String) {
    systemService.registerCustomAgent(name: name, bundleId: bundleId, appPath: appPath, cliCommand: cliCommand, modeLabel: modeLabel, cwd: cwd)
    discoveredAgents = systemService.discoverAllAgents(runningApps: runningApps); recomputeEntities(); showToast("已登记新 Agent：\(name)")
  }

  func dropFileToEntity(filePath: String, entity: StageEntity, autoActivate: Bool = false) {
    if systemService.copyFileToPasteboard(filePath: filePath, targetBundleId: entity.bundleId, autoActivate: autoActivate) {
      showToast("文件 \(URL(fileURLWithPath: filePath).lastPathComponent) 已注入剪贴板（目标：\(entity.name)）")
    }
  }

  func deliverPayloadToEntity(entity: StageEntity, filePath: String?, image: NSImage?, text: String?, note: String = "") {
    let style = sendKeyStyle(for: entity.id), noteText = note.trimmingCharacters(in: .whitespacesAndNewlines)
    lastSendTargetId = entity.id
    func withNote(_ body: String) -> String { noteText.isEmpty ? body : "\(noteText)\n\n\(body)" }

    if entity.kind == .agent && entity.windowCount == 0 && entity.hasCliRunner {
      let prompt = filePath ?? text ?? ""
      guard !prompt.isEmpty || !noteText.isEmpty else { return }
      sendMessage(to: entity, text: filePath != nil ? withNote("请处理文件：\(filePath!)") : withNote(prompt), attachments: filePath.map { [$0] } ?? [])
      return
    }

    let onStage = perimeterStage.isActive
    Task {
      let sendImg: (NSImage, String, String) async -> Void = { img, authMsg, okMsg in
        let res = await DirectInputInjector.sendImage(
          img, bundleId: entity.bundleId, keyStyle: style, shelf: self.shelfService,
          windowTitle: entity.windowTitle, windowBounds: entity.windowBounds, returnFocusToMacStage: !onStage, elevateMacStage: !onStage
        )
        await self.finishDirectDelivery(entity: entity, onStage: onStage, res: res, authMsg: authMsg, okMsg: okMsg, noteText: noteText)
      }
      if let img = image, filePath == nil || entity.kind == .desktopApp {
        await sendImg(img, "已复制图片到剪贴板！请先开启「辅助功能」权限以自动直发", "已将图片直发到 \(entity.name) 对话框")
      } else if let path = filePath {
        let isImg = ["png", "jpg", "jpeg", "webp", "gif"].contains(URL(fileURLWithPath: path).pathExtension.lowercased())
        if entity.kind == .agent {
          sendMessage(to: entity, text: withNote(path))
        } else if isImg, let loaded = NSImage(contentsOfFile: path) {
          await sendImg(loaded, "已复制图片！请先开启「辅助功能」权限以自动发出", "已向 \(entity.name) 对话框发送图片")
        } else {
          let res = await DirectInputInjector.sendFileURL(
            URL(fileURLWithPath: path), bundleId: entity.bundleId, keyStyle: style, shelf: shelfService,
            windowTitle: entity.windowTitle, windowBounds: entity.windowBounds, returnFocusToMacStage: !onStage, elevateMacStage: !onStage
          )
          await finishDirectDelivery(entity: entity, onStage: onStage, res: res, authMsg: "文件已进剪贴板！开启辅助功能即可自动发出", okMsg: "已向 \(entity.name) 对话框发送文件", noteText: noteText)
        }
      } else if let txt = text, !txt.isEmpty { sendMessage(to: entity, text: withNote(txt)) }
      else if !noteText.isEmpty { sendMessage(to: entity, text: noteText) }
    }
  }

  private func finishDirectDelivery(entity: StageEntity, onStage: Bool, res: (ok: Bool, needsAuth: Bool), authMsg: String, okMsg: String, noteText: String) async {
    if onStage { perimeterStage.keepFrontTiledAppAboveBackdrop() }
    if res.needsAuth { showToast(authMsg); return }
    guard res.ok else { return }
    showToast(okMsg)
    if !noteText.isEmpty { try? await Task.sleep(nanoseconds: 450_000_000); sendMessage(to: entity, text: noteText) }
    try? await Task.sleep(nanoseconds: 180_000_000)
    await captureService.captureImmediate(for: entity.id)
  }
}
