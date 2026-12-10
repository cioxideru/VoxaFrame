import Foundation
import Testing

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

@Suite("Offline store pause")
struct OfflineStorePauseTests {
    private let track = OfflineTrack(id: "muxed", kind: .video, label: "V", hasAudio: true)

    @Test func pauseIsDurableKeepsTheAttemptAndRetryClearsIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OfflineLibraryStore(directory: directory)
        let job = try #require(
            try await store.enqueue(video: Video(id: "v", title: "V", channelTitle: "T"), tracks: [track]).jobs.first)
        try await store.update(attempt: job.attempt, state: .downloading, progress: 0.4)
        try await store.setPaused(id: job.id, paused: true)

        // A relaunch reads the manifest again: the pause, the attempt and the progress survive.
        let reloaded = try #require(try await OfflineLibraryStore(directory: directory).snapshot().jobs.first)
        #expect(reloaded.isPaused)
        #expect(reloaded.attempt == job.attempt)
        #expect(reloaded.state == .downloading)
        #expect(reloaded.progress == 0.4)

        // Recovery after a lost system task requeues the job but keeps it paused.
        let recovered = try #require(try await store.recover(activeAttempts: []).jobs.first)
        #expect(recovered.state == .queued)
        #expect(recovered.isPaused)

        try await store.update(attempt: recovered.attempt, state: .failed, error: "x")
        #expect(try await store.setPaused(id: job.id, paused: false).jobs.first?.isPaused == true)
        #expect(try await store.retry(id: job.id).jobs.first?.isPaused == false)
    }

    @Test func finishedJobsCannotBePaused() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OfflineLibraryStore(directory: directory)
        let job = try #require(
            try await store.enqueue(video: Video(id: "v", title: "V", channelTitle: "T"), tracks: [track]).jobs.first)
        try await store.update(attempt: job.attempt, state: .cancelled)
        #expect(try await store.setPaused(id: job.id, paused: true).jobs.first?.isPaused == false)
    }

    @Test func manifestsWithoutThePauseFieldStillDecode() throws {
        let job = OfflineJob(
            id: UUID(), batch: UUID(), attempt: UUID(), videoID: "v", track: track, state: .queued, progress: 0)
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(job)) as? [String: Any])
        object["pausedByUser"] = nil
        let decoded = try JSONDecoder().decode(OfflineJob.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(!decoded.isPaused)
    }
}

@MainActor @Suite("Offline coordinator pause", .serialized)
struct OfflineCoordinatorPauseTests {
    private func wait(_ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !predicate(), ContinuousClock.now < deadline { await Task.yield() }
        return predicate()
    }

    private func coordinator(_ store: OfflineLibraryStore, _ transport: OfflineFakeTransport) -> OfflineCoordinator {
        OfflineCoordinator(
            store: store, transport: transport, resolver: OfflineFakeResolver(),
            notifications: OfflineFakeNotifications(),
            demand: PlaybackDemandCoordinator(waitForRecovery: {}, waitForBudget: {}), validate: { _, _, _ in })
    }

    @Test func pausedQueuedJobIsSkippedAndItsSlotGoesToTheNext() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = OfflineFakeTransport()
        defer { transport.continuation.finish() }
        let coordinator = coordinator(OfflineLibraryStore(directory: directory), transport)
        coordinator.setDownloadLimit(1)
        coordinator.enqueue(video: Video(id: "one", title: "One", channelTitle: "Test"))
        #expect(await wait { coordinator.snapshot.jobs.first?.state == .downloading })
        let first = try #require(coordinator.snapshot.jobs.first)
        coordinator.enqueue(video: Video(id: "two", title: "Two", channelTitle: "Test"))
        #expect(await wait { coordinator.snapshot.jobs.count == 2 })
        let second = try #require(coordinator.snapshot.jobs.last)
        coordinator.pause(second)
        #expect(await wait { coordinator.snapshot.jobs.last?.isPaused == true })

