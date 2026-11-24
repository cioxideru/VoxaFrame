import AVFoundation
import Foundation
import SmartTubeIOSCore
import os

private let offlineExportLog = Logger(subsystem: appSubsystem, category: "OfflineExport")

/// Builds the one file a library video is shared or saved as; `OfflineFileExport` decides how.
@MainActor
enum OfflineFileExporter {
    /// Only the latest export is kept: each new one, and closing Playback options, clears the folder.
    static var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("OfflineShare", isDirectory: true)
    }

    static func clear() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// `video` comes from `OfflineCoordinator.playbackVideo`; `progress` gets 0…1 while AVFoundation writes.
    static func export(
        _ video: Video, keepsOriginalAudio: Bool, progress: @escaping @MainActor (Double) -> Void
    ) async throws -> URL {
        let plan = try OfflineFileExport.plan(for: video)
        let sources = [video.localFileURL, video.localAudioFileURL, video.localTranslationFileURL].compactMap(\.self)
        guard let videoURL = video.localFileURL, sources.allSatisfy(OfflineMedia.validLocalURL) else {
            throw OfflineFileExportError.invalidFile
        }
        clear()
        let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            if plan == .savedFile {
                let ext = videoURL.pathExtension.isEmpty ? "mp4" : videoURL.pathExtension
                let target = folder.appendingPathComponent(
                    OfflineFileExport.filename(title: video.title, fallback: video.id, fileExtension: ext))
                try await link(videoURL, to: target)
                progress(1)
                return target
            }
            return try await write(
                video, plan: plan, keepsOriginalAudio: keepsOriginalAudio, into: folder, progress: progress)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            if !(error is CancellationError) {
                let failure = error as NSError
                offlineExportLog.error(
                    "export failed videoId=\(video.id, privacy: .public) plan=\(String(describing: plan), privacy: .public) domain=\(failure.domain, privacy: .public) code=\(failure.code)"
                )
            }
            throw error
        }
    }

    /// A hard link shares the saved file instantly without a second copy on disk.
    private static func link(_ source: URL, to target: URL) async throws {
        do {
            try FileManager.default.linkItem(at: source, to: target)
        } catch {
            try await copy(source, to: target)
        }
    }

    /// A copy of a large video runs off the main actor.
    @concurrent nonisolated private static func copy(_ source: URL, to target: URL) async throws {
        try FileManager.default.copyItem(at: source, to: target)
    }

    /// Writes a remux or a voice-over mix; `export` has already checked that the sources are library files.
    static func write(
        _ video: Video, plan: OfflineFileExport, keepsOriginalAudio: Bool, into folder: URL,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws -> URL {
        guard let videoURL = video.localFileURL else { throw OfflineFileExportError.invalidFile }
        let picture = AVURLAsset(url: videoURL)
        let original = video.localAudioFileURL.map { AVURLAsset(url: $0) } ?? picture
        let originalVolume = VoiceOverTranslationController.originalAudioVolume(
            keepsOriginalAudio: keepsOriginalAudio)
        var sound: [AVURLAsset] = []
        if plan == .remux || originalVolume > 0 { sound.append(original) }
        if plan == .mixVoiceOver, let voiceURL = video.localTranslationFileURL {
            sound.append(AVURLAsset(url: voiceURL))
        }
        let built = try await OfflineMedia.composition(video: picture, sound: sound)
        var audioMix: AVMutableAudioMix?
        if built.sound.count > 1 {
            // The voice-over is the last track; the original plays under it at the player's volume.
            let mix = AVMutableAudioMix()
            mix.inputParameters = built.sound.enumerated().map { index, track in
                let parameters = AVMutableAudioMixInputParameters(track: track)
                parameters.setVolume(index == built.sound.count - 1 ? 1 : originalVolume, at: .zero)
                return parameters
            }
            audioMix = mix
        }
        let (preset, fileType) = try await format(for: built.composition, mixes: audioMix != nil)
        guard let session = AVAssetExportSession(asset: built.composition, presetName: preset) else {
            throw OfflineFileExportError.unsupportedFormat
        }
        session.audioMix = audioMix
        session.shouldOptimizeForNetworkUse = true
        let ext = fileType == .mov ? "mov" : "mp4"
        let target = folder.appendingPathComponent(
            OfflineFileExport.filename(title: video.title, fallback: video.id, fileExtension: ext))
        let states = session.states(updateInterval: 0.25)
        let observer = Task { @MainActor in
            for await state in states {
                if case .exporting(let current) = state { progress(current.fractionCompleted) }
            }
        }
        defer { observer.cancel() }
        let started = ContinuousClock.now
        try await session.export(to: target, as: fileType)
        progress(1)
        let bytes = (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let elapsed = started.duration(to: .now).components.seconds
        offlineExportLog.notice(
            "export done videoId=\(video.id, privacy: .public) plan=\(String(describing: plan), privacy: .public) preset=\(preset, privacy: .public) type=\(ext, privacy: .public) bytes=\(bytes) elapsedS=\(elapsed)"
        )
        return target
    }

    /// Copies the streams unchanged when the container allows it; a mix (or a codec MP4 and QuickTime cannot
    /// carry unchanged) is re-encoded.
    private static func format(
        for asset: AVAsset, mixes: Bool
    ) async throws -> (String, AVFileType) {
        let presets =
            mixes
            ? [AVAssetExportPresetHighestQuality] : [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
        for preset in presets {
            for fileType in [AVFileType.mp4, .mov]
            where await AVAssetExportSession.compatibility(
                ofExportPreset: preset, with: asset, outputFileType: fileType)
            {
                return (preset, fileType)
            }
        }
        throw OfflineFileExportError.unsupportedFormat
    }
}

/// The Playback options state of one shared file.
@MainActor @Observable
final class OfflineFileShareModel {
    enum Phase: Equatable {
        case idle
        case preparing(Double)
        case ready(URL)
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private var task: Task<Void, Never>?

    func prepare(keepsOriginalAudio: Bool, video: @escaping @MainActor () async throws -> Video) {
        task?.cancel()
        phase = .preparing(0)
        task = Task { [weak self] in
            do {
                let source = try await video()
                let update: @MainActor (Double) -> Void = { [weak self] value in
                    guard let self, case .preparing = self.phase else { return }
                    self.phase = .preparing(value)
                }
                let url = try await OfflineFileExporter.export(
                    source, keepsOriginalAudio: keepsOriginalAudio, progress: update)
                try Task.checkCancellation()
                self?.phase = .ready(url)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                self?.phase = .failed(error.localizedDescription)
            }
        }
    }

    /// The chosen tracks changed, the sheet closed or the user cancelled: the old file no longer applies.
    func reset() {
        task?.cancel()
        task = nil
        phase = .idle
        OfflineFileExporter.clear()
    }
}
