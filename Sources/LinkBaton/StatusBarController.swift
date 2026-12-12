import AppKit
import Foundation
import LinkBatonCore

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let model: AppModel, item = NSStatusBar.system.statusItem(withLength: 28), icon = NSImageView(frame: .zero), menu = NSMenu()
    private var menuRefreshTimer: Timer?, statusItems: [NSMenuItem] = []

    init(model: AppModel) {
        self.model = model
        super.init()
        let defaults = UserDefaults.standard
        let positionKey = "NSStatusItem Preferred Position \(AppConstants.displayName)"
        if defaults.object(forKey: positionKey) == nil,
           let position = defaults.object(forKey: "NSStatusItem Preferred Position NetworkAuto") {
            defaults.set(position, forKey: positionKey)
        }
        item.autosaveName = AppConstants.displayName
        guard let button = item.button else { return }
        button.window?.title = AppConstants.displayName; button.image = nil
        icon.translatesAutoresizingMaskIntoConstraints = false; icon.imageScaling = .scaleProportionallyUpOrDown
        button.addSubview(icon)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: button.centerXAnchor), icon.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 20), icon.heightAnchor.constraint(equalToConstant: 20)
        ])
        updateIcon(for: model.internetStatus)
        menu.delegate = self; menu.autoenablesItems = false; item.menu = menu
        model.onInternetStatusChange = { [weak self] status in
            self?.updateIcon(for: status)
        }
    }

    func stop() {
        menuRefreshTimer?.invalidate(); menuRefreshTimer = nil; model.onInternetStatusChange = nil
        let key = item.autosaveName.map { "NSStatusItem Preferred Position \($0)" }
        let position = key.flatMap { UserDefaults.standard.object(forKey: $0) }
        NSStatusBar.system.removeStatusItem(item)
        if let key, let position { UserDefaults.standard.set(position, forKey: key) }
    }

    private func updateIcon(for status: InternetStatus) {
        let name = switch status {
        case .waitingForPath, .pathUnavailable, .stalled: "network.slash"
        case .pathAvailable, .responding: "network"
        case .sleeping: "moon.zzz"
        }
        let label = "互联网：\(status.title)"
        item.button?.setAccessibilityLabel(label)
        let base = NSImage(systemSymbolName: name, accessibilityDescription: label)
        let config = NSImage.SymbolConfiguration(pointSize: 17, weight: .regular).applying(.preferringHierarchical())
        icon.image = base?.withSymbolConfiguration(config) ?? base
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshMenu()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refreshMenu() } }
        timer.tolerance = 0.1; RunLoop.main.add(timer, forMode: .common); menuRefreshTimer = timer
    }

    func menuDidClose(_ menu: NSMenu) { menuRefreshTimer?.invalidate(); menuRefreshTimer = nil }

    private func refreshMenu() {
        for (item, row) in zip(statusItems, model.menuStatusRows) { item.title = row.title; item.subtitle = row.subtitle; item.toolTip = row.subtitle }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        func action(_ title: String, _ sel: Selector, key: String = "", sym: String) {
            let i = menu.addItem(withTitle: title, action: sel, keyEquivalent: key)
            i.target = self; i.isEnabled = true; i.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)
        }
        menu.removeAllItems()
        menu.addItem(.sectionHeader(title: "网络状态"))
        statusItems = ["wifi", "building.columns", "personalhotspot", "globe"].map { sym in
            let i = menu.addItem(withTitle: "", action: nil, keyEquivalent: "")
            i.isEnabled = false; i.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil); return i
        }
        menu.addItem(.separator())
        action("打开校园网登录页", #selector(openPortalPage), sym: "safari")
        action("打开日志目录", #selector(openLogsFolder), sym: "doc.text.magnifyingglass")
        menu.addItem(.separator())
        action("设置…", #selector(openSettings), key: ",", sym: "gearshape")
        action("退出", #selector(quit), key: "q", sym: "power")
        refreshMenu()
    }

    @objc private func openPortalPage() { model.openPortalPage() }
    @objc private func openLogsFolder() { model.openLogsFolder() }
    @objc private func openSettings() { (NSApp.delegate as? AppDelegate)?.openSettingsWindow() }
    @objc private func quit() { model.quit() }
}