        // Pausing the running one frees its slot, but the paused queued job still waits.
        coordinator.pause(first)
        // The manifest records the pause first; the transport hears of it right after.
        #expect(
            await wait {
                coordinator.snapshot.jobs.first?.isPaused == true && transport.pausedAttempts.contains(first.attempt)
            })
        #expect(coordinator.snapshot.jobs.first?.state == .downloading)
        #expect(coordinator.snapshot.jobs.last?.state == .queued)
        #expect(transport.startOrder == [first.attempt])

        coordinator.resume(second)
        #expect(await wait { coordinator.snapshot.jobs.last?.state == .downloading })
        #expect(transport.startOrder == [first.attempt, second.attempt])

        coordinator.resume(first)
        #expect(await wait { !transport.pausedAttempts.contains(first.attempt) })
        #expect(coordinator.snapshot.jobs.first?.isPaused == false)
        // The same attempt continues: nothing was restarted.
        #expect(coordinator.snapshot.jobs.first?.attempt == first.attempt)
        #expect(transport.startOrder.count == 2)
    }

    @Test func relaunchSuspendsAPausedTransferBeforeYieldingIsLifted() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OfflineLibraryStore(directory: directory)
        let transport = OfflineFakeTransport()
        defer { transport.continuation.finish() }
        let first = coordinator(store, transport)
        first.enqueue(video: Video(id: "one", title: "One", channelTitle: "Test"))
        #expect(await wait { first.snapshot.jobs.first?.state == .downloading })
        let job = try #require(first.snapshot.jobs.first)
        first.pause(job)
        #expect(await wait { first.snapshot.jobs.first?.isPaused == true })

        // A new process: the transport forgot the pause, the system task is still attached.
        let relaunched = OfflineFakeTransport()
        defer { relaunched.continuation.finish() }
        relaunched.setYielding(true)
        try await relaunched.start(
            OfflineSource(
                track: job.track, url: try #require(URL(string: "https://example.invalid/m")), userAgent: "T"),
            attempt: job.attempt)
        let second = coordinator(OfflineLibraryStore(directory: directory), relaunched)
        second.start()
        #expect(await wait { second.ready })
        #expect(relaunched.pausedAttempts == [job.attempt])
        let change = try #require(relaunched.pauseChanges.first)
        #expect(change.attempt == job.attempt && change.paused && change.whileYielding)
        #expect(!relaunched.isYielding)
        #expect(second.snapshot.jobs.first?.state == .downloading)
        #expect(second.snapshot.jobs.first?.isPaused == true)
        #expect(relaunched.startOrder == [job.attempt])
    }
    /// A manifest writer whose failures the test switches on and off. Guarded by `lock`.
    final class Writes: @unchecked Sendable {
        private let lock = NSLock()
        private var failing = false
        var fail: Bool {
            get { lock.withLock { failing } }
            set { lock.withLock { failing = newValue } }
        }
        func write(_ data: Data, _ url: URL) throws {
            if fail { throw CocoaError(.fileWriteNoPermission) }
            try data.write(to: url, options: .atomic)
        }
    }

    @Test func storageRecoveryClearsATransportPauseTheManifestNeverRecorded() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writes = Writes()
        let store = OfflineLibraryStore(directory: directory, writeManifest: { try writes.write($0, $1) })
        let transport = OfflineFakeTransport()
        defer { transport.continuation.finish() }
        let coordinator = coordinator(store, transport)
        coordinator.enqueue(video: Video(id: "one", title: "One", channelTitle: "Test"))
        #expect(await wait { coordinator.snapshot.jobs.first?.state == .downloading })
        let job = try #require(coordinator.snapshot.jobs.first)

        // A stale pause in the transport (as an earlier build could leave one) must not survive recovery.
        await transport.setPaused(job.attempt, paused: true)
        writes.fail = true
        coordinator.pause(job)
        #expect(await wait { coordinator.persistenceBlocked })
        // The pause is written first: a failed write never reaches the transport.
        #expect(transport.pauseChanges.count == 1)
        #expect(coordinator.snapshot.jobs.first?.isPaused == false)

        writes.fail = false
        coordinator.retryStorage()
        // The transfer runs again: no pause left, and the storage hold on the transport is lifted.
        #expect(
            await wait {
                !coordinator.persistenceBlocked && transport.pausedAttempts.isEmpty && !transport.isYielding
            })
        #expect(coordinator.snapshot.jobs.first?.state == .downloading)
    }

    /// A paused, half-fetched direct file whose system task did not survive the process.
    private func pausedPartial(in directory: URL) async throws -> OfflineJob {
        let store = OfflineLibraryStore(directory: directory)
        let track = OfflineTrack(id: "muxed", kind: .video, label: "V", hasAudio: true)
        let queued = try await store.enqueue(video: Video(id: "one", title: "One", channelTitle: "T"), tracks: [track])
        let job = try #require(queued.jobs.first)
        try await store.update(
            attempt: job.attempt, state: .downloading, progress: 0.4, bytes: OfflineByteCounts(done: 400, total: 1000))
        try await store.setPaused(id: job.id, paused: true)
        let partial = directory.appendingPathComponent("\(job.attempt.uuidString).mp4")
        try Data(count: 300).write(to: partial)
        try OfflineTransferReceipt(attempt: job.attempt, url: partial, systemPackage: false, isPartial: true)
            .persist(in: directory)
        return job
    }

    @Test func relaunchWithoutTheTaskKeepsTheCompleteRangesAndResumesTheSameAttempt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let job = try await pausedPartial(in: directory)
        let partial = directory.appendingPathComponent("\(job.attempt.uuidString).mp4")

        let transport = OfflineFakeTransport()
        defer { transport.continuation.finish() }
        let coordinator = coordinator(OfflineLibraryStore(directory: directory), transport)
        coordinator.start()
        #expect(await wait { coordinator.ready })
        let kept = try #require(coordinator.snapshot.jobs.first)
        #expect(FileManager.default.fileExists(atPath: partial.path))
        #expect(kept.attempt == job.attempt && kept.state == .queued && kept.isPaused)
        // Progress drops to the complete ranges on disk, not to zero.
        #expect(kept.bytes == OfflineByteCounts(done: 300, total: 1000))
        #expect(kept.progress == 0.3)
        #expect(kept.restartsFromBeginning == nil)
        #expect(transport.startOrder.isEmpty)

        coordinator.resume(kept)
        #expect(await wait { transport.startOrder == [job.attempt] })
        #expect(FileManager.default.fileExists(atPath: partial.path))
    }

    @Test func aPausedTransferEndedBySystemIsRequeuedWithItsPartialFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let job = try await pausedPartial(in: directory)
        let transport = OfflineFakeTransport()
        defer { transport.continuation.finish() }
        try await transport.start(
            OfflineSource(
                track: job.track, url: try #require(URL(string: "https://example.invalid/m")), userAgent: "T"),
            attempt: job.attempt)
        let coordinator = coordinator(OfflineLibraryStore(directory: directory), transport)
        coordinator.start()
        #expect(await wait { coordinator.ready && coordinator.snapshot.jobs.first?.state == .downloading })

        transport.continuation.yield(.failed(job.attempt, "Download failed (NSURLErrorDomain, -999)."))
        #expect(await wait { coordinator.snapshot.jobs.first?.state == .queued })
        let kept = try #require(coordinator.snapshot.jobs.first)
        #expect(kept.attempt == job.attempt && kept.isPaused && kept.error == nil)
        #expect(kept.bytes?.done == 300)
    }

    @Test func aPausedJobThatLostItsDataSaysItStartsOver() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OfflineLibraryStore(directory: directory)
        let track = OfflineTrack(id: "hls", kind: .hls, label: "HLS")
        let job = try #require(
            try await store.enqueue(video: Video(id: "one", title: "One", channelTitle: "T"), tracks: [track]).jobs
                .first)
        try await store.update(attempt: job.attempt, state: .downloading, progress: 0.5)
        try await store.setPaused(id: job.id, paused: true)

        let transport = OfflineFakeTransport()
        defer { transport.continuation.finish() }
        let coordinator = coordinator(OfflineLibraryStore(directory: directory), transport)
        coordinator.start()
        #expect(await wait { coordinator.ready })
        let lost = try #require(coordinator.snapshot.jobs.first)
        #expect(lost.attempt != job.attempt && lost.progress == 0 && lost.isPaused)
        #expect(lost.restartsFromBeginning == true)
        #expect(OfflinePresentation.status(lost) == .pausedStartsOver)
        coordinator.resume(lost)
        #expect(await wait { coordinator.snapshot.jobs.first?.restartsFromBeginning == nil })
    }

    @Test func spaceCheckReadsFreeSpaceNowAndCountsTheQueueAndTheNewTracks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let gb = OfflineSizes.lowSpaceThreshold
        let free = Writes()  // reused as a switch: false = plenty, true = nearly full
        let transport = OfflineFakeTransport()
        defer { transport.continuation.finish() }
        let coordinator = OfflineCoordinator(
            store: OfflineLibraryStore(directory: directory), transport: transport, resolver: OfflineFakeResolver(),
            notifications: OfflineFakeNotifications(),
            demand: PlaybackDemandCoordinator(waitForRecovery: {}, waitForBudget: {}), validate: { _, _, _ in },
            freeSpace: { _ in free.fail ? 3 * gb : 100 * gb })
        var track = OfflineTrack(id: "big", kind: .video, label: "V", hasAudio: true)
        track.estimatedBytes = 4 * gb
        #expect(coordinator.spaceCheck(adding: [track]) == .enough)
        free.fail = true
        #expect(coordinator.spaceCheck(adding: [track]) == .insufficient(free: 3 * gb, needed: 4 * gb))
    }
}

