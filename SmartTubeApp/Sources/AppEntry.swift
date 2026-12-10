import SmartTubeIOS
import SmartTubeIOSCore
import SwiftUI
import os

#if os(iOS)
import CoreSpotlight
#endif

/// Unified entry point for iOS, iPadOS and macOS.
@main
struct AppEntry: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #endif

    // Declared without default values so that init() can build them from settingsStore.
    @State private var api: InnerTubeAPI
    /// Publishes token, SAPISID and sign-in session to `api` as one ordered pair (PLAN-0058).
    @State private var authSessionPublisher: AuthSessionPublisher
    @State private var authService: AuthService
    @State private var homeViewModel: HomeViewModel
    @State private var browseViewModel: BrowseViewModel
    @State private var settingsStore: SettingsStore
    #if os(iOS)
    @State private var playerStateStore: PlayerStateStore
    @State private var playerRouter: PlayerRouter
    #endif
    @State private var deepLinkLaunchArgConsumed = false
    @State private var pendingVideoArgConsumed = false
    @State private var channelDeepLinkConsumed = false
    @State private var queueInjectConsumed = false
    /// Shared download service for video cards. See SmartTubeIOS/RootView.swift.
    #if ENABLE_DOWNLOADS
    @State private var cardDownloadService: VideoDownloadService
    #endif
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @State private var watchLaterAlert: WatchLaterAlert?
    private struct WatchLaterAlert: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }
    #endif

    private static let appGroup = "group.com.void.smarttube"
    private static let pendingKey = "pendingVideoID"
    private static let pendingWatchLaterKey = "pendingWatchLaterVideoID"
    private static let pendingQueueKey = "pendingQueueVideoID"
    private static let pendingRSSFeedKey = "pendingRSSFeedURL"

    init() {
        let settingsStore = SettingsStore()
        let poTokenProvider: (any PoTokenProvider)? = {
            if let url = settingsStore.settings.poTokenServiceURL {
                return ServerPoTokenProvider(serviceURL: url)
            }
            return BotGuardClient()
        }()
        let api = InnerTubeAPI(authToken: nil, poTokenProvider: poTokenProvider)
        // The one network path monitor; the API, the preload cache and the shells subscribe to it.
        SystemNetworkPathMonitor.start()
        OfflineCoordinator.shared.configure(api: api, settings: settingsStore)
        let authService = AuthService()
        // One publisher for the whole app: views and the background alert check hand the session over through it.
        let authSessionPublisher = AuthSessionPublisher(api: api)
        #if !os(tvOS)
        // Before launch finishes, so a tap that launched the app is delivered.
        NotificationTapRouter.shared.install()
        NewUploadAlerts.shared.configure(api: api, settings: settingsStore) {
            // A background launch has no view to hand the token to the API: do it here.
            await authService.refreshIfNeeded()
            guard authService.isSignedIn, let token = authService.accessToken else { return nil }
            // Through the publisher: the API takes the token and SAPISID only as one versioned pair (PLAN-0058).
            await authSessionPublisher.publish(
                token: token, sapisid: authService.sapisid, sessionID: authService.sessionGeneration
            ).value
            return NewUploadAlerts.accountIdentity(gaiaId: authService.gaiaId, pageId: authService.activePageId)
        }
        #endif
        let homeViewModel = HomeViewModel(api: api)
        _homeViewModel = State(initialValue: homeViewModel)
        _api = State(initialValue: api)
        _authSessionPublisher = State(initialValue: authSessionPublisher)
        _authService = State(initialValue: authService)
        let browseViewModel = BrowseViewModel(api: api)
        _browseViewModel = State(initialValue: browseViewModel)
        _settingsStore = State(initialValue: settingsStore)
        #if os(iOS)
        let playerStateStore = PlayerStateStore(api: api)
        _playerStateStore = State(initialValue: playerStateStore)
        _playerRouter = State(initialValue: PlayerRouter(playerState: playerStateStore, settingsStore: settingsStore))
        #endif
        #if ENABLE_DOWNLOADS
        _cardDownloadService = State(initialValue: VideoDownloadService(api: api))
        #endif
        #if os(iOS)
        // Task #353: keep the Home Screen widget's snapshot in step with the Home page.
        HomeWidgetPublisher.attach(to: homeViewModel)
        // Player-control App Intents (play/pause, skip, next) act on these stores.
        PlayerRemote.attach(playerState: playerStateStore)
        #endif

        // --uitesting-force-stream-method=<method>: restricts exhaustiveRetry to a
        // single named stream-fetching client.  Written here (main thread, before any
        // concurrent work) so the nonisolated(unsafe) static is safe to read later.
        if let arg = ProcessInfo.processInfo.arguments
            .first(where: { $0.hasPrefix("--uitesting-force-stream-method=") })
        {
            let method = String(arg.dropFirst("--uitesting-force-stream-method=".count))
            if !method.isEmpty {
                StreamMethodProbeSupport.forcedStreamMethod = method
            }
        }
    }

    /// When launched with `--uitesting-shorts` the app skips the full navigation
    /// stack and presents ShortsPlayerView directly with three stub videos so
    /// XCUITest can exercise swipe-up / swipe-down navigation without a network
    /// call or sign-in state.
    private var isShortsUITesting: Bool {
        ProcessInfo.processInfo.arguments.contains("--uitesting-shorts")
    }

    /// When launched with `--uitesting-sign-out`, clears the in-memory auth session
    /// so UI tests can verify signed-out UI on a simulator with a real account stored
    /// in the keychain. Keychain credentials are preserved and will be used again on
    /// the next cold start — this only affects the current app launch.
    private func signOutIfNeeded() {
        guard ProcessInfo.processInfo.arguments.contains("--uitesting-sign-out") else { return }
        authService.clearSession()
    }

    /// Publishes the current token, SAPISID and sign-in session to the shared API as one pair (PLAN-0058). The API
    /// accepts no other token once this has run, so code that needs the token set before a request awaits this.
    @discardableResult
    private func publishAuthSession() -> Task<Void, Never> {
        authSessionPublisher.publish(
            token: authService.accessToken, sapisid: authService.sapisid, sessionID: authService.sessionGeneration)
    }

    /// Runs `update` after `publication` reaches the API, unless the account's token changed meanwhile: a delayed
    /// update from an earlier session must not hand its token to a view model.
    private func afterPublication(
        _ publication: Task<Void, Never>, of token: String?, _ update: @escaping @MainActor () async -> Void
    ) {
        Task {
            await publication.value
            guard authService.accessToken == token else { return }
            await update()
        }
    }

    var body: some Scene {
        #if os(macOS)
        WindowGroup {
            let root = RootView()
                .environment(authService)
                .environment(browseViewModel)
                .environment(homeViewModel)
                .task(id: authService.sessionState) {
                    // The API takes only the published token: publish first so Home loads with it.
                    let token = authService.accessToken
                    await publishAuthSession().value
                    guard !Task.isCancelled, authService.accessToken == token else { return }
                    await homeViewModel.updateAuthToken(
                        authService.accessToken, signedIn: authService.isSignedIn,
                        sessionID: authService.sessionGeneration)
                }
                .environment(settingsStore)
                .environment(\.innerTubeAPI, api)
                .onChange(of: authService.accessToken, initial: true) { _, newToken in
                    afterPublication(publishAuthSession(), of: newToken) {
                        await browseViewModel.updateAuthToken(
                            newToken, reloadOnSignIn: browseViewModel.currentSection.type != .home)
                    }
                }
                .onChange(of: authService.sapisid, initial: true) { _, _ in publishAuthSession() }
                // A Brand Account switch starts a new session without a new token.
                .onChange(of: authService.sessionGeneration) { _, _ in publishAuthSession() }
                .onChange(of: settingsStore.settings.enabledSections) { _, newSections in
                    browseViewModel.configureSections(newSections)
                }
                .onChange(of: settingsStore.settings.historyState, initial: true) { _, newState in
                    browseViewModel.updateHistoryEnabled(newState == .enabled)
                }
                .onChange(of: settingsStore.settings.perDeviceRecommendationsEnabled) { _, enabled in
                    Task {
                        if !enabled { await api.resetVisitorData() }
                        homeViewModel.refreshIfStale(threshold: 0)
                    }
                }
                .onOpenURL { url in handleOpenURL(url) }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active {
                        consumeQueueInjectFromLaunchArgs()
                        consumeDeepLinkFromLaunchArgs()
                        authService.handleForeground()
                        homeViewModel.refreshIfStale()
                        if browseViewModel.currentSection.type != .home { browseViewModel.refreshIfStale() }
                        OfflineCoordinator.shared.appBecameActive(settingsStore.settings)
                        NewUploadAlerts.shared.appBecameActive()
                    }
                }
                .task {
                    for await url in NotificationTapRouter.shared.taps() { handleOpenURL(url) }
                }
                .onAppear {
                    signOutIfNeeded()
                }
            withDownloads(root)
                // smarttube:// links open in the existing window instead of a new one.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        .defaultSize(width: 1280, height: 800)
        .commands { MacWindowCommands() }

        MacSettingsScene(authService: authService, browseViewModel: browseViewModel, settingsStore: settingsStore)
        #elseif os(tvOS)
        // tvOS: no Share Extension, no Settings scene, no App Group pending video.
        // The device-code + QR sign-in flow works natively on Apple TV.
        WindowGroup {
            let root = RootView()
                .environment(authService)
                .environment(browseViewModel)
                .environment(homeViewModel)
                .task(id: authService.sessionState) {
                    // The API takes only the published token: publish first so Home loads with it.
                    let token = authService.accessToken
                    await publishAuthSession().value
                    guard !Task.isCancelled, authService.accessToken == token else { return }
                    await homeViewModel.updateAuthToken(
                        authService.accessToken, signedIn: authService.isSignedIn,
                        sessionID: authService.sessionGeneration)
                }
                .environment(settingsStore)
                .environment(\.innerTubeAPI, api)
                .onChange(of: authService.accessToken, initial: true) { _, newToken in
                    afterPublication(publishAuthSession(), of: newToken) {
                        await browseViewModel.updateAuthToken(
                            newToken, reloadOnSignIn: browseViewModel.currentSection.type != .home)
                    }
                }
                .onChange(of: authService.sapisid, initial: true) { _, _ in publishAuthSession() }
                // A Brand Account switch starts a new session without a new token.
                .onChange(of: authService.sessionGeneration) { _, _ in publishAuthSession() }
                .onChange(of: settingsStore.settings.enabledSections) { _, newSections in
                    browseViewModel.configureSections(newSections)
                }
                .onChange(of: settingsStore.settings.historyState, initial: true) { _, newState in
                    browseViewModel.updateHistoryEnabled(newState == .enabled)
                }
                .onChange(of: settingsStore.settings.perDeviceRecommendationsEnabled) { _, enabled in
                    Task {
                        if !enabled { await api.resetVisitorData() }
                        homeViewModel.refreshIfStale(threshold: 0)
                    }
                }
            withDownloads(root)
        }
        #else
        WindowGroup {
            if isShortsUITesting {
                let shorts = Group {
                    #if DEBUG
                    if ShortsPlaybackUITestFixture.baseURL != nil {
                        ShortsPlaybackFixtureHost(videos: AppEntry.shortsForUITesting(), api: api)
                    } else {
                        ShortsPlayerView(videos: AppEntry.shortsForUITesting(), startIndex: 0, api: api)
                    }
                    #else
                    ShortsPlayerView(videos: AppEntry.shortsForUITesting(), startIndex: 0, api: api)
                    #endif
                }
                .environment(authService)
                .environment(settingsStore)
                .environment(\.innerTubeAPI, api)
                .environment(playerStateStore)
                withDownloads(shorts)
            } else {
                let root = RootView()
                    .environment(authService)
                    .environment(browseViewModel)
                    .environment(homeViewModel)
                    .task(id: authService.sessionState) {
                        // The API takes only the published token: publish first so Home loads with it.
                        let token = authService.accessToken
                        await publishAuthSession().value
                        guard !Task.isCancelled, authService.accessToken == token else { return }
                        await homeViewModel.updateAuthToken(
                            authService.accessToken, signedIn: authService.isSignedIn,
                            sessionID: authService.sessionGeneration)
                    }
                    .environment(settingsStore)
                    .environment(\.innerTubeAPI, api)
                    .onChange(of: authService.accessToken, initial: true) { _, newToken in
                        #if os(iOS)
                        playerStateStore.vm.updateAuthToken(newToken)
                        #endif
                        afterPublication(publishAuthSession(), of: newToken) {
                            await browseViewModel.updateAuthToken(
                                newToken, reloadOnSignIn: browseViewModel.currentSection.type != .home)
                        }
                    }
                    .onChange(of: authService.sapisid, initial: true) { _, newSapisid in
                        #if os(iOS)
                        playerStateStore.vm.updateSAPISID(newSapisid)
                        #endif
                        publishAuthSession()
                    }
                    // A Brand Account switch starts a new session without a new token.
                    .onChange(of: authService.sessionGeneration) { _, _ in publishAuthSession() }
                    .onChange(of: settingsStore.settings.enabledSections) { _, newSections in
                        browseViewModel.configureSections(newSections)
                    }
                    .onChange(of: settingsStore.settings.historyState, initial: true) { _, newState in
                        browseViewModel.updateHistoryEnabled(newState == .enabled)
                    }
                    .onChange(of: settingsStore.settings.perDeviceRecommendationsEnabled) { _, enabled in
                        Task {
                            if !enabled { await api.resetVisitorData() }
                            homeViewModel.refreshIfStale(threshold: 0)
                        }
                    }
                    .onOpenURL { url in handleOpenURL(url) }
                    .onChange(of: scenePhase, initial: true) { _, phase in
                        OfflineCoordinator.shared.setForeground(phase != .background)
                        if phase == .active {
                            consumePendingVideoID()
                            consumePendingVideoFromLaunchArgs()
                            consumeDeepLinkFromLaunchArgs()
                            consumeChannelDeepLinkFromLaunchArgs()
                            consumeQueueInjectFromLaunchArgs()
                            consumeBotGuardProbeFromLaunchArgs()
                            authService.handleForeground()
                            OfflineCoordinator.shared.appBecameActive(settingsStore.settings)
                            NewUploadAlerts.shared.appBecameActive()
                            homeViewModel.refreshIfStale()
                            if browseViewModel.currentSection.type != .home { browseViewModel.refreshIfStale() }
                            consumePendingRSSFeedURL()
                            #if os(iOS)
                            consumePendingWatchLaterID()
                            consumePendingQueueVideoID()
                            if playerStateStore.presentation == .miniPlayer {
                                playerStateStore.vm.handleForeground()
                            }
                            #endif
                        } else if phase == .background {
                            NewUploadAlerts.shared.appEnteredBackground()
                            #if os(iOS)
                            if playerStateStore.presentation == .miniPlayer {
                                playerStateStore.vm.handleBackground()
                            }
                            #endif
                        }
                    }
                    .task {
                        for await url in NotificationTapRouter.shared.taps() { handleOpenURL(url) }
                    }
                    .onAppear {
                        signOutIfNeeded()
                    }
                #if os(iOS)
                withDownloads(root)
                    .environment(playerStateStore)
                    .environment(playerRouter)
                    // Spotlight: tapping a video or channel result opens it.
                    .onContinueUserActivity(CSSearchableItemActionType) { activity in
                        guard let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                            let route = SpotlightIndexer.route(forIdentifier: id)
                        else { return }
                        handleOpenURL(route.url)
                    }
                    // Spotlight: recently watched videos (removed when history is off or cleared)
                    // and subscribed channels (removed on sign-out).
                    .onChange(of: LocalWatchHistoryStore.shared.entries.map(\.video.id), initial: true) { _, _ in
                        syncSpotlightHistory()
                    }
                    .onChange(of: settingsStore.settings.historyState) { _, _ in syncSpotlightHistory() }
                    .onChange(of: browseViewModel.subscribedChannels) { _, channels in
                        if !channels.isEmpty { SpotlightIndexer.shared.syncChannels(channels) }
                    }
                    .onChange(of: authService.isSignedIn) { _, signedIn in
                        if !signedIn { SpotlightIndexer.shared.syncChannels([]) }
                    }
                    .alert(
                        watchLaterAlert?.title ?? "",
                        isPresented: Binding(
                            get: { watchLaterAlert != nil },
                            set: { if !$0 { watchLaterAlert = nil } }
                        )
                    ) {
                        Button("OK") { watchLaterAlert = nil }
                    } message: {
                        Text(watchLaterAlert?.message ?? "")
                    }
                #else
                withDownloads(root)
                #endif
            }
        }
        #endif
    }

    /// Adds the download service to `view`'s environment in builds with downloads.
    @ViewBuilder
    private func withDownloads(_ view: some View) -> some View {
        #if ENABLE_DOWNLOADS
        view.environment(cardDownloadService)
        #else
        view
        #endif
    }

}

