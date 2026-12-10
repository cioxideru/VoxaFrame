import Foundation
import Network
import SmartTubeIOSCore
import Synchronization

/// The process's one `NWPathMonitor`. It feeds `NetworkConnectivity.shared`, which every consumer subscribes to.
/// Started once by each app entry point; later calls do nothing.
public enum SystemNetworkPathMonitor {
    private static let monitor = NWPathMonitor()
    private static let started = Mutex(false)

    public static func start(into hub: NetworkConnectivity = .shared) {
        let first = started.withLock { started in
            defer { started = true }
            return !started
        }
        guard first else { return }
        monitor.pathUpdateHandler = { path in
            hub.publish(
                ConnectivityPath(
                    isSatisfied: path.status == .satisfied, isExpensive: path.isExpensive,
                    isConstrained: path.isConstrained))
        }
        monitor.start(queue: .global(qos: .utility))
    }
}
