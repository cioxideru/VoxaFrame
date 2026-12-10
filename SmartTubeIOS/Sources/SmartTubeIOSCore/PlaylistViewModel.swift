import Foundation
import Observation
import os

private let playlistLog = ViewModelLogger(category: "Playlist")

// MARK: - QueuedPlaylistLoader
//
// Seam that decouples PlaylistViewModel from CurrentQueueStore's concrete type.
// The default adapter (`CurrentQueuePlaylistLoader`) delegates to the store;
// tests inject a mock that returns controlled video arrays.

public protocol QueuedPlaylistLoader: Sendable {
    /// Returns the current play-queue videos tagged with playlist metadata,
    /// or `nil` if the given playlist ID is not the play queue.
    func loadQueuedVideos(for playlistId: String) async -> [Video]?
}

public struct CurrentQueuePlaylistLoader: QueuedPlaylistLoader {
    private let store: CurrentQueueStore

    public init() { store = .shared }
    /// Tests pass an isolated store.
    init(store: CurrentQueueStore) { self.store = store }

    public func loadQueuedVideos(for playlistId: String) async -> [Video]? {
        guard playlistId == CurrentQueueStore.playlistID else { return nil }
        let videos = await store.videos
        return videos.enumerated().map { index, v in
            var copy = v
            copy.playlistId = CurrentQueueStore.playlistID
            copy.playlistIndex = index
            return copy
        }
    }

    /// Plays `video` from the queue screen: the stored queue becomes the `visible` list, so videos hidden there
    /// (Hide Shorts, Not Interested) drop out and Next never reaches them, and `video` comes back tagged with its
    /// position in that list.
    public func play(_ video: Video, from visible: [Video]) async -> Video {
        await store.replaceAll(with: visible)
        let position = visible.firstIndex { $0.id == video.id && $0.playlistIndex == video.playlistIndex } ?? 0
        return await store.videoAt(index: position) ?? video
    }

    /// How many videos are stored, hidden ones included.
    public func storedCount() async -> Int {
        await store.videos.count
    }
}

// MARK: - PlaylistViewModel
//
// Fetches and paginates the videos inside a single playlist.
// Mirrors the Android `PlaylistPresenter`.

@MainActor
@Observable
public final class PlaylistViewModel {
    public private(set) var videos: [Video] = []
    public private(set) var isLoading = false
    public var error: Error?

    private var playlistId: String = ""
    private var nextPageToken: String?
    private var fetchTask: Task<Void, Never>?
    /// Numbers each load or page request; only the newest one may change the videos or clear `isLoading`, so a
    /// cancelled page that finishes late cannot reopen pagination during a refresh.
    private var requestGeneration = 0
    /// The generation still in flight (scheduled or fetching); nil when idle. Blocks pagination synchronously.
    private var activeGeneration: Int?
    private let api: any InnerTubeAPIProtocol
    private let queueLoader: any QueuedPlaylistLoader
    private var hideObserverTasks: [Task<Void, Never>] = []

    public init(
        api: any InnerTubeAPIProtocol = InnerTubeAPI(),
        queueLoader: any QueuedPlaylistLoader = CurrentQueuePlaylistLoader()
    ) {
        self.api = api
        self.queueLoader = queueLoader
        observeFeedHideNotifications()
    }

    public func load(playlistId: String, refresh: Bool = false) {
        // ── Queue short-circuit ────────────────────────────────────────────────
        // Delegates to `queueLoader` so this ViewModel is not coupled to
        // CurrentQueueStore's concrete type or magic playlist ID.
        fetchTask?.cancel()
        let generation = beginRequest()
        fetchTask = Task {
            defer { endRequest(generation) }
            if let queuedVideos = await self.queueLoader.loadQueuedVideos(for: playlistId) {
                self.videos = queuedVideos
                return
            }
            // ── Existing API path ──────────────────────────────────────────────────
            // If the same playlist is already loaded and no refresh was requested,
            // do nothing — this preserves scroll position when navigating back.
            if !refresh && self.playlistId == playlistId && !self.videos.isEmpty {
                return
            }
            // A refresh of the playlist on screen keeps its videos until the first page replaces them in one swap
            // (a failed refresh leaves them); another playlist starts empty.
            let keepsList = refresh && self.playlistId == playlistId && !self.videos.isEmpty
            if !keepsList && (refresh || self.playlistId != playlistId) {
                self.playlistId = playlistId
                self.videos = []
                self.nextPageToken = nil
            }
            await self.fetch(replacingList: keepsList, generation: generation)
        }
    }

    /// Reloads and returns when the videos are in, e.g. for `.task` and `.refreshable`.
    /// The videos on screen stay until the new ones replace them.
    public func refresh(playlistId: String) async {
        load(playlistId: playlistId, refresh: true)
        await fetchTask?.value
    }

    /// Waits for the load or page request in flight; lets tests await `load` instead of a wall clock.
    internal func awaitCurrentLoad() async {
        await fetchTask?.value
    }

