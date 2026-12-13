import Foundation
import Testing

@testable import LinkBatonCore

@Suite("Campus authentication")
struct CampusAuthenticationTests {
    private let campus = WiFiNetwork(
        interfaceName: "en0", ssid: AppConstants.defaultCampusSSID, bssid: "aa", ip: "10.183.0.2"
    )

    @Test("A new check can immediately confirm a session and a network change clears it")
    func sessionConfirmation() {
        var auth = CampusAuthentication(state: AppState())
        auth.observe(generation: 1, revision: 1, manual: false)
        auth.observeCampusNetwork(campus, now: 100)
        auth.beginAttempt()
        #expect(auth.state.phase == .loggingIn)
        auth.completeAttempt(outcome: .online, route: "direct", now: 100)
        #expect(auth.state.lastSuccess == 100 && auth.state.attempt == 0 && !auth.state.checking)

        auth.observe(generation: 1, revision: 1, manual: false)
        auth.beginAttempt()
        #expect(auth.state.phase == .online && auth.state.checking)
        auth.completeAttempt(outcome: .online, route: "direct", now: 101)
        #expect(auth.state.lastSuccess == 101)

        auth.observe(generation: 2, revision: 1, manual: false)
        auth.beginAttempt()
        #expect(auth.state.phase == .loggingIn && auth.state.route.isEmpty)
    }

    @Test("Rejection stops the current burst but allows the very next event, even for a legacy block")
    func rejectedCredentialsRetry() throws {
        let legacy = Data(#"{"phase":"credentials","credentials_blocked":true,"config_key":"same"}"#.utf8)
        var auth = CampusAuthentication(state: try JSONDecoder().decode(AppState.self, from: legacy))
        auth.observe(generation: 1, revision: 0, manual: false)
        auth.observeCampusNetwork(campus, now: 100)
        auth.beginAttempt()
        auth.completeAttempt(outcome: .credentials, route: "direct", now: 100)
        #expect(auth.state.phase == .credentials && !auth.state.checking)
        auth.observe(generation: 1, revision: 0, manual: false)
        auth.beginAttempt()
        auth.completeAttempt(outcome: .online, route: "direct", now: 100)
        #expect(auth.state.phase == .online)
    }

    @Test("Transient errors stop after three immediate attempts, new credentials reset the budget")
    func updatedCredentials() {
        var auth = CampusAuthentication(state: AppState())
        auth.observe(generation: 1, revision: 0, manual: false)
        for attempt in 1...3 {
            auth.beginAttempt()
            auth.completeAttempt(outcome: .retry("temporary"), route: "direct", now: 100)
            #expect(auth.state.checking == (attempt < 3))
        }
        auth.observe(generation: 1, revision: 1, manual: false)
        auth.beginAttempt()
        #expect(auth.state.attempt == 1 && auth.state.route.isEmpty)
    }
}
