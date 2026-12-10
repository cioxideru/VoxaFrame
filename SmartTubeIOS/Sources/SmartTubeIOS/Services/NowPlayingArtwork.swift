import Foundation
import SmartTubeIOSCore

/// Where the lock-screen cover comes from. Local playback uses only the cover saved with the entry, never the
/// network; its identity differs from the online one, so an earlier online fetch for the same video cannot
/// publish artwork after a local start.
struct NowPlayingArtwork: Equatable {
    let key: String
    let url: URL

    /// Nil when there is nothing to show: no thumbnail online, or no saved cover for a local file.
    static func source(for video: Video) -> Self? {
        if video.isDownloaded {
            return video.localArtworkURL.map { Self(key: "local:\(video.id)", url: $0) }
        }
        return video.thumbnailURL.map { Self(key: video.id, url: $0) }
    }
}
