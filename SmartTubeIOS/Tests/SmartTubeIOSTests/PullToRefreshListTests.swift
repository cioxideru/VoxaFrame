import Foundation
import Testing

@testable import SmartTubeIOSCore

// MARK: - PullToRefreshListTests
//
// Pull to refresh on the section and playlist lists: the list on screen stays while the new one loads,
// the call returns only once the load has finished (the system spinner waits for it), the new list
// replaces the old one in one swap, and a failed refresh leaves the old list.

private struct RefreshFailure: Error {}

/// One response the test hands out when it chooses, so the state during the request can be checked.
@MainActor
private final class HeldResponse<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Never>?
    /// A value released before the request asked for it (a slow machine); `wait()` returns it at once,
    /// so the test never hangs.
    private var released: Value?
    private(set) var isWaiting = false

    func wait() async -> Value {
        if let released { return released }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            isWaiting = true
        }
    }

    func release(_ value: Value) {
        if let continuation {
            continuation.resume(returning: value)
            self.continuation = nil
        } else {
            released = value
        }
    }
}

/// Scripted signed-out Subscriptions feed: each call takes the next result.
private actor GuestFeedScript {
    private var results: [Result<[Video], any Error>]

    init(_ results: [Result<[Video], any Error>]) { self.results = results }

    func next() throws -> [Video] {
        guard !results.isEmpty else { throw RefreshFailure() }
        return try results.removeFirst().get()
    }
}

private struct NoQueueLoader: QueuedPlaylistLoader {
    // Keep the async protocol witness signature. swiftlint:disable:next async_without_await
    func loadQueuedVideos(for playlistId: String) async -> [Video]? { nil }
}

// A held response that never comes back would hang the run; the limit fails the test instead.
@Suite("Pull to refresh keeps the list", .timeLimit(.minutes(1)))
@MainActor
struct PullToRefreshListTests {

    private func loadedSubscriptions(_ mock: MockInnerTubeAPI) async -> BrowseViewModel {
        mock.subscriptionsResult = VideoGroup(title: "Subs", videos: [makeVideo("old_0000001")], nextPageToken: "p2")
        let vm = BrowseViewModel(api: mock, initialSection: BrowseSection(type: .subscriptions))
        await vm.updateAuthToken("token")
        await waitForTasks(until: { vm.loadedAt != nil && !vm.isLoading })
        return vm
    }

    @Test("A section refresh keeps the list on screen and swaps the new one in when it returns")
    func sectionRefreshKeepsListUntilSwap() async {
        let mock = MockInnerTubeAPI()
        let vm = await loadedSubscriptions(mock)
        let held = HeldResponse<VideoGroup>()
        mock.subscriptionsHandler = { _ in await held.wait() }

        let refresh = Task { await vm.refresh() }
        await waitForTasks(until: { held.isWaiting })

        #expect(vm.isLoading)
        #expect(vm.videoGroups.first?.videos.map(\.id) == ["old_0000001"])
        held.release(VideoGroup(title: "Subs", videos: [makeVideo("new_0000001")]))
        await refresh.value

        #expect(!vm.isLoading)
        #expect(vm.videoGroups.flatMap(\.videos).map(\.id) == ["new_0000001"])
    }

    @Test("A failed section refresh leaves the old list and reports the error")
    func failedSectionRefreshKeepsList() async {
        let mock = MockInnerTubeAPI()
        let vm = await loadedSubscriptions(mock)
        mock.errorToThrow = RefreshFailure()

        await vm.refresh()

        #expect(vm.error is RefreshFailure)
        #expect(vm.videoGroups.first?.videos.map(\.id) == ["old_0000001"])
        #expect(vm.videoGroups.first?.nextPageToken == "p2")
    }

    @Test("A refresh bumps feedGeneration once when the new list is swapped in, not while loading or on failure")
    func refreshBumpsFeedGenerationOnSwapOnly() async {
        let mock = MockInnerTubeAPI()
        let vm = await loadedSubscriptions(mock)
        let loaded = vm.feedGeneration
        let held = HeldResponse<VideoGroup>()
        mock.subscriptionsHandler = { _ in await held.wait() }
        defer { held.release(VideoGroup(title: "Subs", videos: [])) }

        let refresh = Task { await vm.refresh() }
        await waitForTasks(until: { held.isWaiting })
        #expect(vm.feedGeneration == loaded)
        held.release(VideoGroup(title: "Subs", videos: [makeVideo("new_0000001")]))
        await refresh.value
        #expect(vm.feedGeneration == loaded + 1)

        mock.subscriptionsHandler = nil
        mock.errorToThrow = RefreshFailure()
        await vm.refresh()
        #expect(vm.feedGeneration == loaded + 1)
    }

