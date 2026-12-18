import AppKit
import Foundation

/// Owns NotificationCenter and NSWorkspace observer tokens and tears them down reliably.
@MainActor
public final class NotificationObserverBag {
    private var entries: [(center: NotificationCenter, token: any NSObjectProtocol)] = []

    public init() {}

    public var count: Int { entries.count }

    public func observe(
        _ name: Notification.Name,
        object: Any? = nil,
        on center: NotificationCenter = .default,
        handler: @escaping @MainActor (Notification) -> Void
    ) {
        let token = center.addObserver(forName: name, object: object, queue: .main) { notification in
            nonisolated(unsafe) let delivered = notification
            MainActor.assumeIsolated { handler(delivered) }
        }
        entries.append((center, token))
    }

    public func observe(
        _ names: [Notification.Name],
        object: Any? = nil,
        on center: NotificationCenter = .default,
        handler: @escaping @MainActor (Notification) -> Void
    ) {
        for name in names {
            observe(name, object: object, on: center, handler: handler)
        }
    }

    public func observeWorkspace(
        _ name: Notification.Name,
        center: NotificationCenter = NSWorkspace.shared.notificationCenter,
        handler: @escaping @MainActor (NSRunningApplication?) -> Void
    ) {
        observe(name, on: center) { notification in
            handler(notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
        }
    }

    public func observeWorkspace(
        _ names: [Notification.Name],
        center: NotificationCenter = NSWorkspace.shared.notificationCenter,
        handler: @escaping @MainActor (Notification.Name) -> Void
    ) {
        for name in names {
            observe(name, on: center) { _ in handler(name) }
        }
    }

    public func invalidate() {
        for entry in entries {
            entry.center.removeObserver(entry.token)
        }
        entries.removeAll()
    }
}

/// Manages a single `ProcessInfo.beginActivity` / `endActivity` assertion idempotently.
@MainActor
public final class BackgroundActivityToken {
    private var token: (any NSObjectProtocol)?

    public init() {}

    public var isActive: Bool { token != nil }

    public func begin(options: ProcessInfo.ActivityOptions, reason: String) {
        guard token == nil else { return }
        token = ProcessInfo.processInfo.beginActivity(options: options, reason: reason)
    }

    public func end() {
        guard let current = token else { return }
        ProcessInfo.processInfo.endActivity(current)
        token = nil
    }
}
