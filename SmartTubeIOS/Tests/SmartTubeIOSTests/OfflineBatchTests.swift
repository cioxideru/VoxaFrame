import AVFoundation
import Foundation
import Testing

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

private func video(_ id: String, duration: TimeInterval? = 100, channel: String = "Channel") -> Video {
    Video(id: id, title: id, channelTitle: channel, duration: duration)
}

@Suite("Offline batch plan")
struct OfflineBatchPlanTests {
    @Test func skipsUnavailableLiveSavedAndDuplicateVideos() {
        var live = video("live")
        live.isLive = true
        var upcoming = video("upcoming")
        upcoming.isUpcoming = true
        var privateTitle = video("private")
        privateTitle.title = "[Private video]"
        let deleted = video("deleted", duration: nil, channel: "")
        var snapshot = OfflineSnapshot()
        var savedEntry = OfflineEntry(video: video("saved"))
        savedEntry.assets = [
            OfflineAsset(
                track: OfflineTrack(id: "muxed", kind: .video, label: "V", hasAudio: true), filename: "a.mp4",
                systemRelativePath: nil)
        ]
        snapshot.entries = [savedEntry, OfflineEntry(video: video("voice-only"))]
        snapshot.jobs = [
            OfflineJob(
                id: UUID(), batch: UUID(), attempt: UUID(), videoID: "running", track: .automatic, state: .downloading,
                progress: 0.5)
        ]
        let plan = OfflineBatch.plan(
            videos: [
                video("new"), live, upcoming, privateTitle, deleted, video("saved"), video("running"), video("new"),
                video("voice-only"),
            ],
            snapshot: snapshot, translationLanguage: nil)
        #expect(plan.items.map(\.video.id) == ["new", "voice-only"])
        #expect(plan.skipped["live"] == .live)
        #expect(plan.skipped["upcoming"] == .live)
        #expect(plan.skipped["private"] == .unavailable)
        #expect(plan.skipped["deleted"] == .unavailable)
        #expect(plan.skipped["saved"] == .saved)
        #expect(plan.skipped["running"] == .saved)
        // A repeated video that is queued once is not reported as skipped.
        #expect(plan.skipped["new"] == nil)
        #expect(plan.count(.live) == 2)
    }

    @Test func defaultTracksFollowTheSingleVideoDefaultWithEstimates() {
        let tracks = OfflineBatch.defaultTracks(for: video("v", duration: 60), translationLanguage: "ru")
        #expect(tracks.map(\.id) == [OfflineTrack.automatic.id, OfflineTrack.translation("ru").id])
        #expect(tracks[0].estimatedBytes == 60 * OfflineBatch.automaticBytesPerSecond)
        #expect(tracks[1].estimatedBytes == 60 * OfflineBatch.translationBytesPerSecond)
        let long = OfflineBatch.defaultTracks(
            for: video("long", duration: YandexVOTClient.maximumDuration + 1), translationLanguage: "ru")
        #expect(long.map(\.id) == [OfflineTrack.automatic.id])
        let unknown = OfflineBatch.defaultTracks(for: video("unknown", duration: nil), translationLanguage: nil)
        #expect(unknown.first?.estimatedBytes == nil)
    }

    @Test func translationLanguageIsTheSheetsPreselection() {
        #expect(OfflineBatch.translationLanguage(preferredAudioLanguage: "ru") == "ru")
        #expect(OfflineBatch.translationLanguage(preferredAudioLanguage: "original") == nil)
        #expect(OfflineBatch.translationLanguage(preferredAudioLanguage: "de") == nil)
        #expect(
            OfflineBatch.translationLanguage(preferredAudioLanguage: nil, locale: Locale(identifier: "en_US")) == "en")
    }

    @Test func estimateSumsKnownSizesAndCountsUnknownOnes() {
        let plan = OfflineBatch.plan(
            videos: [video("a", duration: 10), video("b", duration: nil, channel: "C")], snapshot: OfflineSnapshot(),
            translationLanguage: "en")
        #expect(
            plan.estimatedBytes == 10 * (OfflineBatch.automaticBytesPerSecond + OfflineBatch.translationBytesPerSecond))
        #expect(plan.unestimatedCount == 1)
    }

    @Test func fittingStopsWhereTheSpaceCheckWouldWarn() {
        let plan = OfflineBatch.plan(
            videos: (1...5).map { video("v\($0)", duration: 1_000) }, snapshot: OfflineSnapshot(),
            translationLanguage: nil)
        let perVideo = 1_000 * OfflineBatch.automaticBytesPerSecond
        let free = OfflineSizes.lowSpaceThreshold + 2 * perVideo + perVideo / 2
        #expect(OfflineBatch.fitting(plan, free: free, jobs: []).map(\.video.id) == ["v1", "v2"])
        #expect(OfflineBatch.fitting(plan, free: nil, jobs: []).count == 5)
        #expect(OfflineBatch.fitting(plan, free: 0, jobs: []).isEmpty)
    }

    @Test func confirmationTextNamesCountSizeAndSkips() {
        var plan = OfflineBatch.plan(
            videos: [video("a", duration: 10)], snapshot: OfflineSnapshot(), translationLanguage: nil)
        plan.skipped = ["s": .saved, "u": .unavailable]
        let text = PlaylistDownloadPresentation.message(plan: plan, check: .enough)
        #expect(text.contains("1"))
        #expect(text.contains(OfflinePresentation.bytesText(plan.estimatedBytes)))
        #expect(text.contains("already saved"))
        #expect(text.contains("unavailable"))
        #expect(PlaylistDownloadPresentation.skippedText(OfflineBatchPlan()) == nil)
        let low = PlaylistDownloadPresentation.message(plan: plan, check: .insufficient(free: 1, needed: 2))
        #expect(low.contains(OfflinePresentation.spaceWarning(.insufficient(free: 1, needed: 2)) ?? "-"))
    }
}

