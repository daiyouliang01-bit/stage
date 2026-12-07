import Cocoa
import Foundation
import SwiftUI

// 会话与投递：发送消息、CLI Agent 运行、待办、文件/文本投递到外部 App。
// 存储属性仍定义在 MissionStore.swift。

extension MissionStore {
  func sendKeyStyle(for entityId: String) -> SendKeyStyle {
    sendKeyStyles[entityId] ?? .enter
  }

  func cycleSendKeyStyle(for entityId: String) {
    let next = sendKeyStyle(for: entityId).next
    sendKeyStyles[entityId] = next
    storage.saveSetting(key: "send_key_styles", value: sendKeyStyles)
  }

  func messages(for entity: StageEntity) -> [StoredMessage] {
    let sub = entity.activeSubId
    return messages.filter { $0.entityId == entity.id && $0.subId == sub }
  }

  private func appendAndPersistMessage(_ msg: StoredMessage) {
    if let idx = messages.firstIndex(where: { $0.id == msg.id }) {
      messages[idx] = msg
    } else {
      messages.append(msg)
    }
    storage.insertMessage(msg)
    recomputeEntities()
  }

  func sendMessage(
    to entity: StageEntity,
    text: String,
    attachments: [String] = [],
    autoActivate: Bool = false
  ) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }

    let nowMs = Double(Int64(Date().timeIntervalSince1970 * 1000))
    let userMsg = StoredMessage(
      id: "msg-\(Int64(nowMs))-\(Int.random(in: 100...999))",
      entityId: entity.id,
      subId: entity.activeSubId,
      role: entity.kind == .agent ? "user" : "me",
      author: "我",
      text: trimmed,
      timeLabel: nowHHMM(),
      status: "final",
      progress: nil,
      attachments: attachments.isEmpty ? nil : attachments,
      createdAt: nowMs
    )
    appendAndPersistMessage(userMsg)

    let isPureCli = (entity.kind == .agent && entity.windowCount == 0 && entity.hasCliRunner)

    if isPureCli {
      if let firstAtt = attachments.first {
        _ = systemService.copyFileToPasteboard(filePath: firstAtt, targetBundleId: entity.bundleId, autoActivate: autoActivate)
      }
      let prompt = attachments.isEmpty ? trimmed : "\(trimmed)\n\n[附件文件]: \(attachments.joined(separator: ", "))"
      let replyId = "msg-\(Int64(Date().timeIntervalSince1970 * 1000))-\(Int.random(in: 100...999))"
      let initialReply = StoredMessage(
        id: replyId,
        entityId: entity.id,
        subId: entity.activeSubId,
        role: "assistant",
        author: entity.name,
        text: "正在本机执行 CLI 任务…",
        timeLabel: nowHHMM(),
        status: "streaming",
        progress: 12,
        attachments: nil,
        createdAt: nowMs + 2
      )
      appendAndPersistMessage(initialReply)

      var streamFinished = false
      var lastPersistAt: CFAbsoluteTime = 0
      let started = agentRunner.runPrompt(
        entityId: entity.id,
        bundleId: entity.bundleId,
        cliCommand: entity.cliCommand,
        prompt: prompt,
        cwd: entity.cwd ?? projectRoot,
        onChunk: { [weak self] chunk in
          guard let self, !streamFinished else { return }
          let capped = chunk.count > 1_000_000 ? String(chunk.suffix(1_000_000)) : chunk
          let txt = capped.isEmpty ? "正在生成响应…" : capped
          if let idx = self.messages.firstIndex(where: { $0.id == replyId }) {
            self.messages[idx].text = txt
            self.messages[idx].status = "streaming"
            self.messages[idx].progress = 60
          }
          let now = CFAbsoluteTimeGetCurrent()
          if now - lastPersistAt >= 1.5 {
            lastPersistAt = now
            self.storage.updateMessage(id: replyId, text: txt, status: "streaming", progress: 60)
          }
          let nextRunning = self.agentRunner.runningEntityIds
          if self.runningAgentIds != nextRunning {
            self.runningAgentIds = nextRunning
          }
        },
        onDone: { [weak self] finalTxt, ok, _ in
          guard let self else { return }
          streamFinished = true
          let capped = finalTxt.count > 1_000_000 ? String(finalTxt.suffix(1_000_000)) : finalTxt
          let st = ok ? "final" : "error"
          if let idx = self.messages.firstIndex(where: { $0.id == replyId }) {
            self.messages[idx].text = capped
            self.messages[idx].status = st
            self.messages[idx].progress = 100
          }
          self.storage.updateMessage(id: replyId, text: capped, status: st, progress: 100)
          self.runningAgentIds = self.agentRunner.runningEntityIds
          self.recomputeEntities()
        }
      )
      if started {
        runningAgentIds = agentRunner.runningEntityIds
        recomputeEntities()
      } else {
        showToast("未找到可执行 CLI，请检查命令配置")
      }
      return
    }

    let style = sendKeyStyle(for: entity.id)
    // 聚焦/连排里目标窗口就在舞台上：发完留在目标 App，不把 MacStage 切回前台（否则背景窗会盖住真窗口），
    // 也不把 MacStage 的窗口临时提到最上层
    let onStage = perimeterStage.isActive
    Task {
      let res = await DirectInputInjector.injectAndSend(
        text: trimmed,
        bundleId: entity.bundleId,
        keyStyle: style,
        shelf: shelfService,
        windowTitle: entity.windowTitle,
        windowBounds: entity.windowBounds,
        returnFocusToMacStage: !onStage,
        elevateMacStage: !onStage
      )
      if onStage {
        perimeterStage.keepFrontTiledAppAboveBackdrop()
      }
      if res.needsAuth {
        showToast("已复制到剪贴板！请在系统设置 → 辅助功能勾选 MacStage 以启用无弹窗直发")
      } else if res.ok {
        showToast(style == .pasteOnly ? "已自动填入 \(entity.name) 对话框" : "已直发到 \(entity.name) 对话框")
        try? await Task.sleep(nanoseconds: 350_000_000)
        await captureService.captureImmediate(for: entity.id)
        digestService.refreshImmediate(for: entity.id)
        try? await Task.sleep(nanoseconds: 850_000_000)
        digestService.refreshImmediate(for: entity.id)
      } else {
        showToast("已写入剪贴板，正幕后发送至 \(entity.name)")
      }
    }
  }

  func cancelAgentRun(_ entityId: String) {
    agentRunner.cancel(entityId: entityId)
    runningAgentIds = agentRunner.runningEntityIds
    showToast("已请求中断当前执行")
  }

  func addTodo(title: String, projectDir: String, assignee: StageEntity, dispatchNow: Bool) {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    let dir = projectDir.trimmingCharacters(in: .whitespacesAndNewlines)
    let targetDir = dir.isEmpty ? projectRoot : dir
    let nowMs = Double(Int64(Date().timeIntervalSince1970 * 1000))
    let record = TodoTask(
      id: "td-\(Int64(nowMs))",
      title: trimmed,
      projectDir: targetDir,
      assigneeId: assignee.id,
      assigneeName: assignee.name,
      status: dispatchNow ? "running" : "queued",
      createdAt: nowHHMM(),
      updatedAt: nowMs
    )
    todos = storage.upsertTodo(record)
    if dispatchNow {
      sendMessage(to: assignee, text: "【待办派发】\(trimmed)\n工作目录：\(targetDir)")
      showToast("已派发待办给 \(assignee.name)")
    } else {
      showToast("已保存待办任务")
    }
  }

  func toggleTodo(_ id: String) {
    todos = storage.toggleTodo(id: id)
  }

  func deleteTodo(_ id: String) {
    todos = storage.deleteTodo(id: id)
  }

  func registerCustomAgent(
    name: String,
    bundleId: String,
    appPath: String,
    cliCommand: String,
    modeLabel: String,
    cwd: String
  ) {
    systemService.registerCustomAgent(
      name: name,
      bundleId: bundleId,
      appPath: appPath,
      cliCommand: cliCommand,
      modeLabel: modeLabel,
      cwd: cwd
    )
    discoveredAgents = systemService.discoverAllAgents(runningApps: runningApps)
    recomputeEntities()
    showToast("已登记新 Agent：\(name)")
  }

  func dropFileToEntity(filePath: String, entity: StageEntity, autoActivate: Bool = false) {
    let ok = systemService.copyFileToPasteboard(
      filePath: filePath,
      targetBundleId: entity.bundleId,
      autoActivate: autoActivate
    )
    if ok {
      let filename = URL(fileURLWithPath: filePath).lastPathComponent
      showToast("文件 \(filename) 已注入剪贴板（目标：\(entity.name)）")
    }
  }

  func deliverPayloadToEntity(
    entity: StageEntity,
    filePath: String?,
    image: NSImage?,
    text: String?,
    note: String = ""
  ) {
    let style = sendKeyStyle(for: entity.id)
    let isPureCli = (entity.kind == .agent && entity.windowCount == 0 && entity.hasCliRunner)
    // 附带的一句话：文本/CLI/Agent 路径并入同一条消息；图片与文件先发内容，再单独发这句话
    let noteText = note.trimmingCharacters(in: .whitespacesAndNewlines)
    lastSendTargetId = entity.id
    func withNote(_ body: String) -> String { noteText.isEmpty ? body : "\(noteText)\n\n\(body)" }

    if isPureCli {
      let prompt = filePath ?? text ?? ""
      guard !prompt.isEmpty || !noteText.isEmpty else { return }
      sendMessage(
        to: entity,
        text: filePath != nil ? withNote("请处理文件：\(filePath!)") : withNote(prompt),
        attachments: filePath != nil ? [filePath!] : []
      )
      return
    }

    let onStage = perimeterStage.isActive
    Task {
      if let img = image, filePath == nil || entity.kind == .desktopApp {
        let res = await DirectInputInjector.sendImage(
          img,
          bundleId: entity.bundleId,
          keyStyle: style,
          shelf: shelfService,
          windowTitle: entity.windowTitle,
          windowBounds: entity.windowBounds,
          returnFocusToMacStage: !onStage,
          elevateMacStage: !onStage
        )
        if onStage {
          perimeterStage.keepFrontTiledAppAboveBackdrop()
        }
        if res.needsAuth {
          showToast("已复制图片到剪贴板！请先开启「辅助功能」权限以自动直发")
        } else if res.ok {
          showToast("已将图片直发到 \(entity.name) 对话框")
          if !noteText.isEmpty {
            try? await Task.sleep(nanoseconds: 450_000_000)
            sendMessage(to: entity, text: noteText)
          }
          try? await Task.sleep(nanoseconds: 180_000_000)
          await captureService.captureImmediate(for: entity.id)
        }
        return
      }

      if let path = filePath {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        let isImgFile = ["png", "jpg", "jpeg", "webp", "gif"].contains(ext)

        if entity.kind == .agent {
          sendMessage(to: entity, text: withNote(path))
        } else if isImgFile, let loadedImg = NSImage(contentsOfFile: path) {
          let res = await DirectInputInjector.sendImage(
            loadedImg,
            bundleId: entity.bundleId,
            keyStyle: style,
            shelf: shelfService,
            windowTitle: entity.windowTitle,
            windowBounds: entity.windowBounds,
            returnFocusToMacStage: !onStage,
            elevateMacStage: !onStage
          )
          if onStage {
            perimeterStage.keepFrontTiledAppAboveBackdrop()
          }
          if res.needsAuth {
            showToast("已复制图片！请先开启「辅助功能」权限以自动发出")
          } else if res.ok {
            showToast("已向 \(entity.name) 对话框发送图片")
            if !noteText.isEmpty {
              try? await Task.sleep(nanoseconds: 450_000_000)
              sendMessage(to: entity, text: noteText)
            }
            try? await Task.sleep(nanoseconds: 180_000_000)
            await captureService.captureImmediate(for: entity.id)
          }
        } else {
          let res = await DirectInputInjector.sendFileURL(
            URL(fileURLWithPath: path),
            bundleId: entity.bundleId,
            keyStyle: style,
            shelf: shelfService,
            windowTitle: entity.windowTitle,
            windowBounds: entity.windowBounds,
            returnFocusToMacStage: !onStage,
            elevateMacStage: !onStage
          )
          if onStage {
            perimeterStage.keepFrontTiledAppAboveBackdrop()
          }
          if res.needsAuth {
            showToast("文件已进剪贴板！开启辅助功能即可自动发出")
          } else if res.ok {
            showToast("已向 \(entity.name) 对话框发送文件")
            if !noteText.isEmpty {
              try? await Task.sleep(nanoseconds: 450_000_000)
              sendMessage(to: entity, text: noteText)
            }
            try? await Task.sleep(nanoseconds: 180_000_000)
            await captureService.captureImmediate(for: entity.id)
          }
        }
        return
      }

      if let txt = text, !txt.isEmpty {
        sendMessage(to: entity, text: withNote(txt))
      } else if !noteText.isEmpty {
        sendMessage(to: entity, text: noteText)
      }
    }
  }
}
