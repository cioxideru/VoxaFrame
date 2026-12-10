#if !os(tvOS)
import Foundation
import Testing

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

/// A feed whose videos the test replaces between checks; counts fetches.
/// Unchecked Sendable: all mutable state is guarded by `lock`.
private final class FakeUploadSource: UploadFeedSource, @unchecked Sendable {
    private let lock = NSLock()
    private var videos: [Video]
    private var fetches = 0
    init(_ videos: [Video]) { self.videos = videos }
    var fetchCount: Int { lock.withLock { fetches } }
    func set(_ videos: [Video]) { lock.withLock { self.videos = videos } }
    // Async protocol witness. swiftlint:disable:next async_without_await
    func latestUploads() async -> [Video] {
        lock.withLock {
            fetches += 1
            return videos
        }
    }
}

/// Unchecked Sendable: all mutable state is guarded by `lock`.
private final class FakePoster: UploadNotificationPosting, @unchecked Sendable {
    /// Decides one submission (may suspend); `nil` accepts every submission at once.
    typealias Outcome = @Sendable (String) async -> Bool
    private let lock = NSLock()
    private var authorized: Bool
    private let grants: Bool
    private var attempts: [String] = []
    private var posts: [String] = []
    private var requests = 0
    private var outcomeHook: Outcome?
    private var prepareHook: (@Sendable (String) async -> Void)?
    init(authorized: Bool = true, grants: Bool = true) {
        self.authorized = authorized
        self.grants = grants
    }
    /// Successful submissions.
    var posted: [String] { lock.withLock { posts } }
    /// Every submission, including refused ones.
    var attempted: [String] { lock.withLock { attempts } }
    var requestCount: Int { lock.withLock { requests } }
    func setOutcome(_ hook: Outcome?) { lock.withLock { outcomeHook = hook } }
    /// Runs while a notification is prepared (the thumbnail download), before any submission.
    func setPrepare(_ hook: (@Sendable (String) async -> Void)?) { lock.withLock { prepareHook = hook } }
    // Async protocol witness. swiftlint:disable:next async_without_await
    func isAuthorized() async -> Bool { lock.withLock { authorized } }
    // Async protocol witness. swiftlint:disable:next async_without_await
    func requestAuthorization() async -> Bool {
        lock.withLock {
            requests += 1
            authorized = grants
            return grants
        }
    }
    func prepare(_ video: Video) async -> PreparedUploadNotification {
        let hook = lock.withLock { prepareHook }
        await hook?(video.id)
        return PreparedUploadNotification(video: video)
    }
    func submit(_ notification: PreparedUploadNotification) async -> Bool {
        let id = notification.video.id
        let hook = lock.withLock {
            attempts.append(id)
            return outcomeHook
        }
        let accepted = await hook?(id) ?? true
        if accepted { lock.withLock { posts.append(id) } }
        return accepted
    }
}

/// A feed that signals when it is fetched and answers only once released.
private struct GatedUploadSource: UploadFeedSource {
    let feed: [Video]
    let entered: AsyncStream<Void>.Continuation
    let release: AsyncStream<Void>
    func latestUploads() async -> [Video] {
        entered.yield()
        for await _ in release { break }
        return feed
    }
}

/// The setting the service reads, changeable mid-test.
@MainActor
private final class SettingsBox {
    var settings = AppSettings()
    /// The active account's identity; `nil` when signed out.
    var account: String?
}

@MainActor
private final class FakeScheduler: UploadRefreshScheduling {
    var scheduled: [Date] = []
    var cancels = 0
    func schedule(earliest: Date) { scheduled.append(earliest) }
    func cancel() { cancels += 1 }
}

/// A mutable clock for the throttle. Unchecked Sendable: `value` is guarded by `lock`.
private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

private func video(_ id: String, channel: String = "UC1") -> Video {
    Video(id: id, title: "Video \(id)", channelTitle: "Channel", channelId: channel)
}

@MainActor
private struct Harness {
    let local = FakeUploadSource([video("a")])
    let account = FakeUploadSource([video("s1", channel: "UC2")])
    let poster: FakePoster
    let scheduler: FakeScheduler
    let clock: Clock
    let store: SeenUploadsStore
    let suiteName = "uploads-\(UUID().uuidString)"
    let alerts: NewUploadAlerts
    let settings = SettingsBox()

    init(
        enabled: Bool = true, signedIn: Bool = false, yielding: Bool = false, poster: FakePoster = FakePoster()
    )
        throws
    {
        self.poster = poster
        store = SeenUploadsStore(suiteName: suiteName)
        let clock = Clock()
        let scheduler = FakeScheduler()
        self.clock = clock
        self.scheduler = scheduler
        alerts = NewUploadAlerts(
            poster: poster, store: store, scheduler: scheduler, now: { clock.now },
            sleep: { _ in throw CancellationError() })
        settings.settings.newUploadNotificationsEnabled = enabled
        let box = settings
        box.account = signedIn ? "account-1|" : nil
        alerts.configure(
            localSources: [local], accountSource: account, prepareAccount: { box.account }, settings: { box.settings },
            playbackYielding: { yielding })
    }
}

