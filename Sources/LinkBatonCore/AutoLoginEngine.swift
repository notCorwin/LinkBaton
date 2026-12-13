import Foundation

public actor AutoLoginEngine {
    public typealias AuthenticateClosure = @Sendable (AppConfig, String, @escaping @Sendable () -> Bool) async -> (AuthOutcome, String)
    public typealias UpdateClosure = @Sendable (AppState, UpdateContext) -> Void

    public struct UpdateContext: Equatable, Sendable {
        fileprivate let networkGeneration: UInt64
        fileprivate let credentialRevision: UInt64

        public func isCurrent(snapshot: EngineSnapshot, store: AppStore) -> Bool {
            snapshot.read().generation == networkGeneration && store.isCurrentAuthenticationConfig(credentialRevision)
        }
    }

    private let store: AppStore
    private let snapshot: EngineSnapshot
    private let authenticate: AuthenticateClosure?
    private let onUpdate: UpdateClosure?
    private var authentication: CampusAuthentication
    private var savedState: AppState
    private var stopped = false
    private var worker: (context: UpdateContext, task: Task<Void, Never>)?

    public init(
        store: AppStore, snapshot: EngineSnapshot,
        authenticate: AuthenticateClosure? = nil, onUpdate: UpdateClosure? = nil
    ) {
        self.store = store
        self.snapshot = snapshot
        self.authenticate = authenticate
        self.onUpdate = onUpdate
        let loaded = store.loadState()
        authentication = CampusAuthentication(state: loaded)
        savedState = loaded
    }

    public func start() { request() }
    public func request() { check(manual: false) }
    public func checkNow() { check(manual: true) }

    public func stop() {
        stopped = true
        worker?.task.cancel()
        worker = nil
    }

    private func check(manual: Bool) {
        guard !stopped else { return }
        let current = snapshot.read()
        let config = store.authenticationConfig()
        let context = UpdateContext(networkGeneration: current.generation, credentialRevision: config.revision)
        if !manual && worker?.context == context { return }
        // Cancelling the owning task also cancels URLSession.data(for:) in flight.
        worker?.task.cancel()
        worker = nil
        authentication.observe(generation: current.generation, revision: config.revision, manual: manual)

        guard current.permissionAuthorized, let network = selectNetwork(current.networks) else {
            authentication.loseCampusNetwork(permissionAuthorized: current.permissionAuthorized, now: timestamp)
            publish(context)
            return
        }
        authentication.observeCampusNetwork(network, now: timestamp)
        guard let address = network.usableAddress else {
            publish(context)
            return
        }
        switch config.config {
        case .failure(let error):
            authentication.rejectConfiguration(error, now: timestamp)
            publish(context)
        case .success(let config):
            worker = (context, Task {
                defer { if !Task.isCancelled { worker = nil } }
                let stillConnected: @Sendable () -> Bool = { [snapshot, store] in
                    !Task.isCancelled && context.isCurrent(snapshot: snapshot, store: store)
                }
                repeat {
                    guard stillConnected() else { return }
                    authentication.beginAttempt()
                    publish(context)
                    let result: (AuthOutcome, String)
                    if let authenticate {
                        result = await authenticate(config.settings, address.rawValue, stillConnected)
                    } else {
                        result = await LoginService.login(
                            credentials: config.credentials, ip: address.rawValue, stillConnected: stillConnected)
                    }
                    guard stillConnected() else { return }
                    authentication.completeAttempt(outcome: result.0, route: result.1, now: timestamp)
                    publish(context)
                } while authentication.state.checking
            })
        }
    }

    private var timestamp: Int64 { Int64(Date().timeIntervalSince1970) }

    private func publish(_ context: UpdateContext) {
        guard context.isCurrent(snapshot: snapshot, store: store) else { return }
        let state = authentication.state
        if !state.checking && state != savedState {
            store.saveState(state)
            savedState = state
        }
        onUpdate?(state, context)
    }
}
