import Foundation
import SmartTubeIOSCore
import os

private let watchLaterAutoLog = Logger(subsystem: appSubsystem, category: "WatchLaterAutoDownload")

/// The library side of a batch download: the queue as it is now, free space, and the one batch-enqueue entry.
@MainActor protocol OfflineBatchQueuing: AnyObject {
    var snapshot: OfflineSnapshot { get }
    func freeBytes() -> Int64?
    /// Loads the library if needed; false while storage is failing.
    func waitUntilReady() async -> Bool
    func enqueue(_ items: [OfflineBatchItem], playlist: OfflinePlaylist?) async -> Bool
}

extension OfflineCoordinator: OfflineBatchQueuing {
    func freeBytes() -> Int64? { freeSpace(store.directory) }
    func waitUntilReady() async -> Bool {
        start()
        await startup?.value
        return ready && !persistenceBlocked
    }
}

/// Where the auto-download reads Watch Later from.
@MainActor protocol WatchLaterSource: AnyObject {
    func isSignedIn() async -> Bool
    /// Every page of Watch Later, in its order.
    func videos() async throws -> [Video]
}

/// Reads Watch Later through the playlist screen's paging.
@MainActor final class InnerTubeWatchLaterSource: WatchLaterSource {
    private let api: InnerTubeAPI
    init(api: InnerTubeAPI) { self.api = api }
    func isSignedIn() async -> Bool { await api.isSignedIn }
    func videos() async throws -> [Video] {
        let model = PlaylistViewModel(api: api)
        guard await model.loadAllPages(playlistId: WatchLaterAutoDownload.playlistID) else {
            throw model.error ?? CancellationError()
        }
        return model.videos
    }
}

/// Opt-in: queues videos newly added to Watch Later with the default download selection. Runs when the app becomes
/// active and when Watch Later is loaded, at most once per `WatchLaterAutoDownload.minimumInterval`.
@MainActor final class WatchLaterAutoDownloader {
    static let shared = WatchLaterAutoDownloader()

    private let queue: any OfflineBatchQueuing
    private let handled: any WatchLaterHandledStoring
    private let connectivity: any ConnectivityMonitoring
    private let now: @MainActor () -> Date
    private var source: (any WatchLaterSource)?
    private var settings: @MainActor () -> AppSettings = { AppSettings() }
    private var observer: Task<Void, Never>?
    private var running = false
    private var lastRun: Date?

    init(
        queue: any OfflineBatchQueuing = OfflineCoordinator.shared,
        handled: any WatchLaterHandledStoring = WatchLaterHandledDefaults(),
        connectivity: any ConnectivityMonitoring = NetworkConnectivity.shared,
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.queue = queue
        self.handled = handled
        self.connectivity = connectivity
        self.now = now
    }

    func configure(source: any WatchLaterSource, settings: @escaping @MainActor () -> AppSettings) {
        self.source = source
        self.settings = settings
        guard observer == nil else { return }
        observer = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .watchLaterDidLoad) {
                guard let self else { return }
                trigger()
            }
        }
    }

    /// Starts a run unless one ran recently.
    func trigger() {
        Task { await run() }
    }

    /// Turning the setting on takes the current Watch Later as the starting point; turning it off forgets it.
    func settingChanged(enabled: Bool) {
        handled.save(nil)
        if enabled { Task { await run(force: true) } }
    }

    /// Returns how many videos it queued.
    @discardableResult func run(force: Bool = false) async -> Int {
        let current = settings()
        guard current.offlineAutoDownloadWatchLater, !running, let source else { return 0 }
        if !force, let lastRun, now().timeIntervalSince(lastRun) < WatchLaterAutoDownload.minimumInterval {
            return 0
        }
        guard WatchLaterAutoDownload.networkAllows(connectivity.current, wifiOnly: current.offlineAutoDownloadWiFiOnly)
        else {
            watchLaterAutoLog.notice("Watch Later auto-download waits for Wi-Fi")
            return 0
        }
        running = true
        defer { running = false }
        guard await source.isSignedIn(), await queue.waitUntilReady() else { return 0 }
        lastRun = now()
        let videos: [Video]
        do { videos = try await source.videos() } catch {
            watchLaterAutoLog.error("Watch Later auto-download could not load the list: \(error.localizedDescription)")
            return 0
        }
        // The person may have turned it off while the list loaded.
        let latest = settings()
        guard latest.offlineAutoDownloadWatchLater else { return 0 }
        let decision = WatchLaterAutoDownload.decide(
            videos: videos, handled: handled.load(), snapshot: queue.snapshot, free: queue.freeBytes(),
            translationLanguage: OfflineBatch.translationLanguage(preferredAudioLanguage: latest.preferredAudioLanguage)
        )
        if decision.deferredForSpace > 0 {
            watchLaterAutoLog.notice(
                "Watch Later auto-download skipped \(decision.deferredForSpace) videos: not enough free space")
        }
        if !decision.queue.isEmpty {
            guard await queue.enqueue(decision.queue, playlist: nil) else { return 0 }
            watchLaterAutoLog.notice("Watch Later auto-download queued \(decision.queue.count) videos")
        }
        handled.save(decision.handled)
        return decision.queue.count
    }
}
