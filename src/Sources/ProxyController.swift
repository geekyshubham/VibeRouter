import Combine
import Foundation

enum ProxyState: Equatable {
    case stopped, starting, running
    /// The server ended by itself; this is the numbered attempt to bring it back.
    case restarting(attempt: Int)
    /// `message` is ready to show.
    case failed(message: String)
}

/// One of the two local servers. Starting one that already runs succeeds at once.
protocol LocalServer: AnyObject {
    var onUnexpectedStop: (() -> Void)? { get set }
    func launch(completion: @escaping (Result<Void, ServerStartError>) -> Void)
    func shutDown(completion: @escaping () -> Void)
}

extension ServerManager: LocalServer {
    func shutDown(completion: @escaping () -> Void) { stop(completion: completion) }
}

extension ThinkingProxy: LocalServer {
    func launch(completion: @escaping (Result<Void, ServerStartError>) -> Void) { start(completion: completion) }
    func shutDown(completion: @escaping () -> Void) {
        stop()
        completion()
    }
}

/// The only place that starts or stops the proxy and the backend, and restarts them after a crash.
@MainActor
final class ProxyController: ObservableObject {
    static let shared = ProxyController(serverManager: ServerManager(), proxy: ThinkingProxy())

    @Published private(set) var state = ProxyState.stopped {
        didSet {
            guard state != oldValue else { return }
            NSLog("[Proxy] %@", "\(state)")
            NotificationCenter.default.post(name: .serverStatusChanged, object: nil)
        }
    }

    let serverManager: ServerManager
    let proxy: ThinkingProxy

    /// Seconds before each attempt to bring a crashed server back. When all fail, the user has to act.
    private let retryDelays: [TimeInterval]
    /// A server that ran this long is healthy again, so the next crash starts from the first delay.
    private let stableAfter: TimeInterval
    private let findHolder: (Int) -> PortHolder?
    private let client: LocalServer
    private let backend: LocalServer

    private var attempt = 0
    private var runningSince: Date?
    /// Changes whenever the user starts or stops, so answers that belong to an earlier request are ignored.
    private var generation = 0

    convenience init(serverManager: ServerManager, proxy: ThinkingProxy) {
        self.init(serverManager: serverManager, proxy: proxy, client: proxy, backend: serverManager)
    }

    init(
        serverManager: ServerManager, proxy: ThinkingProxy, client: LocalServer, backend: LocalServer,
        retryDelays: [TimeInterval] = [1, 2, 5, 15, 30], stableAfter: TimeInterval = 120,
        findHolder: @escaping (Int) -> PortHolder? = PortHolder.find
    ) {
        self.serverManager = serverManager
        self.proxy = proxy
        self.client = client
        self.backend = backend
        self.retryDelays = retryDelays
        self.stableAfter = stableAfter
        self.findHolder = findHolder
        client.onUnexpectedStop = { [weak self] in Task { @MainActor in self?.serverEnded() } }
        backend.onUnexpectedStop = { [weak self] in Task { @MainActor in self?.serverEnded() } }
    }

    func start() {
        switch state {
        case .starting, .running, .restarting: return
        case .stopped, .failed: break
        }
        generation += 1
        attempt = 0
        state = .starting
        launch(generation)
    }

    func stop() { stop {} }

    /// Reports when both servers are gone, for quitting.
    func stop(completion: @escaping () -> Void) {
        generation += 1
        state = .stopped
        shutDown(completion: completion)
    }

    func restart() {
        generation += 1
        attempt = 0
        state = .starting
        let current = generation
        shutDown { [weak self] in Task { @MainActor in self?.launch(current) } }
    }

    // MARK: - Steps

    private func shutDown(completion: @escaping () -> Void) {
        // The proxy first, so it takes no new requests.
        client.shutDown { [backend] in backend.shutDown(completion: completion) }
    }

    private func launch(_ current: Int) {
        guard current == generation else { return }
        client.launch { [weak self] result in
            Task { @MainActor in
                guard let self, current == self.generation else { return }
                if case .failure(let error) = result { return self.launchFailed(error) }
                self.backend.launch { [weak self] result in
                    Task { @MainActor in
                        guard let self, current == self.generation else { return }
                        if case .failure(let error) = result { return self.launchFailed(error) }
                        self.runningSince = Date()
                        self.state = .running
                    }
                }
            }
        }
    }

    private func launchFailed(_ error: ServerStartError) {
        // Only a crash is worth retrying. When the user presses Start, the reason helps more.
        if case .restarting = state, attempt < retryDelays.count { return retry() }
        let current = generation
        switch error {
        case .failed(let message):
            fail(message)
        case .portInUse(let port):
            // Asking macOS takes a moment.
            Task.detached { [findHolder] in
                let message = PortHolder.message(port: port, holder: findHolder(port))
                await MainActor.run {
                    guard current == self.generation else { return }
                    self.fail(message)
                }
            }
        }
    }

    private func serverEnded() {
        guard state == .running else { return }
        if let runningSince, Date().timeIntervalSince(runningSince) >= stableAfter { attempt = 0 }
        runningSince = nil
        guard attempt < retryDelays.count else {
            return fail("VibeRouter's server keeps stopping. Start it again. If that does not help, export diagnostics and send them to support.")
        }
        retry()
    }

    /// The proxy stays up meanwhile, so tools get a clear answer instead of a refused connection.
    private func retry() {
        let delay = retryDelays[attempt]
        attempt += 1
        state = .restarting(attempt: attempt)
        let current = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            Task { @MainActor in self?.launch(current) }
        }
    }

    private func fail(_ message: String) {
        generation += 1
        state = .failed(message: message)
        shutDown {}
    }
}
