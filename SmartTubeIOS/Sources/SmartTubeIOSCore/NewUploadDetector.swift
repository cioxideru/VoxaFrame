import Foundation

// MARK: - NewUploadDetector
//
// Pure decision for new-upload notifications: which videos in freshly fetched feeds are new, and
// what the "seen" state becomes. Videos are grouped by channel; a channel the state has never seen
// is only seeded (no notification), so the first check, a newly followed channel and signing in
// later never announce videos that were already there.

/// What the app remembers between checks: recent video IDs per channel and the last check time.
public struct SeenUploads: Codable, Equatable, Sendable {
    public struct Channel: Codable, Equatable, Sendable {
        /// Newest first, at most `NewUploadDetector.maxIDsPerChannel`.
        public var videoIDs: [String]
        public var updatedAt: Date

        public init(videoIDs: [String], updatedAt: Date) {
            self.videoIDs = videoIDs
            self.updatedAt = updatedAt
        }
    }

    /// A detected video whose notification has not been submitted yet.
    public struct Pending: Codable, Equatable, Sendable {
        public var video: Video
        /// Failed submissions so far.
        public var attempts: Int
        /// The signed-in account (and channel) whose subscriptions produced it; `nil` for
        /// followed channels and RSS feeds. Dropped once that account is no longer the active one.
        public var account: String?

        public init(video: Video, attempts: Int = 0, account: String? = nil) {
            self.video = video
            self.attempts = attempts
            self.account = account
        }
    }

    public var channels: [String: Channel]
    public var lastCheck: Date?
    /// Detected but not yet delivered, oldest first. A video stays here until its notification is
    /// submitted (or has failed `NewUploadDetector.maxDeliveryAttempts` times), so a failed or
    /// interrupted delivery is retried by the next check.
    public var pending: [Pending]

    public init(channels: [String: Channel] = [:], lastCheck: Date? = nil, pending: [Pending] = []) {
        self.channels = channels
        self.lastCheck = lastCheck
        self.pending = pending
    }

    /// Tolerates missing keys so a future field never resets the store.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        channels = (try? container.decodeIfPresent([String: Channel].self, forKey: .channels)) ?? [:]
        lastCheck = try? container.decodeIfPresent(Date.self, forKey: .lastCheck)
        pending = (try? container.decodeIfPresent([Pending].self, forKey: .pending)) ?? []
    }

    /// Drops queued alerts that came from an account other than `activeAccount` (sign-out, an
    /// account switch or a Brand Account switch), so one account's subscriptions are never
    /// announced to another. `nil` means signed out; an empty identity means signed in but not
    /// identifiable (no account ID yet after a relaunch), and then every account-derived alert is
    /// dropped, since it cannot be shown to belong to this account.
    public mutating func dropPending(notFrom activeAccount: String?) {
        let active = activeAccount ?? ""
        pending.removeAll { item in
            guard let account = item.account else { return false }
            return active.isEmpty || account != active
        }
    }

    /// The notification for `videoID` was submitted.
    public mutating func delivered(_ videoID: String) {
        pending.removeAll { $0.video.id == videoID }
    }

    /// Submitting the notification for `videoID` failed; it is dropped after the last attempt.
    public mutating func deliveryFailed(_ videoID: String) {
        guard let index = pending.firstIndex(where: { $0.video.id == videoID }) else { return }
        pending[index].attempts += 1
        if pending[index].attempts >= NewUploadDetector.maxDeliveryAttempts { pending.remove(at: index) }
    }
}

public enum NewUploadDetector {
    /// Video IDs remembered per channel. An RSS feed lists 15; the subscriptions page a few per channel.
    public static let maxIDsPerChannel = 50
    /// Channels remembered; the least recently updated are dropped first.
    public static let maxChannels = 1_000
    /// Most notifications from one check; the rest are marked seen silently.
    public static let maxNotificationsPerCheck = 8
    /// A video published longer ago than this is never announced, even if the store has not seen it
    /// (a channel that reorders its feed or an old upload resurfacing on the subscriptions page).
    public static let maxAge: TimeInterval = 7 * 24 * 60 * 60
    /// Submissions tried per notification before it is given up.
    public static let maxDeliveryAttempts = 3
    /// Undelivered notifications kept; the oldest are dropped first.
    public static let maxPending = 2 * maxNotificationsPerCheck

