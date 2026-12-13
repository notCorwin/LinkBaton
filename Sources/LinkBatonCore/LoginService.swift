import Foundation
import Synchronization

public enum AuthOutcome: Equatable, Sendable { case online, credentials, retry(String), networkChanged }

private enum AuthRoute: CaseIterable, Sendable {
    case direct, system
    var label: String { self == .direct ? "直连" : "系统代理" }
}

private final class LoginSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let location = Mutex<String?>(nil)

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest: URLRequest) async -> URLRequest? {
        location.withLock { $0 = response.value(forHTTPHeaderField: "Location") }
        return nil
    }

    func redirectLocation() -> String? { location.withLock { $0 } }
}

public enum LoginService {
    private static let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private static func percentEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    public static func makeRequest(url: URL, parameters: [(String, String)], referer: String) -> URLRequest? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.percentEncodedQuery = parameters.map { "\(percentEncode($0.0))=\(percentEncode($0.1))" }.joined(separator: "&")
        guard let requestURL = components.url else { return nil }
        var request = URLRequest(url: requestURL)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(referer, forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
        return request
    }

    public static func login(
        credentials: CampusCredentials, ip: String, stillConnected: @escaping @Sendable () -> Bool,
        serverURL: URL? = nil, systemProxy: URL? = nil, timeout: TimeInterval = AppConstants.loginRequestTimeoutSecs
    ) async -> AuthOutcome {
        guard stillConnected(), !Task.isCancelled else { return .networkChanged }
        let target = serverURL ?? AppConstants.defaultCampusLoginURL
        let params = [
            ("callback", "dr1003"), ("login_method", "1"), ("user_account", ",0,\(credentials.username)"),
            ("user_password", credentials.password), ("wlan_user_ip", ip), ("wlan_user_ipv6", ""),
            ("wlan_user_mac", "000000000000"), ("wlan_ac_ip", ""), ("wlan_ac_name", ""),
            ("jsVersion", "4.2.1"), ("terminal_type", "1"), ("lang", "zh-cn"), ("v", "8207")
        ]
        var origin = URLComponents(url: target, resolvingAgainstBaseURL: false)
        origin?.path = "/"
        origin?.query = nil
        origin?.fragment = nil
        guard let request = makeRequest(url: target, parameters: params, referer: origin?.url?.absoluteString ?? "") else {
            return .retry("认证地址无效")
        }

        var errors: [String] = []
        for route in AuthRoute.allCases {
            if !stillConnected() || Task.isCancelled { return .networkChanged }
            let outcome = await perform(request: request, route: route, systemProxy: systemProxy, timeout: timeout)
            if !stillConnected() || Task.isCancelled { return .networkChanged }
            guard case .retry(let detail) = outcome else { return outcome }
            errors.append("\(route.label)：\(detail)")
        }
        return .retry(errors.joined(separator: "；"))
    }

    private static func perform(request: URLRequest, route: AuthRoute, systemProxy: URL?, timeout: TimeInterval) async -> AuthOutcome {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        switch route {
        case .direct:
            cfg.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0]
        case .system:
            if let systemProxy, let proxy = URLComponents(url: systemProxy, resolvingAgainstBaseURL: false),
               let host = proxy.host, let scheme = proxy.scheme?.lowercased() {
                let port = proxy.port ?? (scheme == "https" ? 443 : 80)
                cfg.connectionProxyDictionary = [
                    "HTTPEnable": 1, "HTTPProxy": host, "HTTPPort": port,
                    "HTTPSEnable": 1, "HTTPSProxy": host, "HTTPSPort": port
                ]
            }
        }

        let delegate = LoginSessionDelegate()
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (data, response) = try await session.data(for: request)
            if let redirect = delegate.redirectLocation() { return parseResponse(redirect) }
            return switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200...299: String(data: data, encoding: .utf8).map(parseResponse) ?? .retry("响应读取失败")
            case 300...399: parseResponse("")
            case 0: .retry("连接中断")
            case let status: .retry("认证服务器返回 HTTP \(status)")
            }
        } catch {
            return switch (error as? URLError)?.code {
            case .timedOut: .retry("连接超时")
            case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet:
                .retry("无法建立连接（请检查网络或代理是否启动）")
            default: .retry("连接中断")
            }
        }
    }
}

public func parseResponse(_ text: String) -> AuthOutcome {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    var jsonText = trimmed
    if let open = trimmed.firstIndex(of: "("), trimmed[..<open].trimmingCharacters(in: .whitespacesAndNewlines) == "dr1003",
       let close = trimmed.lastIndex(of: ")"), close > open {
        jsonText = String(trimmed[trimmed.index(after: open)..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
        if jsonText.hasSuffix(";") { jsonText.removeLast() }
    }
    let obj = (try? JSONSerialization.jsonObject(with: Data(jsonText.utf8))) as? [String: Any]
    let msg = ((obj?["msg"] as? String) ?? trimmed).trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = msg.lowercased()
    let credWords = [
        "密码错误", "账号错误", "帐号错误", "账号不存在", "用户不存在", "用户名或密码错误", "账号已欠费",
        "password error", "incorrect password", "wrong password", "invalid password",
        "invalid credentials", "username or password", "account does not exist", "user not found"
    ]
    if credWords.contains(where: lower.contains) { return .credentials }
    let norm = lower.trimmingCharacters(in: CharacterSet(charactersIn: "!.！"))
    let online = msg.contains("已经在线") || msg.contains("已在线")
        || ["already online", "user already online", "user is already online"].contains(norm)
    if (obj?["result"] as? NSNumber)?.intValue == 1 || (obj?["result"] as? String) == "1"
        || online || trimmed.contains("Dr.COMWebLoginID_3.htm") { return .online }
    if trimmed.contains("认证超时") { return .retry("认证超时，将自动重试。") }
    if trimmed.contains("Dr.COMWebLoginID_2.htm") { return .retry("认证被拒绝，请检查认证参数。") }
    return .retry("未收到可确认的认证结果，将自动重试。")
}
