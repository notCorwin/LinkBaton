import Darwin
import Foundation
import Synchronization

public enum AppConstants {
  public static let displayName = "LinkBaton"
  public static let bundleIdentifier = "com.nowaywastaken.csustautologin"
  public static let defaultCampusSSID = "CSUST-Student"
  public static let defaultCampusLoginURL = URL(
    string: "https://login.csust.edu.cn:802/eportal/portal/login")!
  public static let loginRequestTimeoutSecs: TimeInterval = 15
}

public struct AppError: Error, LocalizedError, Sendable, Equatable {
  public let message: String
  public init(message: String) { self.message = message }
  public var errorDescription: String? { message }
}

public enum CredentialField: Equatable, Sendable { case username, password }

public struct CredentialError: Error, LocalizedError, Sendable, Equatable {
  public let field: CredentialField
  public var message: String { "账号或密码为空，请在设置中补充。" }
  public var errorDescription: String? { message }
}

public struct AppConfig: Equatable, Sendable {
  public var username: String
  public var password: String
  public var launchAtLogin: Bool
  public static let `default` = AppConfig(username: "", password: "")

  public init(username: String, password: String, launchAtLogin: Bool = true) {
    self.username = username
    self.password = password
    self.launchAtLogin = launchAtLogin
  }

  var credentials: Result<CampusCredentials, AppError> {
    Result { () throws(CredentialError) in try CampusCredentials(config: self) }
      .mapError { AppError(message: $0.message) }
  }
}

public struct CampusCredentials: Equatable, Sendable {
  public let username: String
  public let password: String

  public init(config: AppConfig) throws(CredentialError) {
    let trimmed = config.username.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw CredentialError(field: .username) }
    guard !config.password.isEmpty else { throw CredentialError(field: .password) }
    username = trimmed
    password = config.password
  }
}

public struct AppPaths: Sendable {
  public let data: URL
  public var legacyConfig: URL { data.appendingPathComponent("config.json") }
  public var passwordFallback: URL { data.appendingPathComponent("password") }
  public var runLock: URL { data.appendingPathComponent("run.lock") }

  public init(
    data: URL = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/csust-auto-login", isDirectory: true)
  ) {
    self.data = data
  }

  public func ensurePrivateDirectory() throws {
    try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: data.path)
  }
}

public enum AppInstanceLockError: Error, LocalizedError, Equatable {
  case alreadyRunning
  case openFailed(String)
  case lockFailed(String)

  public var errorDescription: String? {
    switch self {
    case .alreadyRunning: "\(AppConstants.displayName) 已经在运行。"
    case .openFailed(let message): "无法打开运行锁：\(message)"
    case .lockFailed(let message): "无法取得运行锁：\(message)"
    }
  }
}

public final class AppInstanceLock: Sendable {
  let descriptor: Int32

  public init(path: URL) throws {
    for _ in 0..<3 {
      let fd = Darwin.open(path.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
      guard fd >= 0 else { throw AppInstanceLockError.openFailed(String(cString: strerror(errno))) }
      var info = stat()
      var pathInfo = stat()
      guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid()
      else {
        close(fd)
        throw AppInstanceLockError.lockFailed("运行锁文件类型或权限无效")
      }
      if flock(fd, LOCK_EX | LOCK_NB) != 0 {
        let err = errno
        close(fd)
        throw (err == EWOULDBLOCK || err == EAGAIN)
          ? AppInstanceLockError.alreadyRunning
          : AppInstanceLockError.lockFailed(String(cString: strerror(err)))
      }
      if lstat(path.path, &pathInfo) == 0, pathInfo.st_dev == info.st_dev,
        pathInfo.st_ino == info.st_ino
      {
        descriptor = fd
        return
      }
      close(fd)
    }
    throw AppInstanceLockError.lockFailed("运行锁状态不稳定")
  }

  deinit {
    _ = flock(descriptor, LOCK_UN)
    close(descriptor)
  }
}

public final class EngineSnapshot: Sendable {
  public struct State: Sendable {
    public let networks: [WiFiNetwork]
    public let permissionAuthorized: Bool
    public let generation: UInt64
  }

  private let state = Mutex(State(networks: [], permissionAuthorized: false, generation: 0))

  public init() {}

  @discardableResult
  public func update(networks: [WiFiNetwork], permissionAuthorized: Bool, pathChanged: Bool = false)
    -> Bool
  {
    state.withLock { current in
      let changed =
        pathChanged || current.networks != networks
        || current.permissionAuthorized != permissionAuthorized
      current = State(
        networks: networks,
        permissionAuthorized: permissionAuthorized,
        generation: changed ? current.generation &+ 1 : current.generation
      )
      return changed
    }
  }

  public func read() -> State { state.withLock { $0 } }
}
