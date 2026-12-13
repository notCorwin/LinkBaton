import Testing

@testable import LinkBatonCore

@Suite("Campus authentication")
struct CampusAuthenticationTests {
  @Test("Missing permission, Wi-Fi and IPv4 take precedence over invalid credentials")
  func prerequisites() {
    let campus = AppConstants.defaultCampusSSID
    let waiting = WiFiNetwork(interfaceName: "en0", ssid: campus, bssid: "aa", ip: "169.254.1.1")
    let connected = WiFiNetwork(interfaceName: "en0", ssid: campus, bssid: "aa", ip: "10.183.0.2")
    func state(_ networks: [WiFiNetwork], authorized: Bool = true) -> AuthState? {
      guard
        case .waiting(let state) = CampusSession.prepare(
          networks: networks,
          permissionAuthorized: authorized,
          credentials: .failure(AppError(message: "missing"))
        )
      else { return nil }
      return state
    }
    #expect(state([connected], authorized: false) == .permission)
    #expect(state([]) == .outside)
    #expect(state([waiting]) == .waitingIP)
    #expect(state([connected]) == .configError("missing"))
    #expect(AuthState.configError("missing").allowsTimeout == false)
  }

  @Test("A new check can immediately confirm an online session while a new session logs in fresh")
  func sessionConfirmation() throws {
    let login = CampusSession.begin()
    #expect(login.state == .loggingIn && login.attempt == 1)
    let online = try #require(login.completing(.online))
    #expect(online.state == .online && online.attempt == 0 && online.state.allowsTimeout)
    let confirmation = CampusSession.begin(from: online)
    #expect(confirmation.state == .confirming && !confirmation.state.allowsTimeout)
    let fresh = CampusSession.begin()
    #expect(fresh.state == .loggingIn && fresh.attempt == 1)
  }

  @Test(
    "Transient failures bound immediate retries to three attempts and rejection allows the next event"
  )
  func retryBoundsAndRejection() throws {
    var session: CampusSession?
    for expected in 1...3 {
      let next = try #require(CampusSession.begin(from: session).completing(.retry("temporary")))
      #expect(next.attempt == expected)
      #expect(next.shouldContinue == (expected < 3))
      session = next
    }
    let exhausted = try #require(session)
    #expect(exhausted.state == .retryFailed("temporary") && exhausted.state.allowsTimeout)
    #expect(CampusSession.begin().completing(.networkChanged) == nil)

    let rejected = try #require(CampusSession.begin().completing(.credentials))
    #expect(rejected.state == .credentials && !rejected.shouldContinue && rejected.state.allowsTimeout)
    #expect(CampusSession.begin(from: rejected).completing(.online)?.state == .online)
  }
}