extension AppEntry {

    // MARK: - URL handling

    @MainActor
    private func handleOpenURL(_ url: URL) {
        // smarttube://video/ID and smarttube://watch?v=ID come from the Share Extension, the
        // widget and hand-built links (#84); the other routes from App Intents and Spotlight.
        // See SmartTubeRoute for the full list.
        guard let route = SmartTubeRoute(url: url) else { return }
        os.Logger(subsystem: "com.void.smarttube.app", category: "DeepLink")
            .notice("handleOpenURL \(url.absoluteString, privacy: .public)")
        switch route {
        case .video(let videoID):
            // Use video ID as placeholder title during UI testing so player.titleLabel
            // has non-empty text and is visible to XCTest in the AX tree from the moment
            // the player opens, before the API call returns the real title.
            let isUITesting = ProcessInfo.processInfo.arguments.contains("--uitesting")
            openVideo(Video(id: videoID, title: isUITesting ? videoID : "", channelTitle: ""))
        case .channel(let channelID):
            leaveFullScreenPlayer()
            NotificationCenter.default.post(
                name: Notification.Name("com.smarttube.openChannel"), object: nil,
                userInfo: ["channelId": channelID, "channelTitle": ""])
        case .search(let query):
            leaveFullScreenPlayer()
            NotificationCenter.default.post(name: .smartTubeOpenSearch, object: nil, userInfo: ["query": query])
        case .section(let type):
            leaveFullScreenPlayer()
            NotificationCenter.default.post(
                name: .smartTubeOpenSection, object: nil, userInfo: ["section": type.rawValue])
        case .playWatchLater:
            Task { @MainActor in
                // Needs a signed-in account; otherwise show the Watch Later section, which
                // explains that.
                guard let first = try? await api.fetchPlaylistVideos(playlistId: "WL").videos.first else {
                    handleOpenURL(SmartTubeRoute.section(.watchLater).url)
                    return
                }
                var video = first
                video.playlistId = "WL"
                video.playlistIndex = 0
                openVideo(video)
            }
        case .continueWatching:
            // The player resumes from the saved position (VideoStateStore).
            if let last = LocalWatchHistoryStore.shared.videos.first {
                openVideo(last)
            } else {
                handleOpenURL(SmartTubeRoute.section(.history).url)
            }
        }
    }

