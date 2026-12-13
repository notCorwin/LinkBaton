import AppKit
import LinkBatonCore

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let model: AppModel
    private let item = NSStatusBar.system.statusItem(withLength: 28)
    private let status = NSMenuItem()

    init(model: AppModel) {
        self.model = model
        super.init()
        item.autosaveName = AppConstants.displayName
        if let button = item.button {
            let image = NSImage(systemSymbolName: "network", accessibilityDescription: AppConstants.displayName)
            let config = NSImage.SymbolConfiguration(pointSize: 17, weight: .regular).applying(.preferringHierarchical())
            let icon = NSImageView(frame: .zero)
            icon.image = image?.withSymbolConfiguration(config) ?? image
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(icon)
            NSLayoutConstraint.activate([
                icon.centerXAnchor.constraint(equalTo: button.centerXAnchor),
                icon.centerYAnchor.constraint(equalTo: button.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 20),
                icon.heightAnchor.constraint(equalToConstant: 20)
            ])
            button.setAccessibilityLabel(AppConstants.displayName)
        }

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