@Suite("Offline batch enqueue", .serialized)
@MainActor
struct OfflineBatchEnqueueTests {
    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    private func wait(_ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !predicate(), ContinuousClock.now < deadline { await Task.yield() }
        return predicate()
    }

    @Test func storeQueuesTheBatchInOneWriteAndRecordsThePlaylist() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let writes = WriteCounter()
        let store = OfflineLibraryStore(
            directory: folder,
            writeManifest: { data, url in
                writes.increment()
                try data.write(to: url, options: .atomic)
            })
        let playlist = OfflinePlaylist(id: "PL1", title: "Trip")
        let items = ["a", "b"].map { OfflineBatchItem(video: video($0), tracks: [.automatic]) }
        let snapshot = try await store.enqueue(items: items, playlist: playlist)
        #expect(writes.count == 1)
        #expect(snapshot.entries.map(\.playlist) == [playlist, playlist])
        #expect(Set(snapshot.jobs.map(\.batch)).count == 1)
        #expect(snapshot.jobs.map(\.videoID) == ["a", "b"])
        // The same batch again adds nothing: the jobs are still active.
        let again = try await store.enqueue(items: items, playlist: playlist)
        #expect(again.jobs.count == 2)
    }

    @Test func storeLeavesOutSavedVideosAndVideosBeingRemoved() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = OfflineLibraryStore(directory: folder)
        let job = try #require(try await store.enqueue(video: video("saved"), tracks: [.automatic]).jobs.first)
        try await store.update(
            attempt: job.attempt, state: .downloading,
            track: OfflineTrack(id: "muxed", kind: .video, label: "V", hasAudio: true))
        let staged = folder.appendingPathComponent(job.attempt.uuidString + ".mp4")
        try Data([1]).write(to: staged)
        try await store.finish(attempt: job.attempt, staged: staged)
        try await store.enqueue(video: video("leaving"), tracks: [.automatic])
        _ = try await store.beginRemoval(videoID: "leaving")
        let snapshot = try await store.enqueue(
            items: ["saved", "leaving", "fresh"].map { OfflineBatchItem(video: video($0), tracks: [.automatic]) },
            playlist: OfflinePlaylist(id: "PL", title: "P"))
        let queued = snapshot.jobs.filter { $0.state == .queued }.map(\.videoID)
        #expect(queued == ["fresh"])
        #expect(snapshot.entries.first { $0.id == "saved" }?.playlist == nil)
    }

    @Test func entriesWithoutAPlaylistStillDecode() throws {
        let json =
            #"{"video":{"id":"old","title":"Old","channelTitle":"C","isLive":false,"isUpcoming":false,"isShort":false,"hasPortraitThumbnail":false,"badges":[]},"assets":[]}"#
        let entry = try JSONDecoder().decode(OfflineEntry.self, from: Data(json.utf8))
        #expect(entry.playlist == nil)
        var tagged = entry
        tagged.playlist = OfflinePlaylist(id: "PL", title: "T")
        let decoded = try JSONDecoder().decode(OfflineEntry.self, from: JSONEncoder().encode(tagged))
        #expect(decoded.playlist == tagged.playlist)
    }

    @Test func completedPlaylistBatchIsAnnouncedByThePlaylistTitle() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = OfflineLibraryStore(directory: folder)
        let snapshot = try await store.enqueue(
            items: ["a", "b"].map { OfflineBatchItem(video: video($0), tracks: [.automatic]) },
            playlist: OfflinePlaylist(id: "PL", title: "Road Trip"))
        for job in snapshot.jobs {
            try await store.update(attempt: job.attempt, state: .downloading)
            let staged = folder.appendingPathComponent(job.attempt.uuidString + ".mp4")
            try Data([1]).write(to: staged)
            try await store.finish(attempt: job.attempt, staged: staged)
        }
        let batches = try await store.takeCompletedBatches()
        #expect(batches.map(\.1) == ["Road Trip"])
    }

    @Test func coordinatorQueuesTheBatchAndRemovesAGroup() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let transport = OfflineFakeTransport()
        defer { transport.continuation.finish() }
        let coordinator = OfflineCoordinator(
            store: OfflineLibraryStore(directory: folder), transport: transport, resolver: OfflineFakeResolver(),
            notifications: OfflineFakeNotifications(),
            demand: PlaybackDemandCoordinator(waitForRecovery: {}, waitForBudget: {}), validate: { _, _, _ in })
        let playlist = OfflinePlaylist(id: "PL", title: "P")
        let queued = await coordinator.enqueue(
            ["a", "b", "c"].map { OfflineBatchItem(video: video($0), tracks: [.automatic]) }, playlist: playlist)
        #expect(queued)
        #expect(coordinator.snapshot.entries.count == 3)
        #expect(Set(coordinator.snapshot.jobs.map(\.batch)).count == 1)
        #expect(await coordinator.enqueue([], playlist: playlist))
        coordinator.remove(videoIDs: ["a", "b", "c"])
        #expect(await wait { coordinator.snapshot.entries.isEmpty && coordinator.snapshot.pendingRemovals == nil })
    }
}

