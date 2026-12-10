import Foundation
import Testing

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

/// Guarded by `lock`; set from a transport hook, read by the test.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Pausing a direct file parks its task (resume data on disk); cancelling a job no transfer owns cleans its files.
@MainActor @Suite("Offline parked pause and leftovers", .serialized)
struct OfflineParkedPauseTests {
    private func wait(_ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !predicate(), ContinuousClock.now < deadline { await Task.yield() }
        return predicate()
    }

    private func coordinator(_ directory: URL, _ transport: OfflineFakeTransport) -> OfflineCoordinator {
        OfflineCoordinator(
            store: OfflineLibraryStore(directory: directory), transport: transport, resolver: OfflineFakeResolver(),
            notifications: OfflineFakeNotifications(),
            demand: PlaybackDemandCoordinator(waitForRecovery: {}, waitForBudget: {}), validate: { _, _, _ in })
    }

    private func files(in directory: URL, named attempt: UUID) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.contains(attempt.uuidString) }.sorted()
    }

    /// Downloading 400 of 1000 bytes, the transfer still mid-request (no complete range on disk).
    private func downloading(
        _ coordinator: OfflineCoordinator, _ transport: OfflineFakeTransport
    ) async throws
        -> OfflineJob
    {
        coordinator.enqueue(video: Video(id: "one", title: "One", channelTitle: "Test"))
        #expect(await wait { coordinator.snapshot.jobs.first?.state == .downloading })
        let job = try #require(coordinator.snapshot.jobs.first)
        transport.continuation.yield(.progress(job.attempt, 0.4, bytes: OfflineByteCounts(done: 400, total: 1000)))
        #expect(await wait { coordinator.snapshot.jobs.first?.bytes?.done == 400 })
        return job
    }

    @Test func thePauseIsDurableBeforeParkingAndAParkedJobKeepsItsBytesAcrossARelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OfflineLibraryStore(directory: directory)
        let transport = OfflineFakeTransport()
        defer { transport.continuation.finish() }
        let first = OfflineCoordinator(
            store: store, transport: transport, resolver: OfflineFakeResolver(),
            notifications: OfflineFakeNotifications(),
            demand: PlaybackDemandCoordinator(waitForRecovery: {}, waitForBudget: {}), validate: { _, _, _ in })
        let job = try await downloading(first, transport)
        let resume = OfflineTransferReceipt.resumeDataLocation(job.attempt, in: directory)
        let pausedWhenParked = Flag()
        // What the real transport does: cancel for resume data, write it, and return once the task completed.
        transport.onPause = { attempt in
            let manifest = try? await store.snapshot()
            pausedWhenParked.value = manifest?.jobs.first { $0.attempt == attempt }?.isPaused == true
            try? Data("resume".utf8).write(to: resume)
            return .parked
        }
        first.pause(job)
        #expect(await wait { first.snapshot.jobs.first?.state == .queued })
        #expect(pausedWhenParked.value)
        let parked = try #require(first.snapshot.jobs.first)
        #expect(parked.attempt == job.attempt && parked.isPaused && parked.bytes?.done == 400)
        #expect(transport.startOrder == [job.attempt])

        // A relaunch with no surviving system task: nothing is discarded and the job still shows 40 %.
        let relaunched = OfflineFakeTransport()
        defer { relaunched.continuation.finish() }
        let second = coordinator(directory, relaunched)
        second.start()
        #expect(await wait { second.ready })
        let kept = try #require(second.snapshot.jobs.first)
        #expect(kept.attempt == job.attempt && kept.isPaused && kept.state == .queued)
        #expect(kept.progress == 0.4 && kept.restartsFromBeginning == nil)
        #expect(FileManager.default.fileExists(atPath: resume.path))
        #expect(OfflinePresentation.status(kept) == .paused(0.4))

        second.resume(kept)
        #expect(await wait { relaunched.startOrder == [job.attempt] })
    }

    @Test func aProcessEndingBetweenThePauseAndParkingKeepsTheAttemptFromItsResumeData() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        // The manifest says paused and downloading; resume data is on disk; no range finished; no task survived.
        let store = OfflineLibraryStore(directory: directory)
        let track = OfflineTrack(id: "muxed", kind: .video, label: "V", hasAudio: true)
        let job = try #require(
            try await store.enqueue(video: Video(id: "one", title: "One", channelTitle: "T"), tracks: [track]).jobs
                .first)
        try await store.update(
            attempt: job.attempt, state: .downloading, progress: 0.4, bytes: OfflineByteCounts(done: 400, total: 1000))
        try await store.setPaused(id: job.id, paused: true)
        let resume = OfflineTransferReceipt.resumeDataLocation(job.attempt, in: directory)
        try Data("resume".utf8).write(to: resume)

        let transport = OfflineFakeTransport()
        defer { transport.continuation.finish() }
        let coordinator = coordinator(directory, transport)
        coordinator.start()
        #expect(await wait { coordinator.ready })
        let kept = try #require(coordinator.snapshot.jobs.first)
        #expect(kept.attempt == job.attempt && kept.state == .queued && kept.isPaused)
        #expect(kept.bytes?.done == 400 && kept.restartsFromBeginning == nil)
        #expect(FileManager.default.fileExists(atPath: resume.path))
    }

    @Test func aParkingThatKeptNothingSaysItStartsOver() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = OfflineFakeTransport()
        defer { transport.continuation.finish() }
        let coordinator = coordinator(directory, transport)
        let job = try await downloading(coordinator, transport)
        transport.onPause = { _ in .parked }  // the server gave no resume data and no range had finished
        coordinator.pause(job)
        #expect(await wait { coordinator.snapshot.jobs.first?.state == .queued })
        let parked = try #require(coordinator.snapshot.jobs.first)
        #expect(parked.attempt != job.attempt && parked.restartsFromBeginning == true && parked.isPaused)
        #expect(transport.startOrder == [job.attempt])
    }

    @Test func cancellingWhileParkingLeavesNoFilesAndARetryAndDeleteLeaveNone() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = OfflineFakeTransport()
        defer { transport.continuation.finish() }
        let coordinator = coordinator(directory, transport)
        let job = try await downloading(coordinator, transport)
        let partial = directory.appendingPathComponent("\(job.attempt.uuidString).mp4")
        try Data(count: 300).write(to: partial)
        try OfflineTransferReceipt(attempt: job.attempt, url: partial, systemPackage: false, isPartial: true)
            .persist(in: directory)
        // The person cancels while the task is still being cancelled for resume data.
        transport.onPause = { [directory] attempt in
            try? Data("resume".utf8).write(to: OfflineTransferReceipt.resumeDataLocation(attempt, in: directory))
            await MainActor.run { coordinator.cancel(job) }
            return .cancelled
        }
        coordinator.pause(job)
        #expect(await wait { coordinator.snapshot.jobs.first?.state == .cancelled })
        #expect(await wait { files(in: directory, named: job.attempt).isEmpty })

        coordinator.retry(try #require(coordinator.snapshot.jobs.first))
        #expect(await wait { coordinator.snapshot.jobs.first?.state == .downloading })
        let retried = try #require(coordinator.snapshot.jobs.first)
        coordinator.remove(videoID: "one")
        #expect(await wait { coordinator.snapshot.jobs.isEmpty })
        #expect(files(in: directory, named: job.attempt).isEmpty)
        #expect(files(in: directory, named: retried.attempt).isEmpty)
    }

    @Test func cancellingARecoveredPausedJobRemovesItsFilesAndARetryAndDeleteLeaveNone() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OfflineLibraryStore(directory: directory)
        let track = OfflineTrack(id: "muxed", kind: .video, label: "V", hasAudio: true)
        let job = try #require(
            try await store.enqueue(video: Video(id: "one", title: "One", channelTitle: "T"), tracks: [track]).jobs
                .first)
        try await store.update(
            attempt: job.attempt, state: .downloading, progress: 0.4, bytes: OfflineByteCounts(done: 400, total: 1000))
        try await store.setPaused(id: job.id, paused: true)
        let partial = directory.appendingPathComponent("\(job.attempt.uuidString).mp4")
        try Data(count: 300).write(to: partial)
        try OfflineTransferReceipt(attempt: job.attempt, url: partial, systemPackage: false, isPartial: true)
            .persist(in: directory)
        try Data("resume".utf8).write(to: OfflineTransferReceipt.resumeDataLocation(job.attempt, in: directory))
        #expect(files(in: directory, named: job.attempt).count == 3)

        let transport = OfflineFakeTransport()
        defer { transport.continuation.finish() }
        let coordinator = coordinator(directory, transport)
        coordinator.start()
        #expect(await wait { coordinator.ready })
        let recovered = try #require(coordinator.snapshot.jobs.first)
        #expect(recovered.attempt == job.attempt && recovered.state == .queued)

        coordinator.cancel(recovered)
        #expect(await wait { coordinator.snapshot.jobs.first?.state == .cancelled })
        #expect(await wait { files(in: directory, named: job.attempt).isEmpty })

        coordinator.retry(try #require(coordinator.snapshot.jobs.first))
        #expect(await wait { coordinator.snapshot.jobs.first?.state == .downloading })
        let retried = try #require(coordinator.snapshot.jobs.first)
        #expect(retried.attempt != job.attempt)
        coordinator.remove(videoID: "one")
        #expect(await wait { coordinator.snapshot.jobs.isEmpty })
        #expect(files(in: directory, named: job.attempt).isEmpty)
        #expect(files(in: directory, named: retried.attempt).isEmpty)
    }

    @Test func leftoverCleanupTouchesOnlyThatAttempt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OfflineLibraryStore(directory: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let gone = UUID()
        let other = UUID()
        for attempt in [gone, other] {
            try Data([1]).write(to: directory.appendingPathComponent("\(attempt.uuidString).mp4"))
            try Data([1]).write(to: OfflineTransferReceipt.resumeDataLocation(attempt, in: directory))
        }
        try await store.discardLeftovers(attempt: gone)
        #expect(files(in: directory, named: gone).isEmpty)
        #expect(files(in: directory, named: other).count == 2)
    }

    @Test func aRangeFinishedFromResumeDataIsCheckedAgainstTheRequestedRange() throws {
        var request = URLRequest(url: try #require(URL(string: "https://example.invalid/v?clen=30000000")))
        request.setValue("bytes=10485760-20971519", forHTTPHeaderField: "Range")
        let chunk = try OfflineDownloadChunk(resumedRequest: request, fileSize: 10_485_760)
        #expect(chunk.start == 10_485_760 && chunk.end == 20_971_519 && chunk.total == 30_000_000)
        #expect(throws: OfflineLibraryError.self) {
            try OfflineDownloadChunk(resumedRequest: request, fileSize: 1_000)
        }
        request.setValue(nil, forHTTPHeaderField: "Range")
        #expect(throws: OfflineLibraryError.self) {
            try OfflineDownloadChunk(resumedRequest: request, fileSize: 10_485_760)
        }
    }
}

