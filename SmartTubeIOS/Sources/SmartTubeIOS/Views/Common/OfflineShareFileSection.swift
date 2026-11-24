#if !os(tvOS)
import SmartTubeIOSCore
import SwiftUI

/// Playback options: the chosen video, audio and voice-over as one file for AirDrop, Files, Photos or a messenger.
struct OfflineShareFileSection: View {
    let entry: OfflineEntry
    let asset: OfflineAsset
    let audio: OfflineAsset?
    let translation: OfflineAsset?
    let model: OfflineFileShareModel
    @State private var coordinator = OfflineCoordinator.shared
    @Environment(SettingsStore.self) private var store
    #if os(macOS)
    @State private var savesToDisk = false
    #endif

    private var isPackage: Bool { asset.track.kind == .hls }

    var body: some View {
        Section {
            switch model.phase {
            case .idle, .failed:
                prepareButton
            case .preparing(let value):
                preparing(value)
            case .ready(let url):
                ready(url)
            }
            if case .failed(let message) = model.phase {
                Text(message).font(.footnote).foregroundStyle(VFColor.danger)
            }
        } header: {
            Text("File", bundle: .module)
        } footer: {
            footer
        }
    }

    private var prepareButton: some View {
        Button {
            let keepsOriginalAudio = store.settings.yandexVOTKeepOriginalAudio
            model.prepare(keepsOriginalAudio: keepsOriginalAudio) { [coordinator, entry, asset, audio, translation] in
                try await coordinator.playbackVideo(
                    entry: entry, videoAsset: asset, audio: audio, translation: translation)
            }
        } label: {
            Label {
                Text("Prepare File for Sharing", bundle: .module)
            } icon: {
                Image(systemName: AppSymbol.share)
            }
        }
        .disabled(isPackage)
        .accessibilityIdentifier(AccessibilityID.offlineSharePrepare)
    }

    private func preparing(_ value: Double) -> some View {
        VStack(alignment: .leading, spacing: VFSpace.s8) {
            ProgressView(value: value) {
                Text("Preparing file…", bundle: .module)
            } currentValueLabel: {
                Text(value.formatted(.percent.precision(.fractionLength(0))))
            }
            .accessibilityIdentifier(AccessibilityID.offlineShareProgress)
            Button(role: .cancel) {
                model.reset()
            } label: {
                Text("Cancel", bundle: .module)
            }
            .accessibilityIdentifier(AccessibilityID.offlineShareCancel)
        }
    }

    @ViewBuilder private func ready(_ url: URL) -> some View {
        ShareLink(item: url, preview: SharePreview(entry.video.title)) {
            Label {
                Text("Share File…", bundle: .module)
            } icon: {
                Image(systemName: AppSymbol.share)
            }
        }
        .accessibilityIdentifier(AccessibilityID.offlineShareFile)
        #if os(macOS)
        Button {
            savesToDisk = true
        } label: {
            Label {
                Text("Save to Disk…", bundle: .module)
            } icon: {
                Image(systemName: AppSymbol.saveToDisk)
            }
        }
        .accessibilityIdentifier(AccessibilityID.offlineShareSaveToDisk)
        .fileMover(isPresented: $savesToDisk, file: url) { result in
            // The file left the temporary folder; a new share prepares it again.
            if case .success = result { model.reset() }
        }
        #endif
    }

    @ViewBuilder private var footer: some View {
        if isPackage {
            Text(OfflineFileExportError.systemPackage.localizedDescription)
        } else if translation != nil {
            Text(
                "The voice-over is mixed into the sound, so the video is re-encoded. This takes longer than sharing the saved file.",
                bundle: .module)
        } else {
            Text("Picture and sound are joined into one file without re-encoding.", bundle: .module)
        }
    }
}
#endif