    /// Loads every remaining page, at most `maxPages` more, e.g. before downloading the whole playlist.
    /// Returns false when a page failed (`error` says why), the caller was cancelled or another playlist was loaded.
    /// Each page is a numbered request like a scroll page, and a request already in flight finishes first.
    public func loadAllPages(playlistId: String, maxPages: Int = 200) async -> Bool {
        error = nil
        if self.playlistId != playlistId || videos.isEmpty { load(playlistId: playlistId) }
        await fetchTask?.value
        var pages = 0
        while error == nil, self.playlistId == playlistId, nextPageToken != nil, pages < maxPages, !Task.isCancelled {
            if activeGeneration != nil {
                await fetchTask?.value
                continue
            }
            let generation = beginRequest()
            fetchTask = Task {
                defer { endRequest(generation) }
                await fetch(replacingList: false, generation: generation)
            }
            await fetchTask?.value
            pages += 1
        }
        return error == nil && self.playlistId == playlistId && !Task.isCancelled
    }

    /// Try Again after an error: clears it and reloads through the refresh path, which keeps the videos on screen
    /// (a plain `load` returns early while the list is not empty).
    public func retryAfterError(playlistId: String) {
        error = nil
        load(playlistId: playlistId, refresh: true)
    }

    public func loadMoreIfNeeded(lastVideo: Video) {
        guard let last = videos.last, last.id == lastVideo.id,
            nextPageToken != nil, !isLoading, activeGeneration == nil
        else { return }
        let generation = beginRequest()
        fetchTask = Task {
            defer { endRequest(generation) }
            await fetch(replacingList: false, generation: generation)
        }
    }

    private func beginRequest() -> Int {
        requestGeneration += 1
        activeGeneration = requestGeneration
        return requestGeneration
    }

    private func endRequest(_ generation: Int) {
        guard activeGeneration == generation else { return }
        activeGeneration = nil
        isLoading = false
    }

    private func isCurrent(_ generation: Int) -> Bool {
        !Task.isCancelled && requestGeneration == generation
    }

    /// `replacingList`: loads the first page and swaps it in for the current videos instead of appending.
    private func fetch(replacingList: Bool, generation: Int) async {
        guard isCurrent(generation) else { return }
        isLoading = true
        let token = replacingList ? nil : nextPageToken
        playlistLog.notice("fetchPlaylistVideos id=\(self.playlistId) page=\(token ?? "first")")
        do {
            let group = try await retryWithBackoff(label: "PlaylistVM") {
                try await api.fetchPlaylistVideos(playlistId: self.playlistId, continuationToken: token)
            }
            if isCurrent(generation) {
                // Tag each video with the playlistId and its position so the player
                // can navigate next/prev in the correct order. The offset accounts for
                // previously-loaded pages so indices are monotonically increasing.
                let offset = replacingList ? 0 : videos.count
                let tagged = group.videos.enumerated().map { (idx, v) -> Video in
                    var copy = v
                    copy.playlistId = playlistId
                    copy.playlistIndex = offset + idx
                    return copy
                }
                if replacingList {
                    videos = tagged
                } else {
                    videos.append(contentsOf: tagged)
                }
                nextPageToken = group.nextPageToken
                if offset == 0, playlistId == WatchLaterAutoDownload.playlistID {
                    NotificationCenter.default.post(name: .watchLaterDidLoad, object: nil)
                }
                playlistLog.notice("fetchPlaylistVideos → \(tagged.count) videos (total \(self.videos.count))")
            }
        } catch {
            if isCurrent(generation) {
                playlistLog.error("fetchPlaylistVideos error: \(ViewModelLogger.errorSummary(error))")
                self.error = error
            }
        }
    }

    // MARK: - Feed hide handling

    private func observeFeedHideNotifications() {
        hideObserverTasks.append(
            Task { [weak self] in
                for await note in NotificationCenter.default.notifications(named: .hideVideoFromFeed) {
                    guard let self, let videoId = note.userInfo?["videoId"] as? String else { continue }
                    self.videos.removeAll { $0.id == videoId }
                }
            })
        hideObserverTasks.append(
            Task { [weak self] in
                // #157: a video removed from Watch Later leaves the open Watch Later playlist.
                for await note in NotificationCenter.default.notifications(named: .watchLaterDidChange) {
                    guard let self, self.playlistId == "WL", note.userInfo?["added"] as? Bool == false,
                        let videoId = note.userInfo?["videoId"] as? String
                    else { continue }
                    self.videos.removeAll { $0.id == videoId }
                }
            })
        hideObserverTasks.append(
            Task { [weak self] in
                for await note in NotificationCenter.default.notifications(named: .hideChannelFromFeed) {
                    guard let self, let channelId = note.userInfo?["channelId"] as? String else { continue }
                    self.videos.removeAll { $0.channelId == channelId }
                }
            })
    }
}