    @MainActor
    private func openVideo(_ video: Video) {
        #if os(iOS)
        // While a full-screen player is up, UIKit has removed the main SwiftUI view from the
        // window and its updates are paused, so MainTabView's onChange(of: deepLinkedVideo)
        // would not run until the player closed: a widget / Share Extension link opened
        // while watching did nothing. Route straight to the player instead.
        if playerStateStore.presentation == .fullScreen {
            playerRouter.open(video: video, api: api)
        } else {
            browseViewModel.deepLinkedVideo = video
        }
        #else
        browseViewModel.deepLinkedVideo = video
        #endif

        // Clear the App Group pending key so consumePendingVideoID() does not replay
        // this video on the next cold start. When the app is already active, scenePhase
        // never transitions to .active, so the onChange handler never fires —
        // handleOpenURL is the only thing that runs, and it must clean up the key itself.
        if let defaults = UserDefaults(suiteName: Self.appGroup) {
            defaults.removeObject(forKey: Self.pendingKey)
            defaults.synchronize()
        }
    }

    #if os(iOS)
    @MainActor
    private func syncSpotlightHistory() {
        let enabled = settingsStore.settings.historyState == .enabled
        SpotlightIndexer.shared.syncHistory(enabled ? LocalWatchHistoryStore.shared.videos : [])
    }
    #endif

