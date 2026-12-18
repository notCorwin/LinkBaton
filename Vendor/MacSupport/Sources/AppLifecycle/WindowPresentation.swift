import AppKit
import Foundation

/// Shared window styling, screen-aware centering, and accessory-to-regular presentation.
@MainActor
public enum WindowPresentation {
    public static func centeredOrigin(windowSize: CGSize, in visibleFrame: CGRect) -> CGPoint {
        CGPoint(
            x: (visibleFrame.minX + (visibleFrame.width - windowSize.width) / 2).rounded(),
            y: (visibleFrame.minY + (visibleFrame.height - windowSize.height) / 2).rounded()
        )
    }

    public static func screen(containing point: CGPoint, fallback window: NSWindow? = nil) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) }
            ?? window?.screen
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    public static func center(
        _ window: NSWindow,
        onScreenContaining point: CGPoint = NSEvent.mouseLocation,
        recenterAfterLayout: Bool = false
    ) {
        guard let screen = screen(containing: point, fallback: window) else {
            window.center()
            return
        }
        @MainActor func apply(_ target: NSWindow) {
            target.contentView?.layoutSubtreeIfNeeded()
            target.setFrameOrigin(centeredOrigin(windowSize: target.frame.size, in: screen.visibleFrame))
        }
        apply(window)
        if recenterAfterLayout {
            DispatchQueue.main.async { [weak window] in
                guard let window, window.isVisible, !window.inLiveResize else { return }
                apply(window)
            }
        }
    }

    public static func configureUtilityWindow(
        _ window: NSWindow,
        title: String,
        hideTitle: Bool = false,
        fullSizeContent: Bool = true,
        collectionBehavior: NSWindow.CollectionBehavior = [.primary, .managed]
    ) {
        var mask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        if fullSizeContent { mask.insert(.fullSizeContentView) }
        window.styleMask = mask
        window.title = title
        if hideTitle { window.titleVisibility = .hidden }
        window.titlebarSeparatorStyle = .none
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = collectionBehavior
    }

    @discardableResult
    public static func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) -> Bool {
        guard let app = NSApp, app.activationPolicy() != policy else { return false }
        app.setActivationPolicy(policy)
        return true
    }

    public static func activateAndShow(
        _ window: NSWindow,
        switchToRegular: Bool = true,
        stageManagerReassert: Bool = false
    ) {
        let switched = switchToRegular ? setActivationPolicy(.regular) : false
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp?.activate(ignoringOtherApps: true)
        if stageManagerReassert && switched {
            DispatchQueue.main.async { [weak window] in
                guard let window else { return }
                window.makeKeyAndOrderFront(nil)
                NSRunningApplication.current.activate(options: [.activateAllWindows])
            }
        }
    }
}
