import Foundation

public actor AutoLoginEngine {
  public typealias AuthenticateClosure = @Sendable (
    CampusCredentials, String, @escaping @Sendable () -> Bool
  ) async -> AuthOutcome
  public typealias UpdateClosure = @Sendable (AuthState, UpdateContext) -> Void

  public struct UpdateContext: Equatable, Sendable {
    fileprivate let networkGeneration: UInt64
    fileprivate let credentialRevision: UInt64

    public func isCurrent(snapshot: EngineSnapshot, store: AppStore) -> Bool {
      snapshot.read().generation == networkGeneration
        && store.isCurrentAuthenticationConfig(credentialRevision)
    }
  }

  private let store: AppStore
  private let snapshot: EngineSnapshot
  private let authenticate: AuthenticateClosure
  private let onUpdate: UpdateClosure?
  private var context: UpdateContext?
  private var session: CampusSession?
  private var stopped = false
  private var worker: Task<Void, Never>?

  public init(
    store: AppStore, snapshot: EngineSnapshot,
    authenticate: AuthenticateClosure? = nil, onUpdate: UpdateClosure? = nil
  ) {
    self.store = store
    self.snapshot = snapshot
    self.authenticate =
      authenticate ?? { credentials, ip, stillConnected in
        await LoginService.login(credentials: credentials, ip: ip, stillConnected: stillConnected)
      }
    self.onUpdate = onUpdate
  }

  public func stop() {
    stopped = true
    worker?.cancel()
    worker = nil
  }

  public func request() {
    guard !stopped else { return }
    let current = snapshot.read()
    let config = store.authenticationConfig()
    let context = UpdateContext(
      networkGeneration: current.generation, credentialRevision: config.revision)
    let sameSession = self.context == context
    if sameSession && worker != nil { return }
    // Cancelling the owning task also cancels URLSession.data(for:) in flight.
    worker?.cancel()
    self.context = context
    if !sameSession { session = nil }

    switch CampusSession.prepare(
      networks: current.networks, permissionAuthorized: current.permissionAuthorized,
      credentials: config.credentials
    ) {
    case .waiting(let state):
      worker = nil
      session = nil
      publish(state, context)
    case .ready(let credentials, let address):
      worker = Task {
        defer { if !Task.isCancelled { worker = nil } }
        let stillConnected: @Sendable () -> Bool = { [snapshot, store] in
          !Task.isCancelled && context.isCurrent(snapshot: snapshot, store: store)
        }
        while stillConnected() {
          let active = CampusSession.begin(from: session)
          session = active
          publish(active.state, context)
          let outcome = await authenticate(credentials, address.rawValue, stillConnected)
          guard stillConnected(), let completed = active.completing(outcome) else { return }
          session = completed
          publish(completed.state, context)
          if !completed.shouldContinue { return }
        }
      }
    }
  }

  private func publish(_ state: AuthState, _ context: UpdateContext) {
    guard context.isCurrent(snapshot: snapshot, store: store) else { return }
    onUpdate?(state, context)
  }
}
