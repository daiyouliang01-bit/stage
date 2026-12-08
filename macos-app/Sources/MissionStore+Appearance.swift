import Cocoa
import Foundation

extension MissionStore {
  func isSystemCurrentlyDark() -> Bool {
    (UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleInterfaceStyle"] as? String)?.lowercased() == "dark"
  }

  func installSystemAppearanceObserver() {
    guard systemThemeObserver == nil else { return }
    systemThemeObserver = DistributedNotificationCenter.default().addObserver(
      forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, Date() >= self.suppressSystemThemeObserverUntil, self.themePreference == .system else { return }
        let resolved: ThemeTone = self.isSystemCurrentlyDark() ? .dusk : .gallery
        if self.theme != resolved {
          self.theme = resolved; self.storage.saveSetting(key: "theme", value: resolved.rawValue); self.syncPerimeterIfActive()
        }
      }
    }
  }

  func removeSystemAppearanceObserver() {
    if let obs = systemThemeObserver { DistributedNotificationCenter.default().removeObserver(obs); systemThemeObserver = nil }
  }

  func setThemePreference(_ pref: ThemePreference, userInitiated: Bool = true) {
    themePreference = pref
    if userInitiated { hasExplicitThemePreference = true; storage.saveSetting(key: "theme_preference", value: pref.rawValue) }
    if pref == .system {
      let restored = (didOverrideSystemAppearance && syncAppsWithStageTheme) ? originalSystemDarkMode : nil
      didOverrideSystemAppearance = false; originalSystemDarkMode = nil
      if let orig = restored { applySystemDarkMode(orig, notifyOnError: false) }
      let resolved: ThemeTone = (restored ?? isSystemCurrentlyDark()) ? .dusk : .gallery
      lastAppearanceSyncError = nil; theme = resolved; storage.saveSetting(key: "theme", value: resolved.rawValue); syncPerimeterIfActive()
      if userInitiated { showToast("外观已设为跟随电脑（当前\(resolved == .dusk ? "黑夜" : "白天")）") }
      return
    }
    let dark = (pref == .dusk)
    theme = dark ? .dusk : .gallery; storage.saveSetting(key: "theme", value: theme.rawValue); syncPerimeterIfActive()
    if syncAppsWithStageTheme && (userInitiated || hasExplicitThemePreference) {
      if originalSystemDarkMode == nil { originalSystemDarkMode = isSystemCurrentlyDark() }
      didOverrideSystemAppearance = true; applySystemDarkMode(dark, notifyOnError: userInitiated)
      if userInitiated { showToast(dark ? "已切换黑夜模式（同步所有 App）" : "已切换白天模式（同步所有 App）") }
    } else if userInitiated {
      showToast(dark ? "已切换黑夜模式（仅 MacStage）" : "已切换白天模式（仅 MacStage）")
    }
  }

  func cycleThemePreference() {
    setThemePreference(themePreference == .system ? .gallery : (themePreference == .gallery ? .dusk : .system), userInitiated: true)
  }

  func setSyncAppsWithStageTheme(_ enabled: Bool) {
    guard syncAppsWithStageTheme != enabled else { return }
    syncAppsWithStageTheme = enabled; storage.saveSetting(key: "sync_apps_theme", value: enabled)
    guard enabled else { lastAppearanceSyncError = nil; showToast("已关闭系统外观同步（仅切换 MacStage 自身）"); return }
    guard themePreference != .system else { showToast("已开启所有 App 跟随（切到白天/黑夜时生效）"); return }
    hasExplicitThemePreference = true; storage.saveSetting(key: "theme_preference", value: themePreference.rawValue)
    if originalSystemDarkMode == nil { originalSystemDarkMode = isSystemCurrentlyDark() }
    didOverrideSystemAppearance = true; applySystemDarkMode(themePreference == .dusk, notifyOnError: true)
    showToast("已开启所有 App 跟随 Stage 外观")
  }

  func setRestoreSystemThemeOnExit(_ enabled: Bool) {
    guard restoreSystemThemeOnExit != enabled else { return }
    restoreSystemThemeOnExit = enabled; storage.saveSetting(key: "restore_system_theme_on_exit", value: enabled)
  }

