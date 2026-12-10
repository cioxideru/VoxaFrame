#if !os(tvOS)
import Foundation
import SmartTubeIOSCore
import UserNotifications
import os

private let uploadLog = Logger(subsystem: appSubsystem, category: "NewUploads")

// MARK: - Seams

/// Where fresh uploads come from, newest first. Empty on any failure.
protocol UploadFeedSource: Sendable {
    func latestUploads() async -> [Video]
}

/// Raises the notifications. Production: `UNUserNotificationCenter`.
protocol UploadNotificationPosting: Sendable {
    func isAuthorized() async -> Bool
    func requestAuthorization() async -> Bool
    /// Gathers what the notification shows (the thumbnail download). May be slow; nothing is
    /// submitted yet, so the caller can still drop it.
    func prepare(_ video: Video) async -> PreparedUploadNotification
    /// Submits the notification; `false` when the system refused it.
    func submit(_ notification: PreparedUploadNotification) async -> Bool
}

/// A notification ready to submit: the video and its downloaded thumbnail, if any.
struct PreparedUploadNotification: Sendable {
    let video: Video
    var thumbnailFile: URL?
}

/// Requests and cancels the iOS background refresh. A no-op on macOS.
@MainActor
protocol UploadRefreshScheduling {
    func schedule(earliest: Date)
    func cancel()
}

// MARK: - Production sources

/// Locally followed channels: RSS first, InnerTube channel page as fallback (shared TTL cache).
struct FollowedChannelsUploadSource: UploadFeedSource {
    let api: any InnerTubeAPIProtocol
    func latestUploads() async -> [Video] {
        await LocalSubscriptionFeedService.shared.fetchFeed(api: api)
    }
}

/// Active YouTube channel feeds added under RSS, except channels already followed (fetched above).
/// Shorts are marked from each channel's Shorts feed, as for followed channels.
struct RSSChannelFeedsUploadSource: UploadFeedSource {
    var feeds: RSSFeedStore = .shared
    var followed: LocalSubscriptionStore = .shared
    var load: LocalSubscriptionFeedService.RSSLoader = LocalSubscriptionFeedService.sessionLoader(.shared)

    func latestUploads() async -> [Video] {
        let followedIDs = Set(await followed.allChannels().map(\.id))
        let channelIDs = await feeds.allFeeds().compactMap { feed -> String? in
            guard feed.isActive, let id = RSSFeedInfo.channelId(from: feed.feedURL), !followedIDs.contains(id)
            else { return nil }
            return id
        }
        var videos: [Video] = []
        for channelID in channelIDs {
            guard !Task.isCancelled else { return [] }
            if let parsed = await LocalSubscriptionFeedService.fetchChannelRSS(channelId: channelID, load: load) {
                videos += parsed.videos
            }
        }
        return videos
    }
}

/// The signed-in account's subscriptions: one page of the feed the Subscriptions section loads.
struct AccountSubscriptionsUploadSource: UploadFeedSource {
    let api: any InnerTubeAPIProtocol
    func latestUploads() async -> [Video] {
        (try? await api.fetchSubscriptions(continuationToken: nil).videos) ?? []
    }
}

// MARK: - Notification content

enum NewUploadNotificationContent {
    static let identifierPrefix = "upload."

    static func identifier(for video: Video) -> String { identifierPrefix + video.id }
    static func isUploadAlert(_ identifier: String) -> Bool { identifier.hasPrefix(identifierPrefix) }

    static func make(for video: Video) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title =
            video.channelTitle.isEmpty ? String(localized: "New video", bundle: .module) : video.channelTitle
        content.body = video.title
        content.sound = .default
        content.threadIdentifier = NewUploadDetector.channelKey(for: video) ?? "uploads"
        content.userInfo = [NotificationTapRouter.urlKey: SmartTubeRoute.video(id: video.id).url.absoluteString]
        return content
    }
}

struct SystemUploadNotificationPoster: UploadNotificationPosting {
    static let thumbnailTimeout: TimeInterval = 8

    func isAuthorized() async -> Bool { await LocalNotificationPermission.isAuthorized() }
    func requestAuthorization() async -> Bool { await LocalNotificationPermission.request() }

    func prepare(_ video: Video) async -> PreparedUploadNotification {
        PreparedUploadNotification(video: video, thumbnailFile: await thumbnailFile(for: video))
    }

