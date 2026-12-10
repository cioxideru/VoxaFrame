import Foundation
import Testing

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

private func video(_ id: String, duration: TimeInterval = 60) -> Video {
    Video(id: id, title: id, channelTitle: "Channel", duration: duration)
}

@Suite("Watch Later auto-download decision")
struct WatchLaterAutoDownloadDecisionTests {
    @Test func firstRunTakesTheCurrentListAsTheStartingPoint() {
        let decision = WatchLaterAutoDownload.decide(
            videos: [video("a"), video("b")], handled: nil, snapshot: OfflineSnapshot(), free: nil,
            translationLanguage: nil)
        #expect(decision.queue.isEmpty)
        #expect(decision.handled == ["a", "b"])
    }

    @Test func queuesOnlyNewVideosAndRemembersThem() {
        let decision = WatchLaterAutoDownload.decide(
            videos: [video("new"), video("a")], handled: ["a", "gone"], snapshot: OfflineSnapshot(), free: nil,
            translationLanguage: "ru")
        #expect(decision.queue.map(\.video.id) == ["new"])
        #expect(
            decision.queue.first?.tracks.map(\.id) == [OfflineTrack.automatic.id, OfflineTrack.translation("ru").id])
        // "gone" left Watch Later, so it is forgotten.
        #expect(decision.handled == ["a", "new"])
    }

    @Test func aDeletedDownloadIsNotQueuedAgain() {
        // "a" was queued by an earlier run and then deleted from the library: the snapshot no longer has it.
        let decision = WatchLaterAutoDownload.decide(
            videos: [video("a")], handled: ["a"], snapshot: OfflineSnapshot(), free: nil, translationLanguage: nil)
        #expect(decision.queue.isEmpty)
        #expect(decision.handled == ["a"])
    }

    @Test func liveVideosWaitAndSavedOrUnavailableOnesSettle() {
        var live = video("live")
        live.isUpcoming = true
        var gone = video("gone")
        gone.title = "[Deleted video]"
        var snapshot = OfflineSnapshot()
        snapshot.jobs = [
            OfflineJob(
                id: UUID(), batch: UUID(), attempt: UUID(), videoID: "saving", track: .automatic, state: .queued,
                progress: 0)
        ]
        let decision = WatchLaterAutoDownload.decide(
            videos: [live, gone, video("saving")], handled: [], snapshot: snapshot, free: nil, translationLanguage: nil)
        #expect(decision.queue.isEmpty)
        #expect(decision.handled == ["gone", "saving"])
    }

    @Test func videosThatDoNotFitWaitForALaterRun() {
        let perVideo = 60 * OfflineBatch.automaticBytesPerSecond
        let decision = WatchLaterAutoDownload.decide(
            videos: [video("a"), video("b"), video("c")], handled: [], snapshot: OfflineSnapshot(),
            free: OfflineSizes.lowSpaceThreshold + perVideo, translationLanguage: nil)
        #expect(decision.queue.map(\.video.id) == ["a"])
        #expect(decision.deferredForSpace == 2)
        #expect(decision.handled == ["a"])
    }

    @Test func wifiOnlyWaitsOnExpensiveConstrainedOrUnknownNetworks() {
        let wifi = ConnectivityPath(isSatisfied: true)
        let cellular = ConnectivityPath(isSatisfied: true, isExpensive: true)
        let lowData = ConnectivityPath(isSatisfied: true, isConstrained: true)
        #expect(OfflineNetworkPolicy.allows(wifi, wifiOnly: true))
        #expect(!OfflineNetworkPolicy.allows(cellular, wifiOnly: true))
        #expect(!OfflineNetworkPolicy.allows(lowData, wifiOnly: true))
        #expect(!OfflineNetworkPolicy.allows(nil, wifiOnly: true))
        #expect(OfflineNetworkPolicy.allows(cellular, wifiOnly: false))
        #expect(OfflineNetworkPolicy.allows(nil, wifiOnly: false))
        #expect(!OfflineNetworkPolicy.allows(ConnectivityPath(isSatisfied: false), wifiOnly: false))
    }

    @Test func settingsDecodeWithDefaultsWhenTheKeysAreMissing() throws {
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(!decoded.offlineAutoDownloadWatchLater)
        #expect(decoded.offlineAutoDownloadWiFiOnly)
        var changed = AppSettings()
        changed.offlineAutoDownloadWatchLater = true
        changed.offlineAutoDownloadWiFiOnly = false
        let again = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(changed))
        #expect(again.offlineAutoDownloadWatchLater)
        #expect(!again.offlineAutoDownloadWiFiOnly)
    }

    @Test func handledIDsPersistPerAccountInDefaults() throws {
        let suite = "watchLater.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WatchLaterHandledDefaults(defaults: defaults)
        #expect(store.load(identity: "A|primary") == nil)
        store.save(["a", "b"], identity: "A|primary")
        store.save(["c"], identity: "A|brand")
        #expect(store.load(identity: "A|primary") == ["a", "b"])
        #expect(store.load(identity: "A|brand") == ["c"])
        // No account name is stored, only its hash.
        let stored = try #require(defaults.dictionary(forKey: WatchLaterHandledDefaults.key))
        #expect(!stored.keys.contains { $0.contains("A|") })
        store.reset()
        #expect(store.load(identity: "A|primary") == nil)
    }

    @Test func identityNeedsAStableAccountIDAndNamesTheChannel() {
        #expect(WatchLaterAutoDownload.identity(accountID: nil, pageID: nil) == nil)
        #expect(WatchLaterAutoDownload.identity(accountID: "", pageID: "p1") == nil)
        let primary = WatchLaterAutoDownload.identity(accountID: "111", pageID: nil)
        let brand = WatchLaterAutoDownload.identity(accountID: "111", pageID: "p1")
        // Two accounts that YouTube shows with the same name still have different IDs.
        let other = WatchLaterAutoDownload.identity(accountID: "222", pageID: nil)
        #expect(primary != nil && brand != nil && primary != brand && primary != other)
    }
}

