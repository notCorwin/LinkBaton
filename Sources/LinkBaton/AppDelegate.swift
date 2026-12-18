import AppKit
import AppLifecycle
import Foundation
import LinkBatonCore
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  private var instanceLock: AppInstanceLock?, statusBar: StatusBarController?,
    settingsWindow: SettingsWindowController?
  private let notifications = NotificationObserverBag()

  func applicationDidFinishLaunching(_ notification: Notification) {
    setupMainMenu()
    notifications.observe(NSWindow.willCloseNotification) { [weak self] _ in
      DispatchQueue.main.async { [weak self] in self?.updateActivationPolicy() }
    }
    if CommandLine.arguments.contains("--unregister") {
      try? SMAppService.mainApp.unregister()
      NSApp.terminate(nil)
      return
    }
    do {
      let paths = AppPaths()
      try paths.ensurePrivateDirectory()
      instanceLock = try AppInstanceLock(path: paths.runLock)
    } catch AppInstanceLockError.alreadyRunning {
      NSLog("\(AppConstants.displayName) 已在运行，退出重复实例。")
      showStartupError("\(AppConstants.displayName) 已经在运行。请使用菜单栏中的现有图标。")
      NSApp.terminate(nil)
      return
    } catch {
      NSLog("无法取得 \(AppConstants.displayName) 运行锁：%@", error.localizedDescription)
      showStartupError("无法启动 \(AppConstants.displayName)：\(error.localizedDescription)")
      NSApp.terminate(nil)
      return
    }
    WindowPresentation.setActivationPolicy(.accessory)
    AppModel.shared.start()
    statusBar = StatusBarController(model: AppModel.shared)
    updateActivationPolicy()
    let environment = ProcessInfo.processInfo.environment
    if let path = environment["LINKBATON_READY_FILE"] ?? environment["NETWORK_AUTO_READY_FILE"],
      !path.isEmpty
    {
      FileManager.default.createFile(atPath: path, contents: Data())
    }
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    Task { @MainActor in
      await AppModel.shared.stop()
      sender.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }

  func applicationWillTerminate(_ notification: Notification) {
    notifications.invalidate()
    statusBar?.stop()
    statusBar = nil
  }

  func openSettingsWindow() {
    settingsWindow = settingsWindow ?? SettingsWindowController(model: .shared)
    WindowPresentation.setActivationPolicy(.regular)
    settingsWindow?.showWindow(nil)
  }

  private func updateActivationPolicy() {
    WindowPresentation.setActivationPolicy(
      (settingsWindow?.window?.isVisible == true || NSApp.modalWindow?.isVisible == true)
        ? .regular : .accessory)
  }

  private func setupMainMenu() {
    NSApp.mainMenu = AppMenu.make(
      appTitle: "",
      appEntries: [
        .item(
          title: "退出 \(AppConstants.displayName)",
          action: #selector(NSApplication.terminate(_:)),
          keyEquivalent: "q")
      ],
      editTitle: "编辑",
      editEntries: AppMenu.standardEditEntries(
        undo: "撤销", redo: "重做", cut: "剪切", copy: "拷贝", paste: "粘贴", selectAll: "全选"),
      windowTitle: "窗口",
      windowEntries: AppMenu.standardWindowEntries(close: "关闭窗口")
    )
  }

  private func showStartupError(_ message: String) {
    let alert = NSAlert()
    alert.messageText = AppConstants.displayName
    alert.informativeText = message
    alert.addButton(withTitle: "好")
    WindowPresentation.setActivationPolicy(.regular)
    alert.layout()
    let w = alert.window
    w.center()
    if let s = w.screen {
      w.setFrameOrigin(NSPoint(x: w.frame.minX, y: s.visibleFrame.midY - w.frame.height / 2))
    }
    WindowPresentation.activateAndShow(w, switchToRegular: false)
    alert.runModal()
    updateActivationPolicy()
  }
}

@main
enum LinkBatonApp {
  @MainActor static func main() {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
  }
}
