import Foundation
import SmartTubeIOSCore

/// Retry, pause and resume of single downloads (pause: PLAN-0057). A pause is durable (`OfflineJob.pausedByUser`) and is held by
/// the transport per attempt, separately from the playback-priority suspend (PLAN-0020).
extension OfflineCoordinator {
    func retry(_ job: OfflineJob) {
        guard !persistenceBlocked else { return }
        Task {
            do {
                apply(try await store.retry(id: job.id))
                pump()
            } catch { blockPersistence(error) }
        }
    }
    /// Holds a job where it is. One order, one owner: the pause is written to the manifest first; then the
    /// transport parks a running direct file (resume data on disk, its cancelled task's completion handled) or
    /// suspends anything else; only then is a parked job requeued. A failed write leaves the transfer untouched.
    /// Playback yielding (PLAN-0020) never resumes a paused job; only `resume` does.
    func pause(_ job: OfflineJob) {
        guard !persistenceBlocked else { return }
        Task {
            do {
                apply(try await store.setPaused(id: job.id, paused: true))
            } catch {
                blockPersistence(error)
                return
            }
            guard let current = snapshot.jobs.first(where: { $0.id == job.id }), current.isPaused,
                OfflineSizes.isActive(current)
            else { return }
            let outcome = await transport.setPaused(current.attempt, paused: true)
            do {
                switch outcome {
                case .parked: try await requeueParked(current.attempt)
                case .cancelled: try await store.discardLeftovers(attempt: current.attempt)
                case .held, .finished: break
                }
                pump()
            } catch { blockPersistence(error) }
        }
    }
    func resume(_ job: OfflineJob) {
        guard !persistenceBlocked else { return }
        Task {
            do {
                apply(try await store.setPaused(id: job.id, paused: false))
                if let current = snapshot.jobs.first(where: { $0.id == job.id }) {
                    await transport.setPaused(current.attempt, paused: false)
                }
                pump()
            } catch { blockPersistence(error) }
        }
    }
    /// Makes the transport's pauses match the durable ones, clearing any the manifest never recorded (a pause whose
    /// write failed). Called on launch, before playback yielding is lifted, and after storage recovers.
    /// The space check for queueing `tracks` now (a retry passes its job's track), with free space read now.
    func spaceCheck(adding tracks: [OfflineTrack]) -> OfflineSpaceCheck {
        OfflineSizes.queueSpaceCheck(free: freeSpace(store.directory), jobs: snapshot.jobs, adding: tracks)
    }

    func syncPausedTransfers() async {
        await transport.setPausedAttempts(
            Set(snapshot.jobs.filter { $0.isPaused && OfflineSizes.isActive($0) }.map(\.attempt)))
    }

    /// Bytes of a paused job's partial direct file that a later start can continue; nil for HLS packages, which
    /// cannot continue without their system task, and for anything that is not that job's own partial file.
    func keepablePartialBytes(_ receipt: OfflineTransferReceipt) -> Int64? {
        guard receipt.isPartial == true, !receipt.systemPackage,
            snapshot.jobs.contains(where: { $0.attempt == receipt.attempt && $0.isPaused && OfflineSizes.isActive($0) }
            ),
            OfflineLibraryStore.contains(receipt.url, in: store.directory),
            receipt.url.deletingPathExtension().lastPathComponent == receipt.attempt.uuidString,
            let size = (try? receipt.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 0
        else { return nil }
        return Int64(size)
    }

    /// A paused direct file parked its task (the pause is already durable). What it fetched survives on disk: resume
    /// data covers every byte the transport counted, otherwise only the complete ranges do. The attempt continues.
    func requeueParked(_ attempt: UUID) async throws {
        guard let job = snapshot.jobs.first(where: { $0.attempt == attempt }) else { return }
        let hasResumeData = FileManager.default.fileExists(
            atPath: OfflineTransferReceipt.resumeDataLocation(attempt, in: store.directory).path)
        let receipt = try await store.pendingReceipts().first { $0.attempt == attempt && $0.isPartial == true }
        let ranges = receipt.flatMap(keepablePartialBytes) ?? receipt.flatMap { Self.fileBytes($0.url) }
        let kept = hasResumeData ? max(job.bytes?.done ?? 0, ranges ?? 0) : ranges
        apply(try await store.requeuePaused(attempt: attempt, keptBytes: kept))
        transport.acknowledge(attempt)
    }

    /// A cancelled job that no transfer owns (a paused job recovered or parked without a task) would otherwise keep
    /// its partial file and resume data: no completion arrives to remove them, and a retry starts a new attempt.
    func discardLeftovers(of attempt: UUID) async throws {
        guard !(await transport.activeAttempts()).contains(attempt) else { return }
        try await store.discardLeftovers(attempt: attempt)
    }

    private static func fileBytes(_ url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
    }

    /// The system ended a paused transfer: keep it paused, with its complete ranges when it has them.
    func requeueEndedPause(_ attempt: UUID) async throws {
        let receipt = try await store.pendingReceipts().first { $0.attempt == attempt && $0.isPartial == true }
        apply(try await store.requeuePaused(attempt: attempt, keptBytes: receipt.flatMap(keepablePartialBytes)))
        transport.acknowledge(attempt)
    }

    func observeDownloadLimit(_ settings: SettingsStore) {
        let limit = withObservationTracking {
            settings.settings.maximumConcurrentDownloads
        } onChange: { [weak self, weak settings] in
            Task { @MainActor [weak self, weak settings] in
                guard let self, let settings else { return }
                observeDownloadLimit(settings)
            }
        }
        setDownloadLimit(limit)
    }
    func setDownloadLimit(_ limit: Int) {
        maximumConcurrentDownloads = AppSettings.clampedConcurrentDownloads(limit)
        pump()
    }
}