@MainActor private final class FakeBatchQueue: OfflineBatchQueuing {
    var snapshot = OfflineSnapshot()
    var free: Int64?
    var ready = true
    var accepts = true
    var batches: [[OfflineBatchItem]] = []
    var wifiOnly: [Bool] = []
    func freeBytes() -> Int64? { free }
    // Keep the async protocol witness signature. swiftlint:disable:next async_without_await
    func waitUntilReady() async -> Bool { ready }
    // Keep the async protocol witness signature. swiftlint:disable:next async_without_await
    func enqueue(_ items: [OfflineBatchItem], playlist: OfflinePlaylist?, wifiOnly: Bool) async -> Bool {
        guard accepts else { return false }
        batches.append(items)
        self.wifiOnly.append(wifiOnly)
        return true
    }
}

@MainActor private final class FakeWatchLater: WatchLaterSource {
    /// What `identity()` answers: nil while signed out or without a stable account ID.
    var account: String? = "A"
    var list: [Video] = []
    var loads = 0
    var identityChecks = 0
    /// Runs while the list "loads", e.g. to change the network or the account.
    var duringLoad: (@MainActor () -> Void)?
    // Keep the async protocol witness signature. swiftlint:disable:next async_without_await
    func identity() async -> String? {
        identityChecks += 1
        return account
    }
    // Keep the async protocol witness signature. swiftlint:disable:next async_without_await
    func videos() async throws -> [Video] {
        loads += 1
        duringLoad?()
        return list
    }
}

/// The sets are guarded by `lock`.
private final class MemoryHandled: WatchLaterHandledStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var value: [String: Set<String>]
    init(_ value: [String: Set<String>] = [:]) { self.value = value }
    func load(identity: String) -> Set<String>? { lock.withLock { value[identity] } }
    func save(_ handled: Set<String>, identity: String) { lock.withLock { value[identity] = handled } }
    func reset() { lock.withLock { value = [:] } }
}

@Suite("Watch Later auto-downloader")
@MainActor
struct WatchLaterAutoDownloaderTests {
    private struct Fixture {
        let queue = FakeBatchQueue()
        let source = FakeWatchLater()
        let handled: MemoryHandled
        let network = NetworkConnectivity()
        var settings = AppSettings()
        let downloader: WatchLaterAutoDownloader
        let clock: TestClock

