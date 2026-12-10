import Foundation
import Observation
import SmartTubeIOSCore
import os

private let offlineLibraryLog = Logger(subsystem: appSubsystem, category: "OfflineLibrary")

#if !os(tvOS)
import UserNotifications
#endif

protocol OfflineNotifying: Sendable {
    func requestPermission() async
    func completed(id: UUID, title: String) async
}
struct OfflineNotifications: OfflineNotifying {
    func requestPermission() async {
        #if !os(tvOS)
        _ = await LocalNotificationPermission.request()
        #endif
    }
    func completed(id: UUID, title: String) async {
        #if !os(tvOS)
        let content = UNMutableNotificationContent()
        content.title = "Ready to watch offline"
        content.body = title
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: id.uuidString, content: content, trigger: nil))
        #endif
    }
}

@MainActor @Observable
public final class OfflineCoordinator {
    public static let shared = OfflineCoordinator()
    public private(set) var snapshot = OfflineSnapshot()
    let savedIDs = OfflineSavedIDs()
    public private(set) var error: String?
    public private(set) var isYielding = false
    public private(set) var ready = false
    @ObservationIgnored let store: OfflineLibraryStore
    @ObservationIgnored let transport: any OfflineTransporting
    @ObservationIgnored private var resolver: any OfflineResolving
    @ObservationIgnored private let notifications: any OfflineNotifying
    @ObservationIgnored private let validate: @Sendable (URL, OfflineTrack, Bool) async throws -> Void
    @ObservationIgnored private(set) var persistenceBlocked = false
    @ObservationIgnored private let demand: PlaybackDemandCoordinator
    @ObservationIgnored let now: @Sendable () -> Date
    @ObservationIgnored let freeSpace: @Sendable (URL) -> Int64?
    /// Decides when Wi-Fi-only jobs may start; a path change pumps the queue again.
    @ObservationIgnored let connectivity: any ConnectivityMonitoring
    let sponsor = OfflineSponsorState()
    @ObservationIgnored let artwork = OfflineArtworkState()
    @ObservationIgnored private let waitUntil: @Sendable (Date) async throws -> Void
    @ObservationIgnored private var wakeTask: Task<Void, Never>?
    @ObservationIgnored private var deferredEvents: [OfflineTransferEvent] = []
    @ObservationIgnored var startup: Task<Void, Never>?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var demandTask: Task<Void, Never>?
    @ObservationIgnored private var resolverTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var maximumConcurrentDownloads = AppSettings.defaultConcurrentDownloads
    @ObservationIgnored private var backgroundHandlers: [String: () -> Void] = [:]
    @ObservationIgnored private var drainedSessions: Set<String> = []

