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
        #expect(await wait { coordinator.snapshot.jobs.first?.isPaused == true })
        #expect(transport.pausedAttempts.contains(first.attempt))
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
        #expect(OfflinePresentation.status(job(.queued, paused: true)) == .paused(0))
        #expect(!OfflinePresentation.showsYieldNotice(isYielding: true, jobs: [job(.downloading, paused: true)]))
        let entry = OfflineEntry(video: Video(id: "v", title: "V", channelTitle: "T"))
        #expect(OfflinePresentation.entryStatus(entry, jobs: [job(.downloading, paused: true)]) == .paused)
    }
}