    /// Search, section and channel routes navigate the tabs underneath the player, so a
    /// full-screen player shrinks to the mini player (playback continues).
    @MainActor
    private func leaveFullScreenPlayer() {
        #if os(iOS)
        if playerStateStore.presentation == .fullScreen { playerStateStore.minimize(reason: "external-navigation") }
        #endif
    }

    // MARK: - App Group pending video (from Share Extension)

    @MainActor
    private func consumePendingVideoID() {
        guard let defaults = UserDefaults(suiteName: Self.appGroup),
            let videoID = defaults.string(forKey: Self.pendingKey),
            !videoID.isEmpty
        else { return }

        defaults.removeObject(forKey: Self.pendingKey)
        defaults.synchronize()
        browseViewModel.deepLinkedVideo = Video(id: videoID, title: "", channelTitle: "")
    }

    // MARK: - App Group Watch Later queue (from Share Extension)

    #if os(iOS)
    @MainActor
    private func consumePendingWatchLaterID() {
        guard let defaults = UserDefaults(suiteName: Self.appGroup),
            let videoID = defaults.string(forKey: Self.pendingWatchLaterKey),
            !videoID.isEmpty
        else { return }

        defaults.removeObject(forKey: Self.pendingWatchLaterKey)
        defaults.synchronize()
        let token = authService.accessToken
        guard token != nil else {
            watchLaterAlert = WatchLaterAlert(
                title: "Sign In Required",
                message: "Please sign in to save videos to Watch Later."
            )
            return
        }
        Task {
            // On cold start the session may not have reached the API yet. Publish it here so the API call
            // always has credentials regardless of Task scheduling order.
            await publishAuthSession().value
            do {
                try await api.addToWatchLater(videoId: videoID)
                watchLaterAlert = WatchLaterAlert(
                    title: "Saved to Watch Later",
                    message: "The video was added to your Watch Later playlist."
                )
            } catch {
                watchLaterAlert = WatchLaterAlert(
                    title: "Could Not Save",
                    message: error.localizedDescription
                )
            }
        }
    }