    public static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(
            "SmartTubeOffline")
    }
    private convenience init() {
        self.init(
            store: OfflineLibraryStore(directory: Self.directory),
            transport: OfflineDownloadTransport(directory: Self.directory),
            resolver: OfflineSourceResolver(api: InnerTubeAPI()), notifications: OfflineNotifications())
    }
    init(
        store: OfflineLibraryStore, transport: any OfflineTransporting, resolver: any OfflineResolving,
        notifications: any OfflineNotifying,
        demand: PlaybackDemandCoordinator = .shared,
        now: @escaping @Sendable () -> Date = { Date() },
        waitUntil: @escaping @Sendable (Date) async throws -> Void = { date in
            try await ContinuousClock().sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
        },
        validate: @escaping @Sendable (URL, OfflineTrack, Bool) async throws -> Void = {
            try await OfflineMedia.validate($0, track: $1, systemPackage: $2)
        },
        freeSpace: @escaping @Sendable (URL) -> Int64? = OfflineSizes.freeBytes(at:),
        connectivity: any ConnectivityMonitoring = NetworkConnectivity.shared
    ) {
        self.freeSpace = freeSpace
        self.connectivity = connectivity
        self.store = store
        self.transport = transport
        self.resolver = resolver
        self.notifications = notifications
        self.validate = validate
        self.demand = demand
        self.now = now
        self.waitUntil = waitUntil
    }
    public func configure(api: InnerTubeAPI, settings: SettingsStore) {
        observeDownloadLimit(settings)
        guard startup == nil else { return }
        #if DEBUG
        resolver = OfflineUITestFixture.resolver() ?? OfflineSourceResolver(api: api)
        #else
        resolver = OfflineSourceResolver(api: api)
        #endif
        configureSponsor(settings: settings)
        configureArtwork()
        WatchLaterAutoDownloader.shared.configure(source: InnerTubeWatchLaterSource(api: api)) { settings.settings }
        start()
    }
    public func start() {
        guard startup == nil else { return }
        startup = Task {
            do {
                apply(try await store.snapshot())
                try await finishRemovals()
                let kept = try await restoreCompletions()
                let active = await transport.activeAttempts()
                apply(try await store.recover(activeAttempts: active, keptPartials: kept))
                for attempt in active.subtracting(activeIDs) { await transport.cancel(attempt) }
                await syncPausedTransfers()
                isYielding = demand.isYielding
                await transport.setYielding(isYielding)
                error = nil
                persistenceBlocked = false
                for (batch, title) in try await store.takeCompletedBatches() {
                    await notifications.completed(id: batch, title: title)
                }
                eventTask = Task { [weak self = self, transport] in
                    for await event in transport.events {
                        guard let self, !Task.isCancelled else { return }
                        await receive(event)
                    }
                }
                demandTask = Task { [weak self = self, demand] in
                    for await yielding in demand.changes() {
                        guard let self, !Task.isCancelled else { return }
                        isYielding = yielding
                        await transport.setYielding(yielding || persistenceBlocked)
                        pump()
                    }
                }
                observeNetwork()
                ready = true
                pump()
            } catch {
                blockPersistence(error)
                startup = nil
            }
        }
    }
    func blockPersistence(_ failure: Error) {
        let failureInfo = failure as NSError
        let underlying = failureInfo.userInfo[NSUnderlyingErrorKey] as? NSError
        offlineLibraryLog.error(
            "Storage failed: \(failureInfo.domain, privacy: .public) \(failureInfo.code); underlying \(underlying?.domain ?? "none", privacy: .public) \(underlying?.code ?? 0)"
        )
        error = failure.localizedDescription
        persistenceBlocked = true
        for task in resolverTasks.values { task.cancel() }
        resolverTasks.removeAll()
        wakeTask?.cancel()
        wakeTask = nil
        Task { await transport.setYielding(true) }
    }
    /// Publishes finished transfers and removes orphaned partial ones, except the complete ranges of a paused
    /// direct file, whose sizes it returns (attempt → bytes) so the job can continue from them.
    private func restoreCompletions() async throws -> [UUID: Int64] {
        let active = await transport.activeAttempts()
        var kept: [UUID: Int64] = [:]
        for receipt in try await store.pendingReceipts() {
            if receipt.isPartial == true {
                if !active.contains(receipt.attempt), let bytes = keepablePartialBytes(receipt) {
                    kept[receipt.attempt] = bytes
                } else if !active.contains(receipt.attempt) {
                    await store.discard(
                        attempt: receipt.attempt, url: receipt.url, systemPackage: receipt.systemPackage)
                }
                continue
            }
            if let job = snapshot.jobs.first(where: { $0.attempt == receipt.attempt && $0.state == .downloading }) {
                do { try await validate(receipt.url, job.track, receipt.systemPackage) } catch {
                    apply(
                        try await store.update(
                            attempt: receipt.attempt, state: .failed, error: error.localizedDescription))
                    await store.discard(
                        attempt: receipt.attempt, url: receipt.url, systemPackage: receipt.systemPackage)
                    transport.acknowledge(receipt.attempt)
                    continue
                }
            }
            apply(
                try await store.finish(
                    attempt: receipt.attempt, staged: receipt.url, systemPackage: receipt.systemPackage,
                    savedVideoSizes: receipt.savedVideoSizes))
            transport.acknowledge(receipt.attempt)
        }
        // A pause is written before its task is parked: a process that ended between the two left a paused
        // `.downloading` job with resume data but maybe no complete range. Its attempt continues from that data.
        for job in snapshot.jobs
        where job.isPaused && [.resolving, .downloading].contains(job.state) && !active.contains(job.attempt)
            && FileManager.default.fileExists(
                atPath: OfflineTransferReceipt.resumeDataLocation(job.attempt, in: store.directory).path)
        {
            kept[job.attempt] = max(kept[job.attempt] ?? 0, job.bytes?.done ?? 0)
        }
        return kept
    }
    func retryStorage() {
        guard persistenceBlocked else { return }
        if !ready {
            persistenceBlocked = false
            start()
            return
        }
        Task {
            do {
                try await finishRemovals()
                let kept = try await restoreCompletions()
                let active = await transport.activeAttempts()
                apply(try await store.recover(activeAttempts: active, keptPartials: kept))
                for attempt in active.subtracting(activeIDs) { await transport.cancel(attempt) }
                await syncPausedTransfers()
                persistenceBlocked = false
                error = nil
                let events = deferredEvents
                deferredEvents = []
                for event in events { await receive(event) }
                if !persistenceBlocked {
                    for (batch, title) in try await store.takeCompletedBatches() {
                        await notifications.completed(id: batch, title: title)
                    }
                    await transport.setYielding(isYielding)
                    for identifier in Array(drainedSessions) { finishBackgroundEvents(identifier) }
                    pump()
                }
            } catch { blockPersistence(error) }
        }
    }
    public func enqueue(video: Video, translationLanguage: String? = nil) {
        var tracks: [OfflineTrack] = [.automatic]
        if let translationLanguage { tracks.append(.translation(translationLanguage)) }
        enqueue(video: video, tracks: tracks)
    }
    func enqueue(video: Video, tracks: [OfflineTrack]) {
        start()
        Task {
            await startup?.value
            guard ready, !persistenceBlocked else { return }
            do {
                apply(try await store.enqueue(video: video, tracks: tracks))
                error = nil
                pump()
                await notifications.requestPermission()
            } catch { blockPersistence(error) }
        }
    }
    func cancel(_ job: OfflineJob) {
        guard !persistenceBlocked else { return }
        Task {
            do {
                apply(try await store.update(attempt: job.attempt, state: .cancelled))
                resolverTasks.removeValue(forKey: job.attempt)?.cancel()
                await transport.cancel(job.attempt)
                try await discardLeftovers(of: job.attempt)
                pump()
            } catch { blockPersistence(error) }
        }
    }
    func pump() {
        guard ready, !persistenceBlocked, !isYielding, (snapshot.pendingRemovals ?? []).isEmpty
        else { return }
        wakeTask?.cancel()
        wakeTask = nil
        // Reserve slots before any store/resolver suspension; concurrent pump calls cannot admit a job twice.
        // A paused transfer gives up its slot; resuming it may briefly exceed the limit.
        let paused = Set(snapshot.jobs.filter(\.isPaused).map(\.attempt))
        var active = activeIDs.subtracting(paused).union(resolverTasks.keys)
        // Wi-Fi-only jobs wait in the queue on mobile data; resolving them early would leave signed URLs to expire.
        let unmetered = OfflineNetworkPolicy.allows(connectivity.current, wifiOnly: true)
        for job in snapshot.jobs where isStartable(job, unmetered: unmetered) {
            guard active.count < maximumConcurrentDownloads else { break }
            guard !active.contains(job.attempt), let entry = snapshot.entries.first(where: { $0.id == job.videoID })
            else { continue }
            active.insert(job.attempt)
            resolverTasks[job.attempt] = Task { await resolve(job, entry: entry) }
        }
        if active.count < maximumConcurrentDownloads { scheduleWake() }
    }
    private func resolve(_ job: OfflineJob, entry: OfflineEntry) async {
        defer {
            resolverTasks[job.attempt] = nil
            pump()
        }
        do {
            try Task.checkCancellation()
            apply(try await store.update(attempt: job.attempt, state: .resolving))
            try Task.checkCancellation()
            guard !persistenceBlocked,
                snapshot.jobs.contains(where: { $0.attempt == job.attempt && $0.state == .resolving })
            else { return }
            if isYielding {
                apply(try await store.update(attempt: job.attempt, state: .queued))
                return
            }
            var source = try await resolver.resolve(video: entry.video, track: job.track, attempt: job.attempt)
            source.wifiOnly = job.wifiOnly == true
            try Task.checkCancellation()
            guard snapshot.jobs.contains(where: { $0.attempt == job.attempt && $0.state == .resolving }) else {
                return
            }
            if job.track.id == OfflineTrack.automatic.id, source.track.kind == .video, !source.track.hasAudio,
                !entry.assets.contains(where: { $0.track.kind == .audio }),
                !snapshot.jobs.contains(where: {
                    $0.videoID == job.videoID && $0.track.kind == .audio
                        && [.queued, .resolving, .downloading, .completed].contains($0.state)
                })
            {
                let catalog = try await resolver.catalog(video: entry.video)
                try Task.checkCancellation()
                guard !persistenceBlocked,
                    snapshot.jobs.contains(where: { $0.attempt == job.attempt && $0.state == .resolving })
                else { return }
                guard let audio = catalog.first(where: { $0.track.kind == .audio }) else {
                    throw OfflineLibraryError.missingAudio
                }
                apply(
                    try await store.enqueue(
                        video: entry.video, tracks: [audio.track], batch: job.batch, wifiOnly: job.wifiOnly == true))
                try Task.checkCancellation()
            }
            apply(try await store.update(attempt: job.attempt, state: .downloading, track: source.track))
            try Task.checkCancellation()
            guard !persistenceBlocked,
                snapshot.jobs.contains(where: { $0.attempt == job.attempt && $0.state == .downloading })
            else { return }
            try await transport.start(source, attempt: job.attempt)
            guard snapshot.jobs.contains(where: { $0.attempt == job.attempt && $0.state == .downloading }) else {
                await transport.cancel(job.attempt)
                return
            }
        } catch let deferred as OfflineResolutionDeferred {
            guard !Task.isCancelled else { return }
            do {
                apply(
                    try await store.deferResolution(
                        attempt: job.attempt, until: now().addingTimeInterval(deferred.delay)))
            } catch { blockPersistence(error) }
        } catch {
            if !Task.isCancelled {
                do {
                    apply(
                        try await store.update(
                            attempt: job.attempt, state: .failed, error: error.localizedDescription))
                } catch { blockPersistence(error) }
            }
        }
    }
    private func scheduleWake() {
        wakeTask?.cancel()
        guard
            let date = snapshot.jobs.filter({
                $0.state == .queued && !$0.isPaused && resolverTasks[$0.attempt] == nil
            })
            .compactMap(\.nextResolutionAt).min()
        else {
            return
        }
        wakeTask = Task { [weak self, waitUntil] in
            do { try await waitUntil(date) } catch { return }
            guard let self, !Task.isCancelled else { return }
            wakeTask = nil
            pump()
        }
    }
    private func receive(_ event: OfflineTransferEvent) async {
        guard !persistenceBlocked else {
            if case .progress = event { return }
            deferredEvents.append(event)
            return
        }
        do {
            switch event {
            case .progress(let attempt, let progress, let bytes):
                guard progress.isFinite, let job = snapshot.jobs.first(where: { $0.attempt == attempt }),
                    Int(progress * 100) != Int(job.progress * 100)
                else { return }
                apply(try await store.update(attempt: attempt, state: .downloading, progress: progress, bytes: bytes))
            case .finished(let attempt, let url, let systemPackage, let savedVideoSizes):
                guard let job = snapshot.jobs.first(where: { $0.attempt == attempt && $0.state == .downloading }) else {
                    await store.discard(attempt: attempt, url: url, systemPackage: systemPackage)
                    transport.acknowledge(attempt)
                    return
                }
                do { try await validate(url, job.track, systemPackage) } catch {
                    apply(try await store.update(attempt: attempt, state: .failed, error: error.localizedDescription))
                    await store.discard(attempt: attempt, url: url, systemPackage: systemPackage)
                    transport.acknowledge(attempt)
                    pump()
                    return
                }
                apply(
                    try await store.finish(
                        attempt: attempt, staged: url, systemPackage: systemPackage, savedVideoSizes: savedVideoSizes))
                transport.acknowledge(attempt)
                fetchSponsorSegmentsIfMissing(videoID: job.videoID)
                fetchArtworkIfMissing(videoID: job.videoID)
                for (batch, title) in try await store.takeCompletedBatches() {
                    await notifications.completed(id: batch, title: title)
                }
            case .failed(let attempt, _)
            where snapshot.jobs.contains(where: { $0.attempt == attempt && $0.isPaused }):
                try await requeueEndedPause(attempt)
            case .failed(let attempt, let reason):
                apply(try await store.update(attempt: attempt, state: .failed, error: reason))
                transport.acknowledge(attempt)
            case .drained(let identifier):
                drainedSessions.insert(identifier)
                finishBackgroundEvents(identifier)
            }
            pump()
        } catch {
            blockPersistence(error)
            deferredEvents.append(event)
        }
    }
    public func handleBackgroundEvents(identifier: String, completion: @escaping () -> Void) {
        guard [OfflineDownloadTransport.fileSessionID, OfflineDownloadTransport.hlsSessionID].contains(identifier)
        else {
            completion()
            return
        }
        backgroundHandlers[identifier] = completion
        start()
        finishBackgroundEvents(identifier)
    }
    private func finishBackgroundEvents(_ identifier: String) {
        guard !persistenceBlocked, drainedSessions.contains(identifier),
            let completion = backgroundHandlers.removeValue(forKey: identifier)
        else { return }
        drainedSessions.remove(identifier)
        completion()
    }
}

