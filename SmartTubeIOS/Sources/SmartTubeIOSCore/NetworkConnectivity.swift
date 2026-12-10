import Foundation
import Network

/// What the app needs to know about the current network path, without Network framework types.
public struct ConnectivityPath: Equatable, Sendable {
    public var isSatisfied: Bool
    /// Cellular or a personal hotspot.
    public var isExpensive: Bool
    /// Low Data Mode.
    public var isConstrained: Bool
    public init(isSatisfied: Bool, isExpensive: Bool = false, isConstrained: Bool = false) {
        self.isSatisfied = isSatisfied
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }
}

/// The app's one source of network reachability; a protocol so tests can feed paths by hand.
public protocol ConnectivityMonitoring: AnyObject, Sendable {
    /// The latest path, nil until the system has reported one.
    var current: ConnectivityPath? { get }
    /// The latest path when known, then every change, until the consumer stops iterating.
    func paths() -> AsyncStream<ConnectivityPath>
}

/// One `NWPathMonitor` for the whole process, started on first use and shared by every consumer.
/// All state is guarded by `lock`; continuations are yielded inside it so each consumer sees paths in order.
public final class NetworkConnectivity: ConnectivityMonitoring, @unchecked Sendable {
    public static let shared = NetworkConnectivity()

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var latest: ConnectivityPath?
    private var listeners: [UUID: AsyncStream<ConnectivityPath>.Continuation] = [:]
    private var started = false

    private init() {}

    public var current: ConnectivityPath? {
        startIfNeeded()
        return lock.withLock { latest }
    }

    public func paths() -> AsyncStream<ConnectivityPath> {
        startIfNeeded()
        let (stream, continuation) = AsyncStream.makeStream(
            of: ConnectivityPath.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        lock.withLock {
            listeners[id] = continuation
            if let latest { continuation.yield(latest) }
        }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            _ = lock.withLock { listeners.removeValue(forKey: id) }
        }
        return stream
    }

    private func startIfNeeded() {
        let shouldStart = lock.withLock {
            defer { started = true }
            return !started
        }
        guard shouldStart else { return }
        monitor.pathUpdateHandler = { [weak self] path in
            self?.publish(
                ConnectivityPath(
                    isSatisfied: path.status == .satisfied, isExpensive: path.isExpensive,
                    isConstrained: path.isConstrained))
        }
        monitor.start(queue: .global(qos: .utility))
    }

    private func publish(_ path: ConnectivityPath) {
        lock.withLock {
            guard path != latest else { return }
            latest = path
            for listener in listeners.values { listener.yield(path) }
        }
    }
}