        @MainActor init(handled: [String: Set<String>] = ["A": []], account: String? = "A", wifi: Bool = true) {
            self.handled = MemoryHandled(handled)
            clock = TestClock()
            downloader = WatchLaterAutoDownloader(
                queue: queue, handled: self.handled, connectivity: network, now: { [clock] in clock.now },
                notifications: NotificationCenter())
            settings.offlineAutoDownloadWatchLater = true
            if wifi { network.publish(ConnectivityPath(isSatisfied: true)) }
            source.account = account
        }

        @MainActor func configure() {
            let settings = settings
            downloader.configure(source: source) { settings }
        }
    }

    private func wait(_ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !predicate(), ContinuousClock.now < deadline { await Task.yield() }
        return predicate()
    }

    @Test func queuesNewVideosAsWiFiOnlyJobs() async {
        let fixture = Fixture()
        fixture.source.list = [video("a"), video("b")]
        fixture.configure()
        #expect(await fixture.downloader.run() == 2)
        #expect(fixture.queue.batches.first?.map(\.video.id) == ["a", "b"])
        #expect(fixture.queue.wifiOnly == [true])
        #expect(fixture.handled.load(identity: "A") == ["a", "b"])
        #expect(!fixture.downloader.isPending)
    }

    @Test func doesNothingWhenOffOrSignedOut() async {
        var off = Fixture()
        off.settings.offlineAutoDownloadWatchLater = false
        off.source.list = [video("a")]
        off.configure()
        #expect(await off.downloader.run() == 0)
        #expect(off.source.loads == 0)
        #expect(!off.downloader.isPending)

        let signedOut = Fixture(account: nil)
        signedOut.source.list = [video("a")]
        signedOut.configure()
        #expect(await signedOut.downloader.run() == 0)
        #expect(signedOut.source.loads == 0)
    }

    @Test func waitsBetweenRunsUnlessForced() async {
        let fixture = Fixture()
        fixture.source.list = [video("a")]
        fixture.configure()
        #expect(await fixture.downloader.run() == 1)
        fixture.source.list = [video("b"), video("a")]
        #expect(await fixture.downloader.run() == 0)
        #expect(fixture.source.loads == 1)
        fixture.clock.advance(WatchLaterAutoDownload.minimumInterval)
        #expect(await fixture.downloader.run() == 1)
        #expect(fixture.handled.load(identity: "A") == ["a", "b"])
    }

    @Test func keepsTheHandledSetWhenTheLibraryRefuses() async {
        let fixture = Fixture()
        fixture.source.list = [video("a")]
        fixture.queue.accepts = false
        fixture.configure()
        #expect(await fixture.downloader.run() == 0)
        #expect(fixture.handled.load(identity: "A") == [])
        #expect(fixture.downloader.isPending)
    }

    @Test func turningTheSettingOnStartsFromTheCurrentList() async {
        let fixture = Fixture(handled: ["A": ["old"], "B": ["b"]])
        fixture.source.list = [video("a")]
        fixture.configure()
        fixture.downloader.settingChanged(enabled: false)
        #expect(fixture.handled.load(identity: "B") == nil)
        #expect(await fixture.downloader.run(force: true) == 0)
        #expect(fixture.handled.load(identity: "A") == ["a"])
        #expect(fixture.queue.batches.isEmpty)
    }

    @Test func eachAccountKeepsItsOwnHandledVideos() async {
        // Both accounts are called "Alex" on YouTube; only their stable IDs tell them apart.
        let alexA = WatchLaterAutoDownload.identity(accountID: "111", pageID: nil)
        let alexB = WatchLaterAutoDownload.identity(accountID: "222", pageID: nil)
        let fixture = Fixture(handled: ["111|primary": ["a1"]], account: alexA)
        fixture.configure()
        fixture.source.list = [video("a1"), video("a2")]
        #expect(await fixture.downloader.run(force: true) == 1)
        // B's first run is its starting point: its videos are not new, and A's set stays.
        fixture.source.account = alexB
        fixture.source.list = [video("b1")]
        #expect(await fixture.downloader.run(force: true) == 0)
        #expect(fixture.handled.load(identity: "222|primary") == ["b1"])
        #expect(fixture.handled.load(identity: "111|primary") == ["a1", "a2"])
        // Back on A: a2 was handled (even if its download was deleted meanwhile); only a3 is new.
        fixture.source.account = alexA
        fixture.source.list = [video("a1"), video("a2"), video("a3")]
        #expect(await fixture.downloader.run(force: true) == 1)
        #expect(fixture.queue.batches.map { $0.map(\.video.id) } == [["a2"], ["a3"]])
    }

