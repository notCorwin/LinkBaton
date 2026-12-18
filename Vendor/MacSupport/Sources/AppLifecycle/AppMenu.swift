import AppKit

/// Declarative builders for standard macOS utility and background app menus.
@MainActor
public enum AppMenu {
    public enum Entry {
        case item(title: String, action: Selector, keyEquivalent: String, target: AnyObject? = nil)
        case separator
    }

    public static func submenu(_ title: String, entries: [Entry]) -> NSMenu {
        let menu = NSMenu(title: title)
        for entry in entries {
            switch entry {
            case let .item(itemTitle, action, keyEquivalent, target):
                let item = menu.addItem(withTitle: itemTitle, action: action, keyEquivalent: keyEquivalent)
                item.target = target
            case .separator:
                menu.addItem(.separator())
            }
        }
        return menu
    }

    public static func standardEditEntries(
        undo: String? = nil,
        redo: String? = nil,
        cut: String? = nil,
        copy: String? = nil,
        paste: String? = nil,
        selectAll: String? = nil
    ) -> [Entry] {
        var entries: [Entry] = []
        if let undo { entries.append(.item(title: undo, action: Selector(("undo:")), keyEquivalent: "z")) }
        if let redo { entries.append(.item(title: redo, action: Selector(("redo:")), keyEquivalent: "Z")) }
        let clipboard: [(String?, Selector, String)] = [
            (cut, #selector(NSText.cut(_:)), "x"),
            (copy, #selector(NSText.copy(_:)), "c"),
            (paste, #selector(NSText.paste(_:)), "v"),
            (selectAll, #selector(NSText.selectAll(_:)), "a"),
        ]
        let clipboardEntries: [Entry] = clipboard.compactMap { title, action, key in
            title.map { .item(title: $0, action: action, keyEquivalent: key) }
        }
        if !entries.isEmpty && !clipboardEntries.isEmpty {
            entries.append(.separator)
        }
        entries.append(contentsOf: clipboardEntries)
        return entries
    }

    public static func standardWindowEntries(close: String, minimize: String? = nil) -> [Entry] {
        var entries: [Entry] = [
            .item(title: close, action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        ]
        if let minimize {
            entries.append(
                .item(title: minimize, action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
            )
        }
        return entries
    }

    public static func make(
        appTitle: String,
        appEntries: [Entry],
        editTitle: String? = nil,
        editEntries: [Entry] = [],
        windowTitle: String? = nil,
        windowEntries: [Entry] = [],
        assignWindowsMenu: Bool = false
    ) -> NSMenu {
        let mainMenu = NSMenu()
        func append(_ title: String, _ entries: [Entry]) -> NSMenu {
            let item = NSMenuItem()
            let menu = submenu(title, entries: entries)
            item.submenu = menu
            mainMenu.addItem(item)
            return menu
        }
        _ = append(appTitle, appEntries)
        if let editTitle, !editEntries.isEmpty {
            _ = append(editTitle, editEntries)
        }
        if let windowTitle, !windowEntries.isEmpty {
            let windowMenu = append(windowTitle, windowEntries)
            if assignWindowsMenu {
                NSApp?.windowsMenu = windowMenu
            }
        }
        return mainMenu
    }
}
