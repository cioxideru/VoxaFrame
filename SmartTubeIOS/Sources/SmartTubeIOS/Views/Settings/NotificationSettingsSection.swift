import SmartTubeIOSCore
import SwiftUI

extension SettingsView {
    /// Settings › Notifications. Not offered on tvOS (no notifications there).
    @ViewBuilder
    var notificationsSection: some View {
        #if os(tvOS)
        EmptyView()
        #else
        NewUploadNotificationsSection()
        #endif
    }
}

#if !os(tvOS)
/// The "New uploads" toggle. Turning it on asks for notification permission first; when the
/// permission is refused the toggle stays off and the footer says where to allow it.
private struct NewUploadNotificationsSection: View {
    @Environment(SettingsStore.self) private var store
    @State private var isRequesting = false
    @State private var permissionDenied = false

    var body: some View {
        Section {
            Toggle(isOn: binding) {
                Text("New uploads", bundle: .module)
            }
            .disabled(isRequesting)
            .accessibilityIdentifier(AccessibilityID.settingsNewUploadsToggle)
        } header: {
            Text("Notifications", bundle: .module)
                .accessibilityIdentifier(AccessibilityID.settingsNotificationsSection)
        } footer: {
            VStack(alignment: .leading, spacing: VFSpace.s8) {
                Text(
                    "Get a notification when a followed channel, a YouTube RSS feed or, when signed in, one of your subscriptions posts a video. Shorts are skipped. Live streams and premieres are skipped only for your subscriptions: channel feeds don't mark them.",
                    bundle: .module)
                if permissionDenied {
                    Text("Notifications are turned off for VoxaFrame. Allow them in System Settings.", bundle: .module)
                        .accessibilityIdentifier(AccessibilityID.settingsNotificationsDenied)
                }
            }
        }
    }

    private var binding: Binding<Bool> {
        Binding(
            get: { store.settings.newUploadNotificationsEnabled },
            set: { enabled in
                guard enabled else {
                    store.settings.newUploadNotificationsEnabled = false
                    Task { await NewUploadAlerts.shared.enabledChanged(false) }
                    return
                }
                isRequesting = true
                Task {
                    let granted = await NewUploadAlerts.shared.requestPermission()
                    isRequesting = false
                    permissionDenied = !granted
                    guard granted else { return }
                    store.settings.newUploadNotificationsEnabled = true
                    await NewUploadAlerts.shared.enabledChanged(true)
                }
            })
    }
}
#endif
