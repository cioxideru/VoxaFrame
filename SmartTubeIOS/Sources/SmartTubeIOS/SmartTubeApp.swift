import SmartTubeIOSCore
import SwiftUI

/// App entry point – supports iOS 18+, iPadOS 18+, macOS 15+.
struct SmartTubeApp: App {
    @State private var api: InnerTubeAPI
    @State private var authService: AuthService
    @State private var homeViewModel: HomeViewModel
    @State private var browseViewModel: BrowseViewModel
    @State private var settingsStore: SettingsStore
    /// Grows with every token or SAPISID change, so the API applies only the newest pair (PLAN-0058).
    @State private var authSessionRevision = 0
    /// Shared download service used by video cards. Lives at the app scope so
    /// the download task is not orphaned when a card view leaves the hierarchy
    /// (e.g. after a context menu dismiss). PlayerView creates its own isolated
    /// service instance and is unaffected.
    #if ENABLE_DOWNLOADS
    @State private var cardDownloadService: VideoDownloadService
    #endif
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let api = InnerTubeAPI()
        let homeViewModel = HomeViewModel(api: api)
        _homeViewModel = State(initialValue: homeViewModel)
        #if os(iOS)
        HomeWidgetPublisher.attach(to: homeViewModel)
        #endif
        _api = State(initialValue: api)
        _authService = State(initialValue: AuthService())
        _browseViewModel = State(initialValue: BrowseViewModel(api: api))
        let settingsStore = SettingsStore()
        _settingsStore = State(initialValue: settingsStore)
        #if ENABLE_DOWNLOADS
        _cardDownloadService = State(initialValue: VideoDownloadService(api: api))
        #endif

        #if os(iOS)
        // #107: UIKit reads UIDesignRequiresCompatibility once at process launch to
        // decide whether to render iOS 26's Liquid Glass tab bar or the pre-26 style —
        // there's no live/runtime API to flip it, so this can only take effect on the
        // *next* launch after the user toggles it in Settings.
        UserDefaults.standard.set(
            settingsStore.settings.disableLiquidGlass, forKey: "UIDesignRequiresCompatibility")
        #endif
    }

    /// Publishes the current token and SAPISID as one pair: separate hops could land out of order and leave a
    /// signed-in token without its web session, or a SAPISID after sign-out.
    private func publishAuthSession() {
        authSessionRevision += 1
        let revision = authSessionRevision
        let token = authService.accessToken
        let sapisid = authService.sapisid
        Task { await api.setSession(token: token, sapisid: sapisid, revision: revision) }
    }

    var body: some Scene {
        WindowGroup {
            let root = RootView()
                .environment(authService)
                .environment(browseViewModel)
                .environment(homeViewModel)
                .task(id: authService.sessionState) {
                    await homeViewModel.updateAuthToken(
                        authService.accessToken, signedIn: authService.isSignedIn,
                        sessionID: authService.sessionGeneration)
                }
                .environment(settingsStore)
                .environment(\.innerTubeAPI, api)
                .onChange(of: authService.accessToken, initial: true) { _, newToken in
                    publishAuthSession()
                    Task {
                        await browseViewModel.updateAuthToken(
                            newToken, reloadOnSignIn: browseViewModel.currentSection.type != .home)
                    }
                }
                // Channel pages sign their WEB requests with the SAPISID, so it is published with the token.
                .onChange(of: authService.sapisid) { _, _ in publishAuthSession() }
                .onChange(of: settingsStore.settings.enabledSections) { _, newSections in
                    browseViewModel.configureSections(newSections)
                }
                .task {
                    // Sync enablement state on launch, then start the iCloud KV listener.
                    iCloudSyncManager.shared.syncEnabled = settingsStore.settings.iCloudSyncEnabled
                    await iCloudSyncManager.shared.start()
                }
            #if ENABLE_DOWNLOADS
            root.environment(cardDownloadService).environment(DownloadStore.shared)
            #else
            root
            #endif
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            OfflineCoordinator.shared.setForeground(phase != .background)
            if phase == .active {
                Task {
                    await authService.refreshIfNeeded()
                    authService.handleForeground()
                }
            }
        }
        #if os(macOS)
        .defaultSize(width: 1280, height: 800)
        #endif
    }
}
