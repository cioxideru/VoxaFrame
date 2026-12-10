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
    /// Durable pauses outlive the process; re-attached background tasks are suspended before yielding is lifted.
    func holdPausedTransfers() async {
        for job in snapshot.jobs where job.isPaused && [.resolving, .downloading].contains(job.state) {
            await transport.setPaused(job.attempt, paused: true)
        }
    }
}
