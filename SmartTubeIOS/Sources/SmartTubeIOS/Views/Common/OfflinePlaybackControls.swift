import SmartTubeIOSCore
import SwiftUI
import os

private let offlinePlaybackLog = Logger(subsystem: appSubsystem, category: "OfflinePlayback")

/// Keeps playback errors below the full row while controls occupy its trailing edge.
struct OfflinePlaybackControls<Content: View>: View {
    let entry: OfflineEntry
    let open: (Video) -> Void
    @ViewBuilder let content: Content
    @State private var coordinator = OfflineCoordinator.shared
    @State private var selection = OfflineDetailPresentation.Selection()
    @State private var showsOptions = false
    @State private var pendingVideo: Video?
    @State private var error: String?
    @State private var preparing = false
    @State private var share = OfflineFileShareModel()

    private var video: OfflineAsset? { selection.video(in: entry.assets) }
    /// The audio file played alone when the entry has no saved picture.
    private var audioOnly: OfflineAsset? { selection.audioOnly(in: entry.assets) }
    private var playable: OfflineAsset? { video ?? audioOnly }

    var body: some View {
        VStack(alignment: .leading, spacing: VFSpace.s4) {
            HStack(spacing: VFSpace.s12) {
                content.frame(maxWidth: .infinity, alignment: .leading)
                if let playable {
                    VStack(spacing: VFSpace.s4) {
                        Button {
                            play(entry, asset: playable)
                        } label: {
                            Label {
                                Text("Play", bundle: .module)
                            } icon: {
                                if preparing { ProgressView() } else { Image(systemName: AppSymbol.play) }
                            }
                            .labelStyle(.iconOnly)
                            .frame(minWidth: VFSpace.s20)
                        }
                        .accessibilityLabel(Text("Play", bundle: .module))
                        .accessibilityIdentifier(AccessibilityID.offlineLibraryPlay(entry.id))
                        Button {
                            showsOptions = true
                        } label: {
                            Image(systemName: AppSymbol.chevronDown)
                                .frame(minWidth: VFSpace.s20)
                        }
                        .accessibilityLabel(Text("Playback options", bundle: .module))
                        .accessibilityIdentifier(AccessibilityID.offlinePlayOptions(entry.id))
                    }
                    .buttonStyle(.vfProminent)
                    #if os(iOS)
                    .controlSize(.small)
                    #endif
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(preparing)
                }
            }
            if let error { Text(error).font(.footnote).foregroundStyle(VFColor.danger) }
        }
        .onChange(of: entry.assets.map(\.id), initial: true) { selection.update(entry: entry) }
        .sheet(
            isPresented: $showsOptions,
            onDismiss: {
                if let pendingVideo {
                    self.pendingVideo = nil
                    open(pendingVideo)
                }
            }, content: { options })
    }

