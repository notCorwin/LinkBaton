import AppKit
import Foundation

/// Detects an already-running instance of the same bundle and optionally notifies it.
public enum SingleInstance {
    public static func hasOtherInstance(runningPIDs: [pid_t], currentPID: pid_t) -> Bool {
        runningPIDs.contains { $0 != currentPID }
    }

    public static func hasOtherRunningInstance(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        currentPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> Bool {
        guard let bundleIdentifier else { return false }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .map(\.processIdentifier)
        return hasOtherInstance(runningPIDs: running, currentPID: currentPID)
    }

    @discardableResult
    public static func notifyExistingInstanceIfRunning(
        notification: Notification.Name,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        currentPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> Bool {
        guard hasOtherRunningInstance(bundleIdentifier: bundleIdentifier, currentPID: currentPID) else {
            return false
        }
        DistributedNotificationCenter.default().postNotificationName(
            notification,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        return true
    }
}
