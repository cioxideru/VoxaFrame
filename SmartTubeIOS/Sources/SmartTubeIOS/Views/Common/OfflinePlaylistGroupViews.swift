import SmartTubeIOSCore
import SwiftUI

/// A downloaded playlist in the Offline library: title, how many videos are saved, and what is running or failed.
struct OfflinePlaylistGroupLabel: View {
    let group: OfflinePlaylistGroup

    static func status(_ group: OfflinePlaylistGroup) -> String {
        var parts = [String(localized: "\(group.saved) of \(group.total) saved", bundle: .module)]
        if group.running > 0 { parts.append(String(localized: "\(group.running) downloading", bundle: .module)) }
        if group.failed > 0 { parts.append(String(localized: "\(group.failed) failed", bundle: .module)) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: VFSpace.s12) {
            Image(systemName: AppSymbol.offlinePlaylist)
                .font(.title2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: VFSpace.s4) {
                Text(group.playlist.title).font(.headline).lineLimit(2)
                Text(Self.status(group))
                    .font(.footnote)
                    .foregroundStyle(group.failed > 0 ? VFColor.danger : .secondary)
                if group.saved < group.total {
                    ProgressView(value: group.progress).accessibilityHidden(true)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The videos of one downloaded playlist. Pushed from the library; it reads the shared coordinator itself and gets
/// playback as a closure, so it needs nothing from the environment that the pushed screen might not have.
struct OfflinePlaylistGroupView: View {
    let playlistID: String
    let watchProgress: [String: Double]
    let open: (Video) -> Void
    @State private var coordinator = OfflineCoordinator.shared
    @State private var deletion: OfflineEntry?
    @State private var groupDeletion: OfflinePlaylistGroup?
    @Environment(\.dismiss) private var dismiss

    private var snapshot: OfflineSnapshot { coordinator.snapshot }
    private var entries: [OfflineEntry] { OfflinePlaylistGroups.entries(of: playlistID, in: snapshot.entries) }
    private var group: OfflinePlaylistGroup? {
        OfflinePlaylistGroups.groups(entries: snapshot.entries, jobs: snapshot.jobs).first { $0.id == playlistID }
    }
    private var isLocked: Bool {
        OfflinePresentation.isLocked(
            storageError: coordinator.error, persistenceBlocked: coordinator.persistenceBlocked,
            pendingRemovals: snapshot.pendingRemovals)
    }

    var body: some View {
        List {
            if let group {
                Section {
                    Text(OfflinePlaylistGroupLabel.status(group)).foregroundStyle(.secondary)
                }
            }
            Section {
                ForEach(entries) { entry in
                    OfflinePlaybackControls(entry: entry, open: open) {
                        NavigationLink {
                            OfflineVideoDetail(videoID: entry.id)
                        } label: {
                            OfflineEntryLabel(
                                entry: entry, title: OfflinePresentation.title(of: entry.id, in: snapshot.entries),
                                isSelected: false, status: OfflinePresentation.entryStatus(entry, jobs: snapshot.jobs),
                                tracks: OfflinePresentation.trackBadges(entry, jobs: snapshot.jobs),
                                progress: watchProgress[entry.id])
                        }
                        .accessibilityIdentifier(AccessibilityID.offlineEntry(entry.id))
                    }
                    .offlineDeleteActions(
                        Text("Delete video and files", bundle: .module), isDisabled: isLocked,
                        identifier: AccessibilityID.offlineDeleteEntry(entry.id)
                    ) {
                        deletion = entry
                    }
                }
            }
        }
        .accessibilityIdentifier(AccessibilityID.offlinePlaylistGroupList)
        .navigationTitle(group?.playlist.title ?? "")
        .toolbarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(role: .destructive) {
                    groupDeletion = group
                } label: {
                    Label {
                        Text("Delete playlist and files", bundle: .module)
                    } icon: {
                        Image(systemName: AppSymbol.trash)
                    }
                }
                .disabled(group == nil || isLocked)
                .accessibilityIdentifier(AccessibilityID.offlineDeletePlaylistGroup(playlistID))
            }
        }
        // The last video left the group (deleted here or elsewhere): nothing to show.
        .onChange(of: entries.isEmpty) { _, isEmpty in
            if isEmpty { dismiss() }
        }
        .offlinePlaylistDeletion($groupDeletion, isLocked: isLocked)
        .confirmationDialog(
            Text("Delete “\(deletion?.video.title ?? "")”?", bundle: .module),
            isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
            titleVisibility: .visible, presenting: deletion
        ) { item in
            Button(role: .destructive) {
                defer { deletion = nil }
                guard !isLocked else { return }
                coordinator.remove(videoID: item.id)
            } label: {
                Text("Delete", bundle: .module)
            }
            Button(role: .cancel) {
            } label: {
                Text("Cancel", bundle: .module)
            }
        } message: { _ in
            Text(
                "This removes the video, all downloaded audio and translations, and its pending downloads.",
                bundle: .module)
        }
    }
}

extension View {
    /// Asks before deleting every video of a downloaded playlist.
    func offlinePlaylistDeletion(_ group: Binding<OfflinePlaylistGroup?>, isLocked: Bool) -> some View {
        confirmationDialog(
            Text("Delete “\(group.wrappedValue?.playlist.title ?? "")”?", bundle: .module),
            isPresented: Binding(get: { group.wrappedValue != nil }, set: { if !$0 { group.wrappedValue = nil } }),
            titleVisibility: .visible, presenting: group.wrappedValue
        ) { item in
            Button(role: .destructive) {
                defer { group.wrappedValue = nil }
                guard !isLocked else { return }
                OfflineCoordinator.shared.remove(videoIDs: item.videoIDs)
            } label: {
                Text("Delete \(item.total) Videos", bundle: .module)
            }
            Button(role: .cancel) {
            } label: {
                Text("Cancel", bundle: .module)
            }
        } message: { _ in
            Text(
                "This removes the playlist's saved videos, their audio and translations, and their pending downloads.",
                bundle: .module)
        }
    }
}