    private var options: some View {
        NavigationStack {
            Form {
                Section {
                    Text(entry.video.title).font(.headline)
                    watchWith(entry)
                }
                if let video {
                    Section {
                        Text(
                            OfflineDetailPresentation.summary(video: video, selection: selection, assets: entry.assets)
                                .text
                        )
                        .accessibilityIdentifier(AccessibilityID.offlinePlaySummary)
                        Button {
                            play(entry, asset: video)
                        } label: {
                            Label {
                                Text("Play", bundle: .module)
                            } icon: {
                                if preparing { ProgressView() } else { Image(systemName: AppSymbol.play) }
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.vfProminent)
                        .disabled(preparing)
                        .accessibilityIdentifier(AccessibilityID.offlinePlay(video.id))
                    }
                } else if let audioOnly {
                    Section {
                        Label {
                            Text(
                                "Audio only · \(audioOnlyLabel(audioOnly))", bundle: .module
                            )
                        } icon: {
                            Image(systemName: AppSymbol.audioOnly)
                        }
                        .accessibilityIdentifier(AccessibilityID.offlinePlaySummary)
                        Button {
                            play(entry, asset: audioOnly)
                        } label: {
                            Label {
                                Text("Play", bundle: .module)
                            } icon: {
                                if preparing { ProgressView() } else { Image(systemName: AppSymbol.play) }
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.vfProminent)
                        .disabled(preparing)
                        .accessibilityIdentifier(AccessibilityID.offlinePlay(audioOnly.id))
                    } footer: {
                        Text("Add a video quality in Library to watch the picture.", bundle: .module)
                    }
                }
                if let error { Text(error).foregroundStyle(VFColor.danger) }
                #if !os(tvOS)
                if let video, OfflineFileExport.canShare(video.track) {
                    OfflineShareFileSection(
                        entry: entry, asset: video, audio: selection.audio(for: video, in: entry.assets),
                        translation: selection.translation(in: entry.assets), model: share)
                }
                #endif
            }
            .accessibilityIdentifier(AccessibilityID.offlinePlaybackOptionsList)
            // A prepared file holds the previous choices; closing the sheet drops it.
            .onChange(of: selection) { share.reset() }
            .onDisappear { share.reset() }
            .navigationTitle(Text("Playback options", bundle: .module))
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        showsOptions = false
                    } label: {
                        Text("Done", bundle: .module)
                    }
                    .accessibilityIdentifier(AccessibilityID.offlinePlayOptionsClose)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 600, minHeight: 350, idealHeight: 500)
        #elseif os(iOS)
        .presentationDetents([.medium, .large])
        #endif
    }

    @ViewBuilder private func watchWith(_ entry: OfflineEntry) -> some View {
        let videos = entry.assets.filter { [.video, .hls].contains($0.track.kind) }
        let audio = entry.assets.filter { $0.track.kind == .audio }.map(\.track)
        let translations = entry.assets.filter { $0.track.kind == .translation }
        let video = selection.video(in: entry.assets)
        let includesAudio = video?.track.hasAudio == true || video?.track.kind == .hls
        let showsAudio = video != nil && !audio.isEmpty && (includesAudio || audio.count > 1)
        let showsAudioOnly = video == nil && audio.count > 1
        if videos.count > 1 || showsAudio || showsAudioOnly || !translations.isEmpty {
            Group {
                if videos.count > 1 {
                    Picker(selection: $selection.videoID) {
                        ForEach(videos) { asset in
                            #if os(tvOS)
                            Text(OfflineDetailPresentation.savedVideoLabel(asset)).tag(Optional(asset.id))
                            #else
                            // The share mark tells which variants the File section can export.
                            Group {
                                if OfflineFileExport.canShare(asset.track) {
                                    Label {
                                        Text(OfflineDetailPresentation.savedVideoLabel(asset))
                                    } icon: {
                                        Image(systemName: AppSymbol.share)
                                    }
                                    .accessibilityValue(Text("Can be shared as a file", bundle: .module))
                                } else {
                                    Text(OfflineDetailPresentation.savedVideoLabel(asset))
                                }
                            }
                            .tag(Optional(asset.id))
                            #endif
                        }
                    } label: {
                        Text("Video", bundle: .module)
                    }
                    .accessibilityIdentifier(AccessibilityID.offlineVideoPicker)
                    .accessibilityValue(video.map(OfflineDetailPresentation.savedVideoLabel) ?? "")
                }
                if showsAudio, let video {
                    Picker(
                        selection: Binding(
                            get: { selection.audio(for: video, in: entry.assets)?.id },
                            set: { selection.audioID = $0 }
                        )
                    ) {
                        ForEach(OfflineDetailPresentation.audioOptions(for: video.track, saved: audio)) { option in
                            Text(option.label).tag(option.id)
                        }
                    } label: {
                        Text("Audio", bundle: .module)
                    }
                    .disabled(video.track.kind == .hls)
                    .accessibilityIdentifier(AccessibilityID.offlineAudioPicker)
                    if video.track.kind == .hls {
                        Text("HLS uses the audio saved inside the video.", bundle: .module)
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if showsAudioOnly { audioOnlyPicker(audio) }
                if !translations.isEmpty {
                    Picker(
                        selection: Binding(get: { selection.translationID }, set: { selection.chooseTranslation($0) })
                    ) {
                        Text("Off", bundle: .module).tag(nil as String?)
                        ForEach(translations) { asset in
                            Text(OfflineDetailPresentation.languageName(asset.track.language)).tag(Optional(asset.id))
                        }
                    } label: {
                        Text("Voice-over (Yandex)", bundle: .module)
                    }
                    .accessibilityIdentifier(AccessibilityID.offlineTranslationPicker)
                    .accessibilityValue(
                        selection.translation(in: entry.assets).map {
                            OfflineDetailPresentation.languageName($0.track.language)
                        } ?? String(localized: "Off", bundle: .module))
                }
            }
        }
    }

    /// Which saved audio file plays when the entry has no picture.
    private func audioOnlyPicker(_ audio: [OfflineTrack]) -> some View {
        Picker(
            selection: Binding(
                get: { selection.audioOnly(in: entry.assets)?.id },
                set: { selection.audioID = $0 }
            )
        ) {
            ForEach(OfflineDetailPresentation.savedAudioOptions(audio)) { option in
                Text(option.label).tag(option.id)
            }
        } label: {
            Text("Audio", bundle: .module)
        }
        .accessibilityIdentifier(AccessibilityID.offlineAudioPicker)
    }

    /// The same distinct label the audio picker shows for this file.
    private func audioOnlyLabel(_ asset: OfflineAsset) -> String {
        let saved = entry.assets.filter { $0.track.kind == .audio }.map(\.track)
        return OfflineDetailPresentation.savedAudioOptions(saved).first { $0.id == asset.id }?.label
            ?? OfflineDetailPresentation.audioLabel(asset.track)
    }

    private func play(_ entry: OfflineEntry, asset: OfflineAsset) {
        offlinePlaybackLog.notice("[offline-start] tap videoId=\(entry.id, privacy: .public)")
        let translation = selection.translation(in: entry.assets)
        preparing = true
        Task {
            defer { preparing = false }
            do {
                let video =
                    asset.track.kind == .audio
                    ? try await coordinator.playbackVideo(entry: entry, audioOnly: asset, translation: translation)
                    : try await coordinator.playbackVideo(
                        entry: entry, videoAsset: asset, audio: selection.audio(for: asset, in: entry.assets),
                        translation: translation)
                if showsOptions {
                    pendingVideo = video
                    showsOptions = false
                } else {
                    open(video)
                }
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }
}
