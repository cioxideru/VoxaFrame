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
    /// Holds a job where it is: a running transfer is suspended with its partial data, a queued job is not started.
    /// Playback yielding (PLAN-0020) never resumes it; only `resume` does.
    func pause(_ job: OfflineJob) {
        guard !persistenceBlocked else { return }
        Task {
            // The transport learns first, so a resolver finishing meanwhile starts the transfer suspended.
            await transport.setPaused(job.attempt, paused: true)
            do {
                apply(try await store.setPaused(id: job.id, paused: true))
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
