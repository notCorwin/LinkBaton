import AppKit
import LinkBatonCore

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let model: AppModel
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let status = NSMenuItem()

    init(model: AppModel) {
        self.model = model
        super.init()
        item.autosaveName = AppConstants.displayName
        item.button?.image = NSImage(systemSymbolName: "network", accessibilityDescription: AppConstants.displayName)

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())
        menu.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
        item.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        status.title = model.status
    }

    @objc private func openSettings() {
        (NSApp.delegate as? AppDelegate)?.openSettingsWindow()
    }

    func stop() {
        NSStatusBar.system.removeStatusItem(item)
    }
}
