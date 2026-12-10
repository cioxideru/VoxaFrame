import Foundation

// MARK: - LocalSubscriptionFeedService
//
// Builds a subscription feed from locally followed channels, with no authentication.
// Mirrors FreeTube's SubscriptionsVideos fetch strategy:
//   Primary:  YouTube public Atom/RSS feed (no auth, returns last ~15 videos per channel)
//   Fallback: InnerTube fetchChannelVideos (no auth, richer metadata, more rate-limit risk)
//
// Implemented as a Sendable struct — all mutable state lives in the actor dependencies
// (LocalSubscriptionStore, LocalSubscriptionFeedCache) that are passed as parameters.

public enum LocalSubscriptionFeedError: LocalizedError, Equatable {
    case allChannelsFailed

    public var errorDescription: String? {
        "Couldn't load your subscriptions. Check your connection and try again."
    }
}

public struct LocalSubscriptionFeedService: Sendable {

    // MARK: - Singleton

    public static let shared = LocalSubscriptionFeedService()

    // MARK: - Dependencies

    let session: URLSession
    static let maxConcurrentChannels = 4
    private typealias ChannelResult = (channelId: String, feed: RSSParseResult)

    // MARK: - Init

    public init(session: URLSession = .shared) {
        self.session = session
    }

    // MARK: - Public API

    /// Fetches new videos for all locally followed channels.
    /// Returns videos sorted newest-first, deduplicated by videoId.
    /// Updates channel name / thumbnail metadata as a side effect.
    ///
    /// - Parameters:
    ///   - store: Where followed channels are persisted. Defaults to `.shared`.
    ///   - cache: Per-channel TTL cache. Defaults to `.shared`.
    ///   - api: InnerTube API instance used as RSS fallback (no auth required for channel videos).
    public func fetchFeed(
        store: LocalSubscriptionStore = .shared,
        cache: LocalSubscriptionFeedCache = .shared,
        api: any InnerTubeAPIProtocol
    ) async -> [Video] {
        (try? await loadFeed(store: store, cache: cache, api: api)) ?? []
    }

    /// `fetchFeed`, but throws `LocalSubscriptionFeedError.allChannelsFailed` when there are followed channels
    /// and not one of them loaded (offline, every RSS and InnerTube request failed), so a refresh can keep the
    /// feed it shows instead of replacing it with an empty one. A valid empty channel feed counts as loaded.
    public func loadFeed(
        store: LocalSubscriptionStore = .shared,
        cache: LocalSubscriptionFeedCache = .shared,
        api: any InnerTubeAPIProtocol
    ) async throws -> [Video] {
        let channels = await store.allChannels()
        guard !channels.isEmpty, !Task.isCancelled else { return [] }

        // Force RSS-only when following many channels to avoid InnerTube rate limiting.
        // Matches FreeTube's 125-channel threshold.
        let forceRSS = channels.count >= 125

        var allVideos: [Video] = []
        var loadedChannels = 0
        var metadataUpdates: [(channelId: String, name: String)] = []

        await withTaskGroup(of: ChannelResult?.self) { group in
            var remaining = channels.makeIterator()
            for _ in 0..<Self.maxConcurrentChannels {
                guard !Task.isCancelled, let channel = remaining.next() else { break }
                group.addTask { await fetchChannel(channel, forceRSS: forceRSS, cache: cache, api: api) }
            }
            for await result in group {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                if let result {
                    loadedChannels += 1
                    allVideos.append(contentsOf: result.feed.videos)
                    if let name = result.feed.channelName {
                        metadataUpdates.append((result.channelId, name))
                    }
                }
                if let channel = remaining.next() {
                    group.addTask { await fetchChannel(channel, forceRSS: forceRSS, cache: cache, api: api) }
                }
            }
        }

        if loadedChannels == 0, !Task.isCancelled { throw LocalSubscriptionFeedError.allChannelsFailed }

        // Persist any updated channel names / thumbnails from RSS
        for update in metadataUpdates {
            guard !Task.isCancelled else { return [] }
            await store.updateMetadata(
                channelId: update.channelId,
                title: update.name,
                thumbnailURL: nil
            )
        }

        // Deduplicate by videoId — preserve the RSS/InnerTube arrival order rather
        // than sorting by date so both the pinned shorts row and the regular video
        // grid show videos in the same order as they were fetched from each channel.
        var seen = Set<String>()
        guard !Task.isCancelled else { return [] }
        return
            allVideos
            .filter { seen.insert($0.id).inserted }
    }

    // MARK: - Per-channel fetch (nonisolated — no actor state accessed)