@Suite("Offline pause presentation")
struct OfflinePausePresentationTests {
    private func job(_ state: OfflineJob.State, paused: Bool, progress: Double = 0.3) -> OfflineJob {
        var job = OfflineJob(
            id: UUID(), batch: UUID(), attempt: UUID(), videoID: "v",
            track: OfflineTrack(id: "t", kind: .video, label: "V", hasAudio: true), state: state, progress: progress)
        job.pausedByUser = paused ? true : nil
        return job
    }

    @Test func unfinishedJobsOfferPauseOrResumeAndFinishedOnesNeither() {
        #expect(OfflinePresentation.pauseAction(job(.downloading, paused: false)) == .pause)
        #expect(OfflinePresentation.pauseAction(job(.queued, paused: false)) == .pause)
        #expect(OfflinePresentation.pauseAction(job(.downloading, paused: true)) == .resume)
        #expect(OfflinePresentation.pauseAction(job(.completed, paused: false)) == nil)
        #expect(OfflinePresentation.pauseAction(job(.failed, paused: true)) == nil)
        #expect(OfflinePresentation.action(job(.downloading, paused: true)) == .cancel)
    }

    @Test func pausedJobsShowPausedWithTheirProgressAndNoYieldNotice() {
        #expect(OfflinePresentation.status(job(.downloading, paused: true)) == .paused(0.3))
        #expect(OfflinePresentation.status(job(.queued, paused: true, progress: 0)) == .paused(0))
        // A queued job that kept its complete ranges across a relaunch shows them.
        #expect(OfflinePresentation.status(job(.queued, paused: true)) == .paused(0.3))
        #expect(!OfflinePresentation.showsYieldNotice(isYielding: true, jobs: [job(.downloading, paused: true)]))
        let entry = OfflineEntry(video: Video(id: "v", title: "V", channelTitle: "T"))
        #expect(OfflinePresentation.entryStatus(entry, jobs: [job(.downloading, paused: true)]) == .paused)
    }
}

