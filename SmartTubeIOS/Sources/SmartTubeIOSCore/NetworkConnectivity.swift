import Foundation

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
    /// The latest path when known, then every path change, until the consumer stops iterating. A change can carry
    /// an equal value (Wi-Fi to another Wi-Fi, a VPN coming up): each element is one change reported by the system.
    func paths() -> AsyncStream<ConnectivityPath>
}

/// The process-wide fan-out of network path changes. Core stays Foundation-only: the platform adapter
/// (`SystemNetworkPathMonitor` in the app module, the one `NWPathMonitor`) publishes into it, and Core consumers
/// (`InnerTubeAPI`, `VideoPreloadCache`) and the shells subscribe. Before the adapter reports, `current` is nil.
/// All state is guarded by `lock`; continuations are yielded inside it so each consumer sees changes in order.
public final class NetworkConnectivity: ConnectivityMonitoring, @unchecked Sendable {
    public static let shared = NetworkConnectivity()

    private let lock = NSLock()
    private var latest: ConnectivityPath?
    private var listeners: [UUID: AsyncStream<ConnectivityPath>.Continuation] = [:]

    /// `shared` in the app; tests make their own.
    public init() {}

    public var current: ConnectivityPath? { lock.withLock { latest } }

    public func paths() -> AsyncStream<ConnectivityPath> {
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

    /// One path change from the platform. Not deduplicated: equal values still mean the path changed.
    public func publish(_ path: ConnectivityPath) {
        lock.withLock {
            latest = path
            for listener in listeners.values { listener.yield(path) }
        }
    }
}

/// Keeps a consumer's subscription alive exactly as long as the consumer: an actor's nonisolated init cannot store
/// into its isolated state, and releasing the consumer releases this box, which ends the subscription.
final class ConnectivitySubscription: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    func hold(_ task: Task<Void, Never>) { lock.withLock { self.task = task } }
    deinit { task?.cancel() }
}
