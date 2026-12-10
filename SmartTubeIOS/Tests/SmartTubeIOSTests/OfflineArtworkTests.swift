import Foundation
import Testing
import os

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

/// Returns fixed bytes and records which covers were asked for.
private final class FakeArtworkFetcher: OfflineArtworkFetching {
    private let requests = OSAllocatedUnfairLock(initialState: [URL]())
    let bytes: Data
    init(bytes: Data) { self.bytes = bytes }
    var requested: [URL] { requests.withLock { $0 } }
    // swiftlint:disable:next async_without_await
    func artwork(from url: URL) async throws -> Data {
        requests.withLock { $0.append(url) }
        return bytes
    }
}

@Suite("Offline saved artwork")
struct OfflineArtworkTests {
    private static let thumbnail = URL(string: "https://example.invalid/cover.jpg")

    private static func savedStore(_ directory: URL) async throws -> (OfflineLibraryStore, OfflineEntry) {
        let store = OfflineLibraryStore(directory: directory)
        let video = Video(id: "cover", title: "Cover", channelTitle: "Test", thumbnailURL: thumbnail, duration: 60)
        let sound = OfflineTrack(id: "en", kind: .audio, label: "English", language: "en")
        for job in try await store.enqueue(video: video, tracks: [sound]).jobs {
            try await store.update(attempt: job.attempt, state: .downloading)
            let staged = directory.appendingPathComponent(job.attempt.uuidString + ".m4a")
            try Data([1]).write(to: staged)
            try await store.finish(attempt: job.attempt, staged: staged)
        }
        return (store, try #require(try await store.snapshot().entries.first))
    }

    @Test func storeSavesReplacesAndRemovesTheCover() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (store, _) = try await Self.savedStore(directory)
        #expect(try await store.artworkURL(videoID: "cover") == nil)

        try await store.setArtwork(videoID: "cover", data: Data([1, 2, 3]))
        let first = try #require(try await store.artworkURL(videoID: "cover"))
        #expect(try Data(contentsOf: first) == Data([1, 2, 3]))
        #expect(first.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL)

        try await store.setArtwork(videoID: "cover", data: Data([4]))
        let second = try #require(try await store.artworkURL(videoID: "cover"))
        #expect(second != first)
        #expect(!FileManager.default.fileExists(atPath: first.path))

        try await store.setArtwork(videoID: "missing", data: Data([5]))
        try await store.setArtwork(videoID: "cover", data: Data())
        #expect(try await store.artworkURL(videoID: "cover") == second)

        try await store.beginRemoval(videoID: "cover")
        try await store.completeRemovals()
        #expect(!FileManager.default.fileExists(atPath: second.path))
        #expect(try await store.artworkURL(videoID: "cover") == nil)
    }

    @MainActor @Test func playbackUsesTheSavedCoverAndFetchesAMissingOneOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (store, entry) = try await Self.savedStore(directory)
        let transport = OfflineFakeTransport()
        defer { transport.continuation.finish() }
        let coordinator = OfflineCoordinator(
            store: store, transport: transport, resolver: OfflineFakeResolver(),
            notifications: OfflineFakeNotifications(),
            demand: PlaybackDemandCoordinator(waitForRecovery: {}, waitForBudget: {}))
        coordinator.apply(try await store.snapshot())
        let fetcher = FakeArtworkFetcher(bytes: Data([7, 7]))
        coordinator.artwork.fetcher = fetcher
        let sound = try #require(entry.assets.first)

        let first = try await coordinator.playbackVideo(entry: entry, audioOnly: sound, translation: nil)
        #expect(first.localArtworkURL == nil)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while try await store.artworkURL(videoID: "cover") == nil, ContinuousClock.now < deadline {
            await Task.yield()
        }

        let second = try await coordinator.playbackVideo(entry: entry, audioOnly: sound, translation: nil)
        let saved = try #require(second.localArtworkURL)
        #expect(try Data(contentsOf: saved) == Data([7, 7]))
        #expect(fetcher.requested == [try #require(Self.thumbnail)])
    }

    @MainActor @Test func coverIsNotSavedWithoutAFetcherOrAThumbnail() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (store, _) = try await Self.savedStore(directory)
        let transport = OfflineFakeTransport()
        defer { transport.continuation.finish() }
        let coordinator = OfflineCoordinator(
            store: store, transport: transport, resolver: OfflineFakeResolver(),
            notifications: OfflineFakeNotifications(),
            demand: PlaybackDemandCoordinator(waitForRecovery: {}, waitForBudget: {}))
        // The default fetcher never reaches the network.
        #expect(await !coordinator.storeArtwork(videoID: "cover", from: try #require(Self.thumbnail)))
        #expect(try await store.artworkURL(videoID: "cover") == nil)
    }

    @Test func lockScreenCoverNeverUsesTheNetworkForALocalFile() throws {
        var online = Video(id: "v", title: "V", channelTitle: "T", thumbnailURL: Self.thumbnail)
        let thumbnail = try #require(Self.thumbnail)
        #expect(NowPlayingArtwork.source(for: online) == NowPlayingArtwork(key: "v", url: thumbnail))
        online.thumbnailURL = nil
        #expect(NowPlayingArtwork.source(for: online) == nil)

        var local = Video(id: "v", title: "V", channelTitle: "T", thumbnailURL: Self.thumbnail)
        local.localFileURL = URL(fileURLWithPath: "/tmp/v.m4a")
        #expect(NowPlayingArtwork.source(for: local) == nil)
        let cover = URL(fileURLWithPath: "/tmp/artwork-1")
        local.localArtworkURL = cover
        #expect(NowPlayingArtwork.source(for: local) == NowPlayingArtwork(key: "local:v", url: cover))
    }
}