    public struct Result: Equatable, Sendable {
        /// Videos detected by this check, in feed order, deduplicated across sources and capped.
        /// They are queued in `state.pending`, which is what gets delivered.
        public var toNotify: [Video]
        /// The state to persist.
        public var state: SeenUploads

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.toNotify.map(\.id) == rhs.toNotify.map(\.id) && lhs.state == rhs.state
        }
    }

    /// The key a video's channel is remembered under: its channel ID, else its channel name.
    public static func channelKey(for video: Video) -> String? {
        if let id = video.channelId, !id.isEmpty { return id }
        let title = video.channelTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : "title:\(title)"
    }

    /// Shorts, live streams and premieres are not announced (they are still remembered as seen).
    /// Shorts are recognised where the feed says so: the RSS Shorts playlist and the InnerTube flags.
    /// Live streams and premieres are flagged only by InnerTube (the account's subscriptions): a
    /// channel's Atom feed does not mark them, and telling them apart would cost a request per
    /// video, so followed channels and RSS feeds announce them like any upload.
    public static func isAnnounceable(_ video: Video) -> Bool {
        !video.isShort && !video.isLive && !video.isUpcoming
    }

    /// Uploads from one source; `account` identifies the signed-in account for its subscriptions.
    public struct Feed: Sendable {
        public var videos: [Video]
        public var account: String?

        public init(videos: [Video], account: String? = nil) {
            self.videos = videos
            self.account = account
        }
    }

    /// Sources without an account (followed channels and RSS feeds).
    public static func evaluate(
        feeds: [[Video]], state: SeenUploads, now: Date, limit: Int = maxNotificationsPerCheck
    ) -> Result {
        evaluate(sources: feeds.map { Feed(videos: $0) }, state: state, now: now, limit: limit)
    }

    /// - Parameters:
    ///   - sources: freshly fetched uploads per source, each newest first. An empty or failed feed
    ///     changes nothing, so a network error never counts as a baseline.
    ///   - state: what earlier checks remembered.
    ///   - now: the check time; stored as `lastCheck` and used for `maxAge`.
    public static func evaluate(
        sources: [Feed], state: SeenUploads, now: Date, limit: Int = maxNotificationsPerCheck
    ) -> Result {
        var next = state
        next.lastCheck = now
        let known = Set(state.channels.values.flatMap(\.videoIDs))
        var handled = Set<String>()
        var fetched: [String: [String]] = [:]
        var toNotify: [Video] = []
        var accounts: [String: String] = [:]

        for (video, account) in sources.flatMap({ feed in feed.videos.map { ($0, feed.account) } }) {
            guard !video.id.isEmpty, let key = channelKey(for: video), handled.insert(video.id).inserted else {
                continue
            }
            fetched[key, default: []].append(video.id)
            guard let channel = state.channels[key], !channel.videoIDs.contains(video.id), !known.contains(video.id),
                isAnnounceable(video), toNotify.count < limit
            else { continue }
            if let published = video.publishedAt, now.timeIntervalSince(published) > maxAge { continue }
            toNotify.append(video)
            if let account { accounts[video.id] = account }
        }

        for (key, ids) in fetched {
            let previous = next.channels[key]?.videoIDs ?? []
            let merged = ids + previous.filter { !ids.contains($0) }
            next.channels[key] = .init(videoIDs: Array(merged.prefix(maxIDsPerChannel)), updatedAt: now)
        }
        if next.channels.count > maxChannels {
            let drop = next.channels.sorted { $0.value.updatedAt < $1.value.updatedAt }.prefix(
                next.channels.count - maxChannels)
            for (key, _) in drop { next.channels.removeValue(forKey: key) }
        }
        next.pending += toNotify.map { SeenUploads.Pending(video: $0, account: accounts[$0.id]) }
        if next.pending.count > maxPending { next.pending.removeFirst(next.pending.count - maxPending) }
        return Result(toNotify: toNotify, state: next)
    }
}

// MARK: - UploadCheckPolicy

/// When a check may run. Foreground checks are throttled; a background refresh is the system's
/// decision and runs unless the feature is off. Optional work yields to playback.
public enum UploadCheckPolicy {
    public enum Trigger: Sendable, Equatable {
        /// The app became active, or the macOS timer fired.
        case foreground
        /// iOS `BGAppRefreshTask`.
        case background
        /// The user just turned the feature on: seed now.
        case enabled
    }

    public enum Decision: Sendable, Equatable {
        case run
        case skip(Reason)
    }

    public enum Reason: Sendable, Equatable {
        case disabled, notAuthorized, tooSoon, playbackPriority
    }

    /// Minimum gap between foreground checks.
    public static let minimumForegroundInterval: TimeInterval = 15 * 60
    /// How long after a check the next background refresh is requested (the system decides when).
    public static let backgroundInterval: TimeInterval = 60 * 60
    /// How often the macOS app checks while it runs.
    public static let macTimerInterval: TimeInterval = 30 * 60

    /// What a decision looks at besides the trigger.
    public struct Context: Sendable, Equatable {
        public var enabled: Bool
        public var authorized: Bool
        public var playbackYielding: Bool
        public var lastCheck: Date?

        public init(enabled: Bool, authorized: Bool, playbackYielding: Bool, lastCheck: Date?) {
            self.enabled = enabled
            self.authorized = authorized
            self.playbackYielding = playbackYielding
            self.lastCheck = lastCheck
        }
    }

    public static func decide(trigger: Trigger, context: Context, now: Date) -> Decision {
        guard context.enabled else { return .skip(.disabled) }
        guard context.authorized else { return .skip(.notAuthorized) }
        if trigger == .foreground {
            if context.playbackYielding { return .skip(.playbackPriority) }
            if let lastCheck = context.lastCheck, now >= lastCheck,
                now.timeIntervalSince(lastCheck) < minimumForegroundInterval
            {
                return .skip(.tooSoon)
            }
        }
        return .run
    }

    /// The earliest begin date for the next background refresh, or `nil` to cancel it.
    public static func nextBackgroundRefresh(enabled: Bool, now: Date) -> Date? {
        enabled ? now.addingTimeInterval(backgroundInterval) : nil
    }
}
