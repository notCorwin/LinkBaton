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
            guard case .waiting(let state) = CampusSession.prepare(
                networks: networks,
                permissionAuthorized: authorized,
                credentials: .failure(AppError(message: "missing"))
            ) else { return nil }
            return state
        }
        #expect(state([connected], authorized: false) == .permission)
        #expect(state([]) == .outside)
        #expect(state([waiting]) == .waitingIP)
        #expect(state([connected]) == .configError("missing"))
        #expect(AuthState.configError("missing").allowsTimeout == false)
    }

    @Test("A new check can immediately confirm an online session while a new session logs in fresh")
    func sessionConfirmation() {
        let login = CampusSession().beginningAttempt()
        #expect(login.state == .loggingIn && login.attempt == 1)
        let online = login.completing(.online)
        #expect(online.state == .online && online.attempt == 0 && online.state?.allowsTimeout == true)
        let confirmation = online.beginningAttempt()
        #expect(confirmation.state == .confirming && confirmation.state?.allowsTimeout == false)
        let fresh = CampusSession().beginningAttempt()
        #expect(fresh.state == .loggingIn && fresh.attempt == 1)
    }

    @Test("Transient failures bound immediate retries to three attempts and rejection allows the next event")
    func retryBoundsAndRejection() {
        var session = CampusSession()
        for expected in 1...3 {
            session = session.beginningAttempt().completing(.retry("temporary"))
            #expect(session.attempt == expected)
            #expect(session.shouldContinue == (expected < 3))
        }
        #expect(session.state == .retryFailed("temporary"))
        #expect(session.state?.allowsTimeout == true)

        let rejected = CampusSession().beginningAttempt().completing(.credentials)
        #expect(rejected.state == .credentials && !rejected.shouldContinue && rejected.state?.allowsTimeout == true)
        #expect(rejected.beginningAttempt().completing(.online).state == .online)
    }
}
