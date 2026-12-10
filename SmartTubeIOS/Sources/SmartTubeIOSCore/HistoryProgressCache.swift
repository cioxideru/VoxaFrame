import Foundation

// MARK: - HistoryProgressCache (PLAN-0058)

/// Video ID → YouTube's own progress (0...1) read from the first pages of the account's History, for channel
/// videos whose response carried none. It belongs to one sign-in and Brand Account (`owner`): another owner, a
/// sign-out or an expired entry loads it again. Entries without a progress bar in History are left out, so
/// hide-watched still acts only on YouTube's progress (#121).
struct HistoryProgressCache {
    /// History pages read for one map.
    static let pageLimit = 3
    /// How long a loaded map is reused.
    static let lifetime: TimeInterval = 600

    private var owner: String?
    private var loadedAt: Date?
    private var progress: [String: Double] = [:]
    private var pending: (owner: String, task: Task<[String: Double]?, Never>)?

    /// The stored map for `owner`, while it is fresh.
    func progress(for owner: String, now: Date) -> [String: Double]? {
        guard owner == self.owner, let loadedAt, now.timeIntervalSince(loadedAt) < Self.lifetime else { return nil }
        return progress
    }

    /// A load already running for `owner`, so two channel requests share one History read.
    func pendingLoad(for owner: String) -> Task<[String: Double]?, Never>? {
        pending?.owner == owner ? pending?.task : nil
    }

    mutating func begin(_ task: Task<[String: Double]?, Never>, owner: String) {
        pending = (owner, task)
    }

    /// Keeps `progress` for `owner`. An empty map (a failed or empty History) is not kept, so the next page retries.
    mutating func finish(_ progress: [String: Double], owner: String, now: Date) {
        guard pending?.owner == owner else { return }
        pending = nil
        guard !progress.isEmpty else { return }
        self.owner = owner
        self.progress = progress
        loadedAt = now
    }

    mutating func reset() {
        pending?.task.cancel()
        self = HistoryProgressCache()
    }

    /// One entry per video ID across History pages, newest first: the first occurrence wins.
    static func progressMap(from pages: [[Video]]) -> [String: Double] {
        var map: [String: Double] = [:]
        for video in pages.joined() where map[video.id] == nil {
            guard let progress = video.watchProgress, progress > 0 else { continue }
            map[video.id] = progress
        }
        return map
    }

    /// Fills `watchProgress` from `map` only where the response carried none: YouTube's progress on the video
    /// itself always beats History.
    static func fill(_ videos: [Video], from map: [String: Double]) -> [Video] {
        guard !map.isEmpty else { return videos }
        return videos.map { video in
            guard video.watchProgress == nil, let progress = map[video.id] else { return video }
            var filled = video
            filled.watchProgress = progress
            return filled
        }
    }
}