@MainActor
@Suite("NewUploadAlerts")
struct NewUploadAlertsTests {
    @Test("the first check seeds; a later check posts only the new video")
    func seedThenNotify() async throws {
        let harness = try Harness()
        #expect(await harness.alerts.check(.enabled) == 0)
        harness.local.set([video("b"), video("a")])
        harness.clock.advance(UploadCheckPolicy.minimumForegroundInterval + 1)
        #expect(await harness.alerts.check(.foreground) == 1)
        #expect(harness.poster.posted == ["b"])
        // The same feed again announces nothing.
        #expect(await harness.alerts.check(.background) == 0)
        #expect(harness.poster.posted == ["b"])
    }

    @Test("signed out: the account's subscriptions are not fetched")
    func signedOutSkipsAccount() async throws {
        let harness = try Harness(signedIn: false)
        await harness.alerts.check(.enabled)
        #expect(harness.account.fetchCount == 0)
        #expect(harness.local.fetchCount == 1)
    }

    @Test("signed in: subscriptions are seeded too, then announce, and a video in both feeds posts once")
    func signedInIncludesAccount() async throws {
        let harness = try Harness(signedIn: true)
        await harness.alerts.check(.enabled)
        #expect(harness.account.fetchCount == 1)
        harness.local.set([video("both"), video("a")])
        harness.account.set([video("both"), video("s2", channel: "UC2"), video("s1", channel: "UC2")])
        await harness.alerts.check(.background)
        #expect(harness.poster.posted == ["both", "s2"])
    }

    @Test("a foreground check soon after the last one, or during playback demand, fetches nothing")
    func foregroundGates() async throws {
        let harness = try Harness()
        await harness.alerts.check(.enabled)
        await harness.alerts.check(.foreground)
        #expect(harness.local.fetchCount == 1)

        let busy = try Harness(yielding: true)
        await busy.alerts.check(.foreground)
        #expect(busy.local.fetchCount == 0)
    }

    @Test("off, or without permission, nothing is fetched")
    func disabledOrUnauthorized() async throws {
        let off = try Harness(enabled: false)
        await off.alerts.check(.background)
        #expect(off.local.fetchCount == 0)

        let denied = try Harness(poster: FakePoster(authorized: false))
        await denied.alerts.check(.background)
        #expect(denied.local.fetchCount == 0)
    }

    @Test("permission is requested only when not yet granted")
    func permission() async throws {
        let granted = try Harness()
        #expect(await granted.alerts.requestPermission())
        #expect(granted.poster.requestCount == 0)

        let refused = try Harness(poster: FakePoster(authorized: false, grants: false))
        #expect(await refused.alerts.requestPermission() == false)
        #expect(refused.poster.requestCount == 1)
    }

    @Test("turning on seeds and schedules a refresh; turning off cancels it and forgets the seen videos")
    func enableDisable() async throws {
        let harness = try Harness()
        await harness.alerts.enabledChanged(true)
        #expect(
            harness.scheduler.scheduled == [harness.clock.now.addingTimeInterval(UploadCheckPolicy.backgroundInterval)])
        #expect(await harness.store.current().channels["UC1"] != nil)

