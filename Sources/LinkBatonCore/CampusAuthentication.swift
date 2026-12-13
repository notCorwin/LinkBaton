public enum AuthState: Equatable, Sendable {
    case permission, outside, waitingIP, loggingIn, confirming, online, credentials
    case configError(String), retrying(String), retryFailed(String)

    public var allowsTimeout: Bool {
        switch self {
        case .loggingIn, .confirming, .retrying, .configError: false
        default: true
        }
    }

    public var statusText: String {
        switch self {
        case .permission: "需要定位权限才能读取 Wi‑Fi 名称，请在系统设置中允许本 App。"
        case .outside: "未连接校园网（\(AppConstants.defaultCampusSSID)），等待网络变化。"
        case .waitingIP: "已连接校园 Wi‑Fi，等待分配 IPv4 地址…"
        case .configError(let message): message
        case .loggingIn: "正在登录校园网…"
        case .confirming: "正在确认校园网会话…"
        case .online: "校园网已登录"
        case .retrying, .retryFailed: "校园网认证暂未成功，将自动重试"
        case .credentials: "认证被拒绝，将自动重试。请检查账号和密码。"
        }
    }
}

struct CampusSession: Equatable, Sendable {
    enum Preparation {
        case waiting(AuthState)
        case ready(CampusCredentials, UsableIPv4Address)
    }

    private(set) var state: AuthState?
    private(set) var attempt = 0

    var shouldContinue: Bool { if case .retrying = state { true } else { false } }

    static func prepare(
        networks: [WiFiNetwork], permissionAuthorized: Bool, credentials: Result<CampusCredentials, AppError>
    ) -> Preparation {
        let campus = permissionAuthorized ? networks.campusNetwork : nil
        return switch (permissionAuthorized, campus, campus?.usableAddress, credentials) {
        case (false, _, _, _): .waiting(.permission)
        case (true, nil, _, _): .waiting(.outside)
        case (true, .some, nil, _): .waiting(.waitingIP)
        case (true, .some, .some, .failure(let error)): .waiting(.configError(error.message))
        case (true, .some, let address?, .success(let credentials)): .ready(credentials, address)
        }
    }

    func beginningAttempt() -> Self {
        Self(state: state == .online ? .confirming : .loggingIn, attempt: attempt < .max ? attempt + 1 : attempt)
    }

    func completing(_ outcome: AuthOutcome) -> Self {
        switch outcome {
        case .online: Self(state: .online, attempt: 0)
        case .credentials: Self(state: .credentials, attempt: attempt)
        case .retry(let detail): Self(state: attempt < 3 ? .retrying(detail) : .retryFailed(detail), attempt: attempt)
        case .networkChanged: Self(state: .retryFailed("网络已变化，将重新检查。"), attempt: attempt)
        }
    }
}