@Suite("Wi-Fi-only downloads", .serialized)
@MainActor
struct OfflineWiFiOnlyTests {
    private func wait(_ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !predicate(), ContinuousClock.now < deadline { await Task.yield() }
        return predicate()
    }

    @Test func wifiOnlyJobsWaitOnMobileDataAndStartWithoutIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let transport = OfflineFakeTransport()
        defer { transport.continuation.finish() }
        let network = NetworkConnectivity()
        network.publish(ConnectivityPath(isSatisfied: true, isExpensive: true))
        let coordinator = OfflineCoordinator(
            store: OfflineLibraryStore(directory: folder), transport: transport, resolver: OfflineFakeResolver(),
            notifications: OfflineFakeNotifications(),
            demand: PlaybackDemandCoordinator(waitForRecovery: {}, waitForBudget: {}), validate: { _, _, _ in },
            connectivity: network)
        #expect(
            await coordinator.enqueue(
                [OfflineBatchItem(video: video("auto"), tracks: [.automatic])], playlist: nil, wifiOnly: true))
        #expect(await coordinator.enqueue([OfflineBatchItem(video: video("manual"), tracks: [.automatic])]))
        let auto = try #require(coordinator.snapshot.jobs.first { $0.videoID == "auto" })
        let manual = try #require(coordinator.snapshot.jobs.first { $0.videoID == "manual" })
        #expect(auto.wifiOnly == true)
        #expect(manual.wifiOnly == nil)
        // On mobile data only the person's own download starts.
        #expect(await wait { transport.startOrder.contains(manual.attempt) })
        #expect(!transport.startOrder.contains(auto.attempt))
        #expect(coordinator.snapshot.jobs.first { $0.id == auto.id }?.state == .queued)
        // Wi-Fi comes back: the job starts, and its transfer is told to stay off mobile data.
        network.publish(ConnectivityPath(isSatisfied: true))
        #expect(await wait { transport.startOrder.contains(auto.attempt) })
        #expect(transport.wifiOnlyStarts == [auto.attempt])
    }

    @Test func transfersOfWiFiOnlySourcesRefuseMeteredNetworks() throws {
        let url = try #require(URL(string: "https://example.invalid/media"))
        var source = OfflineSource(track: .automatic, url: url, userAgent: "Agent")
        let open = OfflineDownloadTransport.initialRequest(for: source)
        #expect(open.allowsCellularAccess && open.allowsExpensiveNetworkAccess && open.allowsConstrainedNetworkAccess)
        #expect(OfflineDownloadTransport.assetOptions(for: source).count == 1)
        source.wifiOnly = true
        let request = OfflineDownloadTransport.initialRequest(for: source)
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Agent")
        #expect(!request.allowsCellularAccess)
        #expect(!request.allowsExpensiveNetworkAccess)
        #expect(!request.allowsConstrainedNetworkAccess)
        // Continued ranges are copies of the first request and keep its limits.
        let ranged = OfflineDownloadChunk.prepare(request)
        #expect(!ranged.allowsCellularAccess && !ranged.allowsExpensiveNetworkAccess)
        let options = OfflineDownloadTransport.assetOptions(for: source)
        #expect(options[AVURLAssetAllowsCellularAccessKey] as? Bool == false)
        #expect(options[AVURLAssetAllowsExpensiveNetworkAccessKey] as? Bool == false)
        #expect(options[AVURLAssetAllowsConstrainedNetworkAccessKey] as? Bool == false)
    }

    @Test func aCompanionAudioJobKeepsTheWiFiOnlyLimit() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = OfflineLibraryStore(directory: folder)
        let snapshot = try await store.enqueue(
            video: video("v"), tracks: [OfflineTrack(id: "audio", kind: .audio, label: "A")], wifiOnly: true)
        #expect(snapshot.jobs.allSatisfy { $0.wifiOnly == true })
        // Retrying keeps the limit.
        let job = try #require(snapshot.jobs.first)
        try await store.update(attempt: job.attempt, state: .failed)
        let retried = try await store.retry(id: job.id)
        #expect(retried.jobs.first?.wifiOnly == true)
    }
}