    @Test("Refreshing from a feed without Shorts into a Shorts-only feed shows the Shorts row")
    func refreshIntoShortsResetsSectionLayout() async {
        let mock = MockInnerTubeAPI()
        let vm = await loadedSubscriptions(mock)
        // The view's layout: the old feed's only block was laid out with no Shorts row in front of it.
        var layout = HomeFeedLayout()
        let oldFeed = vm.videoGroups.flatMap(\.videos)
        layout.markLaidOut(block: 0, in: layout.segments(shorts: [Video](), videos: oldFeed, columns: 1))
        let seenGeneration = vm.feedGeneration
        var short = makeVideo("short_00001")
        short.isShort = true
        mock.subscriptionsResult = VideoGroup(title: "Subs", videos: [short])

        await vm.refresh()
        // HomeView resets `sectionLayout` on every `feedGeneration` change.
        if vm.feedGeneration != seenGeneration { layout = HomeFeedLayout() }

        let feed = vm.videoGroups.flatMap(\.videos)
        let segments = layout.segments(
            shorts: feed.filter(\.isShort), videos: feed.filter { !$0.isShort }, columns: 1)
        #expect(segments.map(\.kind) == [.shorts])
    }

    @Test("A guest Subscriptions refresh where every channel fails keeps the feed and reports the error")
    func failedGuestSubscriptionsRefreshKeepsFeed() async {
        let script = GuestFeedScript([
            .success([makeVideo("guest_00001")]),
            .failure(LocalSubscriptionFeedError.allChannelsFailed),
        ])
        let vm = BrowseViewModel(
            api: MockInnerTubeAPI(), initialSection: BrowseSection(type: .subscriptions),
            guestSubscriptionFeed: { _ in try await script.next() })
        vm.loadContent(source: "test")
        await waitForTasks(until: { vm.loadedAt != nil && !vm.isLoading })
        #expect(vm.videoGroups.first?.videos.map(\.id) == ["guest_00001"])

        await vm.refresh()

        #expect(vm.error as? LocalSubscriptionFeedError == .allChannelsFailed)
        #expect(vm.videoGroups.first?.videos.map(\.id) == ["guest_00001"])
    }

