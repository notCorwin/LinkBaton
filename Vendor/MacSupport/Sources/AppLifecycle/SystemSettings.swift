import AppKit
import Foundation
import ServiceManagement

/// Opens macOS System Settings panes with an optional fallback to the root Settings app.
@MainActor
public enum SystemSettings {
    public enum Pane: Equatable, Sendable {
        case accessibility
        case screenRecording
        case wallpaper
        case battery
        case loginItems
        case custom(String)

        public var urlString: String? {
            switch self {
            case .accessibility:
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
            case .screenRecording:
                "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
            case .wallpaper:
                "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension"
            case .battery:
                "x-apple.systempreferences:com.apple.Battery-Settings.extension"
            case .loginItems:
                nil
            case .custom(let raw):
                raw
            }
        }
    }

    @discardableResult
    public static func open(_ pane: Pane, fallbackToRoot: Bool = false) -> Bool {
        if case .loginItems = pane {
            SMAppService.openSystemSettingsLoginItems()
            return true
        }
        if let raw = pane.urlString, let url = URL(string: raw), NSWorkspace.shared.open(url) {
            return true
        }
        if fallbackToRoot, let fallback = URL(string: "x-apple.systempreferences:") {
            return NSWorkspace.shared.open(fallback)
        }
        return false
    }
}
