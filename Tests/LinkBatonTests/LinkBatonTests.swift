import Darwin
import Foundation
import Network
import Synchronization
import Testing
@testable import LinkBatonCore

@Suite("LinkBatonCore")
struct LinkBatonCoreTests {

    @Test("Usable IPv4 validation and deterministic primary address selection")
    func ipv4Selection() {
        for bad in ["127.0.0.1", "169.254.1.1", "198.18.0.1", "224.0.0.1"] { #expect(UsableIPv4Address(bad) == nil) }
        #expect(UsableIPv4Address("10.183.0.2")?.rawValue == "10.183.0.2")
        let entries = [
            InterfaceIPv4Entry(interfaceName: "en0", ip: "169.254.10.2", isUpAndRunning: true),
            InterfaceIPv4Entry(interfaceName: "en0", ip: "10.183.1.1", isUpAndRunning: false),
            InterfaceIPv4Entry(interfaceName: "en0", ip: "10.183.1.2", isUpAndRunning: true),
            InterfaceIPv4Entry(interfaceName: "en0", ip: "10.183.1.99", isUpAndRunning: true),
            InterfaceIPv4Entry(interfaceName: "en1", ip: "192.168.1.5", isUpAndRunning: true)
        ]
        #expect(selectPrimaryIPv4Addresses(from: entries).mapValues(\.rawValue) == ["en0": "10.183.1.2", "en1": "192.168.1.5"])
    }

    @Test("Campus credentials reject blank accounts and empty passwords with field identity")
    func credentialValidation() throws {
        #expect(throws: CredentialError(field: .username)) {
            try CampusCredentials(config: AppConfig(username: " \n ", password: "p"))
        }
        #expect(throws: CredentialError(field: .password)) {
            try CampusCredentials(config: AppConfig(username: "account", password: ""))
        }
        let credentials = try CampusCredentials(config: AppConfig(username: "\t account \n", password: " p&密+?# "))
        #expect(credentials.username == "account" && credentials.password == " p&密+?# ")
    }

    @Test("Dr.COM response parsing")
    func responseParsing() {
        #expect(parseResponse(#"dr1003({"result":1});"#) == .online)
        #expect(parseResponse(#"dr1003({"msg":"密码错误"});"#) == .credentials)
        #expect(parseResponse(#"dr1003({"msg":"10.183.0.2 已经在线！"});"#) == .online)
        #expect(parseResponse("Dr.COMWebLoginID_3.htm") == .online)
        if case .retry = parseResponse("认证超时") {} else { Issue.record("Expected retry on timeout") }
    }

    @Test("Query encoding escapes + as %2B and handles special password characters")
    func queryEncodingEscapesPlus() {
        let req = LoginService.makeRequest(
            url: URL(string: "https://login.csust.edu.cn:802/eportal/portal/login")!,
            parameters: [("user_account", ",0,20240001"), ("user_password", "a+b&c=d#e?f 密")],
            referer: "https://login.csust.edu.cn:802/"
        )
        let query = req?.url?.query ?? ""
        #expect(query.contains("user_password=a%2Bb%26c%3Dd%23e%3Ff%20%E5%AF%86") && !query.contains("+"))
    }

    @Test("HTTP login over direct and system proxy routes", arguments: [false, true], [200, 302, 503])
    func httpLogin(proxy: Bool, status: Int) async throws {
        let requestDone = AsyncGate(), captured = Mutex<[String]>([])
        let credentials = try CampusCredentials(config: AppConfig(username: "account", password: "p&密+?#"))
        try await withTCPServer({ data, conn in
            if let text = String(data: data, encoding: .utf8) { captured.withLock { $0.append(text) } }
            let (header, body) = switch status {
            case 200: ("200 OK", #"{"result":1}"#)
            case 302: ("302 Found\r\nLocation: /Dr.COMWebLoginID_3.htm", "")
            default: ("503 Service Unavailable", "")
            }
            let response = "HTTP/1.1 \(header)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in requestDone.open(); conn.cancel() })
        }) { port in
            let outcome = await LoginService.login(
                credentials: credentials, ip: "10.183.0.2", stillConnected: { true },
                serverURL: URL(string: proxy ? "http://127.0.0.1:9/login" : "http://127.0.0.1:\(port)/login")!,
                systemProxy: URL(string: "http://127.0.0.1:\(port)"), timeout: 3
            )
            if status == 503 {
                guard case .retry(let detail) = outcome else { Issue.record("Expected retry on 503"); return }
                #expect(detail.hasPrefix("直连：") && detail.hasSuffix("；系统代理：认证服务器返回 HTTP 503"))
            } else {
                #expect(outcome == .online)
            }
            #expect(await requestDone.wait())
            let requests = captured.withLock { $0 }
            let raw = try #require(requests.last)
            let expectedPrefix = (proxy || status == 503) ? "GET http://127.0.0.1:\(proxy ? 9 : Int(port))/login?" : "GET /login?"
            #expect(raw.hasPrefix(expectedPrefix))
            #expect(requests.count == (!proxy && status == 503 ? 2 : 1))
            #expect(raw.contains("user_password=p%26%E5%AF%86%2B%3F%23") && raw.contains("wlan_user_ip=10.183.0.2") && !raw.contains("p&密+?#"))
        }
    }

    @Test("AppStore migrates plaintext config into SecretStore and strips password from UserDefaults")
    func storeMigrationAndSecretStore() async throws {
        try await withTempEnv("test") { paths, defaults in
            try FileManager.default.createDirectory(at: paths.data, withIntermediateDirectories: true)
            try Data(#"{"username":"migrated-account","password":"migrated-secret","timeout_secs":15}"#.utf8).write(to: paths.legacyConfig)

            let secrets = InMemorySecretStore(), store = AppStore(defaults: defaults, paths: paths, secretStore: secrets)
            let loaded = try store.effectiveConfig().get()
            #expect(loaded.username == "migrated-account" && loaded.password == "migrated-secret")
            #expect(try secrets.loadPassword() == "migrated-secret")
            #expect(!FileManager.default.fileExists(atPath: paths.legacyConfig.path) && defaults.data(forKey: "config.v1") == nil)
            let v2 = try #require(defaults.data(forKey: "config.v2"))
            #expect(String(decoding: v2, as: UTF8.self) == #"{"launchAtLogin":true,"username":"migrated-account"}"#)
            let reloaded = AppStore(defaults: defaults, paths: paths, secretStore: secrets)
            #expect(try reloaded.effectiveConfig().get() == loaded)
        }
    }

    @Test("Saving settings recovers corrupt config and only advances revision when credentials change")
    func settingsAuthenticationRevision() async throws {
        try await withTempEnv("revision") { paths, defaults in
            defaults.set(Data("corrupt".utf8), forKey: "config.v2")
            let corrupt = AppStore(defaults: defaults, paths: paths, secretStore: InMemorySecretStore())
            #expect(throws: AppError.self) { try corrupt.effectiveConfig().get() }
            let corruptRevision = corrupt.authenticationConfig().revision
            try corrupt.saveConfig(AppConfig(username: "u", password: "p"))
            #expect(!corrupt.isCurrentAuthenticationConfig(corruptRevision))
            defaults.removeObject(forKey: "config.v2")

            let store = AppStore(defaults: defaults, paths: paths, secretStore: InMemorySecretStore())
            #expect(store.settings == .default)
            #expect(throws: AppError.self) { try store.effectiveConfig().get() }
            let initialRevision = store.authenticationConfig().revision

            let credentials = AppConfig(username: " account ", password: "secret")
            try store.saveConfig(credentials)
            let savedRevision = store.authenticationConfig().revision
            #expect(try savedRevision != initialRevision && store.effectiveConfig().get() == credentials)

            var settings = credentials
            settings.launchAtLogin.toggle()
            try store.saveConfig(settings)
            #expect(try store.isCurrentAuthenticationConfig(savedRevision) && store.effectiveConfig().get() == settings)

            settings.password = ""
            #expect(throws: AppStore.StoreError.invalidConfig("账号或密码为空，请在设置中补充。")) { try store.saveConfig(settings) }
            #expect(store.isCurrentAuthenticationConfig(savedRevision))
            #expect(try store.effectiveConfig().get().password == credentials.password)
        }
    }

    @Test("AppInstanceLock prevents duplicate instances")
    func instanceLock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("linkbaton-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let lockPath = root.appendingPathComponent("run.lock")
        do {
            let first = try AppInstanceLock(path: lockPath)
            #expect((fcntl(first.descriptor, F_GETFD) & FD_CLOEXEC) != 0)
            #expect(throws: AppInstanceLockError.alreadyRunning) { _ = try AppInstanceLock(path: lockPath) }
            _ = first
        }
        try? FileManager.default.removeItem(at: lockPath)
        _ = try AppInstanceLock(path: lockPath)
    }

    @Test("Only a confirmed app-managed hotspot may be replaced by campus Wi-Fi")
    func wifiAndHotspotPolicies() {
        let disconnected = WiFiNetwork(interfaceName: "en0", ssid: nil, bssid: nil, ip: nil)
        let hotspot = WiFiNetwork(interfaceName: "en0", ssid: "Phone", bssid: "bb", ip: "192.0.2.2")
        let campus = WiFiNetwork(interfaceName: "en1", ssid: AppConstants.defaultCampusSSID, bssid: "aa", ip: "10.183.0.2")
        let unknown = WiFiNetwork(interfaceName: "en0", ssid: nil, bssid: "cc", ip: "192.168.1.1")
        let owned = HotspotIdentity(ssid: "Phone", bssid: "bb")
        let wrongBSSID = HotspotIdentity(ssid: "Phone", bssid: "cc")

        #expect([hotspot, campus].campusNetwork == campus)
        #expect([hotspot].verifiedHotspot(owned) == "Phone")
        #expect([hotspot].verifiedHotspot(wrongBSSID) == nil)
        #expect([disconnected].canSwitchToCampus(permissionAuthorized: true, ownedHotspotSSID: nil))
        #expect([hotspot].canSwitchToCampus(permissionAuthorized: true, ownedHotspotSSID: [hotspot].verifiedHotspot(owned)))
        #expect(![disconnected].canSwitchToCampus(permissionAuthorized: false, ownedHotspotSSID: nil))
        for linked in [campus, hotspot, unknown] {
            #expect(![linked].canSwitchToCampus(permissionAuthorized: true, ownedHotspotSSID: nil))
        }
        #expect([disconnected].isAwaitingHotspot(requestedSSID: "Phone", campusAppeared: false))
        #expect(![disconnected].isAwaitingHotspot(requestedSSID: "Phone", campusAppeared: true))
        #expect([hotspot].isAwaitingHotspot(requestedSSID: "Phone", campusAppeared: true))
        #expect(![hotspot].isAwaitingHotspot(requestedSSID: "Other", campusAppeared: false))
    }

    @Test("Only confirmed campus absence permits a hotspot, regardless of past failures")
    func hotspotFallback() {
        for result in [CampusSearchResult.connected, .associationFailed, .failed("scan"), .cancelled] {
            #expect(!result.shouldTryHotspot)
        }
        #expect(CampusSearchResult.absent.shouldTryHotspot)
    }

    @Test("Switching to a hotspot discards an in-flight campus login and stops retries")
    func leaveCampusDuringLogin() async throws {
        try await withCampus { store, snapshot in
            let phone = WiFiNetwork(interfaceName: "en0", ssid: "Phone", bssid: "bb", ip: "192.0.2.2")
            let entered = AsyncGate(), cancelled = AsyncGate(), outside = AsyncGate(), calls = Mutex(0)
            try await withTCPServer({ _, conn in
                entered.open()
                // Leave the HTTP request unanswered until the client cancels.
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in conn.cancel() }
            }) { port in
                let url = try #require(URL(string: "http://127.0.0.1:\(port)/login"))
                let engine = AutoLoginEngine(store: store, snapshot: snapshot, authenticate: { credentials, ip, stillConnected in
                    calls.withLock { $0 += 1 }
                    let outcome = await LoginService.login(credentials: credentials, ip: ip, stillConnected: stillConnected, serverURL: url, timeout: 5)
                    #expect(Task.isCancelled && !stillConnected() && outcome == .networkChanged)
                    cancelled.open()
                    return outcome
                }, onUpdate: { state, _ in
                    if case .retrying = state { Issue.record("Unexpected retry after leaving campus") }
                    if case .retryFailed = state { Issue.record("Unexpected retry failure after leaving campus") }
                    if state == .outside { outside.open() }
                })
                await engine.start()
                try #require(await entered.wait())
                snapshot.update(networks: [phone], permissionAuthorized: true)
                await engine.request()
                #expect(await cancelled.wait(timeout: .seconds(1)))
                #expect(await outside.wait() && calls.withLock { $0 } == 1)
                await engine.stop()
            }
        }
    }

    enum Restart: CaseIterable { case manual, network, credentials }

    @Test("Duplicate events coalesce, a new check supersedes the in-flight attempt", arguments: Restart.allCases)
    func restartDuringLogin(_ restart: Restart) async throws {
        try await withCampus { store, snapshot in
            let events = Mutex<[AuthState]>([]), retrying = AsyncGate(), completed = AsyncGate()
            let engine = AutoLoginEngine(store: store, snapshot: snapshot, authenticate: { credentials, _, _ in
                switch events.withLock({ $0.filter { $0 == .loggingIn }.count }) {
                case 1: return .retry("temporary")
                case 2:
                    retrying.open()
                    try? await Task.sleep(for: .seconds(3))
                    return .credentials
                default:
                    #expect(credentials.password == (restart == .credentials ? "new" : "p"))
                    return .online
                }
            }, onUpdate: { state, _ in
                #expect(state != .credentials)
                events.withLock { $0.append(state) }
                if state == .online { completed.open() }
            })
            await engine.start()
            try #require(await retrying.wait())
            await engine.request()
            #expect(events.withLock { $0.filter { $0 == .loggingIn }.count } == 2)
            switch restart {
            case .manual: await engine.checkNow()
            case .network:
                snapshot.update(networks: [campusNetwork(ip: "10.183.0.2")], permissionAuthorized: true, pathChanged: true)
                await engine.request()
            case .credentials:
                try store.saveConfig(AppConfig(username: "u", password: "new"))
                await engine.request()
            }
            try #require(await completed.wait())
            #expect(events.withLock { $0 } == [.loggingIn, .retrying("temporary"), .loggingIn, .loggingIn, .online])
            await engine.stop()
        }
    }

    @Test("IPv4 events start bounded retries without a polling or backoff interval")
    func engineRespondsToIPv4() async throws {
        try await withCampus(ip: "169.254.1.1") { store, snapshot in
            let calls = Mutex(0), lastState = Mutex<AuthState?>(nil), retriesDone = AsyncGate(), recovered = AsyncGate()
            let engine = AutoLoginEngine(store: store, snapshot: snapshot, authenticate: { _, ip, _ in
                #expect(ip == "10.183.0.2")
                let attempt = calls.withLock { $0 += 1; return $0 }
                return attempt > 3 ? .online : .retry("temporary")
            }, onUpdate: { state, _ in
                lastState.withLock { $0 = state }
                if state == .online { recovered.open() }
                if case .retryFailed = state { retriesDone.open() }
            })
            await engine.start()
            #expect(calls.withLock { $0 } == 0 && lastState.withLock { $0 } == .waitingIP)
            snapshot.update(networks: [campusNetwork(ip: "10.183.0.2")], permissionAuthorized: true)
            await engine.request()
            try #require(await retriesDone.wait(timeout: .seconds(1)))
            #expect(calls.withLock { $0 } == 3)
            await engine.request()
            #expect(await recovered.wait() && calls.withLock { $0 } == 4 && lastState.withLock { $0 } == .online)
            await engine.stop()
        }
    }
}