    func submit(_ notification: PreparedUploadNotification) async -> Bool {
        let video = notification.video
        let content = NewUploadNotificationContent.make(for: video)
        if let file = notification.thumbnailFile,
            let attachment = try? UNNotificationAttachment(identifier: "thumbnail", url: file)
        {
            content.attachments = [attachment]
        }
        let request = UNNotificationRequest(
            identifier: NewUploadNotificationContent.identifier(for: video), content: content, trigger: nil)
        do {
            try await UNUserNotificationCenter.current().add(request)
            return true
        } catch {
            uploadLog.error("post failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// One small image request per notification; skipped on failure or cancellation.
    private func thumbnailFile(for video: Video) async -> URL? {
        guard let url = video.thumbnailURL, !Task.isCancelled else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = Self.thumbnailTimeout
        guard let (data, response) = try? await URLSession.shared.data(for: request),
            let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty
        else { return nil }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("upload-\(video.id).jpg")
        return (try? data.write(to: file, options: .atomic)) != nil ? file : nil
    }
}

// MARK: - NewUploadAlerts

/// Opt-in notifications for new uploads. Checks when the app becomes active (throttled), from the
/// iOS background refresh, and on a timer while the macOS app runs. The first sight of a channel
/// only seeds the store; afterwards one notification per new video, grouped by channel.
@MainActor
public final class NewUploadAlerts {
    public static let shared = NewUploadAlerts()

    private var localSources: [any UploadFeedSource] = []
    private var accountSource: (any UploadFeedSource)?
    /// Brings the account session up to date and returns the active account's identity (account
    /// and Brand Account channel), `nil` when signed out, or an empty string when signed in but the
    /// account ID is not known (queued subscription alerts are then dropped, never delivered).
    private var prepareAccount: @MainActor () async -> String? = { nil }
    private var settings: @MainActor () -> AppSettings = { AppSettings() }
    private var playbackYielding: @MainActor () -> Bool = { false }
    private let poster: any UploadNotificationPosting
    private let store: SeenUploadsStore
    private let scheduler: any UploadRefreshScheduling
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    /// The running check; disabling the feature cancels it.
    private var activeCheck: Task<Int, Never>?
    private var timer: Task<Void, Never>?

    private convenience init() {
        self.init(poster: SystemUploadNotificationPoster(), store: .shared, scheduler: Self.systemScheduler())
    }

    init(
        poster: any UploadNotificationPosting, store: SeenUploadsStore, scheduler: any UploadRefreshScheduling,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
            try await ContinuousClock().sleep(for: .seconds($0))
        }
    ) {
        self.poster = poster
        self.store = store
        self.scheduler = scheduler
        self.now = now
        self.sleep = sleep
    }

    /// Production wiring, from the app entry before launch finishes.
    public func configure(
        api: InnerTubeAPI, settings: SettingsStore, prepareAccount: @escaping @MainActor () async -> String?
    ) {
        configure(
            localSources: [FollowedChannelsUploadSource(api: api), RSSChannelFeedsUploadSource()],
            accountSource: AccountSubscriptionsUploadSource(api: api), prepareAccount: prepareAccount,
            settings: { settings.settings }, playbackYielding: { PlaybackDemandCoordinator.shared.isYielding })
    }

    func configure(
        localSources: [any UploadFeedSource], accountSource: (any UploadFeedSource)?,
        prepareAccount: @escaping @MainActor () async -> String?, settings: @escaping @MainActor () -> AppSettings,
        playbackYielding: @escaping @MainActor () -> Bool
    ) {
        self.localSources = localSources
        self.accountSource = accountSource
        self.prepareAccount = prepareAccount
        self.settings = settings
        self.playbackYielding = playbackYielding
    }

    /// The identity queued subscription alerts are tagged with: the account plus its Brand Account
    /// channel. The account ID is not kept across launches (it comes with the web cookies), so
    /// without it the identity is empty and queued subscription alerts are dropped instead of
    /// possibly reaching a different account.
    nonisolated public static func accountIdentity(gaiaId: String?, pageId: String?) -> String {
        guard let gaiaId, !gaiaId.isEmpty else { return "" }
        return "\(gaiaId)|\(pageId ?? "")"
    }

    // MARK: Settings

    /// Asks for notification permission (the offline downloads' flow; the prompt appears once).
    /// Returns whether notifications can be shown; the caller keeps the toggle off otherwise.
    public func requestPermission() async -> Bool {
        if await poster.isAuthorized() { return true }
        return await poster.requestAuthorization()
    }

    /// The toggle changed. On: seed now and request background refresh. Off: forget the seen
    /// videos (turning it on later seeds again instead of announcing a backlog) and cancel refresh.
    public func enabledChanged(_ enabled: Bool) async {
        if enabled {
            scheduleNextRefresh()
            #if os(macOS)
            startTimer()
            #endif
            await check(.enabled)
        } else {
            activeCheck?.cancel()
            activeCheck = nil
            timer?.cancel()
            timer = nil
            scheduler.cancel()
            await store.reset()
        }
    }

    // MARK: Triggers

    public func appBecameActive() {
        Task { await check(.foreground) }
        #if os(macOS)
        startTimer()
        #endif
    }

    /// iOS: the app moved to the background; ask for a refresh while the feature is on.
    public func appEnteredBackground() {
        scheduleNextRefresh()
    }

    /// iOS `BGAppRefreshTask` body: requests the next refresh first, then checks. Returns `false`
    /// when the task was cancelled (expired) before it finished.
    public func performBackgroundRefresh() async -> Bool {
        scheduleNextRefresh()
        await check(.background)
        return !Task.isCancelled
    }

    private func scheduleNextRefresh() {
        if let date = UploadCheckPolicy.nextBackgroundRefresh(
            enabled: settings().newUploadNotificationsEnabled, now: now())
        {
            scheduler.schedule(earliest: date)
        } else {
            scheduler.cancel()
        }
    }

    #if os(macOS)
    private func startTimer() {
        guard timer == nil, settings().newUploadNotificationsEnabled else { return }
        timer = Task { [weak self, sleep] in
            while !Task.isCancelled {
                do { try await sleep(UploadCheckPolicy.macTimerInterval) } catch { return }
                await self?.check(.foreground)
            }
        }
    }
    #endif

    // MARK: Check

    /// Runs one check when the policy allows it and none is running. Returns how many
    /// notifications were delivered. Cancelling the caller (background expiry) or turning the
    /// feature off cancels the check.
    @discardableResult
    func check(_ trigger: UploadCheckPolicy.Trigger) async -> Int {
        guard activeCheck == nil else { return 0 }
        let task = Task { await self.runCheck(trigger) }
        activeCheck = task
        defer { if activeCheck == task { activeCheck = nil } }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// The feature is still on and this check has not been cancelled.
    private var shouldContinue: Bool {
        !Task.isCancelled && settings().newUploadNotificationsEnabled
    }

    private func runCheck(_ trigger: UploadCheckPolicy.Trigger) async -> Int {
        let state = await store.current()
        let context = UploadCheckPolicy.Context(
            enabled: settings().newUploadNotificationsEnabled, authorized: await poster.isAuthorized(),
            playbackYielding: playbackYielding(), lastCheck: state.lastCheck)
        let decision = UploadCheckPolicy.decide(trigger: trigger, context: context, now: now())
        guard decision == .run else {
            uploadLog.debug("check skipped: \(String(describing: decision), privacy: .public)")
            return 0
        }

        let account = accountSource == nil ? nil : await prepareAccount()
        var sources: [(source: any UploadFeedSource, account: String?)] = localSources.map { ($0, nil) }
        if let accountSource, let account { sources.append((accountSource, account)) }
        var feeds: [NewUploadDetector.Feed] = []
        for (source, account) in sources {
            guard !Task.isCancelled else { return 0 }
            feeds.append(.init(videos: await source.latestUploads(), account: account))
        }
        // A cancelled or switched-off check changes nothing; the next one sees the same videos.
        var current = await store.current()
        guard shouldContinue else { return 0 }
        current.dropPending(notFrom: account)
        let result = NewUploadDetector.evaluate(sources: feeds, state: current, now: now())
        await store.replace(with: result.state)
        let delivered = await deliver(result.state.pending)
        uploadLog.notice(
            "checked \(feeds.map(\.videos.count).reduce(0, +), privacy: .public) uploads from \(feeds.count, privacy: .public) sources, detected \(result.toNotify.count, privacy: .public), delivered \(delivered, privacy: .public)"
        )
        return delivered
    }

    /// Submits queued notifications one by one, recording each outcome as it happens: a refused
    /// one stays queued for a later check (up to the attempt limit), and an interruption leaves
    /// the rest queued. Turning the feature off stops before the next submission and records
    /// nothing more (the store was cleared).
    private func deliver(_ pending: [SeenUploads.Pending]) async -> Int {
        var delivered = 0
        for item in pending.prefix(NewUploadDetector.maxNotificationsPerCheck) {
            guard shouldContinue else { break }
            let prepared = await poster.prepare(item.video)
            // Turned off or interrupted while the thumbnail loaded: submit nothing, keep it queued.
            guard shouldContinue else { break }
            let accepted = await poster.submit(prepared)
            guard settings().newUploadNotificationsEnabled else { break }
            if accepted {
                await store.delivered(item.video.id)
                delivered += 1
            } else {
                await store.deliveryFailed(item.video.id)
            }
        }
        return delivered
    }
}

// MARK: - Background refresh scheduling

struct NoUploadRefreshScheduler: UploadRefreshScheduling {
    func schedule(earliest: Date) {}
    func cancel() {}
}

extension NewUploadAlerts {
    /// The `BGTaskSchedulerPermittedIdentifiers` entry in the iOS app's Info.plist.
    nonisolated public static let refreshTaskIdentifier = "com.ibaranov.smarttube.app.newUploads"

    static func systemScheduler() -> any UploadRefreshScheduling {
        #if os(iOS)
        BackgroundUploadRefreshScheduler()
        #else
        NoUploadRefreshScheduler()
        #endif
    }
}
extension NewUploadAlerts {
    /// App launch wiring. A background launch has no view to hand the token to the API, so the account check
    /// refreshes it here and publishes it through `publisher`: the API takes the token and SAPISID only as one
    /// versioned pair (PLAN-0058).
    public func configure(
        api: InnerTubeAPI, settings: SettingsStore, auth: AuthService, publisher: AuthSessionPublisher
    ) {
        configure(api: api, settings: settings) {
            await auth.refreshIfNeeded()
            guard auth.isSignedIn, let token = auth.accessToken else { return nil }
            await publisher.publish(token: token, sapisid: auth.sapisid, sessionID: auth.sessionGeneration).value
            return Self.accountIdentity(gaiaId: auth.gaiaId, pageId: auth.activePageId)
        }
    }
}
#endif