    private func fetchChannel(
        _ channel: LocalChannel, forceRSS: Bool, cache: LocalSubscriptionFeedCache, api: any InnerTubeAPIProtocol
    ) async -> ChannelResult? {
        guard !Task.isCancelled else { return nil }
        if let cached = await cache.videos(for: channel.id) {
            return (channel.id, RSSParseResult(channelName: nil, videos: cached))
        }
        guard !Task.isCancelled,
            let result = await Self.fetchChannelVideos(
                channel: channel, forceRSS: forceRSS, api: api, session: session),
            !Task.isCancelled
        else { return nil }
        await cache.store(videos: result.videos, for: channel.id)
        return (channel.id, result)
    }

    /// RSS primary → InnerTube fallback.
    /// Returns a successful feed, including a valid empty one; nil means failure or cancellation.
    private static func fetchChannelVideos(
        channel: LocalChannel,
        forceRSS: Bool,
        api: any InnerTubeAPIProtocol,
        session: URLSession
    ) async -> RSSParseResult? {
        // Try RSS first (no rate limiting, no auth)
        if let result = await fetchViaRSS(channel: channel, session: session) {
            return result
        }

        // RSS failed — fall back to InnerTube channel videos (no auth required)
        if !Task.isCancelled, !forceRSS, let videos = await fetchViaInnerTube(channel: channel, api: api) {
            return RSSParseResult(channelName: nil, videos: videos)
        }

        return nil
    }

    // MARK: - RSS fetch

    /// Loads one feed URL; `nil` on any failure or a non-2xx status.
    public typealias RSSLoader = @Sendable (URL) async -> Data?

    public static func sessionLoader(_ session: URLSession) -> RSSLoader {
        { url in
            guard let (data, response) = try? await session.data(from: url),
                let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
            else { return nil }
            return data
        }
    }

    private static func fetchViaRSS(channel: LocalChannel, session: URLSession) async -> RSSParseResult? {
        await fetchChannelRSS(channelId: channel.id, load: sessionLoader(session))
    }

    /// A channel's uploads feed with Shorts marked from its Shorts playlist feed (best effort).
    /// `nil` when neither the primary nor the fallback uploads feed loads.
    public static func fetchChannelRSS(channelId: String, load: RSSLoader) async -> RSSParseResult? {
        // Fetch uploads and Shorts playlist feeds concurrently.
        // Shorts RSS is best-effort: if unavailable the enrichment step is skipped.
        async let uploadsPrimary = fetchRSS(url: YouTubeRSS.feedURL(for: channelId), channelId: channelId, load: load)
        async let shortsFetch = fetchRSS(
            url: YouTubeRSS.shortsFeedURL(for: channelId), channelId: channelId, load: load)

        // Await both concurrent fetches before any serial work.
        let primaryResult = await uploadsPrimary
        let shortsFetchResult = await shortsFetch
        guard !Task.isCancelled else { return nil }

        // Resolve uploads: primary first, then fallback if needed.
        let uploads: RSSParseResult
        if let result = primaryResult {
            uploads = result
        } else if let fallback = await fetchRSS(
            url: YouTubeRSS.fallbackFeedURL(for: channelId), channelId: channelId, load: load)
        {
            uploads = fallback
        } else {
            return nil
        }
        return markingShorts(uploads, shortIDs: Set(shortsFetchResult?.videos.map(\.id) ?? []))
    }

    /// Marks the uploads that also appear in the channel's Shorts feed (the uploads RSS feed
    /// cannot tell Shorts apart).
    static func markingShorts(_ uploads: RSSParseResult, shortIDs: Set<String>) -> RSSParseResult {
        guard !shortIDs.isEmpty else { return uploads }
        let enriched = uploads.videos.map { v -> Video in
            guard shortIDs.contains(v.id) else { return v }
            var copy = v
            copy.isShort = true
            return copy
        }
        return RSSParseResult(channelName: uploads.channelName, videos: enriched)
    }

    private static func fetchRSS(url: URL, channelId: String, load: RSSLoader) async -> RSSParseResult? {
        guard !Task.isCancelled, let data = await load(url) else { return nil }
        let result = parseYouTubeRSS(data, channelId: channelId)
        return result.isValidFeed && !Task.isCancelled ? result : nil
    }

    // MARK: - InnerTube fallback

    private static func fetchViaInnerTube(channel: LocalChannel, api: any InnerTubeAPIProtocol) async -> [Video]? {
        guard !Task.isCancelled else { return nil }
        do {
            let group = try await api.fetchChannelVideos(channelId: channel.id, continuationToken: nil)
            return Task.isCancelled ? nil : group.videos
        } catch {
            return nil
        }
    }
}
