import Foundation

/// Which Watch Later videos the opt-in auto-download queues. Pure, so the rules are testable without a library.
public enum WatchLaterAutoDownload {
    public static let playlistID = "WL"
    /// A run triggered by loading Watch Later or by the app becoming active waits this long after the last one.
    public static let minimumInterval: TimeInterval = 5 * 60

    public struct Decision: Equatable, Sendable {
        /// Videos to queue now, in Watch Later order.
        public var queue: [OfflineBatchItem] = []
        /// What to remember as handled after queueing; nil keeps the stored set.
        public var handled: Set<String>
        /// New videos left for a later run because the device is short of space.
        public var deferredForSpace = 0
    }

    /// `handled` nil is the first run after the setting was turned on: what is in Watch Later then is the starting
    /// point, nothing is queued. Later runs queue the videos that are not handled. A queued, saved or unavailable
    /// video becomes handled, so deleting its download never brings it back; live and upcoming videos, and videos
    /// that do not fit the free space, stay new until a later run. Handled IDs no longer in Watch Later are dropped.
    public static func decide(
        videos: [Video], handled: Set<String>?, snapshot: OfflineSnapshot, free: Int64?,
        translationLanguage: String?
    ) -> Decision {
        let present = Set(videos.map(\.id))
        guard let handled else { return Decision(handled: present) }
        let fresh = videos.filter { !handled.contains($0.id) }
        let plan = OfflineBatch.plan(videos: fresh, snapshot: snapshot, translationLanguage: translationLanguage)
        let fitting = OfflineBatch.fitting(plan, free: free, jobs: snapshot.jobs)
        let settled = plan.skipped.filter { $0.value != .live }.keys
        let next = handled.intersection(present).union(fitting.map(\.video.id)).union(settled)
        return Decision(queue: fitting, handled: next, deferredForSpace: plan.items.count - fitting.count)
    }

    /// Unknown paths count as Wi-Fi only when the person allowed any network: a guess must not spend mobile data.
    public static func networkAllows(_ path: ConnectivityPath?, wifiOnly: Bool) -> Bool {
        guard let path else { return !wifiOnly }
        guard path.isSatisfied else { return false }
        return !wifiOnly || (!path.isExpensive && !path.isConstrained)
    }
}

/// Watch Later videos the auto-download already handled. Nil until the first run after it was turned on.
public protocol WatchLaterHandledStoring: Sendable {
    func load() -> Set<String>?
    func save(_ handled: Set<String>?)
}

/// Kept in the app's defaults: video IDs only, no account data. `UserDefaults` is thread-safe; nothing else is stored.
public struct WatchLaterHandledDefaults: WatchLaterHandledStoring, @unchecked Sendable {
    public static let key = "offline.watchLater.handledIDs"
    private let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public func load() -> Set<String>? { defaults.stringArray(forKey: Self.key).map(Set.init) }
    public func save(_ handled: Set<String>?) {
        if let handled {
            defaults.set(handled.sorted(), forKey: Self.key)
        } else {
            defaults.removeObject(forKey: Self.key)
        }
    }
}
