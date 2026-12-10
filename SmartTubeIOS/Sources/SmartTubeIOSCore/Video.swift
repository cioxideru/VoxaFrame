import Foundation

// MARK: - Video

/// Mirrors the Android `Video` data model.
public struct Video: Identifiable, Hashable, Codable, Sendable {
    public let id: String  // videoId
    public var title: String
    public var channelTitle: String
    public var channelId: String?
    public var description: String?
    public var thumbnailURL: URL?
    public var duration: TimeInterval?  // seconds
    public var viewCount: Int?
    public var publishedAt: Date?
    /// Raw relative-date text from the API (e.g. "2 years ago", "3 months ago").
    /// Preserved for display so the UI shows the honest approximation instead of
    /// formatting the computed `publishedAt` as a precise "May 12"-style string.
    public var publishedTimeText: String?
    public var isLive: Bool
    public var isUpcoming: Bool
    public var isShort: Bool
    /// True only when the API response explicitly provided a portrait thumbnail
    /// (i.e. from reelItemRenderer). False for Shorts detected via other signals
    /// (ustreamerConfig, reelWatchEndpoint, etc.) whose portrait thumbnail slot
    /// on YouTube's CDN returns a blank black image rather than a real thumb.
    public var hasPortraitThumbnail: Bool
    public var watchProgress: Double?  // 0.0 – 1.0
    public var playlistId: String?
    public var playlistIndex: Int?
    /// The playlist-entry token for this video within the playlist it was fetched from
    /// (InnerTube's `playlistVideoRenderer.setVideoId`). Distinct from `id` (the video ID) —
    /// a playlist can hold the same video more than once, so removing an item from a playlist
    /// (`ACTION_REMOVE_VIDEO`) is keyed by this token, not by video ID. `nil` when the video
    /// wasn't fetched as part of a playlist listing.
    public var setVideoId: String?
    public var badges: [String]
    // Feed feedback tokens (session-scoped, from InnerTube menuRenderer)
    public var notInterestedToken: String?  // "Not interested" — hide this video
    public var dontLikeToken: String?  // "Don't like this video"
    public var hideChannelToken: String?  // "Don't recommend channel"
    /// The TV menu panel that holds the tokens when the feed sent none inline (TV tiles since 2026-09).
    public var feedbackPanel: FeedbackPanel?
    // MARK: DeArrow overrides (applied from VideoPreloadCache after cache consume)
    public var deArrowTitle: String?
    public var deArrowThumbnailTimestamp: Double?
    // MARK: Local playback (in-app downloads — never persisted to cache JSON)
    /// Transient local file URL set when playing a downloaded video.
    /// Excluded from `CodingKeys` — never persisted to JSON cache.
    public var localFileURL: URL? = nil
    public var localAudioFileURL: URL?
    public var localTranslationFileURL: URL?
    public var localTranslationLanguage: String?
    /// The cover saved with an offline entry; shown instead of the remote thumbnail during local playback.
    public var localArtworkURL: URL?
    /// `localFileURL` is a saved audio file with no picture (an audio-only offline entry).
    public var localFileIsAudioOnly = false
    /// `true` when this video refers to a local downloaded file rather than a remote stream.
    public var isDownloaded: Bool { localFileURL != nil }
    public func hasSamePlaybackSource(as other: Video) -> Bool {
        id == other.id && localFileURL == other.localFileURL && localAudioFileURL == other.localAudioFileURL
            && localTranslationFileURL == other.localTranslationFileURL
            && localFileIsAudioOnly == other.localFileIsAudioOnly
    }
    /// Playing a saved audio-only entry: the player shows the artwork instead of a picture.
    public var isLocalAudioOnly: Bool { localFileURL != nil && localFileIsAudioOnly }

    private enum CodingKeys: String, CodingKey {
        case id, title, channelTitle, channelId, description, thumbnailURL, duration
        case viewCount, publishedAt, publishedTimeText, isLive, isUpcoming, isShort, hasPortraitThumbnail
        case watchProgress, playlistId, playlistIndex, setVideoId, badges
        case notInterestedToken, dontLikeToken, hideChannelToken, feedbackPanel
        case deArrowTitle, deArrowThumbnailTimestamp
        // localFileURL intentionally omitted — runtime only, never persisted to cache JSON
    }

