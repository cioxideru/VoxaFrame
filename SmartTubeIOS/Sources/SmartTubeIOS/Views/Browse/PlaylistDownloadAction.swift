import SmartTubeIOSCore
import SwiftUI

/// Texts of the Download Playlist confirmation.
enum PlaylistDownloadPresentation {
    /// "Queues 12 videos, about 1.4 GB." followed by what is left out and the space warning, one per line.
    static func message(plan: OfflineBatchPlan, check: OfflineSpaceCheck) -> String {
        var lines: [String] = []
        let count = plan.items.count
        if plan.estimatedBytes > 0 {
            let size = OfflinePresentation.bytesText(plan.estimatedBytes)
            lines.append(String(localized: "Queues \(count) videos, about \(size).", bundle: .module))
        } else {
            lines.append(String(localized: "Queues \(count) videos.", bundle: .module))
        }
        if plan.unestimatedCount > 0 {
            lines.append(
                String(localized: "The size of \(plan.unestimatedCount) videos is not known yet.", bundle: .module))
        }
        if let skipped = skippedText(plan) { lines.append(skipped) }
        if let warning = OfflinePresentation.spaceWarning(check) { lines.append(warning) }
        return lines.joined(separator: "\n")
    }

    /// Nil when nothing is left out.
    static func skippedText(_ plan: OfflineBatchPlan) -> String? {
        var parts: [String] = []
        let saved = plan.count(.saved)
        let unavailable = plan.count(.unavailable)
        let live = plan.count(.live)
        if saved > 0 { parts.append(String(localized: "\(saved) already saved", bundle: .module)) }
        if unavailable > 0 { parts.append(String(localized: "\(unavailable) unavailable", bundle: .module)) }
        if live > 0 { parts.append(String(localized: "\(live) live or upcoming", bundle: .module)) }
        guard !parts.isEmpty else { return nil }
        return String(localized: "Skips \(parts.joined(separator: ", ")).", bundle: .module)
    }
}

/// Toolbar action that loads every page of a playlist and, after confirmation, queues its videos for offline
/// viewing with the default download selection, grouped under the playlist in the Offline library.
private struct PlaylistDownloadAction: ViewModifier {
    let playlist: OfflinePlaylist
    let model: PlaylistViewModel
    /// The videos the screen shows once every page is in (Hide Shorts applied).
    let visibleVideos: () -> [Video]
    @Environment(SettingsStore.self) private var store
    @State private var loading = false
    @State private var pending: (plan: OfflineBatchPlan, check: OfflineSpaceCheck)?
    @State private var nothingToDo: OfflineBatchPlan?
    @State private var toast: String?
    @State private var task: Task<Void, Never>?

    private var coordinator: OfflineCoordinator { OfflineCoordinator.shared }
    private var isLocked: Bool {
        OfflinePresentation.isLocked(
            storageError: coordinator.error, persistenceBlocked: coordinator.persistenceBlocked,
            pendingRemovals: coordinator.snapshot.pendingRemovals)
    }

    func body(content: Content) -> some View {
        content
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: prepare) {
                        Label {
                            Text("Download Playlist", bundle: .module)
                        } icon: {
                            if loading {
                                ProgressView().accessibilityIdentifier(AccessibilityID.playlistDownloadProgress)
                            } else {
                                Image(systemName: AppSymbol.download)
                            }
                        }
                    }
                    .disabled(loading || isLocked)
                    .accessibilityIdentifier(AccessibilityID.playlistDownload)
                }
            }
            .confirmationDialog(
                Text("Download Playlist?", bundle: .module),
                isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                titleVisibility: .visible, presenting: pending
            ) { pending in
                Button {
                    queue(pending.plan)
                } label: {
                    if pending.check == .enough {
                        Text("Download \(pending.plan.items.count) Videos", bundle: .module)
                    } else {
                        Text("Download Anyway", bundle: .module)
                    }
                }
                .accessibilityIdentifier(AccessibilityID.playlistDownloadConfirm)
                Button(role: .cancel) {
                } label: {
                    Text("Cancel", bundle: .module)
                }
            } message: { pending in
                Text(PlaylistDownloadPresentation.message(plan: pending.plan, check: pending.check))
            }
            .alert(
                Text("Nothing to Download", bundle: .module),
                isPresented: Binding(get: { nothingToDo != nil }, set: { if !$0 { nothingToDo = nil } }),
                presenting: nothingToDo
            ) { _ in
                Button(role: .cancel) {
                } label: {
                    Text("OK", bundle: .module)
                }
            } message: { plan in
                Text(
                    PlaylistDownloadPresentation.skippedText(plan)
                        ?? String(localized: "This playlist has no videos to save.", bundle: .module))
            }
            .toast(message: $toast)
            .onDisappear { task?.cancel() }
    }

    private func prepare() {
        guard !loading else { return }
        loading = true
        task = Task {
            defer { loading = false }
            // The screen shows its own error alert when a page fails.
            guard await model.loadAllPages(playlistId: playlist.id), await coordinator.waitUntilReady() else {
                return
            }
            let plan = OfflineBatch.plan(
                videos: visibleVideos(), snapshot: coordinator.snapshot,
                translationLanguage: OfflineBatch.translationLanguage(
                    preferredAudioLanguage: store.settings.preferredAudioLanguage))
            if plan.items.isEmpty {
                nothingToDo = plan
            } else {
                pending = (plan, coordinator.spaceCheck(adding: plan.tracks))
            }
        }
    }

    private func queue(_ plan: OfflineBatchPlan) {
        Task {
            guard await coordinator.enqueue(plan.items, playlist: playlist) else { return }
            toast = String(localized: "Queued \(plan.items.count) videos for offline viewing", bundle: .module)
        }
    }
}

extension View {
    /// Adds Download Playlist to the toolbar.
    func playlistDownloadAction(
        playlist: OfflinePlaylist, model: PlaylistViewModel, visibleVideos: @escaping () -> [Video]
    ) -> some View {
        modifier(PlaylistDownloadAction(playlist: playlist, model: model, visibleVideos: visibleVideos))
    }
}