  func setStageBarsDynamicBackground(_ enabled: Bool) {
    guard stageBarsDynamicBackground != enabled else { return }
    stageBarsDynamicBackground = enabled; storage.saveSetting(key: "stage_bars_dynamic_bg", value: enabled)
    showToast(enabled ? "已开启舞台上下栏动态背景（中间区域保持静态）" : "已关闭舞台上下栏动态背景")
  }

  func applyInitialAppearanceOnLaunch() {
    if themePreference == .system {
      let resolved: ThemeTone = isSystemCurrentlyDark() ? .dusk : .gallery
      if theme != resolved { theme = resolved; storage.saveSetting(key: "theme", value: resolved.rawValue) }
      return
    }
    if hasExplicitThemePreference && syncAppsWithStageTheme {
      if originalSystemDarkMode == nil { originalSystemDarkMode = isSystemCurrentlyDark() }
      didOverrideSystemAppearance = true; applySystemDarkMode(themePreference == .dusk, notifyOnError: false)
    }
  }

  func restoreSystemAppearanceOnExitIfNeeded() {
    guard restoreSystemThemeOnExit, didOverrideSystemAppearance, let orig = originalSystemDarkMode else { return }
    didOverrideSystemAppearance = false; originalSystemDarkMode = nil
    guard isSystemCurrentlyDark() != orig else { return }
    _ = Self.runDarkModeScript(dark: orig, timeoutSeconds: 1.0, captureError: false)
  }

  func applySystemDarkMode(_ dark: Bool, notifyOnError: Bool) {
    appearanceSyncGeneration &+= 1; let gen = appearanceSyncGeneration
    if isSystemCurrentlyDark() == dark { lastAppearanceSyncError = nil; return }
    suppressSystemThemeObserverUntil = Date().addingTimeInterval(1.8)
    Task.detached(priority: .userInitiated) {
      let (code, err) = Self.runDarkModeScript(dark: dark, timeoutSeconds: 5.0, captureError: true)
      await MainActor.run { [weak self] in
        guard let self, self.appearanceSyncGeneration == gen else { return }
        if code == 0 { self.lastAppearanceSyncError = nil }
        else if err.contains("-1743") || err.localizedCaseInsensitiveContains("not authorized") {
          self.lastAppearanceSyncError = "缺少「自动化 → 系统事件」权限，无法同步其他 App 外观"
          if notifyOnError { self.showToast("需授权控制「系统事件」才能同步所有 App 外观（按 ⌘, 打开设置前往授权）") }
        } else {
          self.lastAppearanceSyncError = "系统外观同步失败：\(err.isEmpty ? "osascript 退出码 \(code)" : String(err.prefix(90)))"
          if notifyOnError { self.showToast("系统外观同步失败，请在快捷设置中查看权限") }
        }
      }
    }
  }

  private nonisolated static func runDarkModeScript(dark: Bool, timeoutSeconds: TimeInterval, captureError: Bool) -> (Int32, String) {
    let proc = Process(), errPipe = captureError ? Pipe() : nil, doneSem = DispatchSemaphore(value: 0)
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    proc.arguments = ["-e", "tell application \"System Events\" to tell appearance preferences to set dark mode to \(dark ? "true" : "false")"]
    proc.standardOutput = FileHandle.nullDevice; proc.standardError = errPipe ?? FileHandle.nullDevice
    proc.terminationHandler = { _ in doneSem.signal() }
    do {
      try proc.run()
      if captureError, let pipe = errPipe {
        let timeout = DispatchWorkItem { [weak proc] in if proc?.isRunning == true { proc?.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: timeout)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        _ = doneSem.wait(timeout: .now() + timeoutSeconds); timeout.cancel()
        try? pipe.fileHandleForReading.close()
        return (proc.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
      }
      if doneSem.wait(timeout: .now() + timeoutSeconds) == .timedOut, proc.isRunning { proc.terminate() }
      return (proc.isRunning ? -1 : proc.terminationStatus, "")
    } catch { try? errPipe?.fileHandleForReading.close(); return (-1, error.localizedDescription) }
  }

  func openAutomationSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") { NSWorkspace.shared.open(url) }
    showToast("请在「系统设置 → 隐私与安全性 → 自动化」中允许 MacStage 控制 System Events")
  }
}