@Suite("Offline space and resume helpers")
struct OfflineSpaceAndResumeHelperTests {
    @Test func queueCheckAddsWhatActiveJobsStillFetch() {
        let gb = OfflineSizes.lowSpaceThreshold
        var running = OfflineJob(
            id: UUID(), batch: UUID(), attempt: UUID(), videoID: "v",
            track: OfflineTrack(id: "a", kind: .video, label: "A"), state: .downloading, progress: 0.5)
        running.bytes = OfflineByteCounts(done: gb, total: 3 * gb)
        var added = OfflineTrack(id: "b", kind: .video, label: "B")
        added.estimatedBytes = 2 * gb
        #expect(OfflineSizes.queueSpaceCheck(free: 10 * gb, jobs: [running], adding: [added]) == .enough)
        // 2 GB left of the running file plus 2 GB new: it fits exactly, with nothing to spare.
        #expect(OfflineSizes.queueSpaceCheck(free: 4 * gb, jobs: [running], adding: [added]) == .low(free: 4 * gb))
        #expect(
            OfflineSizes.queueSpaceCheck(free: 3 * gb, jobs: [running], adding: [added])
                == .insufficient(free: 3 * gb, needed: 4 * gb))
    }

    @Test func aKeptPartialContinuesAfterItsBytesAndCannotWithoutALength() throws {
        let url = try #require(URL(string: "https://example.invalid/videoplayback?clen=30000000"))
        let request = URLRequest(url: url)
        let resumed = try #require(OfflineDownloadChunk.resuming(request, partialBytes: 10_485_760))
        #expect(resumed.value(forHTTPHeaderField: "Range") == "bytes=10485760-20971519")
        let unbounded = try #require(OfflineDownloadChunk.resuming(request, partialBytes: 100, bounded: false))
        #expect(unbounded.value(forHTTPHeaderField: "Range") == "bytes=100-29999999")
        #expect(OfflineDownloadChunk.resuming(request, partialBytes: 30_000_000) == nil)
        #expect(OfflineDownloadChunk.resuming(request, partialBytes: 0) == nil)
        let noLength = URLRequest(url: try #require(URL(string: "https://example.invalid/voice.mp3")))
        #expect(OfflineDownloadChunk.resuming(noLength, partialBytes: 100) == nil)
    }
}
