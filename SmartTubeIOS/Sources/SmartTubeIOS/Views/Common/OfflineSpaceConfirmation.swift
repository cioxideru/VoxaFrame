import SmartTubeIOSCore
import SwiftUI

/// A queue action held back because the device is nearly full or the estimate does not fit.
struct OfflineSpaceRequest: Identifiable {
    let id = UUID()
    let check: OfflineSpaceCheck
    let perform: () -> Void

    /// Runs `perform` at once when there is room; otherwise returns the request to confirm.
    @MainActor static func gate(
        _ tracks: [OfflineTrack], coordinator: OfflineCoordinator, perform: @escaping () -> Void
    ) -> Self? {
        let check = coordinator.spaceCheck(adding: tracks)
        guard check != .enough else {
            perform()
            return nil
        }
        return Self(check: check, perform: perform)
    }
}

extension View {
    /// Asks before queueing when `request` is set: Download Anyway runs it, Cancel drops it.
    func offlineSpaceConfirmation(_ request: Binding<OfflineSpaceRequest?>) -> some View {
        confirmationDialog(
            Text("Low on Storage", bundle: .module),
            isPresented: Binding(get: { request.wrappedValue != nil }, set: { if !$0 { request.wrappedValue = nil } }),
            titleVisibility: .visible, presenting: request.wrappedValue
        ) { pending in
            Button {
                request.wrappedValue = nil
                pending.perform()
            } label: {
                Text("Download Anyway", bundle: .module)
            }
            .accessibilityIdentifier(AccessibilityID.offlineSpaceConfirm)
            Button(role: .cancel) {
                request.wrappedValue = nil
            } label: {
                Text("Cancel", bundle: .module)
            }
        } message: { pending in
            Text(OfflinePresentation.spaceWarning(pending.check) ?? "")
        }
    }
}