@Suite("Offline parking ledger")
struct OfflineParkingLedgerTests {
    @Test func theOutcomeReachesThePauseInEitherOrder() async {
        let ledger = OfflineParkingLedger()
        let early = UUID()
        ledger.begin(early)
        #expect(ledger.complete(early, error: URLError(.cancelled), cancelled: false) == .parked)
        #expect(await ledger.wait(early) == .parked)

        let late = UUID()
        ledger.begin(late)
        async let outcome = ledger.wait(late)
        // Let the waiter register before the completion arrives.
        for _ in 0..<10 { await Task.yield() }
        ledger.complete(late, error: URLError(.cancelled), cancelled: false)
        #expect(await outcome == .parked)
    }

    @Test func aCancelOrANormalFinishIsNotAParking() async {
        let ledger = OfflineParkingLedger()
        let cancelled = UUID()
        ledger.begin(cancelled)
        #expect(ledger.complete(cancelled, error: URLError(.cancelled), cancelled: true) == .cancelled)
        #expect(await ledger.wait(cancelled) == .cancelled)
        let finished = UUID()
        ledger.begin(finished)
        #expect(ledger.complete(finished, error: nil, cancelled: false) == .finished)
        #expect(await ledger.wait(finished) == .finished)
        #expect(ledger.complete(UUID(), error: nil, cancelled: false) == nil)
    }
}
