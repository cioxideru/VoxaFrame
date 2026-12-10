import SmartTubeIOSCore
import SwiftUI

#if os(iOS)
private let bannerTarget = VFTarget.touch
#elseif os(macOS)
private let bannerTarget = VFTarget.pointer
#else
private let bannerTarget = VFTarget.tv
#endif

/// Decides when the shell should show Offline: once at launch when the first network path is down, and as a
/// dismissible banner when the network drops later. The banner leaves when the network returns.
@MainActor @Observable
final class OfflineFallback {
    private(set) var isOffline = false
    private(set) var showsBanner = false
    @ObservationIgnored private var hasDecidedLaunch = false

    /// Feeds one path. Returns true only for the first path when it is down: the shell then opens Offline itself,
    /// so no banner is shown for that outage.
    func receive(_ path: ConnectivityPath) -> Bool {
        let offline = !path.isSatisfied
        defer { isOffline = offline }
        guard hasDecidedLaunch else {
            hasDecidedLaunch = true
            return offline
        }
        if offline, !isOffline { showsBanner = true }
        if !offline { showsBanner = false }
        return false
    }

    /// Hides the banner until the next outage.
    func dismissBanner() { showsBanner = false }
}

extension View {
    /// Opens Offline when the app starts without a network and offers it in a banner when the network drops.
    /// - Parameters:
    ///   - isShowingOffline: the Offline section is on screen, so the banner has nothing to offer.
    ///   - openOffline: selects the Offline section in this shell.
    func offlineFallback(
        isShowingOffline: Bool, connectivity: any ConnectivityMonitoring = NetworkConnectivity.shared,
        openOffline: @escaping () -> Void
    ) -> some View {
        modifier(
            OfflineFallbackModifier(
                isShowingOffline: isShowingOffline, connectivity: connectivity, openOffline: openOffline))
    }
}

private struct OfflineFallbackModifier: ViewModifier {
    let isShowingOffline: Bool
    let connectivity: any ConnectivityMonitoring
    let openOffline: () -> Void
    @State private var fallback = OfflineFallback()

    func body(content: Content) -> some View {
        let showsBanner = fallback.showsBanner && !isShowingOffline
        content
            .overlay(alignment: .top) {
                if showsBanner {
                    OfflineNetworkBanner {
                        fallback.dismissBanner()
                        openOffline()
                    } dismiss: {
                        fallback.dismissBanner()
                    }
                    .padding(.top, VFSpace.s8)
                    .padding(.horizontal, VFSpace.s16)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .vfAnimation(value: showsBanner)
            .task {
                // `receive` records every path; only the launch decision passes the filter.
                for await path in connectivity.paths() where fallback.receive(path) {
                    openOffline()
                }
            }
    }
}

/// "No connection · Open Offline · ×", over the top of the shell.
private struct OfflineNetworkBanner: View {
    let open: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: VFSpace.s12) {
            Label {
                Text("No connection", bundle: .module)
            } icon: {
                Image(systemName: AppSymbol.noNetwork)
            }
            .font(.subheadline.weight(.semibold))
            Button(action: open) {
                Text("Open Offline", bundle: .module)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier(AccessibilityID.offlineNetworkBannerOpen)
            Button(action: dismiss) {
                Label {
                    Text("Dismiss", bundle: .module)
                } icon: {
                    Image(systemName: AppSymbol.xmark)
                }
                .labelStyle(.iconOnly)
                .frame(minWidth: bannerTarget, minHeight: bannerTarget)
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier(AccessibilityID.offlineNetworkBannerDismiss)
        }
        .padding(.leading, VFSpace.s16)
        .padding(.trailing, VFSpace.s4)
        .padding(.vertical, VFSpace.s4)
        .vfGlass(in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AccessibilityID.offlineNetworkBanner)
    }
}