    @Test func skipsTheRunWithoutAStableAccountID() async {
        let fixture = Fixture(account: nil)
        fixture.source.list = [video("a")]
        fixture.configure()
        #expect(await fixture.downloader.run(force: true) == 0)
        #expect(fixture.source.loads == 0)
        #expect(fixture.queue.batches.isEmpty)
        #expect(fixture.handled.load(identity: "A") == [])
        #expect(fixture.downloader.isPending)
    }

    @Test func discardsAListLoadedWhileTheAccountChanged() async {
        let fixture = Fixture()
        fixture.source.list = [video("a")]
        fixture.source.duringLoad = { fixture.source.account = "B" }
        fixture.configure()
        #expect(await fixture.downloader.run() == 0)
        #expect(fixture.queue.batches.isEmpty)
        #expect(fixture.handled.load(identity: "A") == [])
        #expect(fixture.handled.load(identity: "B") == nil)
    }

    @Test func queuesNothingWhenWiFiDropsWhileTheListLoads() async {
        let fixture = Fixture()
        fixture.source.list = [video("a")]
        fixture.source.duringLoad = {
            fixture.network.publish(ConnectivityPath(isSatisfied: true, isExpensive: true))
        }
        fixture.configure()
        #expect(await fixture.downloader.run() == 0)
        #expect(fixture.queue.batches.isEmpty)
        #expect(fixture.handled.load(identity: "A") == [])
        #expect(fixture.downloader.isPending)
    }

    @Test func anActivationCheckWaitsForTheNetworkThenRuns() async {
        let fixture = Fixture(wifi: false)
        fixture.source.list = [video("a")]
        fixture.configure()
        // No path reported yet: Wi-Fi only treats it as metered and keeps the check pending.
        #expect(await fixture.downloader.run() == 0)
        #expect(fixture.downloader.isPending)
        #expect(fixture.source.loads == 0)
        fixture.network.publish(ConnectivityPath(isSatisfied: true))
        #expect(await wait { fixture.queue.batches.count == 1 })
        #expect(!fixture.downloader.isPending)
    }

    @Test func anActivationCheckWaitsForTheAccount() async {
        let fixture = Fixture(account: nil)
        fixture.source.list = [video("a")]
        fixture.configure()
        #expect(await fixture.downloader.run() == 0)
        #expect(fixture.downloader.isPending)
        // The token is applied and the account ID read: a retry (on the sign-in or channel notification) runs it.
        fixture.source.account = "A"
        let retry = fixture.downloader.retryIfPending()
        #expect(await retry?.value == 1)
        #expect(!fixture.downloader.isPending)
        #expect(fixture.downloader.retryIfPending() == nil)
    }

    @Test func aSignInNotificationRetriesAPendingCheck() async {
        let center = NotificationCenter()
        let queue = FakeBatchQueue()
        let source = FakeWatchLater()
        source.account = nil
        source.list = [video("a")]
        let network = NetworkConnectivity()
        network.publish(ConnectivityPath(isSatisfied: true))
        let downloader = WatchLaterAutoDownloader(
            queue: queue, handled: MemoryHandled(["A": []]), connectivity: network, notifications: center)
        var settings = AppSettings()
        settings.offlineAutoDownloadWatchLater = true
        downloader.configure(source: source) { settings }
        #expect(await downloader.run() == 0)
        source.account = "A"
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while queue.batches.isEmpty, ContinuousClock.now < deadline {
            center.post(name: .innerTubeAuthDidChange, object: nil)
            await Task.yield()
        }
        #expect(queue.batches.count == 1)
    }
}

/// A clock the test moves by hand.
@MainActor private final class TestClock {
    var now = Date(timeIntervalSince1970: 1_000_000)
    func advance(_ interval: TimeInterval) { now += interval }
}