    @MainActor
    private func consumePendingQueueVideoID() {
        guard let defaults = UserDefaults(suiteName: Self.appGroup),
            let videoID = defaults.string(forKey: Self.pendingQueueKey),
            !videoID.isEmpty
        else { return }

        defaults.removeObject(forKey: Self.pendingQueueKey)
        defaults.synchronize()
        Task {
            await CurrentQueueStore.shared.append(Video(id: videoID, title: "", channelTitle: ""))
        }
    }
    #endif

    // MARK: - App Group pending RSS feed (from Share Extension)

    @MainActor
    private func consumePendingRSSFeedURL() {
        guard let defaults = UserDefaults(suiteName: Self.appGroup),
            let urlString = defaults.string(forKey: Self.pendingRSSFeedKey),
            !urlString.isEmpty,
            let feedURL = URL(string: urlString)
        else { return }

        defaults.removeObject(forKey: Self.pendingRSSFeedKey)
        defaults.synchronize()
        Task {
            let title = RSSFeedInfo.channelId(from: feedURL).map { "Channel \($0)" } ?? "RSS Feed"
            let feed = RSSFeedInfo(title: title, feedURL: feedURL)
            await RSSFeedStore.shared.addFeed(feed)
        }
    }

    /// Handles `--uitesting-deeplink-video=<id>` launch argument.
    ///
    /// Simulates `OpenYouTubeVideoIntent.perform()` firing `smarttube://video/<id>`
    /// by re-opening the URL through `UIApplication.shared.open(_:)`. This goes through
    /// the registered `onOpenURL` handler, which fires after the view hierarchy is
    /// fully set up — avoiding the timing issue of setting `deepLinkedVideo` directly
    /// during the initial scene-phase `.active` callback.
    @MainActor
    private func consumeDeepLinkFromLaunchArgs() {
        guard !deepLinkLaunchArgConsumed else { return }
        let args = ProcessInfo.processInfo.arguments
        guard let arg = args.first(where: { $0.hasPrefix("--uitesting-deeplink-video=") }) else { return }
        let videoID = String(arg.dropFirst("--uitesting-deeplink-video=".count))
        guard !videoID.isEmpty, let deepLink = URL(string: "smarttube://video/\(videoID)") else { return }
        deepLinkLaunchArgConsumed = true
        #if os(iOS)
        Task { @MainActor in
            // If the user is signed in but the access token is still being refreshed
            // (expired on cold start), wait up to 5 s for the proactive refresh to
            // finish before opening the video URL. Without this wait, exhaustiveRetry
            // runs with hasAuthToken=false and falls back to muxed-only quality,
            // causing DASH quality-switch tests to fail even on an authenticated simulator.
            if authService.isSignedIn, authService.accessToken == nil {
                for _ in 0..<50 {
                    try? await Task.sleep(nanoseconds: 100_000_000)  // 100 ms
                    if authService.accessToken != nil { break }
                }
            }
            let isUITesting = ProcessInfo.processInfo.arguments.contains("--uitesting")
            if isUITesting {
                // On cold-start simulator launches, UIApplication.shared.open() can
                // race against the view hierarchy not yet being fully mounted, causing
                // the URL to be silently dropped.  Set deepLinkedVideo directly instead,
                // with a brief 0.5 s settling delay so landscapePlayerCover is registered.
                // Use the video ID as the placeholder title so player.titleLabel has
                // non-empty text immediately (empty Text is pruned from the AX tree).
                try? await Task.sleep(nanoseconds: 500_000_000)  // 0.5 s
                var placeholder = Video(id: videoID, title: videoID, channelTitle: "")
                #if DEBUG
                // `--uitesting-video-channel=<id>` gives the placeholder a channel, so channel entry points
                // work without waiting for the live player info.
                let channelPrefix = "--uitesting-video-channel="
                placeholder.channelId = args.first { $0.hasPrefix(channelPrefix) }
                    .map { String($0.dropFirst(channelPrefix.count)) }
                #endif
                browseViewModel.deepLinkedVideo = placeholder
            } else {
                await UIApplication.shared.open(deepLink)
            }
        }
        #endif
    }

