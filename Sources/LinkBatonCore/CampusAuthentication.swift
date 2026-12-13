import Foundation

struct CampusAuthentication {
    private(set) var state: AppState
    private var generation: UInt64?
    private var revision: UInt64?

    init(state: AppState) {
        self.state = state
    }

    mutating func observe(generation: UInt64, revision: UInt64, manual: Bool) {
        if manual || self.generation != generation || self.revision != revision {
            state.phase = .idle
            state.route = ""
            state.attempt = 0
            state.checking = false
        }
        self.generation = generation
        self.revision = revision
    }

    mutating func loseCampusNetwork(permissionAuthorized: Bool, now: Int64) {
        state.network = ""
        if permissionAuthorized {
            state.transition(phase: .outside, detail: "未连接校园网（\(AppConstants.defaultCampusSSID)），等待网络变化。", now: now)
        } else {
            state.transition(phase: .permission, detail: "需要定位权限才能读取 Wi‑Fi 名称，请在系统设置中允许本 App。", now: now)
        }
    }

    mutating func observeCampusNetwork(_ network: WiFiNetwork, now: Int64) {
        state.network = network.key
        if network.usableAddress == nil {
            state.transition(phase: .waitingIP, detail: "已连接校园 Wi‑Fi，等待分配 IPv4 地址…", now: now)
        }
    }

    mutating func rejectConfiguration(_ error: AppError, now: Int64) {
        state.transition(phase: .configError, detail: error.message, now: now)
    }

    mutating func beginAttempt() {
        if state.attempt < .max { state.attempt += 1 }
        state.checking = true
        if state.phase == .online {
            state.detail = "正在确认校园网会话…"
        } else {
            state.phase = .loggingIn
            state.detail = "正在登录校园网…"
        }
    }

    mutating func completeAttempt(outcome: AuthOutcome, route: String, now: Int64) {
        state.route = route
        state.checking = false
        switch outcome {
        case .online:
            state.attempt = 0
            state.transition(phase: .online, detail: "校园网已登录。", now: now)
        case .credentials:
            state.transition(phase: .credentials, detail: "认证被拒绝，将自动重试。请检查账号和密码。", now: now)
        case .retry(let detail):
            // Bound immediate retries even if the server returns errors synchronously.
            state.checking = state.attempt < 3
            state.transition(phase: .retry, detail: detail, now: now)
        case .networkChanged:
            state.transition(phase: .retry, detail: "网络已变化，将重新检查。", now: now)
        }
    }
}
