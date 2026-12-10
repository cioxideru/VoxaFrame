import Foundation

/// The playlist a saved video was downloaded with, so the library can group it.
public struct OfflinePlaylist: Codable, Hashable, Sendable {
    public let id: String
    public var title: String
    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

/// One video of a batch and the tracks to queue for it.
public struct OfflineBatchItem: Sendable, Equatable {
    public let video: Video
    public let tracks: [OfflineTrack]
    public init(video: Video, tracks: [OfflineTrack]) {
        self.video = video
        self.tracks = tracks
    }
}

/// Why a video of a batch is not queued.
public enum OfflineBatchSkip: String, Sendable, Equatable, CaseIterable {
    /// Private, deleted or otherwise unavailable.
    case unavailable
    /// Live now or upcoming: nothing to save yet.
    case live
    /// Already saved or already downloading.
    case saved
    /// The batch lists the same video more than once.
    case duplicate
}

/// What a batch would queue: the items in order, what it leaves out, and the estimated size.
public struct OfflineBatchPlan: Sendable, Equatable {
    public var items: [OfflineBatchItem] = []
    public var skipped: [String: OfflineBatchSkip] = [:]
    public init() {}
    public var tracks: [OfflineTrack] { items.flatMap(\.tracks) }
    /// The sum of the known estimates, voice-over included (the same sum the space check uses).
    public var estimatedBytes: Int64 { tracks.reduce(Int64(0)) { $0 + max(0, $1.estimatedBytes ?? 0) } }
    /// Items whose length is unknown, so the estimate leaves them out.
    public var unestimatedCount: Int {
        items.filter { $0.tracks.contains { ($0.estimatedBytes ?? 0) <= 0 } }.count
    }
    public func count(_ reason: OfflineBatchSkip) -> Int { skipped.values.filter { $0 == reason }.count }
}

/// Queues many videos with the default selection, the one a single video gets without the download sheet:
/// the automatic video with its original audio, plus a Yandex voice-over when the preferred audio language is one
/// Yandex translates into.
public enum OfflineBatch {
    /// The automatic source is usually the progressive 360p/720p H.264 file with audio; about 1 Mbit/s.
    public static let automaticBytesPerSecond: Int64 = 125_000
    /// Yandex voice-over MP3, about 128 kbit/s.
    public static let translationBytesPerSecond: Int64 = 16_000
    /// Titles YouTube gives playlist entries the viewer cannot play.
    static let unavailableTitles: Set<String> = ["[Private video]", "[Deleted video]", "[Unavailable video]"]

    /// The voice-over language the single-video sheet preselects, or nil.
    public static func translationLanguage(preferredAudioLanguage: String?, locale: Locale = .current) -> String? {
        guard
            let language = OfflineSelection.defaultLanguage(preference: preferredAudioLanguage, locale: locale),
            YandexVOTClient.targetLanguages.contains(language)
        else { return nil }
        return language
    }

    /// The default tracks of `video`, with size estimates from its duration so space checks count them.
    public static func defaultTracks(for video: Video, translationLanguage: String?) -> [OfflineTrack] {
        let seconds = video.duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        var automatic = OfflineTrack.automatic
        automatic.estimatedBytes = seconds.map { Int64($0.rounded(.up)) * automaticBytesPerSecond }
        // Yandex refuses longer videos; an unknown length is left to the resolver.
        guard let translationLanguage, (seconds ?? 0) <= YandexVOTClient.maximumDuration else { return [automatic] }
        var translation = OfflineTrack.translation(translationLanguage)
        translation.estimatedBytes = seconds.map { Int64($0.rounded(.up)) * translationBytesPerSecond }
        return [automatic, translation]
    }

    public static func skipReason(_ video: Video) -> OfflineBatchSkip? {
        if video.isLive || video.isUpcoming { return .live }
        if unavailableTitles.contains(video.title.trimmingCharacters(in: .whitespaces)) { return .unavailable }
        // Private and deleted entries carry neither a channel nor a length.
        if video.channelTitle.isEmpty && video.duration == nil { return .unavailable }
        return nil
    }

    /// True when the video has a saved picture or one still on its way.
    public static func isSaved(_ videoID: String, in snapshot: OfflineSnapshot) -> Bool {
        let picture: Set<OfflineTrack.Kind> = [.video, .hls]
        if snapshot.entries.first(where: { $0.id == videoID })?.assets.contains(where: {
            picture.contains($0.track.kind)
        }) == true {
            return true
        }
        return snapshot.jobs.contains {
            $0.videoID == videoID && picture.contains($0.track.kind) && OfflineSizes.isActive($0)
        }
    }

    public static func plan(
        videos: [Video], snapshot: OfflineSnapshot, translationLanguage: String?
    ) -> OfflineBatchPlan {
        var plan = OfflineBatchPlan()
        var seen = Set<String>()
        for video in videos {
            guard seen.insert(video.id).inserted else {
                if plan.skipped[video.id] == nil, !plan.items.contains(where: { $0.video.id == video.id }) {
                    plan.skipped[video.id] = .duplicate
                }
                continue
            }
            if let reason = skipReason(video) ?? (isSaved(video.id, in: snapshot) ? .saved : nil) {
                plan.skipped[video.id] = reason
                continue
            }
            plan.items.append(
                OfflineBatchItem(
                    video: video, tracks: defaultTracks(for: video, translationLanguage: translationLanguage))
            )
        }
        return plan
    }

    /// The longest prefix of `plan` that keeps the space check at `.enough`; what is left out waits for later.
    public static func fitting(_ plan: OfflineBatchPlan, free: Int64?, jobs: [OfflineJob]) -> [OfflineBatchItem] {
        var taken: [OfflineBatchItem] = []
        for item in plan.items {
            let tracks = taken.flatMap(\.tracks) + item.tracks
            guard OfflineSizes.queueSpaceCheck(free: free, jobs: jobs, adding: tracks) == .enough else { break }
            taken.append(item)
        }
        return taken
    }
}

/// Which network a download may use.
public enum OfflineNetworkPolicy {
    /// A Wi-Fi-only transfer needs a satisfied path that is neither expensive (cellular, hotspot) nor constrained
    /// (Low Data Mode). An unknown path counts as metered for Wi-Fi-only: a guess must not spend mobile data.
    public static func allows(_ path: ConnectivityPath?, wifiOnly: Bool) -> Bool {
        guard let path else { return !wifiOnly }
        guard path.isSatisfied else { return false }
        return !wifiOnly || (!path.isExpensive && !path.isConstrained)
    }
}
