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
    private let lock = NSLock()
    private var authorized: Bool
    private let grants: Bool
    private var posts: [String] = []
    private var requests = 0
    init(authorized: Bool = true, grants: Bool = true) {
        self.authorized = authorized
        self.grants = grants
    }
    var posted: [String] { lock.withLock { posts } }
    var requestCount: Int { lock.withLock { requests } }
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
    // Async protocol witness. swiftlint:disable:next async_without_await
    func post(_ video: Video) async { lock.withLock { posts.append(video.id) } }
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
    let alerts: NewUploadAlerts
    var settings = AppSettings()

    init(
        enabled: Bool = true, signedIn: Bool = false, yielding: Bool = false, poster: FakePoster = FakePoster()
    )
        throws
    {
        self.poster = poster
        store = SeenUploadsStore(suiteName: "uploads-\(UUID().uuidString)")
        let clock = Clock()
        let scheduler = FakeScheduler()
        self.clock = clock
        self.scheduler = scheduler
        alerts = NewUploadAlerts(
            poster: poster, store: store, scheduler: scheduler, now: { clock.now },
            sleep: { _ in throw CancellationError() })
        settings.newUploadNotificationsEnabled = enabled
        let snapshot = settings
        alerts.configure(
            localSources: [local], accountSource: account, prepareAccount: { signedIn }, settings: { snapshot },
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