        await harness.alerts.enabledChanged(false)
        #expect(harness.scheduler.cancels == 1)
        #expect(await harness.store.current() == SeenUploads())
    }

    @Test("the background refresh schedules the next one before checking")
    func backgroundRefresh() async throws {
        let harness = try Harness()
        #expect(await harness.alerts.performBackgroundRefresh())
        #expect(harness.scheduler.scheduled.count == 1)
        #expect(harness.local.fetchCount == 1)

        let off = try Harness(enabled: false)
        off.alerts.appEnteredBackground()
        #expect(off.scheduler.scheduled.isEmpty)
        #expect(off.scheduler.cancels == 1)
    }

    @Test("a cancelled check posts nothing and keeps the store")
    func cancelled() async throws {
        let harness = try Harness()
        await harness.alerts.check(.enabled)
        harness.local.set([video("b"), video("a")])
        let alerts = harness.alerts
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await alerts.check(.background)
        }
        #expect(await task.value == 0)
        #expect(harness.poster.posted.isEmpty)
        #expect(await harness.store.current().channels["UC1"]?.videoIDs == ["a"])
    }

    @Test("a refused notification stays queued and is retried by the next check, up to the attempt limit")
    func refusedIsRetried() async throws {
        let harness = try Harness()
        await harness.alerts.check(.enabled)
        harness.local.set([video("b"), video("a")])
        harness.poster.setOutcome { _ in false }
        #expect(await harness.alerts.check(.background) == 0)
        #expect(await harness.store.current().pending.map(\.video.id) == ["b"])

        harness.poster.setOutcome(nil)
        #expect(await harness.alerts.check(.background) == 1)
        #expect(harness.poster.posted == ["b"])
        #expect(await harness.store.current().pending.isEmpty)
    }

    @Test("a notification that keeps failing is given up after the attempt limit")
    func failingIsDropped() async throws {
        let harness = try Harness()
        await harness.alerts.check(.enabled)
        harness.local.set([video("b"), video("a")])
        harness.poster.setOutcome { _ in false }
        for _ in 0..<NewUploadDetector.maxDeliveryAttempts { await harness.alerts.check(.background) }
        #expect(harness.poster.attempted == Array(repeating: "b", count: NewUploadDetector.maxDeliveryAttempts))
        #expect(await harness.store.current().pending.isEmpty)
        await harness.alerts.check(.background)
        #expect(harness.poster.attempted.count == NewUploadDetector.maxDeliveryAttempts)
    }

    @Test("an interruption mid-batch keeps the undelivered rest for the next check")
    func interruptedBatch() async throws {
        let harness = try Harness()
        await harness.alerts.check(.enabled)
        harness.local.set([video("b"), video("c"), video("a")])
        // The task expires while "b" is being submitted (the submission itself completes).
        harness.poster.setOutcome { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return true
        }
        let alerts = harness.alerts
        #expect(await Task { await alerts.check(.background) }.value == 1)
        #expect(harness.poster.posted == ["b"])
        #expect(await harness.store.current().pending.map(\.video.id) == ["c"])

        harness.poster.setOutcome(nil)
        await harness.alerts.check(.background)
        #expect(harness.poster.posted == ["b", "c"])
        #expect(await harness.store.current().pending.isEmpty)
    }

    @Test("turning the feature off during a submission stops the batch and records nothing more")
    func disableDuringSubmission() async throws {
        let harness = try Harness()
        await harness.alerts.check(.enabled)
        harness.local.set([video("b"), video("c"), video("a")])
        let (entered, enteredContinuation) = AsyncStream<String>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        harness.poster.setOutcome { id in
            enteredContinuation.yield(id)
            for await _ in release { break }
            return true
        }
        let alerts = harness.alerts
        let running = Task { await alerts.check(.background) }
        var submissions = entered.makeAsyncIterator()
        #expect(await submissions.next() == "b")

        harness.settings.settings.newUploadNotificationsEnabled = false
        await harness.alerts.enabledChanged(false)
        releaseContinuation.finish()
        _ = await running.value

        #expect(harness.poster.attempted == ["b"])
        #expect(await harness.store.current() == SeenUploads())
        #expect(harness.scheduler.cancels == 1)
    }

    @Test("turning the feature off cancels a running check before it submits anything")
    func disableCancelsRunningCheck() async throws {
        let harness = try Harness()
        await harness.alerts.check(.enabled)
        let (fetching, fetchingContinuation) = AsyncStream<Void>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        let slow = GatedUploadSource(feed: [video("b"), video("a")], entered: fetchingContinuation, release: release)
        harness.alerts.configure(
            localSources: [slow], accountSource: nil, prepareAccount: { nil },
            settings: { [box = harness.settings] in box.settings }, playbackYielding: { false })
        let alerts = harness.alerts
        let running = Task { await alerts.check(.background) }
        var started = fetching.makeAsyncIterator()
        _ = await started.next()

        // The setting is left on: only the cancellation from enabledChanged(false) stops the check.
        await harness.alerts.enabledChanged(false)
        releaseContinuation.finish()
        #expect(await running.value == 0)
        #expect(harness.poster.attempted.isEmpty)
        #expect(await harness.store.current() == SeenUploads())
    }

    @Test("turning the feature off while the thumbnail loads submits nothing")
    func disableDuringThumbnail() async throws {
        let harness = try Harness()
        await harness.alerts.check(.enabled)
        harness.local.set([video("b"), video("a")])
        let (entered, enteredContinuation) = AsyncStream<String>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        harness.poster.setPrepare { id in
            enteredContinuation.yield(id)
            for await _ in release { break }
        }
        let alerts = harness.alerts
        let running = Task { await alerts.check(.background) }
        var preparing = entered.makeAsyncIterator()
        #expect(await preparing.next() == "b")

        harness.settings.settings.newUploadNotificationsEnabled = false
        await harness.alerts.enabledChanged(false)
        releaseContinuation.finish()
        #expect(await running.value == 0)
        #expect(harness.poster.attempted.isEmpty)
    }

    @Test("an expiry while the thumbnail loads submits nothing and keeps the video queued")
    func expiryDuringThumbnail() async throws {
        let harness = try Harness()
        await harness.alerts.check(.enabled)
        harness.local.set([video("b"), video("a")])
        harness.poster.setPrepare { _ in withUnsafeCurrentTask { $0?.cancel() } }
        let alerts = harness.alerts
        #expect(await Task { await alerts.check(.background) }.value == 0)
        #expect(harness.poster.attempted.isEmpty)
        #expect(await harness.store.current().pending.map(\.video.id) == ["b"])
    }

    @Test("a queued subscription alert is dropped after sign-out; a followed channel's is kept")
    func queuedAccountAlertDroppedOnSignOut() async throws {
        let harness = try Harness(signedIn: true)
        await harness.alerts.check(.enabled)
        harness.local.set([video("b"), video("a")])
        harness.account.set([video("s2", channel: "UC2"), video("s1", channel: "UC2")])
        harness.poster.setOutcome { _ in false }
        await harness.alerts.check(.background)
        #expect(await harness.store.current().pending.map(\.video.id) == ["b", "s2"])

        harness.settings.account = nil
        harness.poster.setOutcome(nil)
        await harness.alerts.check(.background)
        #expect(harness.poster.posted == ["b"])
        #expect(await harness.store.current().pending.isEmpty)
    }

    @Test("a queued subscription alert is dropped when another account or channel becomes active")
    func queuedAccountAlertDroppedOnSwitch() async throws {
        let harness = try Harness(signedIn: true)
        await harness.alerts.check(.enabled)
        harness.account.set([video("s2", channel: "UC2"), video("s1", channel: "UC2")])
        harness.poster.setOutcome { _ in false }
        await harness.alerts.check(.background)
        #expect(await harness.store.current().pending.map(\.account) == ["account-1|"])

        harness.settings.account = "account-1|brand-channel"
        harness.account.set([video("s2", channel: "UC2"), video("s1", channel: "UC2")])
        harness.poster.setOutcome(nil)
        await harness.alerts.check(.background)
        #expect(harness.poster.posted.isEmpty)
        #expect(await harness.store.current().pending.isEmpty)
    }

    @Test(
        "after an account switch and a relaunch without account IDs, the previous account's queued alerts are dropped")
    func relaunchWithoutAccountID() async throws {
        // Account A, signed in from saved cookies: the session works but its account ID is unknown.
        let harness = try Harness(signedIn: true)
        harness.settings.account = NewUploadAlerts.accountIdentity(gaiaId: nil, pageId: nil)
        await harness.alerts.check(.enabled)
        harness.account.set([video("s2", channel: "UC2"), video("s1", channel: "UC2")])
        harness.poster.setOutcome { _ in false }
        await harness.alerts.check(.background)
        #expect(await harness.store.current().pending.map(\.video.id) == ["s2"])

        // Switch to account B and relaunch: again saved cookies and no account ID.
        let poster = FakePoster()
        let relaunched = NewUploadAlerts(
            poster: poster, store: SeenUploadsStore(suiteName: harness.suiteName),
            scheduler: FakeScheduler(), now: { harness.clock.now }, sleep: { _ in throw CancellationError() })
        let box = harness.settings
        relaunched.configure(
            localSources: [harness.local], accountSource: FakeUploadSource([video("b1", channel: "UC3")]),
            prepareAccount: { NewUploadAlerts.accountIdentity(gaiaId: nil, pageId: nil) }, settings: { box.settings },
            playbackYielding: { false })
        await relaunched.check(.background)

        #expect(poster.attempted.isEmpty)
        #expect(await SeenUploadsStore(suiteName: harness.suiteName).current().pending.isEmpty)
    }

    @Test("the account identity is the account plus its channel, and empty without an account ID")
    func accountIdentity() {
        #expect(NewUploadAlerts.accountIdentity(gaiaId: "123", pageId: nil) == "123|")
        #expect(NewUploadAlerts.accountIdentity(gaiaId: "123", pageId: "brand") == "123|brand")
        #expect(NewUploadAlerts.accountIdentity(gaiaId: nil, pageId: "brand").isEmpty)
        #expect(NewUploadAlerts.accountIdentity(gaiaId: "", pageId: nil).isEmpty)
    }

    @Test("notification content groups by channel and opens the video")
    func content() {
        let content = NewUploadNotificationContent.make(for: video("abc"))
        #expect(content.title == "Channel")
        #expect(content.body == "Video abc")
        #expect(content.threadIdentifier == "UC1")
        #expect(content.userInfo[NotificationTapRouter.urlKey] as? String == "smarttube://video/abc")
        #expect(NewUploadNotificationContent.isUploadAlert(NewUploadNotificationContent.identifier(for: video("abc"))))
        #expect(!NewUploadNotificationContent.isUploadAlert(UUID().uuidString))
    }
}
#endif
