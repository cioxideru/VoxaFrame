import Foundation
import Observation
import SmartTubeIOSCore
import os

private let artworkLog = Logger(subsystem: appSubsystem, category: "OfflineArtwork")

/// Fetches the bytes of a cover image.
protocol OfflineArtworkFetching: Sendable {
    func artwork(from url: URL) async throws -> Data
}

/// Used until `configure` installs the real fetcher, so a coordinator built outside the app never reaches the network.
private struct InertArtworkFetcher: OfflineArtworkFetching {
    // swiftlint:disable:next async_without_await
    func artwork(from url: URL) async throws -> Data { throw URLError(.notConnectedToInternet) }
}

/// An HTTPS image of a sensible size; anything else is not saved.
struct OfflineArtworkDownloader: OfflineArtworkFetching {
    static let maximumBytes = 5 * 1_024 * 1_024

    func artwork(from url: URL) async throws -> Data {
        guard url.scheme == "https" else { throw URLError(.unsupportedURL) }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
            http.mimeType?.hasPrefix("image/") == true, !data.isEmpty, data.count <= Self.maximumBytes
        else { throw URLError(.badServerResponse) }
        return data
    }
}

@MainActor
final class OfflineArtworkState {
    var fetcher: any OfflineArtworkFetching = InertArtworkFetcher()
    /// Videos whose cover is being fetched; a second request for the same video is dropped.
    var pending: Set<String> = []
}

/// Covers for saved videos: fetched best effort after a download or a local start, stored with the entry.
extension OfflineCoordinator {
    func configureArtwork() {
        artwork.fetcher = OfflineArtworkDownloader()
    }

    /// Never awaited by a download or a playback start: a failed cover only leaves the placeholder.
    func fetchArtworkIfMissing(videoID: String) {
        guard let entry = snapshot.entries.first(where: { $0.id == videoID }), entry.artworkFilename == nil,
            let url = entry.video.thumbnailURL, !persistenceBlocked, artwork.pending.insert(videoID).inserted
        else { return }
        Task { await storeArtwork(videoID: videoID, from: url) }
    }

    @discardableResult func storeArtwork(videoID: String, from url: URL) async -> Bool {
        defer { artwork.pending.remove(videoID) }
        do {
            let data = try await artwork.fetcher.artwork(from: url)
            guard !persistenceBlocked else { return false }
            apply(try await store.setArtwork(videoID: videoID, data: data))
            return true
        } catch {
            artworkLog.notice(
                "Cover not saved videoId=\(videoID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