    /// Handles `--uitesting-inject-queue-video-ids=<id1,id2,...>` launch argument.
    ///
    /// Populates `CurrentQueueStore` with the given video IDs in order so UI tests
    /// can exercise queue auto-advance and prefetch behaviour without navigating
    /// through the full Library UI. The first video is also opened via deeplink
    /// so the player starts automatically. Fires only once per launch.
    @MainActor
    private func consumeQueueInjectFromLaunchArgs() {
        guard !queueInjectConsumed else { return }
        let args = ProcessInfo.processInfo.arguments
        guard let arg = args.first(where: { $0.hasPrefix("--uitesting-inject-queue-video-ids=") }) else { return }
        let raw = String(arg.dropFirst("--uitesting-inject-queue-video-ids=".count))
        let ids = raw.split(separator: ",").map(String.init).filter { !$0.isEmpty }
        guard !ids.isEmpty else { return }
        queueInjectConsumed = true
        Task {
            // Use the video ID as a placeholder title so player.titleLabel is non-empty
            // from the moment each video starts loading. This allows UI tests to detect
            // video transitions via title changes (prevLabel != currentLabel) even before
            // the real title arrives from the /player API response.
            let videos = ids.map { Video(id: $0, title: $0, channelTitle: "") }
            await CurrentQueueStore.shared.replaceAll(with: videos)
            // Use videoAt(index: 0) so the Video carries the queue playlistId and
            // playlistIndex — required for the prefetch trigger in load(video:).
            if let firstQueued = await CurrentQueueStore.shared.videoAt(index: 0) {
                await MainActor.run {
                    browseViewModel.deepLinkedVideo = firstQueued
                }
            }
        }
    }