    @Test("A History refresh shows the new first page alone instead of keeping the old pages below")
    func historyRefreshReplacesPages() async throws {
        let mock = MockInnerTubeAPI()
        mock.historyResult = VideoGroup(title: "History", videos: [makeVideo("old_0000001")], nextPageToken: "p2")
        let vm = BrowseViewModel(
            api: mock, initialSection: BrowseSection(type: .history),
            localHistory: LocalWatchHistoryStore(
                defaults: try #require(UserDefaults(suiteName: "pull-refresh-\(UUID().uuidString)"))))
        await vm.updateAuthToken("token")
        await waitForTasks(until: { vm.loadedAt != nil && !vm.isLoading })
        mock.historyResult = VideoGroup(title: "History", videos: [makeVideo("new_0000001")], nextPageToken: "n2")

        await vm.refresh()

        #expect(vm.videoGroups.first?.videos.map(\.id) == ["new_0000001"])
        #expect(vm.videoGroups.first?.nextPageToken == "n2")
    }

    @Test("A failed History refresh keeps the loaded account history and reports the error")
    func failedHistoryRefreshKeepsList() async throws {
        let mock = MockInnerTubeAPI()
        mock.historyResult = VideoGroup(title: "History", videos: [makeVideo("acct_000001")], nextPageToken: "p2")
        let vm = BrowseViewModel(
            api: mock, initialSection: BrowseSection(type: .history),
            localHistory: LocalWatchHistoryStore(
                defaults: try #require(UserDefaults(suiteName: "pull-refresh-\(UUID().uuidString)"))))
        await vm.updateAuthToken("token")
        await waitForTasks(until: { vm.loadedAt != nil && !vm.isLoading })
        mock.errorToThrow = RefreshFailure()

        await vm.refresh()

        #expect(vm.error is RefreshFailure)
        #expect(vm.videoGroups.first?.videos.map(\.id) == ["acct_000001"])
        #expect(vm.videoGroups.first?.nextPageToken == "p2")
    }

    @Test("A playlist refresh keeps its videos until the first page replaces them")
    func playlistRefreshKeepsVideosUntilSwap() async {
        let mock = MockInnerTubeAPI()
        mock.playlistVideosResult = VideoGroup(
            title: "Playlist", videos: [makeVideo("old_0000001"), makeVideo("old_0000002")], nextPageToken: "p2")
        let vm = PlaylistViewModel(api: mock, queueLoader: NoQueueLoader())
        await vm.refresh(playlistId: "PL1")
        let held = HeldResponse<VideoGroup>()
        mock.playlistVideosHandler = { _ in await held.wait() }

        let refresh = Task { await vm.refresh(playlistId: "PL1") }
        await waitForTasks(until: { held.isWaiting })

        #expect(vm.videos.map(\.id) == ["old_0000001", "old_0000002"])
        held.release(VideoGroup(title: "Playlist", videos: [makeVideo("new_0000001")]))
        await refresh.value

        #expect(vm.videos.map(\.id) == ["new_0000001"])
        #expect(vm.videos.first?.playlistIndex == 0)
        #expect(mock.calls.last?.args == ["PL1", "nil"])
    }

    @Test("A failed playlist refresh leaves its videos")
    func failedPlaylistRefreshKeepsVideos() async {
        let mock = MockInnerTubeAPI()
        mock.playlistVideosResult = VideoGroup(title: "Playlist", videos: [makeVideo("old_0000001")])
        let vm = PlaylistViewModel(api: mock, queueLoader: NoQueueLoader())
        await vm.refresh(playlistId: "PL1")
        mock.errorToThrow = RefreshFailure()

        await vm.refresh(playlistId: "PL1")

        #expect(vm.error is RefreshFailure)
        #expect(vm.videos.map(\.id) == ["old_0000001"])
    }

    @Test("Try Again after a failed playlist refresh clears the error and loads again over the list")
    func playlistRetryAfterFailedRefresh() async {
        let mock = MockInnerTubeAPI()
        mock.playlistVideosResult = VideoGroup(title: "Playlist", videos: [makeVideo("old_0000001")])
        let vm = PlaylistViewModel(api: mock, queueLoader: NoQueueLoader())
        await vm.refresh(playlistId: "PL1")
        mock.errorToThrow = RefreshFailure()
        await vm.refresh(playlistId: "PL1")
        mock.errorToThrow = nil
        mock.playlistVideosResult = VideoGroup(title: "Playlist", videos: [makeVideo("new_0000001")])

        vm.retryAfterError(playlistId: "PL1")

        #expect(vm.error == nil)
        #expect(vm.videos.map(\.id) == ["old_0000001"])
        await waitForTasks(until: { vm.videos.map(\.id) == ["new_0000001"] })
    }

    @Test("A page cancelled by a refresh cannot reopen pagination or append stale videos when it returns late")
    func cancelledPageDoesNotReopenPagination() async {
        let mock = MockInnerTubeAPI()
        mock.playlistVideosResult = VideoGroup(
            title: "Playlist", videos: [makeVideo("old_0000001")], nextPageToken: "p2")
        let vm = PlaylistViewModel(api: mock, queueLoader: NoQueueLoader())
        await vm.refresh(playlistId: "PL1")
        let page = HeldResponse<VideoGroup>()
        let firstPage = HeldResponse<VideoGroup>()
        var pageReturned = false
        mock.playlistVideosHandler = { token in
            guard token == "p2" else { return await firstPage.wait() }
            let group = await page.wait()
            pageReturned = true
            return group
        }
        // Releases whatever is still held, so a failing expectation cannot leave a request waiting.
        defer {
            page.release(VideoGroup(title: "Playlist", videos: []))
            firstPage.release(VideoGroup(title: "Playlist", videos: []))
        }
        guard let lastKept = vm.videos.last else {
            Issue.record("The first page did not load")
            return
        }

        vm.loadMoreIfNeeded(lastVideo: lastKept)
        await waitForTasks(until: { page.isWaiting })
        let refresh = Task { await vm.refresh(playlistId: "PL1") }
        await waitForTasks(until: { firstPage.isWaiting })
        page.release(VideoGroup(title: "Playlist", videos: [makeVideo("stale_00001")], nextPageToken: "p3"))
        await waitForTasks(until: { pageReturned })
        for _ in 0..<20 { await Task.yield() }

        #expect(vm.isLoading)
        vm.loadMoreIfNeeded(lastVideo: lastKept)
        #expect(mock.calls.filter { $0.args == ["PL1", "p2"] }.count == 1)
        firstPage.release(VideoGroup(title: "Playlist", videos: [makeVideo("new_0000001")]))
        await refresh.value

        #expect(vm.videos.map(\.id) == ["new_0000001"])
        #expect(!vm.isLoading)
    }

    @Test("Opening another playlist does not show the previous one's videos")
    func anotherPlaylistStartsEmpty() async {
        let mock = MockInnerTubeAPI()
        mock.playlistVideosResult = VideoGroup(title: "Playlist", videos: [makeVideo("old_0000001")])
        let vm = PlaylistViewModel(api: mock, queueLoader: NoQueueLoader())
        await vm.refresh(playlistId: "PL1")
        let held = HeldResponse<VideoGroup>()
        mock.playlistVideosHandler = { _ in await held.wait() }

        let open = Task { await vm.refresh(playlistId: "PL2") }
        await waitForTasks(until: { held.isWaiting })

        #expect(vm.videos.isEmpty)
        held.release(VideoGroup(title: "Playlist", videos: []))
        await open.value
    }
}
