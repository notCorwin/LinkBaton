import Testing

@testable import LinkBatonCore

@Suite("Campus authentication")
struct CampusAuthenticationTests {
    private let campus = WiFiNetwork(
        interfaceName: "en0", ssid: AppConstants.defaultCampusSSID, bssid: "aa", ip: "10.183.0.2"
    )

    @Test("Cached sessions expire after one minute and end when the network changes")
    func sessionReuse() throws {
        let now = ContinuousClock.now
        var auth = CampusAuthentication(state: AppState())
        _ = auth.observeNetworkGeneration(1)
        auth.observeCampusNetwork(campus)
        let login = try #require(
            attempt(from: auth.nextAttempt(network: campus, revision: 1, fingerprint: "a", now: now)))
        auth.beginAttempt(login)
        #expect(auth.state.phase == .loggingIn)
        _ = auth.completeAttempt(login, outcome: .online, route: "direct", now: 100, instant: now)
        #expect(auth.state.lastSuccess == 100 && auth.state.attempt == 0 && !auth.state.checking)
        #expect(
            auth.nextAttempt(network: campus, revision: 1, fingerprint: "a", now: now + .seconds(59)) == .reuseSession)

        let expires = now + .seconds(60)
        let confirmation = try #require(
            attempt(from: auth.nextAttempt(network: campus, revision: 1, fingerprint: "a", now: expires)))
        auth.beginAttempt(confirmation)
        #expect(auth.state.phase == .online && auth.state.checking)
        _ = auth.completeAttempt(confirmation, outcome: .online, route: "direct", now: 160, instant: expires)
        #expect(auth.state.lastSuccess == 160)

        _ = auth.observeNetworkGeneration(2)
        let freshLogin = try #require(
            attempt(from: auth.nextAttempt(network: campus, revision: 1, fingerprint: "a", now: expires)))
        auth.beginAttempt(freshLogin)
        #expect(auth.state.phase == .loggingIn && auth.state.route.isEmpty)
    }

    @Test("Credential rejection survives reload and is lifted by a credential change or manual check")
    func credentialBlock() throws {
        let now = ContinuousClock.now
        let config = AppConfig(username: "account", password: "original")
        let changedConfig = AppConfig(username: "account", password: "changed")
        var auth = CampusAuthentication(state: AppState())
        _ = auth.observeNetworkGeneration(1)
        auth.observeCampusNetwork(campus)
        let login = try #require(
            attempt(
                from: auth.nextAttempt(network: campus, revision: 0, fingerprint: configFingerprint(config), now: now)))
        auth.beginAttempt(login)
        _ = auth.completeAttempt(login, outcome: .credentials, route: "direct", now: 100, instant: now)
        #expect(auth.state.warrantsHotspotFallback(on: campus))

        var reloaded = CampusAuthentication(state: auth.state)
        _ = reloaded.observeNetworkGeneration(1)
        #expect(
            reloaded.nextAttempt(network: campus, revision: 0, fingerprint: configFingerprint(config), now: now)
                == .credentialsBlocked)
        #expect(
            attempt(
                from: reloaded.nextAttempt(
                    network: campus, revision: 1, fingerprint: configFingerprint(changedConfig), now: now)) != nil)
        #expect(!reloaded.state.credentialsBlocked)

        var reloadedWithChangedPassword = CampusAuthentication(state: auth.state)
        _ = reloadedWithChangedPassword.observeNetworkGeneration(1)
        #expect(
            attempt(
                from: reloadedWithChangedPassword.nextAttempt(
                    network: campus, revision: 0, fingerprint: configFingerprint(changedConfig), now: now
                )) != nil)

        auth.requestManualCheck()
        #expect(
            attempt(
                from: auth.nextAttempt(network: campus, revision: 0, fingerprint: configFingerprint(config), now: now))
                != nil)
        #expect(!auth.state.credentialsBlocked && auth.state.attempt == 0)
    }

    @Test("The third failed attempt satisfies only the authentication condition for fallback")
    func retryExhaustion() throws {
        let now = ContinuousClock.now
        var auth = CampusAuthentication(state: AppState())
        _ = auth.observeNetworkGeneration(1)
        auth.observeCampusNetwork(campus)
        for retry in 1...3 {
            let login = try #require(
                attempt(from: auth.nextAttempt(network: campus, revision: 0, fingerprint: "a", now: now)))
            auth.beginAttempt(login)
            _ = auth.completeAttempt(login, outcome: .retry("temporary"), route: "system", now: 100, instant: now)
            #expect(auth.state.attempt == UInt32(retry))
            #expect(auth.state.checking == (retry < 3))
            #expect(auth.state.warrantsHotspotFallback(on: campus) == (retry == 3))
        }
        let otherCampus = WiFiNetwork(
            interfaceName: "en0", ssid: AppConstants.defaultCampusSSID, bssid: "bb", ip: "10.183.0.3"
        )
        #expect(!auth.state.warrantsHotspotFallback(on: otherCampus))
    }

    @Test("Authentication errors alone never replace campus Wi-Fi")
    func fallbackRequiresOutage() {
        let now = ContinuousClock.now
        for phase in [AuthPhase.retry, .credentials, .configError] {
            var state = AppState()
            state.phase = phase
            state.network = campus.key
            state.attempt = 3
            var fallback = CampusFallback()
            #expect(!fallback.shouldReplaceCampus(campus, state: state, now: now))
            fallback.observeOutage(true, now: now)
            #expect(!fallback.shouldReplaceCampus(campus, state: state, now: now + .seconds(9)))
            let later = now + .seconds(10)
            #expect(fallback.shouldReplaceCampus(campus, state: state, now: later))
            #expect(!fallback.shouldReplaceCampus(campus, state: nil, now: later))
            state.checking = true
            #expect(!fallback.shouldReplaceCampus(campus, state: state, now: later))
            state.checking = false
            fallback.begin(now: later)
            fallback.observeOutage(false, now: later)
            #expect(fallback.until == nil)
            #expect(!fallback.shouldReplaceCampus(campus, state: state, now: later))
        }
    }

    @Test("Returning to campus during cooldown cancels fallback before DHCP completes")
    func campusRejoinedDuringCooldown() {
        let now = ContinuousClock.now
        var fallback = CampusFallback()
        fallback.observeOutage(true, now: now)
        fallback.begin(now: now + .seconds(10))
        fallback.networkChanged(onCampus: false)
        #expect(fallback.until == now + .seconds(130))
        fallback.networkChanged(onCampus: true)
        #expect(fallback.until == nil)
        let waiting = WiFiNetwork(interfaceName: "en0", ssid: campus.ssid, bssid: campus.bssid, ip: nil)
        var state = AppState()
        state.network = waiting.key
        state.phase = .retry
        state.attempt = 3
        fallback.observeOutage(true, now: now + .seconds(20))
        #expect(!fallback.shouldReplaceCampus(waiting, state: state, now: now + .seconds(35)))
        fallback.networkChanged(onCampus: true)
        state.network = campus.key
        #expect(!fallback.shouldReplaceCampus(campus, state: state, now: now + .seconds(36)))
    }

    private func attempt(from next: CampusAuthentication.NextAttempt) -> CampusAuthentication.Attempt? {
        guard case .signIn(let attempt) = next else { return nil }
        return attempt
    }
}
