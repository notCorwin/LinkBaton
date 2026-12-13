import Foundation
import Synchronization

private let configKeyV2 = "config.v2"
private let legacyConfigKeyV1 = "config.v1"

private struct StoredConfig: Codable {
  let username: String?, password: String?, launchAtLogin: Bool?

  static func encode(_ config: AppConfig) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return try encoder.encode(
      Self(username: config.username, password: nil, launchAtLogin: config.launchAtLogin))
  }
}

public final class AppStore: @unchecked Sendable {
  private struct State: Sendable {
    var settings: AppConfig
    var credentials: Result<CampusCredentials, AppError>
    var revision: UInt64 = 0

    init(settings: AppConfig, credentials: Result<CampusCredentials, AppError>? = nil) {
      self.settings = settings
      self.credentials = credentials ?? settings.credentials
    }

    static func corrupt(_ message: String, settings: AppConfig = .default) -> Self {
      Self(settings: settings, credentials: .failure(AppError(message: message)))
    }
  }

  private let defaults: UserDefaults
  private let secretStore: any SecretStore
  private let paths: AppPaths
  private let state: Mutex<State>
  private let saveLock = Mutex(())

  public init(
    defaults: UserDefaults = .standard, paths: AppPaths = AppPaths(),
    secretStore: any SecretStore = KeychainSecretStore()
  ) {
    self.defaults = defaults
    self.paths = paths
    self.secretStore = secretStore
    let (initial, migrated) = Self.loadInitialState(
      defaults: defaults, paths: paths, secretStore: secretStore)
    state = Mutex(initial)
    if migrated { clearLegacy() }
  }

  private static func loadInitialState(
    defaults: UserDefaults, paths: AppPaths, secretStore: any SecretStore
  ) -> (State, Bool) {
    var loaded = AppConfig.default
    var legacyPW: String?
    var hadLegacy = false
    let previousPreferences = defaults.data(forKey: configKeyV2)

    if let data = previousPreferences {
      guard let prefs = try? JSONDecoder().decode(StoredConfig.self, from: data) else {
        return (.corrupt("配置格式错误，无法读取已保存设置。"), false)
      }
      loaded = AppConfig(
        username: prefs.username ?? "", password: "", launchAtLogin: prefs.launchAtLogin ?? true)
    } else if let (data, err) = defaults.data(forKey: legacyConfigKeyV1).map({
      ($0, "配置格式错误，无法读取旧版设置。")
    })
      ?? (try? Data(contentsOf: paths.legacyConfig)).map({ ($0, "旧配置格式错误，无法完成迁移。") })
    {
      hadLegacy = true
      guard let legacy = try? JSONDecoder().decode(StoredConfig.self, from: data) else {
        return (.corrupt(err), false)
      }
      loaded.username = legacy.username ?? ""
      legacyPW = legacy.password.flatMap { $0.isEmpty ? nil : $0 }
    }

    if legacyPW == nil, let pw = try? String(contentsOf: paths.passwordFallback, encoding: .utf8),
      !pw.isEmpty
    {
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
        let encoded = try StoredConfig.encode(loaded)
        if encoded != previousPreferences { defaults.set(encoded, forKey: configKeyV2) }
      }
      return (State(settings: loaded), hadLegacy || legacyPW != nil)
    } catch {
      if let legacyPW {
        loaded.password = legacyPW
        return (State(settings: loaded), false)
      }
      let message =
        if case .encodingFailure? = error as? SecretStoreError {
          "无法读取保存的校园网密码，请在设置中重新输入。"
        } else {
          "无法读取校园网密码，请解锁系统钥匙串并允许本应用访问。"
        }
      return (.corrupt(message, settings: loaded), false)
    }
  }

  private func clearLegacy() {
    defaults.removeObject(forKey: legacyConfigKeyV1)
    try? FileManager.default.removeItem(at: paths.legacyConfig)
    try? FileManager.default.removeItem(at: paths.passwordFallback)
  }

  public var settings: AppConfig { state.withLock { $0.settings } }
  public func effectiveConfig() -> Result<AppConfig, AppError> {
    state.withLock { s in s.credentials.map { _ in s.settings } }
  }
  func authenticationConfig() -> (
    credentials: Result<CampusCredentials, AppError>, revision: UInt64
  ) { state.withLock { ($0.credentials, $0.revision) } }
  func isCurrentAuthenticationConfig(_ revision: UInt64) -> Bool {
    state.withLock { $0.revision == revision }
  }

  @discardableResult
  public func saveConfig(_ config: AppConfig) throws -> Bool {
    let credentials = try CampusCredentials(config: config)
    let encoded = try StoredConfig.encode(config)
    return try saveLock.withLock { _ in
      try secretStore.savePassword(credentials.password)
      let changed = state.withLock { current in
        let changed = current.credentials != .success(credentials)
        if changed { current.revision &+= 1 }
        current.settings = config
        current.credentials = .success(credentials)
        if defaults.data(forKey: configKeyV2) != encoded {
          defaults.set(encoded, forKey: configKeyV2)
        }
        return changed
      }
      clearLegacy()
      return changed
    }
  }
}