extension OfflineCoordinator {
    /// Queues several videos in one library write and one batch (one notification when all finish). Returns false
    /// when the library is not ready or storage failed; videos already saved or being removed are left out.
    /// `wifiOnly` jobs start only on an unmetered network and their transfers never use mobile data.
    @discardableResult func enqueue(
        _ items: [OfflineBatchItem], playlist: OfflinePlaylist? = nil, wifiOnly: Bool = false
    ) async -> Bool {
        guard !items.isEmpty else { return true }
        start()
        await startup?.value
        guard ready, !persistenceBlocked else { return false }
        do {
            apply(try await store.enqueue(items: items, playlist: playlist, wifiOnly: wifiOnly))
            error = nil
            pump()
            await notifications.requestPermission()
            return true
        } catch {
            blockPersistence(error)
            return false
        }
    }
}

extension OfflineCoordinator {
    fileprivate var activeIDs: Set<UUID> {
        Set(snapshot.jobs.filter { [.resolving, .downloading].contains($0.state) }.map(\.attempt))
    }
    func catalog(video: Video) async throws -> [OfflineTrack] {
        try await resolver.catalog(video: video).map(\.track)
    }
    func playbackVideo(
        entry: OfflineEntry, videoAsset: OfflineAsset, audio: OfflineAsset?, translation: OfflineAsset?
    ) async throws -> Video {
        let started = Date()
        defer {
            offlineLibraryLog.notice(
                "[offline-start] file lookup elapsedMs=\(Int(Date().timeIntervalSince(started) * 1_000))"
            )
        }
        guard videoAsset.track.kind != .hls || audio == nil else { throw OfflineLibraryError.unavailable }
        var video = entry.video
        video.localFileURL = try await store.fileURL(videoAsset)
        video.localFileIsAudioOnly = false
        video.localAudioFileURL = nil
        video.localTranslationFileURL = nil
        if let audio { video.localAudioFileURL = try await store.fileURL(audio) }
        if let translation { video.localTranslationFileURL = try await store.fileURL(translation) }
        video.localTranslationLanguage = translation?.track.language
        guard videoAsset.track.hasAudio || audio != nil else { throw OfflineLibraryError.missingAudio }
        video.localArtworkURL = try await savedArtwork(entry)
        return video
    }
    /// A saved audio file alone, with the optional saved voice-over; no picture.
    func playbackVideo(
        entry: OfflineEntry, audioOnly audio: OfflineAsset, translation: OfflineAsset?
    ) async throws -> Video {
        guard audio.track.kind == .audio, translation.map({ $0.track.kind == .translation }) ?? true else {
            throw OfflineLibraryError.unavailable
        }
        var video = entry.video
        video.localFileURL = try await store.fileURL(audio)
        video.localFileIsAudioOnly = true
        video.localAudioFileURL = nil
        video.localTranslationFileURL = nil
        if let translation { video.localTranslationFileURL = try await store.fileURL(translation) }
        video.localTranslationLanguage = translation?.track.language
        video.localArtworkURL = try await savedArtwork(entry)
        return video
    }
    /// The saved cover; an entry saved before covers were kept fetches one for the next start.
    private func savedArtwork(_ entry: OfflineEntry) async throws -> URL? {
        let url = try await store.artworkURL(videoID: entry.id)
        if url == nil { fetchArtworkIfMissing(videoID: entry.id) }
        return url
    }

