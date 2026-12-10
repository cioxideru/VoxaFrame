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
        #expect(WatchLaterAutoDownload.networkAllows(wifi, wifiOnly: true))
        #expect(!WatchLaterAutoDownload.networkAllows(cellular, wifiOnly: true))
        #expect(!WatchLaterAutoDownload.networkAllows(lowData, wifiOnly: true))
        #expect(!WatchLaterAutoDownload.networkAllows(nil, wifiOnly: true))
        #expect(WatchLaterAutoDownload.networkAllows(cellular, wifiOnly: false))
        #expect(WatchLaterAutoDownload.networkAllows(nil, wifiOnly: false))
        #expect(!WatchLaterAutoDownload.networkAllows(ConnectivityPath(isSatisfied: false), wifiOnly: false))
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

    @Test func handledIDsPersistInDefaults() throws {
        let suite = "watchLater.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WatchLaterHandledDefaults(defaults: defaults)
        #expect(store.load() == nil)
        store.save(["a", "b"])
        #expect(store.load() == ["a", "b"])
        store.save(nil)
        #expect(store.load() == nil)
    }
}

@MainActor private final class FakeBatchQueue: OfflineBatchQueuing {
    var snapshot = OfflineSnapshot()
    var free: Int64?
    var ready = true
    var accepts = true
    var batches: [[OfflineBatchItem]] = []
    func freeBytes() -> Int64? { free }
    // Keep the async protocol witness signature. swiftlint:disable:next async_without_await
    func waitUntilReady() async -> Bool { ready }
    // Keep the async protocol witness signature. swiftlint:disable:next async_without_await
    func enqueue(_ items: [OfflineBatchItem], playlist: OfflinePlaylist?) async -> Bool {
        guard accepts else { return false }
        batches.append(items)
        return true
    }
}

@MainActor private final class FakeWatchLater: WatchLaterSource {
    var signedIn = true
    var list: [Video] = []
    var loads = 0
    // Keep the async protocol witness signature. swiftlint:disable:next async_without_await
    func isSignedIn() async -> Bool { signedIn }
    // Keep the async protocol witness signature. swiftlint:disable:next async_without_await
    func videos() async throws -> [Video] {
        loads += 1
        return list
    }
}

/// The set is guarded by `lock`.
private final class MemoryHandled: WatchLaterHandledStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var value: Set<String>?
    init(_ value: Set<String>?) { self.value = value }
    func load() -> Set<String>? { lock.withLock { value } }
    func save(_ handled: Set<String>?) { lock.withLock { value = handled } }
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

        @MainActor init(handled: Set<String>? = []) {
            self.handled = MemoryHandled(handled)
            clock = TestClock()
            downloader = WatchLaterAutoDownloader(
                queue: queue, handled: self.handled, connectivity: network, now: { [clock] in clock.now })
            settings.offlineAutoDownloadWatchLater = true
            network.publish(ConnectivityPath(isSatisfied: true))
        }

        @MainActor func configure() {
            let settings = settings
            downloader.configure(source: source) { settings }
        }
    }

    @Test func queuesNewVideosWithTheDefaultSelection() async {
        let fixture = Fixture()
        fixture.source.list = [video("a"), video("b")]
        fixture.configure()
        #expect(await fixture.downloader.run() == 2)
        #expect(fixture.queue.batches.first?.map(\.video.id) == ["a", "b"])
        #expect(fixture.handled.load() == ["a", "b"])
    }

    @Test func doesNothingWhenOffSignedOutOrOnMobileDataWithWiFiOnly() async {
        var off = Fixture()
        off.settings.offlineAutoDownloadWatchLater = false
        off.source.list = [video("a")]
        off.configure()
        #expect(await off.downloader.run() == 0)
        #expect(off.source.loads == 0)

        let signedOut = Fixture()
        signedOut.source.signedIn = false
        signedOut.source.list = [video("a")]
        signedOut.configure()
        #expect(await signedOut.downloader.run() == 0)
        #expect(signedOut.source.loads == 0)

        let cellular = Fixture()
        cellular.source.list = [video("a")]
        cellular.network.publish(ConnectivityPath(isSatisfied: true, isExpensive: true))
        cellular.configure()
        #expect(await cellular.downloader.run() == 0)
        #expect(cellular.source.loads == 0)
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
        #expect(fixture.handled.load() == ["a", "b"])
    }

    @Test func keepsTheHandledSetWhenTheLibraryRefuses() async {
        let fixture = Fixture()
        fixture.source.list = [video("a")]
        fixture.queue.accepts = false
        fixture.configure()
        #expect(await fixture.downloader.run() == 0)
        #expect(fixture.handled.load() == [])
    }

    @Test func turningTheSettingOnStartsFromTheCurrentList() async {
        let fixture = Fixture(handled: ["old"])
        fixture.source.list = [video("a")]
        fixture.configure()
        fixture.downloader.settingChanged(enabled: false)
        #expect(fixture.handled.load() == nil)
        #expect(await fixture.downloader.run(force: true) == 0)
        #expect(fixture.handled.load() == ["a"])
        #expect(fixture.queue.batches.isEmpty)
    }
}

/// A clock the test moves by hand.
@MainActor private final class TestClock {
    var now = Date(timeIntervalSince1970: 1_000_000)
    func advance(_ interval: TimeInterval) { now += interval }
}
