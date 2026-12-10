#if os(iOS)
import BackgroundTasks
import Foundation
import SmartTubeIOSCore
import os

private let refreshLog = Logger(subsystem: appSubsystem, category: "NewUploads")

/// Submits and cancels the `BGAppRefreshTask` that checks for new uploads.
struct BackgroundUploadRefreshScheduler: UploadRefreshScheduling {
    func schedule(earliest: Date) {
        let request = BGAppRefreshTaskRequest(identifier: NewUploadAlerts.refreshTaskIdentifier)
        request.earliestBeginDate = earliest
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            refreshLog.error("refresh not scheduled: \(error.localizedDescription, privacy: .public)")
        }
    }

    func cancel() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: NewUploadAlerts.refreshTaskIdentifier)
    }
}

extension NewUploadAlerts {
    /// Registers the refresh handler. Must run before the app finishes launching. The task's
    /// expiration cancels the check; it reports success only when the check ran to the end.
    /// Nonisolated: the system calls the handler on a background queue, so it must not inherit the
    /// main actor (the check itself hops there).
    nonisolated public static func registerBackgroundRefresh() {
        let registered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: refreshTaskIdentifier, using: nil
        ) { task in
            nonisolated(unsafe) let task = task
            let work = Task { @MainActor in
                let finished = await NewUploadAlerts.shared.performBackgroundRefresh()
                task.setTaskCompleted(success: finished)
            }
            task.expirationHandler = { work.cancel() }
        }
        if !registered { refreshLog.error("refresh handler not registered") }
    }
}
#endif