    func remove(videoID: String?, jobID: UUID? = nil) {
        guard !persistenceBlocked else { return }
        Task {
            do {
                apply(try await store.beginRemoval(videoID: videoID, jobID: jobID))
                try await finishRemovals()
                error = nil
                pump()
            } catch { blockPersistence(error) }
        }
    }
    /// Removes several videos, e.g. a downloaded playlist group, with one cleanup pass.
    func remove(videoIDs: [String]) {
        guard !persistenceBlocked, !videoIDs.isEmpty else { return }
        Task {
            do {
                for videoID in videoIDs { apply(try await store.beginRemoval(videoID: videoID)) }
                try await finishRemovals()
                error = nil
                pump()
            } catch { blockPersistence(error) }
        }
    }
    private func finishRemovals() async throws {
        let removals = snapshot.pendingRemovals ?? []
        let ids = Set(removals.flatMap { $0.jobIDs })
        var attempts = Set(snapshot.jobs.filter { ids.contains($0.id) }.map(\.attempt))
        if removals.contains(where: { $0.videoID == nil }) {
            attempts.formUnion(await transport.activeAttempts())
            attempts.formUnion(resolverTasks.keys)
        }
        for attempt in attempts {
            resolverTasks.removeValue(forKey: attempt)?.cancel()
            await transport.cancel(attempt)
        }
        apply(try await store.completeRemovals())
    }
}

extension OfflineCoordinator {
    public func setForeground(_ foreground: Bool) {
        transport.setForeground(foreground)
    }
    func apply(_ next: OfflineSnapshot) {
        guard next.revision >= snapshot.revision else { return }
        accept(next)
    }
    /// A path change can let waiting Wi-Fi-only jobs start.
    fileprivate func observeNetwork() {
        Task { [weak self, connectivity] in
            for await _ in connectivity.paths() {
                guard let self, !Task.isCancelled else { return }
                pump()
            }
        }
    }
    /// Queued, not paused, due, and on an unmetered network when it is Wi-Fi only.
    fileprivate func isStartable(_ job: OfflineJob, unmetered: Bool) -> Bool {
        job.state == .queued && !job.isPaused && (job.nextResolutionAt ?? .distantPast) <= now()
            && (job.wifiOnly != true || unmetered)
    }
    fileprivate func accept(_ next: OfflineSnapshot) {
        snapshot = next
        savedIDs.update(next.entries)
    }
}
