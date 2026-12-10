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
    func enqueue(_ items: [OfflineBatchItem], playlist: OfflinePlaylist?, wifiOnly: Bool) async -> Bool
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
    /// The signed-in account and channel (`WatchLaterAutoDownload.identity`); nil while signed out, before the token
    /// is applied, or when the account's stable ID is unavailable.
    func identity() async -> String?
    /// Every page of Watch Later, in its order.
    func videos() async throws -> [Video]
}

/// Reads Watch Later through the playlist screen's paging.
@MainActor final class InnerTubeWatchLaterSource: WatchLaterSource {
    private let api: InnerTubeAPI
    init(api: InnerTubeAPI) { self.api = api }
    func identity() async -> String? {
        let accountID = await api.accountSubject()
        return WatchLaterAutoDownload.identity(accountID: accountID, pageID: await api.activePageID)
    }
    func videos() async throws -> [Video] {
        let model = PlaylistViewModel(api: api)
        guard await model.loadAllPages(playlistId: WatchLaterAutoDownload.playlistID) else {
            throw model.error ?? CancellationError()
        }
        return model.videos
    }
}

/// Opt-in: queues videos newly added to Watch Later with the default download selection. Runs when the app becomes
/// active and when Watch Later is loaded, at most once per `WatchLaterAutoDownload.minimumInterval`. A check that
/// cannot run yet (no network report or only mobile data with Wi-Fi only, account or token not ready, library still
/// loading) stays pending and runs when the network, the account or the token changes.
@MainActor final class WatchLaterAutoDownloader {
    static let shared = WatchLaterAutoDownloader()

    private let queue: any OfflineBatchQueuing
    private let handled: any WatchLaterHandledStoring
    private let connectivity: any ConnectivityMonitoring
    private let now: @MainActor () -> Date
    private var source: (any WatchLaterSource)?
    private var settings: @MainActor () -> AppSettings = { AppSettings() }
    private var observers: [Task<Void, Never>] = []
    private(set) var isRunning = false
    private let notifications: NotificationCenter
    private var lastRun: Date?
    /// A check was asked for but could not run yet.
    private(set) var isPending = false

    init(
        queue: any OfflineBatchQueuing = OfflineCoordinator.shared,
        handled: any WatchLaterHandledStoring = WatchLaterHandledDefaults(),
        connectivity: any ConnectivityMonitoring = NetworkConnectivity.shared,
        now: @escaping @MainActor () -> Date = { Date() },
        notifications: NotificationCenter = .default
    ) {
        self.notifications = notifications
        self.queue = queue
        self.handled = handled
        self.connectivity = connectivity
        self.now = now
    }

    func configure(source: any WatchLaterSource, settings: @escaping @MainActor () -> AppSettings) {
        self.source = source
        self.settings = settings
        guard observers.isEmpty else { return }
        observers = [
            Task { [weak self, notifications] in
                for await _ in notifications.notifications(named: .watchLaterDidLoad) {
                    guard let self else { return }
                    trigger()
                }
            },
            Task { [weak self, notifications] in
                for await _ in notifications.notifications(named: .innerTubeAuthDidChange) {
                    guard let self else { return }
                    retryIfPending()
                }
            },
            Task { [weak self, notifications] in
                for await _ in notifications.notifications(named: .activeChannelDidChange) {
                    guard let self else { return }
                    retryIfPending()
                }
            },
            Task { [weak self, connectivity] in
                for await _ in connectivity.paths() {
                    guard let self else { return }
                    retryIfPending()
                }
            },
        ]
    }

    /// Starts a run unless one ran recently.
    func trigger() {
        Task { await run() }
    }

    /// Runs a check that is still waiting for the network, the account or the token.
    @discardableResult func retryIfPending() -> Task<Int, Never>? {
        guard isPending else { return nil }
        return Task { await run() }
    }

    /// Turning the setting on takes the current Watch Later as the starting point; turning it off forgets it.
    func settingChanged(enabled: Bool) {
        handled.reset()
        lastRun = nil
        isPending = false
        if enabled { Task { await run(force: true) } }
    }

    /// Returns how many videos it queued.
    @discardableResult func run(force: Bool = false) async -> Int {
        let current = settings()
        guard current.offlineAutoDownloadWatchLater else {
            isPending = false
            return 0
        }
        guard !isRunning, let source else { return 0 }
        if !force, let lastRun, now().timeIntervalSince(lastRun) < WatchLaterAutoDownload.minimumInterval {
            return 0
        }
        guard networkAllows(current) else { return wait() }
        isRunning = true
        defer { isRunning = false }
        guard let identity = await source.identity(), await queue.waitUntilReady() else { return wait() }
        let videos: [Video]
        do { videos = try await source.videos() } catch {
            watchLaterAutoLog.error("Watch Later auto-download could not load the list: \(error.localizedDescription)")
            return wait()
        }
        // The person may have turned it off, switched accounts or lost Wi-Fi while the list loaded.
        let latest = settings()
        guard latest.offlineAutoDownloadWatchLater else { return 0 }
        guard await source.identity() == identity else {
            watchLaterAutoLog.notice("Watch Later auto-download discarded a list loaded for another account")
            return wait()
        }
        guard networkAllows(latest) else { return wait() }
        let decision = WatchLaterAutoDownload.decide(
            videos: videos, handled: handled.load(identity: identity), snapshot: queue.snapshot,
            free: queue.freeBytes(),
            translationLanguage: OfflineBatch.translationLanguage(preferredAudioLanguage: latest.preferredAudioLanguage)
        )
        if decision.deferredForSpace > 0 {
            watchLaterAutoLog.notice(
                "Watch Later auto-download skipped \(decision.deferredForSpace) videos: not enough free space")
        }
        if !decision.queue.isEmpty {
            guard await queue.enqueue(decision.queue, playlist: nil, wifiOnly: latest.offlineAutoDownloadWiFiOnly)
            else { return wait() }
            watchLaterAutoLog.notice("Watch Later auto-download queued \(decision.queue.count) videos")
        }
        // The list and the queue belong to `identity` even if the account changed during the enqueue.
        handled.save(decision.handled, identity: identity)
        lastRun = now()
        isPending = false
        return decision.queue.count
    }

    private func networkAllows(_ settings: AppSettings) -> Bool {
        OfflineNetworkPolicy.allows(connectivity.current, wifiOnly: settings.offlineAutoDownloadWiFiOnly)
    }

    private func wait() -> Int {
        isPending = true
        return 0
    }
}