/// The count is guarded by `lock`.
private final class WriteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
}

@Suite("Offline playlist groups")
@MainActor
struct OfflinePlaylistGroupsTests {
    @Test func groupsCountSavedRunningAndFailedVideos() {
        let trip = OfflinePlaylist(id: "trip", title: "Trip")
        let music = OfflinePlaylist(id: "music", title: "Music")
        func entry(_ id: String, _ playlist: OfflinePlaylist?, saved: Bool = false) -> OfflineEntry {
            var entry = OfflineEntry(video: video(id))
            entry.playlist = playlist
            if saved {
                entry.assets = [
                    OfflineAsset(
                        track: OfflineTrack(id: "m", kind: .video, label: "V", hasAudio: true), filename: "\(id).mp4",
                        systemRelativePath: nil)
                ]
            }
            return entry
        }
        func job(_ id: String, _ state: OfflineJob.State) -> OfflineJob {
            OfflineJob(
                id: UUID(), batch: UUID(), attempt: UUID(), videoID: id, track: .automatic, state: state, progress: 0)
        }
        let entries = [
            entry("t1", trip, saved: true), entry("alone", nil), entry("m1", music), entry("t2", trip),
            entry("t3", trip),
        ]
        let jobs = [job("t2", .downloading), job("t3", .failed), job("m1", .failed), job("m1", .queued)]
        let groups = OfflinePlaylistGroups.groups(entries: entries, jobs: jobs)
        #expect(groups.map(\.id) == ["trip", "music"])
        #expect(groups[0].videoIDs == ["t1", "t2", "t3"])
        #expect(groups[0].saved == 1)
        #expect(groups[0].running == 1)
        #expect(groups[0].failed == 1)
        #expect(abs(groups[0].progress - 1.0 / 3.0) < 0.0001)
        // A failed track with a retry running counts as running.
        #expect(groups[1].running == 1)
        #expect(groups[1].failed == 0)
        #expect(OfflinePlaylistGroups.ungrouped(entries).map(\.id) == ["alone"])
        #expect(OfflinePlaylistGroups.entries(of: "trip", in: entries).count == 3)
        let status = OfflinePlaylistGroupLabel.status(groups[0])
        #expect(status.contains("1 of 3"))
        #expect(status.contains("1 downloading"))
        #expect(status.contains("1 failed"))
    }
}

@Suite("Playlist paging for downloads")
@MainActor
struct PlaylistLoadAllPagesTests {
    @Test func loadsEveryPageInOrder() async {
        let mock = MockInnerTubeAPI()
        mock.playlistVideosHandler = { token in
            switch token {
            case nil: VideoGroup(videos: [video("a"), video("b")], nextPageToken: "p2")
            case "p2": VideoGroup(videos: [video("c")], nextPageToken: "p3")
            default: VideoGroup(videos: [video("d")])
            }
        }
        let model = PlaylistViewModel(api: mock, queueLoader: NoQueueLoader())
        #expect(await model.loadAllPages(playlistId: "PL"))
        #expect(model.videos.map(\.id) == ["a", "b", "c", "d"])
        #expect(model.videos.map(\.playlistIndex) == [0, 1, 2, 3])
    }

    @Test func stopsAtThePageLimit() async {
        let mock = MockInnerTubeAPI()
        var page = 0
        mock.playlistVideosHandler = { _ in
            page += 1
            return VideoGroup(videos: [video("v\(page)")], nextPageToken: "next")
        }
        let model = PlaylistViewModel(api: mock, queueLoader: NoQueueLoader())
        #expect(await model.loadAllPages(playlistId: "PL", maxPages: 2))
        #expect(model.videos.count == 3)
    }
}

private struct NoQueueLoader: QueuedPlaylistLoader {
    // Keep the async protocol witness signature. swiftlint:disable:next async_without_await
    func loadQueuedVideos(for playlistId: String) async -> [Video]? { nil }
}
