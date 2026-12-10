import Foundation

/// Which Watch Later videos the opt-in auto-download queues. Pure, so the rules are testable without a library.
public enum WatchLaterAutoDownload {
    public static let playlistID = "WL"
    /// A run triggered by loading Watch Later or by the app becoming active waits this long after the last one.
    public static let minimumInterval: TimeInterval = 5 * 60

    public struct Decision: Equatable, Sendable {
        /// Videos to queue now, in Watch Later order.
        public var queue: [OfflineBatchItem] = []
        /// What to remember as handled for this identity after queueing.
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

    /// The account a run belongs to: the Google account's stable ID (`InnerTubeAPI.accountSubject()`, never the
    /// display name, which two accounts can share) plus the selected channel (Brand Account). Nil without an account
    /// ID: the run is then skipped rather than guessed. Handled videos are kept per identity.
    public static func identity(accountID: String?, pageID: String?) -> String? {
        guard let accountID, !accountID.isEmpty else { return nil }
        return "\(accountID)|\(pageID ?? "primary")"
    }
}

/// Watch Later videos the auto-download already handled, per account identity. Nil until the first run for that
/// identity after the setting was turned on.
public protocol WatchLaterHandledStoring: Sendable {
    func load(identity: String) -> Set<String>?
    func save(_ handled: Set<String>, identity: String)
    /// Forgets every identity (the setting was turned off or on).
    func reset()
}

/// Kept in the app's defaults: video IDs under a hash of the identity, so no account name is stored.
/// `UserDefaults` is thread-safe; nothing else is stored.
public struct WatchLaterHandledDefaults: WatchLaterHandledStoring, @unchecked Sendable {
    public static let key = "offline.watchLater.handledIDsByAccount"
    private let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public func load(identity: String) -> Set<String>? {
        stored()[Self.hash(identity)].map(Set.init)
    }
    public func save(_ handled: Set<String>, identity: String) {
        var all = stored()
        all[Self.hash(identity)] = handled.sorted()
        defaults.set(all, forKey: Self.key)
    }
    public func reset() { defaults.removeObject(forKey: Self.key) }
    private func stored() -> [String: [String]] {
        defaults.dictionary(forKey: Self.key) as? [String: [String]] ?? [:]
    }
    /// FNV-1a, 64 bit: stable across launches, unlike `hashValue`.
    static func hash(_ identity: String) -> String {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in identity.utf8 {
            value ^= UInt64(byte)
            value = value &* 0x0000_0100_0000_01b3
        }
        return String(value, radix: 16)
    }
}