    public init(
        id: String,
        title: String,
        channelTitle: String,
        channelId: String? = nil,
        description: String? = nil,
        thumbnailURL: URL? = nil,
        duration: TimeInterval? = nil,
        viewCount: Int? = nil,
        publishedAt: Date? = nil,
        publishedTimeText: String? = nil,
        isLive: Bool = false,
        isUpcoming: Bool = false,
        isShort: Bool = false,
        hasPortraitThumbnail: Bool = false,
        watchProgress: Double? = nil,
        playlistId: String? = nil,
        playlistIndex: Int? = nil,
        setVideoId: String? = nil,
        badges: [String] = [],
        notInterestedToken: String? = nil,
        dontLikeToken: String? = nil,
        hideChannelToken: String? = nil,
        feedbackPanel: FeedbackPanel? = nil
    ) {
        self.id = id
        self.title = title
        self.channelTitle = channelTitle
        self.channelId = channelId
        self.description = description
        self.thumbnailURL = thumbnailURL
        self.duration = duration
        self.viewCount = viewCount
        self.publishedAt = publishedAt
        self.publishedTimeText = publishedTimeText
        self.isLive = isLive
        self.isUpcoming = isUpcoming
        self.isShort = isShort
        self.hasPortraitThumbnail = hasPortraitThumbnail
        self.watchProgress = watchProgress
        self.playlistId = playlistId
        self.playlistIndex = playlistIndex
        self.setVideoId = setVideoId
        self.badges = badges
        self.notInterestedToken = notInterestedToken
        self.dontLikeToken = dontLikeToken
        self.hideChannelToken = hideChannelToken
        self.feedbackPanel = feedbackPanel
    }
}

// MARK: - Chapter

/// A named time-range bookmark within a video.
/// Mirrors Android's Chapter data class in YouTubeMediaItem.
public struct Chapter: Identifiable, Hashable, Sendable, Codable {
    public let id: UUID
    public let title: String
    public let startTime: TimeInterval  // seconds from the start

    public init(title: String, startTime: TimeInterval) {
        self.id = UUID()
        self.title = title
        self.startTime = startTime
    }
}

// MARK: - Convenience helpers

public extension Video {
    var formattedDuration: String {
        guard let duration else { return "" }
        return formatDuration(duration)
    }

    var formattedViewCount: String {
        guard let viewCount else { return "" }
        switch viewCount {
        case 0..<1_000: return "\(viewCount) views"
        case 1_000..<1_000_000: return String(format: "%.1fK views", Double(viewCount) / 1_000)
        default: return String(format: "%.1fM views", Double(viewCount) / 1_000_000)
        }
    }

