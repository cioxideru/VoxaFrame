import Foundation

/// The videos of one downloaded playlist in the Offline library, with how far their downloads got.
public struct OfflinePlaylistGroup: Identifiable, Equatable, Sendable {
    public let playlist: OfflinePlaylist
    /// In library order.
    public var videoIDs: [String] = []
    /// Videos with a saved picture.
    public var saved = 0
    /// Videos with a download queued, resolving or running.
    public var running = 0
    /// Videos with a failed download and none running.
    public var failed = 0
    public var id: String { playlist.id }
    public var total: Int { videoIDs.count }
    /// Saved videos out of all of them.
    public var progress: Double { total == 0 ? 0 : Double(saved) / Double(total) }
}

public enum OfflinePlaylistGroups {
    /// One group per playlist, in the order their first video appears; videos saved alone are not grouped.
    public static func groups(entries: [OfflineEntry], jobs: [OfflineJob]) -> [OfflinePlaylistGroup] {
        var groups: [OfflinePlaylistGroup] = []
        var index: [String: Int] = [:]
        let jobsByVideo = Dictionary(grouping: jobs, by: \.videoID)
        for entry in entries {
            guard let playlist = entry.playlist else { continue }
            let position = index[playlist.id] ?? groups.count
            if position == groups.count {
                index[playlist.id] = position
                groups.append(OfflinePlaylistGroup(playlist: playlist))
            }
            groups[position].videoIDs.append(entry.id)
            let videoJobs = jobsByVideo[entry.id] ?? []
            if entry.assets.contains(where: { [.video, .hls].contains($0.track.kind) }) { groups[position].saved += 1 }
            if videoJobs.contains(where: OfflineSizes.isActive) {
                groups[position].running += 1
            } else if videoJobs.contains(where: { $0.state == .failed }) {
                groups[position].failed += 1
            }
        }
        return groups
    }

    /// Entries saved alone, which the library lists as rows of their own.
    public static func ungrouped(_ entries: [OfflineEntry]) -> [OfflineEntry] {
        entries.filter { $0.playlist == nil }
    }

    public static func entries(of playlistID: String, in entries: [OfflineEntry]) -> [OfflineEntry] {
        entries.filter { $0.playlist?.id == playlistID }
    }
}
