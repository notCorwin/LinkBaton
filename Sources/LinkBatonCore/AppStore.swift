import Foundation
import Synchronization

private let configKeyV2 = "config.v2"
private let legacyConfigKeyV1 = "config.v1"

private struct StoredPreferences: Codable {
    let username: String?, launchAtLogin: Bool?

    static func encode(_ config: AppConfig) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(Self(username: config.username, launchAtLogin: config.launchAtLogin))
    }
}

private struct LegacyStoredConfig: Decodable {
    let username: String?, password: String?
}

public final class AppStore: @unchecked Sendable {
    private struct State: Sendable {
        var settings: AppConfig
        var credentials: Result<CampusCredentials, AppError>
        var revision: UInt64 = 0
    }

    private let defaults: UserDefaults
    private let secretStore: any SecretStore
    private let paths: AppPaths
    private let passwordFallbackURL: URL
    private let state: Mutex<State>
    private let saveLock = Mutex(())

    public init(defaults: UserDefaults = .standard, paths: AppPaths = AppPaths(), secretStore: any SecretStore = KeychainSecretStore()) {
        self.defaults = defaults
        self.paths = paths
        self.secretStore = secretStore
        let pwURL = paths.data.appendingPathComponent("password")
        passwordFallbackURL = pwURL
        let (initial, migrated) = Self.loadInitialState(defaults: defaults, paths: paths, secretStore: secretStore, passwordFallbackURL: pwURL)
        state = Mutex(initial)
        if migrated { clearLegacy() }
    }

    private static func loadInitialState(
        defaults: UserDefaults, paths: AppPaths, secretStore: any SecretStore, passwordFallbackURL: URL
    ) -> (State, Bool) {
        var loaded = AppConfig.default
        var legacyPW: String?
        var hadLegacy = false
        let previousPreferences = defaults.data(forKey: configKeyV2)

        if let data = previousPreferences {
            guard let prefs = try? JSONDecoder().decode(StoredPreferences.self, from: data) else {
                return (State(settings: loaded, credentials: .failure(AppError(message: "配置格式错误，无法读取已保存设置。"))), false)
            }
            loaded = AppConfig(username: prefs.username ?? "", password: "", launchAtLogin: prefs.launchAtLogin ?? true)
        } else if let (data, err) = defaults.data(forKey: legacyConfigKeyV1).map({ ($0, "配置格式错误，无法读取旧版设置。") })
                    ?? (try? Data(contentsOf: paths.legacyConfig)).map({ ($0, "旧配置格式错误，无法完成迁移。") }) {
            hadLegacy = true
            guard let legacy = try? JSONDecoder().decode(LegacyStoredConfig.self, from: data) else {
                return (State(settings: loaded, credentials: .failure(AppError(message: err))), false)
            }
            loaded.username = legacy.username ?? ""
            if let pw = legacy.password, !pw.isEmpty { legacyPW = pw }
        }

        if legacyPW == nil, let pw = try? String(contentsOf: passwordFallbackURL, encoding: .utf8), !pw.isEmpty {
            legacyPW = pw
        }

        do {
            if let kc = try secretStore.loadPassword(), !kc.isEmpty {
                loaded.password = kc
            } else if let legacyPW {
                loaded.password = legacyPW
                try secretStore.savePassword(legacyPW)
            }
            if previousPreferences != nil || hadLegacy || legacyPW != nil {
                let encoded = try StoredPreferences.encode(loaded)
                if encoded != previousPreferences { defaults.set(encoded, forKey: configKeyV2) }
            }
            return (State(settings: loaded, credentials: loaded.credentials), hadLegacy || legacyPW != nil)
        } catch {
            if let legacyPW {
                loaded.password = legacyPW
                return (State(settings: loaded, credentials: loaded.credentials), false)
            }
            let message = if case .encodingFailure? = error as? SecretStoreError {
                "无法读取保存的校园网密码，请在设置中重新输入。"
            } else {
                "无法读取校园网密码，请解锁系统钥匙串并允许本应用访问。"
            }
            return (State(settings: loaded, credentials: .failure(AppError(message: message))), false)
        }
    }

    private func clearLegacy() {
        defaults.removeObject(forKey: legacyConfigKeyV1)
        try? FileManager.default.removeItem(at: paths.legacyConfig)
        try? FileManager.default.removeItem(at: passwordFallbackURL)
    }

    public var settings: AppConfig { state.withLock { $0.settings } }
    public func effectiveConfig() -> Result<AppConfig, AppError> { state.withLock { s in s.credentials.map { _ in s.settings } } }
    func authenticationConfig() -> (credentials: Result<CampusCredentials, AppError>, revision: UInt64) { state.withLock { ($0.credentials, $0.revision) } }
    func isCurrentAuthenticationConfig(_ revision: UInt64) -> Bool { state.withLock { $0.revision == revision } }

    public func saveConfig(_ config: AppConfig) throws {
        let credentials = try config.validate().mapError { StoreError.invalidConfig($0.message) }.get()
        let encoded = try StoredPreferences.encode(config)
        try saveLock.withLock { _ in
            try secretStore.savePassword(credentials.password)
            state.withLock { current in
                if case .success = current.credentials,
                   current.settings.username == config.username, current.settings.password == config.password {
                } else {
                    current.revision &+= 1
                }
                current.settings = config
                current.credentials = .success(credentials)
                if defaults.data(forKey: configKeyV2) != encoded { defaults.set(encoded, forKey: configKeyV2) }
            }
            clearLegacy()
        }
    }

    public enum StoreError: LocalizedError, Equatable {
        case invalidConfig(String)
        public var errorDescription: String? { switch self { case .invalidConfig(let reason): reason } }
    }
}