private func withTCPServer(
    _ onRequest: @escaping @Sendable (Data, NWConnection) -> Void,
    body: (UInt16) async throws -> Void
) async throws {
    let queue = DispatchQueue(label: "com.nowaywastaken.linkbaton.test-server")
    let listener = try NWListener(using: .tcp, on: .any)
    let ready = AsyncGate()
    listener.stateUpdateHandler = { if case .ready = $0 { ready.open() } }
    listener.newConnectionHandler = { conn in
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, _, _ in onRequest(data ?? Data(), conn) }
    }
    listener.start(queue: queue)
    defer { listener.cancel() }
    try #require(await ready.wait())
    try await body(try #require(listener.port).rawValue)
}

private func campusNetwork(ip: String) -> WiFiNetwork {
    WiFiNetwork(interfaceName: "en0", ssid: AppConstants.defaultCampusSSID, bssid: "aa", ip: ip)
}

private func withCampus(ip: String = "10.183.0.2", _ body: (AppStore, EngineSnapshot) async throws -> Void) async throws {
    try await withTempEnv("campus") { paths, defaults in
        let store = AppStore(defaults: defaults, paths: paths, secretStore: InMemorySecretStore())
        try store.saveConfig(AppConfig(username: "u", password: "p"))
        let snapshot = EngineSnapshot()
        snapshot.update(networks: [campusNetwork(ip: ip)], permissionAuthorized: true)
        try await body(store, snapshot)
    }
}

private func withTempEnv(_ tag: String, _ body: (AppPaths, UserDefaults) async throws -> Void) async throws {
    let id = UUID().uuidString
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("linkbaton-\(tag)-\(id)")
    let data = root.appendingPathComponent("data", isDirectory: true)
    let paths = AppPaths(data: data, legacyConfig: data.appendingPathComponent("config.json"))
    let suite = "linkbaton-\(tag)-\(id)"
    let defaults = UserDefaults(suiteName: suite)!
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
    try await body(paths, defaults)
}

private final class InMemorySecretStore: SecretStore {
    private let password = Mutex<String?>(nil)
    func loadPassword() throws -> String? { password.withLock { $0 } }
    func savePassword(_ password: String) throws { self.password.withLock { $0 = password } }
}

private struct AsyncGate: Sendable {
    private let signal = AsyncStream<Void>.makeStream()
    func open() { signal.continuation.finish() }
    func wait(timeout: Duration = .seconds(3)) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { var i = signal.stream.makeAsyncIterator(); _ = await i.next(); return !Task.isCancelled }
            group.addTask { try? await Task.sleep(for: timeout); return false }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
    }
}