    /// Handles `--uitesting-pending-video=<id>` launch argument.
    ///
    /// Simulates the App Group path: `consumePendingVideoID()` reads `pendingVideoID`
    /// from `UserDefaults(suiteName: appGroup)` after the Share Extension writes it.
    /// In XCUITest the test process cannot write to a shared app group container, so
    /// this launch argument exercises the same `browseViewModel.deepLinkedVideo` code
    /// path without touching UserDefaults at all. Fires only once per launch.
    @MainActor
    private func consumePendingVideoFromLaunchArgs() {
        guard !pendingVideoArgConsumed else { return }
        let args = ProcessInfo.processInfo.arguments
        guard let arg = args.first(where: { $0.hasPrefix("--uitesting-pending-video=") }) else { return }
        let videoID = String(arg.dropFirst("--uitesting-pending-video=".count))
        guard !videoID.isEmpty else { return }
        pendingVideoArgConsumed = true
        browseViewModel.deepLinkedVideo = Video(id: videoID, title: "", channelTitle: "")
    }

    /// Handles `--uitesting-deeplink-channel=<channelId>` launch argument.
    ///
    /// Posts `.openChannel` via NotificationCenter so the shell pushes `ChannelView` on the
    /// selected tab (MainTabView, MainSidebarView, MainTVTabView) directly,
    /// bypassing the need to navigate through the player or search results.
    /// Fires only once per launch so repeated `.active` transitions are no-ops.
    @MainActor
    private func consumeChannelDeepLinkFromLaunchArgs() {
        guard !channelDeepLinkConsumed else { return }
        let args = ProcessInfo.processInfo.arguments
        guard let arg = args.first(where: { $0.hasPrefix("--uitesting-deeplink-channel=") }) else { return }
        let channelID = String(arg.dropFirst("--uitesting-deeplink-channel=".count))
        guard !channelID.isEmpty else { return }
        channelDeepLinkConsumed = true
        // Wrap in a Task to yield one run-loop tick so the shell's
        // onReceive(.openChannel) handler is registered before the notification fires.
        Task { @MainActor in
            NotificationCenter.default.post(
                name: Notification.Name("com.smarttube.openChannel"),
                object: nil,
                userInfo: ["channelId": channelID, "channelTitle": ""]
            )
        }
    }

