import SmartTubeIOS
import SmartTubeIOSCore
import SwiftUI

/// tvOS entry point for SmartTube.
/// The device-code + QR sign-in flow is natively designed for Apple TV —
/// the user reads a code on screen and activates on their phone at yt.be/activate.
@main
struct SmartTubeTVApp: App {
    // Declared without default values so that init() can build them from settingsStore.
    @State private var api: InnerTubeAPI
    @State private var authService: AuthService
    @State private var homeViewModel: HomeViewModel
    @State private var browseViewModel: BrowseViewModel
    @State private var settingsStore: SettingsStore
    @Environment(\.scenePhase) private var scenePhase
    /// Shared download service — required by RootView and VideoCardView even on
    /// tvOS (where downloads are disabled in UI). Must be present in the environment
    /// or SwiftUI throws a fatal "No Observable object of type VideoDownloadService"
    /// error at launch.
    #if ENABLE_DOWNLOADS
    @State private var cardDownloadService: VideoDownloadService
    #endif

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
        let homeViewModel = HomeViewModel(api: api)
        _homeViewModel = State(initialValue: homeViewModel)
        _api = State(initialValue: api)
        _authService = State(initialValue: AuthService())
        _browseViewModel = State(initialValue: BrowseViewModel(api: api))
        _settingsStore = State(initialValue: settingsStore)
        #if ENABLE_DOWNLOADS
        _cardDownloadService = State(initialValue: VideoDownloadService(api: api))
        #endif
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
                    Task {
                        await api.setAuthToken(newToken)
                        await browseViewModel.updateAuthToken(
                            newToken, reloadOnSignIn: browseViewModel.currentSection.type != .home)
                    }
                }
                .onChange(of: authService.sapisid, initial: true) { _, newSapisid in
                    Task { await api.setSAPISID(newSapisid) }
                }
                .onChange(of: settingsStore.settings.enabledSections) { _, newSections in
                    browseViewModel.configureSections(newSections)
                }
                .onChange(of: settingsStore.settings.historyState, initial: true) { _, newState in
                    browseViewModel.updateHistoryEnabled(newState == .enabled)
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active {
                        OfflineCoordinator.shared.appBecameActive(settingsStore.settings)
                    }
                }
            #if ENABLE_DOWNLOADS
            root.environment(cardDownloadService)
            #else
            root
            #endif
        }
    }
}
