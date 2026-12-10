import Foundation
import Testing

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

/// Hand-fed connectivity. All state is guarded by `lock`.
final class FakeConnectivity: ConnectivityMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var latest: ConnectivityPath?
    private var listeners: [AsyncStream<ConnectivityPath>.Continuation] = []
    var current: ConnectivityPath? { lock.withLock { latest } }
    var listenerCount: Int { lock.withLock { listeners.count } }
    func paths() -> AsyncStream<ConnectivityPath> {
        let (stream, continuation) = AsyncStream.makeStream(of: ConnectivityPath.self)
        lock.withLock {
            listeners.append(continuation)
            if let latest { continuation.yield(latest) }
        }
        return stream
    }
    func send(_ path: ConnectivityPath) {
        lock.withLock {
            latest = path
            for listener in listeners { listener.yield(path) }
        }
    }
}

@MainActor @Suite("Offline fallback")
struct OfflineFallbackTests {
    private let online = ConnectivityPath(isSatisfied: true)
    private let offline = ConnectivityPath(isSatisfied: false)

    @Test func launchWithoutNetworkOpensOfflineOnceWithoutABanner() {
        let fallback = OfflineFallback()
        #expect(fallback.receive(offline))
        #expect(!fallback.showsBanner)
        #expect(fallback.isOffline)
        // Still offline: nothing new to do.
        #expect(!fallback.receive(offline))
        #expect(!fallback.showsBanner)
    }

    @Test func launchOnlineStaysOnHomeAndALaterDropShowsTheBannerUntilTheNetworkReturns() {
        let fallback = OfflineFallback()
        #expect(!fallback.receive(online))
        #expect(!fallback.showsBanner)
        #expect(!fallback.receive(offline))
        #expect(fallback.showsBanner)
        #expect(!fallback.receive(online))
        #expect(!fallback.showsBanner)
        #expect(!fallback.isOffline)
    }

    @Test func dismissedBannerStaysHiddenForThatOutageAndReturnsForTheNext() {
        let fallback = OfflineFallback()
        _ = fallback.receive(online)
        _ = fallback.receive(offline)
        fallback.dismissBanner()
        #expect(!fallback.showsBanner)
        _ = fallback.receive(ConnectivityPath(isSatisfied: false, isExpensive: true))
        #expect(!fallback.showsBanner)
        _ = fallback.receive(online)
        _ = fallback.receive(offline)
        #expect(fallback.showsBanner)
    }
}

@Suite("Shared connectivity")
struct SharedConnectivityTests {
    @Test func preloadCacheThrottlesFromTheSharedSource() async throws {
        let connectivity = FakeConnectivity()
        let cache = VideoPreloadCache(connectivity: connectivity)
        #expect(await cache.networkCap == VideoPreloadCache.maxWorkersWiFi)
        #expect(await cache.isNetworkPathUsable)
        connectivity.send(ConnectivityPath(isSatisfied: false))
        try await eventually { await cache.networkCap == 0 }
        #expect(await !cache.isNetworkPathUsable)
        connectivity.send(ConnectivityPath(isSatisfied: true, isExpensive: true))
        try await eventually { await cache.networkCap == VideoPreloadCache.maxWorkersCellular }
        #expect(await cache.allowedPrefetchDataTypes == ["playerInfo", "nextInfo", "sponsorSegments"])
    }

    @Test func aCacheWithoutMonitoringNeverSubscribes() {
        let connectivity = FakeConnectivity()
        _ = VideoPreloadCache(monitorNetwork: false, connectivity: connectivity)
        #expect(connectivity.listenerCount == 0)
    }

    @Test func theHubReplaysTheLatestPathAndPassesEqualChangesOn() async {
        let hub = NetworkConnectivity()
        #expect(hub.current == nil)
        hub.publish(ConnectivityPath(isSatisfied: true))
        var iterator = hub.paths().makeAsyncIterator()
        #expect(await iterator.next() == ConnectivityPath(isSatisfied: true))
        // Wi-Fi to another Wi-Fi: an equal value is still a change.
        hub.publish(ConnectivityPath(isSatisfied: true))
        #expect(await iterator.next() == ConnectivityPath(isSatisfied: true))
        #expect(hub.current == ConnectivityPath(isSatisfied: true))
    }

    @Test func innerTubeClearsVisitorDataWhenASatisfiedPathChangesFromTheSharedSource() async throws {
        let connectivity = FakeConnectivity()
        let api = InnerTubeAPI(activeChannel: ActiveChannel(), connectivity: connectivity)
        #expect(connectivity.listenerCount == 1)
        connectivity.send(ConnectivityPath(isSatisfied: true))
        await api.updateVisitorData(from: ["responseContext": ["visitorData": "first"]])
        // A first report only records the status; it never clears.
        try await eventually { await api.lastPathSatisfiedForTesting == true }
        #expect(await api.currentVisitorData() == "first")
        // Same status, new path (a VPN coming up): cleared.
        connectivity.send(ConnectivityPath(isSatisfied: true))
        try await eventually { await api.currentVisitorData() == nil }
        // Offline then back: not a satisfied-to-satisfied change, kept.
        await api.updateVisitorData(from: ["responseContext": ["visitorData": "second"]])
        connectivity.send(ConnectivityPath(isSatisfied: false))
        try await eventually { await api.lastPathSatisfiedForTesting == false }
        connectivity.send(ConnectivityPath(isSatisfied: true))
        try await eventually { await api.lastPathSatisfiedForTesting == true }
        #expect(await api.currentVisitorData() == "second")
    }

    private func eventually(_ condition: @Sendable () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                Issue.record("Condition not met before the deadline")
                return
            }
            await Task.yield()
        }
    }
}