    /// How long ago the video was published: "45 minutes", "6 hours", "5 days", "1.5 weeks",
    /// "3 months", "2 years". Falls back to the API's own text when there is no date.
    func publishedAgeLabel(now: Date = Date(), locale: Locale = .autoupdatingCurrent) -> String? {
        guard let publishedAt else {
            // Same shape as the computed labels: "3 years", not "Streamed 3 years ago".
            let raw = publishedTimeText?
                .replacingOccurrences(of: RelativeDate.liveEventPrefix, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\s+ago$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            return raw?.isEmpty == false ? raw : nil
        }
        return Self.ageLabel(max(0, now.timeIntervalSince(publishedAt)), locale: locale)
    }

    /// Weeks and longer round to the nearest half; unit lengths come from `RelativeDate`.
    static func ageLabel(_ seconds: TimeInterval, locale: Locale = .autoupdatingCurrent) -> String {
        let hour: TimeInterval = 3_600
        let day = RelativeDate.day
        func halves(_ value: Double) -> Double { (value * 2).rounded() / 2 }
        func label(_ value: Double, _ unit: String) -> String {
            let number = value.formatted(.number.precision(.fractionLength(0...1)).locale(locale))
            return "\(number) \(unit)\(value == 1 ? "" : "s")"
        }
        switch seconds {
        case ..<hour: return label(max(1, (seconds / 60).rounded(.down)), "minute")
        case ..<day: return label((seconds / hour).rounded(.down), "hour")
        case ..<RelativeDate.week: return label((seconds / day).rounded(.down), "day")
        case ..<RelativeDate.month: return label(halves(seconds / RelativeDate.week), "week")
        case ..<RelativeDate.year: return label(halves(seconds / RelativeDate.month), "month")
        default: return label(halves(seconds / RelativeDate.year), "year")
        }
    }

    /// High-quality thumbnail URL using YouTube's image CDN (480×360, always available).
    var highQualityThumbnailURL: URL? {
        URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg")
    }

    /// #121: true when `watchProgress` (YouTube's own resume-progress signal, not a
    /// local-only tracker) is at or past `threshold`. `nil` watchProgress (never
    /// started, or the API didn't report one) is never considered watched.
    func isWatched(threshold: Double) -> Bool {
        guard let watchProgress else { return false }
        return watchProgress >= threshold
    }

    /// The progress cards and offline rows show, given the fraction saved on this device: YouTube's 100 % beats an
    /// earlier saved position (Android SmartTube 348cbe28); otherwise the saved fraction, then YouTube's.
    public func displayedWatchProgress(saved: Double?) -> Double? {
        if isFullyWatchedOnYouTube, let watchProgress { return watchProgress }
        return saved ?? watchProgress
    }

    /// True when YouTube reports this video as 100 % watched; that completion beats a position saved on this device
    /// on cards, Offline rows and on resume (OQ-0025).
    var isFullyWatchedOnYouTube: Bool {
        guard let watchProgress else { return false }
        return watchProgress >= 1
    }

    /// The URL the app's own Share actions hand to ShareLink/UIActivityViewController
    /// (#104). Deliberately just `watch?v=<id>` — no `si=` or other tracking query
    /// parameters — so this is the single place to check/fix if that ever regresses,
    /// instead of four separate `URL(string: "https://www.youtube.com/watch?v=...")`
    /// literals across VideoCardView, ShortsCardView, and
    /// PlayerView+Overlays.
    var shareURL: URL? {
        URL(string: "https://www.youtube.com/watch?v=\(id)")
    }

    /// Standard-definition thumbnail (640×480). Available for most videos.
    var sdThumbnailURL: URL? {
        URL(string: "https://i.ytimg.com/vi/\(id)/sddefault.jpg")
    }

    /// Medium-quality thumbnail (320×180, always available — last resort).
    var mqThumbnailURL: URL? {
        URL(string: "https://i.ytimg.com/vi/\(id)/mqdefault.jpg")
    }

    /// Ordered static CDN fallbacks to try when `thumbnailURL` fails.
    /// Priority: sddefault (640×480) → hqdefault (480×360) → mqdefault (320×180).
    var thumbnailFallbackURLs: [URL] {
        [sdThumbnailURL, highQualityThumbnailURL, mqThumbnailURL].compactMap { $0 }
    }

    /// 1280×720; only exists when the video was uploaded in HD (404 otherwise).
    var maxResThumbnailURL: URL? {
        URL(string: "https://i.ytimg.com/vi/\(id)/maxresdefault.jpg")
    }

    /// Fallbacks after `maxResThumbnailURL`: hq720 (1280×720, 16:9) → standard chain.
    var highResThumbnailFallbackURLs: [URL] {
        [hq720ThumbnailURL].compactMap { $0 } + thumbnailFallbackURLs
    }

    /// 1280×720 (16:9); missing for some older videos (404).
    var hq720ThumbnailURL: URL? {
        URL(string: "https://i.ytimg.com/vi/\(id)/hq720.jpg")
    }

    /// Portrait (9:16) thumbnail used for Shorts cards.
    /// YouTube generates `oardefault.jpg` (360×640) for every Short.
    var portraitThumbnailURL: URL? {
        URL(string: "https://i.ytimg.com/vi/\(id)/oardefault.jpg")
    }
}
