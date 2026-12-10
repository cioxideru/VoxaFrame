import SmartTubeIOSCore
import SwiftUI

struct OfflineWatchButton: View {
    let video: Video
    let action: () -> Void
    static func isQueued(_ video: Video) -> Bool {
        OfflineCoordinator.shared.snapshot.jobs.contains {
            $0.videoID == video.id && [.queued, .resolving, .downloading].contains($0.state)
        }
    }
    private var isQueued: Bool { Self.isQueued(video) }
    var body: some View {
        Button(action: action) {
            Label {
                isQueued ? Text("Offline watch · queued", bundle: .module) : Text("Offline watch", bundle: .module)
            } icon: {
                Image(systemName: AppSymbol.download)
            }
        }
        .accessibilityIdentifier(AccessibilityID.offlineWatch)
        .disabled(video.isLive || video.isUpcoming || video.isDownloaded)
    }
}

struct OfflineVideosView: View {
    @State private var coordinator = OfflineCoordinator.shared
    @State private var downloads: OfflinePresentation.DownloadFilter?
    @State private var assetSizes = OfflineDiskSizes()
    @State private var showsDeleteAll = false
    @State private var sponsorToast: String?
    @State private var deletion: OfflineEntry?
    @State private var groupDeletion: OfflinePlaylistGroup?
    @State private var selectedVideoID: String?
    /// Set once a video has filled the detail column; from then on only the person's choice is kept.
    @State private var hasShownVideo = false
    @State private var contentWidth: CGFloat = 0
    /// Watched fraction per saved video, as the video cards show it.
    @State private var watchProgress: [String: Double] = [:]
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.innerTubeAPI) private var api
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(PlayerRouter.self) private var router
    @Environment(PlayerStateStore.self) private var playerState
    #else
    @State private var playbackVideo: Video?
    #endif

    private var snapshot: OfflineSnapshot { coordinator.snapshot }
    private var isRemoving: Bool { !(snapshot.pendingRemovals ?? []).isEmpty }
    /// Read when a control renders and again when a confirmation is tapped: a dialog may already be open in another
    /// window when a removal starts.
    private var isLocked: Bool {
        OfflinePresentation.isLocked(
            storageError: coordinator.error, persistenceBlocked: coordinator.persistenceBlocked,
            pendingRemovals: snapshot.pendingRemovals)
    }

    /// What the queued downloads still have to fetch against the device's free space.
    private var spaceCheck: OfflineSpaceCheck {
        OfflineSizes.spaceCheck(
            free: assetSizes.freeBytes,
            needed: OfflineSizes.totals(entries: snapshot.entries, jobs: snapshot.jobs, sizes: assetSizes).remaining)
    }

    private var showsColumns: Bool {
        #if os(macOS)
        VFColumn.supportsColumns(width: contentWidth, typeSize: typeSize, listMinimum: VFColumn.offlineListMinimum)
        #elseif os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad && horizontalSizeClass == .regular
            && VFColumn.supportsColumns(
                width: contentWidth, typeSize: typeSize, listMinimum: VFColumn.offlineListMinimum)
        #else
        false
        #endif
    }

    var body: some View {
        adaptiveContent
            .clipped()
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    OfflineLowSpaceNotice(check: spaceCheck, identifier: AccessibilityID.offlineLowSpace)
                        .frame(maxWidth: VFColumn.readableMaximum, alignment: .leading)
                        .padding(.horizontal, VFSpace.s16)
                        .padding(.top, VFSpace.s8)
                    OfflineTransferSummary(jobs: snapshot.jobs) {
                        downloads = .active
                    }
                }
            }
            .navigationTitle(Text("Offline videos", bundle: .module))
            .toolbarTitleDisplayMode(.inline)
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { contentWidth = $0 }
            .onAppear(perform: syncSelection)
            .onChange(of: snapshot.entries.map(\.id)) { _, _ in syncSelection() }
            .onChange(of: showsColumns) { _, _ in syncSelection() }
            .onChange(of: selectedVideoID) { _, videoID in
                if videoID != nil { hasShownVideo = true }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        downloads = .all
                    } label: {
                        Label {
                            Text("Downloads", bundle: .module)
                        } icon: {
                            Image(systemName: AppSymbol.download)
                        }
                    }
                    .accessibilityIdentifier(AccessibilityID.offlineDownloads)
                }
                ToolbarItem(placement: .primaryAction) {
                    OfflineTotalsLabel(entries: snapshot.entries, jobs: snapshot.jobs, sizes: assetSizes)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(role: .destructive) {
                        showsDeleteAll = true
                    } label: {
                        Label {
                            Text("Delete all offline videos", bundle: .module)
                        } icon: {
                            Image(systemName: AppSymbol.trash)
                        }
                    }
                    .accessibilityIdentifier(AccessibilityID.offlineDeleteAll)
                    .disabled(!coordinator.ready || isLocked)
                    .confirmationDialog(
                        Text("Delete All Offline Videos?", bundle: .module), isPresented: $showsDeleteAll,
                        titleVisibility: .visible
                    ) {
                        Button(role: .destructive) {
                            guard coordinator.ready, !isLocked else { return }
                            coordinator.remove(videoID: nil)
                        } label: {
                            Text("Delete All", bundle: .module)
                        }
                        .disabled(!coordinator.ready || isLocked)
                        Button(role: .cancel) {
                        } label: {
                            Text("Cancel", bundle: .module)
                        }
                    } message: {
                        Text(
                            "This cancels all offline downloads and deletes every saved video, audio track, translation and their cache. Watch history, your Google account and settings stay as they are. This cannot be undone.",
                            bundle: .module)
                    }
                }
            }
            .toolbar { ToolbarItem(placement: sponsorPlacement) { updateSponsorBlockButton } }
            .toast(message: $sponsorToast)
            .task { coordinator.start() }
            .task(id: progressRefresh) { await loadWatchProgress() }
            .offlineSizes($assetSizes, store: coordinator.store, snapshot: snapshot)
            .sheet(item: $downloads) { filter in OfflineDownloadsSheet(filter: filter) }
            #if os(macOS)
        .navigationDestination(item: $playbackVideo) { video in PlayerView(video: video, api: api) }
        // The File menu's Downloads and Delete All commands (MacWindowCommands).
        .focusedSceneValue(
            \.macOfflineActions,
            MacOfflineActions(
                showDownloads: { downloads = .all },
                deleteAll: coordinator.ready && !isLocked ? { showsDeleteAll = true } : nil))
            #elseif os(tvOS)
        .fullScreenCover(item: $playbackVideo) { video in PlayerView(video: video, api: api) }
            #endif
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
                .disabled(isLocked)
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

    /// Saved positions change while the player is open, so read them again when it opens or closes and when
    /// the library changes.
    private var progressRefresh: [String] {
        #if os(iOS)
        let player = "\(playerState.presentation)|\(playerState.currentVideo?.id ?? "")"
        #else
        let player = playbackVideo?.id ?? ""
        #endif
        return [player] + snapshot.entries.map(\.id)
    }

    private func loadWatchProgress() async {
        var progress: [String: Double] = [:]
        for entry in snapshot.entries {
            let saved = await VideoStateStore.shared.state(for: entry.id)?.watchedFraction
            if let fraction = entry.video.displayedWatchProgress(saved: saved) { progress[entry.id] = fraction }
        }
        guard !Task.isCancelled else { return }
        watchProgress = progress
    }

    private func syncSelection() {
        selectedVideoID = OfflinePresentation.columnSelection(
            selectedVideoID, entries: snapshot.entries, showsColumns: showsColumns, hasShownVideo: hasShownVideo)
    }

    @ViewBuilder private var adaptiveContent: some View {
        if showsColumns {
            GeometryReader { geometry in
                let listWidth = VFColumn.listWidth(
                    in: geometry.size.width, minimum: VFColumn.offlineListMinimum,
                    fraction: VFColumn.offlineListFraction, maximum: VFColumn.offlineListMaximum)
                HStack(spacing: 0) {
                    #if os(iOS)
                    // Plain rows: the grouped inset would take another 40 pt from a narrow column.
                    libraryPane.listStyle(.plain).frame(width: listWidth)
                    #else
                    libraryPane.frame(width: listWidth)
                    #endif
                    Divider()
                    Group {
                        if let videoID = OfflinePresentation.retainedSelection(
                            selectedVideoID, entries: snapshot.entries)
                        {
                            OfflineVideoDetail(videoID: videoID, isEmbedded: true).id(videoID)
                        } else {
                            ContentUnavailableView {
                                Label {
                                    Text("Select an offline video", bundle: .module)
                                } icon: {
                                    Image(systemName: AppSymbol.download)
                                }
                            } description: {
                                Text("Choose a video from the library to see its saved files.", bundle: .module)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        } else {
            libraryPane
        }
    }

    private var libraryPane: some View {
        VStack(spacing: 0) {
            let state = OfflinePresentation.pageState(
                ready: coordinator.ready, error: coordinator.error,
                isEmpty: snapshot.entries.isEmpty)
            switch state {
            case .loading:
                ProgressView { Text("Loading offline videos…", bundle: .module) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .storageError(let message):
                storageError(message)
            case .empty:
                emptyLibrary
            case .content:
                libraryList
            }
        }
    }

    // MARK: States

    private func storageError(_ message: String) -> some View {
        ContentUnavailableView {
            Label {
                Text("Offline library is unavailable", bundle: .module)
            } icon: {
                Image(systemName: AppSymbol.warning)
            }
        } description: {
            Text(message)
        } actions: {
            Button {
                coordinator.retryStorage()
            } label: {
                Text("Try Again", bundle: .module)
            }
            .buttonStyle(.vfProminent)
        }
    }

    /// The pending removal that holds every other change. It floats over the list instead of becoming a list
    /// section: a section inserted above the rows and removed again made the list jump to its top on every delete.
    @ViewBuilder private var removalNotice: some View {
        if isRemoving {
            HStack(spacing: VFSpace.s12) {
                ProgressView()
                Text("Deleting… Other offline actions wait until it finishes.", bundle: .module)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, VFSpace.s16)
            .padding(.vertical, VFSpace.s12)
            .frame(maxWidth: VFColumn.readableMaximum)
            .background(VFColor.elevated, in: RoundedRectangle(cornerRadius: VFRadius.card))
            .padding(VFSpace.s16)
            .accessibilityElement(children: .combine)
            .allowsHitTesting(false)
        }
    }

    // MARK: Library

    private var libraryList: some View {
        List(selection: showsColumns ? $selectedVideoID : nil) {
            if let error = coordinator.error { OfflineStorageNotice(message: error) }
            // An explicit section keeps the rows in one section whether or not the storage notice is shown.
            Section {
                playlistRows
                entryRows
            }
        }
        .overlay(alignment: .bottom) { removalNotice }
        .accessibilityIdentifier(AccessibilityID.offlineLibraryList)
        #if os(macOS)
        .onDeleteCommand {
            guard showsColumns, !isLocked,
                let videoID = OfflinePresentation.retainedSelection(selectedVideoID, entries: snapshot.entries)
            else { return }
            deletion = snapshot.entries.first { $0.id == videoID }
        }
        #endif
    }

    private func open(_ video: Video) {
        #if os(iOS)
        router.open(video: video, api: api)
        #else
        playbackVideo = video
        #endif
    }

    /// Downloaded playlists, each one row that opens its videos.
    private var playlistRows: some View {
        ForEach(OfflinePlaylistGroups.groups(entries: snapshot.entries, jobs: snapshot.jobs)) { group in
            NavigationLink {
                OfflinePlaylistGroupView(playlistID: group.id, watchProgress: watchProgress, open: open)
            } label: {
                OfflinePlaylistGroupLabel(group: group)
            }
            .accessibilityIdentifier(AccessibilityID.offlinePlaylistGroup(group.id))
            .offlineDeleteActions(
                Text("Delete playlist and files", bundle: .module), isDisabled: isLocked,
                identifier: AccessibilityID.offlineDeletePlaylistGroup(group.id)
            ) {
                groupDeletion = group
            }
        }
    }

    private var entryRows: some View {
        ForEach(OfflinePlaylistGroups.ungrouped(snapshot.entries)) { entry in
            let isSelected = showsColumns && selectedVideoID == entry.id
            let title = OfflinePresentation.title(of: entry.id, in: snapshot.entries)
            let entryLabel = OfflineEntryLabel(
                entry: entry, title: title, isSelected: isSelected,
                status: OfflinePresentation.entryStatus(entry, jobs: snapshot.jobs),
                tracks: OfflinePresentation.trackBadges(entry, jobs: snapshot.jobs),
                progress: watchProgress[entry.id],
                audioOnlyText: OfflinePresentation.audioOnlyText(entry, sizes: assetSizes))
            OfflinePlaybackControls(entry: entry, open: open) {
                if showsColumns {
                    Button {
                        selectedVideoID = entry.id
                    } label: {
                        entryLabel.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    // Reset the selected List row's white foreground before applying text/chip hierarchy.
                    .foregroundStyle(Color.primary)
                    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                    .accessibilityValue(Text(entryLabel.watchedAccessibilityValue ?? ""))
                    .accessibilityIdentifier(AccessibilityID.offlineEntry(entry.id))
                } else {
                    NavigationLink {
                        OfflineVideoDetail(videoID: entry.id)
                    } label: {
                        entryLabel
                    }
                    .accessibilityValue(Text(entryLabel.watchedAccessibilityValue ?? ""))
                    .accessibilityIdentifier(AccessibilityID.offlineEntry(entry.id))
                }
            }
            .offlineDeleteActions(
                Text("Delete video and files", bundle: .module), isDisabled: isLocked,
                identifier: AccessibilityID.offlineDeleteEntry(entry.id)
            ) {
                deletion = entry
            }
            .tag(entry.id)
            // List caches this background across theme changes; refresh it without resetting the list.
            .listRowBackground(isSelected ? VFColor.surface.id(colorScheme) : nil)
        }
    }

}

// MARK: - Empty states

extension OfflineVideosView {
    var sponsorPlacement: ToolbarItemPlacement {
        #if os(tvOS)
        .primaryAction
        #else
        .secondaryAction
        #endif
    }

    fileprivate var emptyLibrary: some View {
        ContentUnavailableView {
            Label {
                Text("No offline videos", bundle: .module)
            } icon: {
                Image(systemName: AppSymbol.download)
            }
        } description: {
            Text(
                "Choose Offline watch from a video's menu. Accepted downloads continue when you leave this page.",
                bundle: .module)
        }
    }

}

extension OfflineVideosView {
    var sponsorResultText: String {
        guard case .finished(let updated, let failed) = coordinator.sponsor.update else { return "" }
        return String(localized: "SponsorBlock: \(updated) updated · \(failed) failed", bundle: .module)
    }

    var updateSponsorBlockButton: some View {
        let running = if case .running = coordinator.sponsor.update { true } else { false }
        return Button {
            Task {
                await coordinator.refreshAllSponsorSegments()
                sponsorToast = sponsorResultText
            }
        } label: {
            Label {
                if case .running(let done, let total) = coordinator.sponsor.update {
                    Text("Updating SponsorBlock \(done)/\(total)", bundle: .module)
                } else {
                    Text("Update SponsorBlock", bundle: .module)
                }
            } icon: {
                Image(systemName: AppSymbol.updateSponsorBlock)
            }
        }
        .accessibilityIdentifier(AccessibilityID.offlineUpdateSponsorBlockAll)
        .disabled(
            !coordinator.ready || isLocked || running || !coordinator.sponsor.isEnabled()
                || snapshot.entries.allSatisfy { $0.assets.isEmpty })
    }
}
