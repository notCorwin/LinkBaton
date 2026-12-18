import Foundation
import ServiceManagement

/// Distinguish the two system launch reasons from manual launches and reopens.
public enum LoginLaunchReason: Sendable {
    case loginItem, serviceItem

    public init?(event: NSAppleEventDescriptor?) {
        guard event?.eventID == kAEOpenApplication,
              let reason = event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue
        else { return nil }
        switch reason {
        case keyAELaunchedAsLogInItem: self = .loginItem
        case keyAELaunchedAsServiceItem: self = .serviceItem
        default: return nil
        }
    }
}

public extension SMAppService.Status {
    /// A pending request can be cancelled even before the user grants approval.
    var isLoginItemRequested: Bool { self == .enabled || self == .requiresApproval }
}

@MainActor
public protocol LoginItemRegistration {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemRegistration {}

public extension LoginItemRegistration {
    /// Automatic reconciliation leaves pending approval alone. An explicit
    /// user request can retry registration. Always report the system's result.
    @discardableResult
    func setLoginItemEnabled(_ enabled: Bool, retryPending: Bool = false) throws -> SMAppService.Status {
        let current = status
        if enabled {
            guard current != .enabled, current != .requiresApproval || retryPending else { return current }
            try register()
        } else {
            guard current.isLoginItemRequested else { return current }
            try unregister()
        }
        return status
    }
}