    /// Handles `--uitesting-botguard-probe=<videoId>` launch argument.
    ///
    /// Runs the full BotGuardClient pipeline (Phases 1-5) for the given videoId in a
    /// background task and logs the result. Intended for testing the WAA Create
    /// descramble fix (Option A) without wiring BotGuardClient into the production
    /// playback path.
    ///
    /// Log signatures to look for (AGENT-POST-RUN-CHECK):
    ///   Phase 1 ✅  "[BotGuard] challenge ok, globalName='...' jsLen=..."
    ///   Full ✅     "[BotGuardProbe] ✅ PIPELINE COMPLETE tokenLen=... videoId=..."
    ///   Full ❌     "[BotGuardProbe] ❌ PIPELINE FAILED error=... videoId=..."
    @MainActor
    private func consumeBotGuardProbeFromLaunchArgs() {
        let args = ProcessInfo.processInfo.arguments
        guard let arg = args.first(where: { $0.hasPrefix("--uitesting-botguard-probe=") }) else { return }
        let videoID = String(arg.dropFirst("--uitesting-botguard-probe=".count))
        guard !videoID.isEmpty else { return }
        // Use fully-qualified os.Logger to avoid type ambiguity with SmartTubeIOS imports.
        let probeLog = os.Logger(subsystem: "com.void.smarttube.app", category: "BotGuardProbe")
        probeLog.notice("[BotGuardProbe] 🔵 starting probe for videoId=\(videoID)")
        Task {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            let resultURL = docs?.appendingPathComponent("bg_probe_result.txt")
            // Write "started" immediately so we know the task launched.
            try? "STARTED\nvideoId=\(videoID)\n".write(to: resultURL!, atomically: true, encoding: .utf8)
            let client = BotGuardClient()
            do {
                let token = try await client.token(for: videoID)
                let hasMinter = client.lastRunHasMinter
                let itLen = client.lastRunIntegrityTokenLen
                probeLog.notice(
                    "[BotGuardProbe] ✅ PIPELINE COMPLETE tokenLen=\(token.count) hasMinter=\(hasMinter) integrityTokenLen=\(itLen) videoId=\(videoID)"
                )
                if let url = resultURL {
                    let result =
                        "SUCCESS\ntokenLen=\(token.count)\nhasMinter=\(hasMinter)\nintegrityTokenLen=\(itLen)\nvideoId=\(videoID)\n"
                    try? result.write(to: url, atomically: true, encoding: .utf8)
                }
            } catch {
                probeLog.notice(
                    "[BotGuardProbe] ❌ PIPELINE FAILED error=\(String(describing: error)) videoId=\(videoID)")
                if let url = resultURL {
                    let result = "FAILED\nerror=\(error)\nvideoId=\(videoID)\n"
                    try? result.write(to: url, atomically: true, encoding: .utf8)
                }
            }
        }
    }

}
