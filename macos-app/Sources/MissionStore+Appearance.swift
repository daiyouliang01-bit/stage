import Cocoa
import Foundation

// 外观偏好（跟随电脑 / 白天 / 黑夜）与 macOS 系统级深浅色同步。
// 当开启「所有 App 跟随 Stage 外观」时，通过 System Events 同步 macOS dark mode，
// 让所有支持跟随系统的 App（AppKit / Electron / Qt / 浏览器）立即跟随 Stage 切换。
// 存储属性定义在 MissionStore.swift。

extension MissionStore {
  /// 读取 macOS 全局外观是否为深色（直接读 globalDomain，不受 App 自身 preferredColorScheme 干扰）。
  func isSystemCurrentlyDark() -> Bool {
    if let domain = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain),
       let style = domain["AppleInterfaceStyle"] as? String {
      return style.lowercased() == "dark"
    }
    return false
  }

  func installSystemAppearanceObserver() {
    guard systemThemeObserver == nil else { return }
    systemThemeObserver = DistributedNotificationCenter.default().addObserver(
      forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self else { return }
        guard Date() >= self.suppressSystemThemeObserverUntil else { return }
        guard self.themePreference == .system else { return }
        let resolved: ThemeTone = self.isSystemCurrentlyDark() ? .dusk : .gallery
        if self.theme != resolved {
          self.theme = resolved
          self.storage.saveSetting(key: "theme", value: resolved.rawValue)
          self.syncPerimeterIfActive()
        }
      }
    }
  }

  func removeSystemAppearanceObserver() {
    if let obs = systemThemeObserver {
      DistributedNotificationCenter.default().removeObserver(obs)
      systemThemeObserver = nil
    }
  }

  func setThemePreference(_ pref: ThemePreference, userInitiated: Bool = true) {
    themePreference = pref
    if userInitiated {
      hasExplicitThemePreference = true
      storage.saveSetting(key: "theme_preference", value: pref.rawValue)
    }

    switch pref {
    case .system:
      let resolved: ThemeTone
      if didOverrideSystemAppearance, syncAppsWithStageTheme, let orig = originalSystemDarkMode {
        didOverrideSystemAppearance = false
        originalSystemDarkMode = nil
        applySystemDarkMode(orig, notifyOnError: false)
        resolved = orig ? .dusk : .gallery
      } else {
        didOverrideSystemAppearance = false
        originalSystemDarkMode = nil
        resolved = isSystemCurrentlyDark() ? .dusk : .gallery
      }
      lastAppearanceSyncError = nil
      theme = resolved
      storage.saveSetting(key: "theme", value: resolved.rawValue)
      syncPerimeterIfActive()
      if userInitiated {
        showToast("外观已设为跟随电脑（当前\(resolved == .dusk ? "黑夜" : "白天")）")
      }

    case .gallery, .dusk:
      let dark = (pref == .dusk)
      theme = dark ? .dusk : .gallery
      storage.saveSetting(key: "theme", value: theme.rawValue)
      syncPerimeterIfActive()

      if syncAppsWithStageTheme && (userInitiated || hasExplicitThemePreference) {
        if originalSystemDarkMode == nil {
          originalSystemDarkMode = isSystemCurrentlyDark()
        }
        didOverrideSystemAppearance = true
        applySystemDarkMode(dark, notifyOnError: userInitiated)
        if userInitiated {
          showToast(dark ? "已切换黑夜模式（同步所有 App）" : "已切换白天模式（同步所有 App）")
        }
      } else if userInitiated {
        showToast(dark ? "已切换黑夜模式（仅 MacStage）" : "已切换白天模式（仅 MacStage）")
      }
    }
  }

  func cycleThemePreference() {
    let next: ThemePreference
    switch themePreference {
    case .system: next = .gallery
    case .gallery: next = .dusk
    case .dusk: next = .system
    }
    setThemePreference(next, userInitiated: true)
  }

  func setSyncAppsWithStageTheme(_ enabled: Bool) {
    guard syncAppsWithStageTheme != enabled else { return }
    syncAppsWithStageTheme = enabled
    storage.saveSetting(key: "sync_apps_theme", value: enabled)
    if enabled {
      if themePreference != .system {
        hasExplicitThemePreference = true
        storage.saveSetting(key: "theme_preference", value: themePreference.rawValue)
        if originalSystemDarkMode == nil {
          originalSystemDarkMode = isSystemCurrentlyDark()
        }
        didOverrideSystemAppearance = true
        applySystemDarkMode(themePreference == .dusk, notifyOnError: true)
        showToast("已开启所有 App 跟随 Stage 外观")
      } else {
        showToast("已开启所有 App 跟随（切到白天/黑夜时生效）")
      }
    } else {
      lastAppearanceSyncError = nil
      showToast("已关闭系统外观同步（仅切换 MacStage 自身）")
    }
  }

  func setRestoreSystemThemeOnExit(_ enabled: Bool) {
    guard restoreSystemThemeOnExit != enabled else { return }
    restoreSystemThemeOnExit = enabled
    storage.saveSetting(key: "restore_system_theme_on_exit", value: enabled)
  }

  func setStageBarsDynamicBackground(_ enabled: Bool) {
    guard stageBarsDynamicBackground != enabled else { return }
    stageBarsDynamicBackground = enabled
    storage.saveSetting(key: "stage_bars_dynamic_bg", value: enabled)
    showToast(enabled ? "已开启舞台上下栏动态背景（中间区域保持静态）" : "已关闭舞台上下栏动态背景")
  }

  /// 启动时同步外观：仅在用户曾显式保存过 theme_preference 时才同步 macOS 深浅色，避免升级后首次启动突兀改掉系统外观。
  func applyInitialAppearanceOnLaunch() {
    if themePreference == .system {
      let resolved: ThemeTone = isSystemCurrentlyDark() ? .dusk : .gallery
      if theme != resolved {
        theme = resolved
        storage.saveSetting(key: "theme", value: resolved.rawValue)
      }
      return
    }
    if hasExplicitThemePreference && syncAppsWithStageTheme {
      if originalSystemDarkMode == nil {
        originalSystemDarkMode = isSystemCurrentlyDark()
      }
      didOverrideSystemAppearance = true
      applySystemDarkMode(themePreference == .dusk, notifyOnError: false)
    }
  }

  /// 退出时恢复进入 MacStage 前的系统深浅色（最长等待 1 秒，不阻塞退出）。
  func restoreSystemAppearanceOnExitIfNeeded() {
    guard restoreSystemThemeOnExit, didOverrideSystemAppearance, let orig = originalSystemDarkMode else {
      return
    }
    didOverrideSystemAppearance = false
    originalSystemDarkMode = nil
    guard isSystemCurrentlyDark() != orig else { return }
    let flag = orig ? "true" : "false"
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    proc.arguments = [
      "-e",
      "tell application \"System Events\" to tell appearance preferences to set dark mode to \(flag)"
    ]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    do {
      try proc.run()
      let deadline = Date().addingTimeInterval(1.0)
      while proc.isRunning && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.03)
      }
      if proc.isRunning { proc.terminate() }
    } catch {
      // 退出阶段静默忽略
    }
  }

  func applySystemDarkMode(_ dark: Bool, notifyOnError: Bool) {
    appearanceSyncGeneration &+= 1
    let gen = appearanceSyncGeneration
    if isSystemCurrentlyDark() == dark {
      lastAppearanceSyncError = nil
      return
    }
    suppressSystemThemeObserverUntil = Date().addingTimeInterval(1.8)
    let flag = dark ? "true" : "false"
    Task.detached(priority: .userInitiated) {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
      proc.arguments = [
        "-e",
        "tell application \"System Events\" to tell appearance preferences to set dark mode to \(flag)"
      ]
      let errPipe = Pipe()
      proc.standardOutput = FileHandle.nullDevice
      proc.standardError = errPipe
      var exitCode: Int32 = -1
      var errText = ""
      do {
        try proc.run()
        let timeoutItem = DispatchWorkItem { [weak proc] in
          if proc?.isRunning == true { proc?.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5.0, execute: timeoutItem)
        // 先排空 stderr 再 waitUntilExit，避免 64KB Pipe 缓冲区写满引发经典死锁
        let data = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        timeoutItem.cancel()
        exitCode = proc.terminationStatus
        errText = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      } catch {
        errText = error.localizedDescription
      }
      let finalExit = exitCode
      let finalErr = errText
      await MainActor.run { [weak self] in
        guard let self, self.appearanceSyncGeneration == gen else { return }
        if finalExit == 0 {
          self.lastAppearanceSyncError = nil
        } else if finalErr.contains("-1743") || finalErr.localizedCaseInsensitiveContains("not authorized") {
          self.lastAppearanceSyncError = "缺少「自动化 → 系统事件」权限，无法同步其他 App 外观"
          if notifyOnError {
            self.showToast("需授权控制「系统事件」才能同步所有 App 外观（按 ⌘, 打开设置前往授权）")
          }
        } else {
          let short = finalErr.isEmpty ? "osascript 退出码 \(finalExit)" : String(finalErr.prefix(90))
          self.lastAppearanceSyncError = "系统外观同步失败：\(short)"
          if notifyOnError {
            self.showToast("系统外观同步失败，请在快捷设置中查看权限")
          }
        }
      }
    }
  }

  func openAutomationSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
      NSWorkspace.shared.open(url)
    }
    showToast("请在「系统设置 → 隐私与安全性 → 自动化」中允许 MacStage 控制 System Events")
  }
}
