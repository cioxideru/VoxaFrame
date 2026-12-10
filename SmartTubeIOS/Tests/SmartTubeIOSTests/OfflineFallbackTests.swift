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

    @Test func theSystemSourceReportsAPath() async {
        // One shared monitor: a consumer gets the current path (or the first one) from the stream.
        var iterator = NetworkConnectivity.shared.paths().makeAsyncIterator()
        let first = await iterator.next()
        #expect(first != nil)
        #expect(NetworkConnectivity.shared.current != nil)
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
