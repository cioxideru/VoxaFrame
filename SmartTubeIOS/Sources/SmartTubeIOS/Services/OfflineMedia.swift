import AVFoundation
import Foundation
import SmartTubeIOSCore

@MainActor
protocol OfflineMediaPreparing {
    func item(video: Video) async throws -> AVPlayerItem
}

struct OfflineMediaPreparer: OfflineMediaPreparing {
    func item(video: Video) async throws -> AVPlayerItem { try await OfflineMedia.item(video: video) }
}

/// AVFoundation loads media metadata asynchronously; no file reads run on the UI actor.
enum OfflineMedia {
    static func validate(_ url: URL, track: OfflineTrack, systemPackage: Bool) async throws {
        guard url.isFileURL else { throw OfflineLibraryError.invalidFile }
        let asset = AVURLAsset(url: url.absoluteURL)
        if systemPackage {
            guard OfflineLibraryStore.isSystemPackage(url) else { throw OfflineLibraryError.invalidFile }
            try validateOfflineCache(asset)
            return
        }
        let type: AVMediaType = [.audio, .translation].contains(track.kind) ? .audio : .video
        guard try await !asset.loadTracks(withMediaType: type).isEmpty else { throw OfflineLibraryError.invalidFile }
        if track.hasAudio {
            guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else {
                throw OfflineLibraryError.missingAudio
            }
        }
    }

    private static func validateOfflineCache(_ asset: AVURLAsset) throws {
        #if os(iOS)
        guard asset.assetCache?.isPlayableOffline == true else { throw OfflineLibraryError.invalidFile }
        #else
        throw OfflineLibraryError.invalidFile
        #endif
    }

    @MainActor static func item(video: Video) async throws -> AVPlayerItem {
        guard let url = video.localFileURL, validLocalURL(url) else { throw OfflineLibraryError.invalidFile }
        let asset = AVURLAsset(url: url)
        switch try OfflineLocalSource.decide(
            isPackage: url.pathExtension == "movpkg", hasSeparateAudio: video.localAudioFileURL != nil,
            isAudioOnly: video.localFileIsAudioOnly)
        {
        case .package:
            try validateOfflineCache(asset)
            // Choose cached audio explicitly; the online master may default to an unsaved language.
            let group = try await asset.loadMediaSelectionGroup(for: .audible)
            let item = AVPlayerItem(asset: asset)
            if let group {
                guard let option = asset.assetCache?.mediaSelectionOptions(in: group).first else {
                    throw OfflineLibraryError.missingAudio
                }
                item.select(option, in: group)
            }
            return item
        case .audioOnly:
            return try await audioOnlyItem(asset)
        case .file:
            guard try await !asset.loadTracks(withMediaType: .video).isEmpty else {
                throw OfflineLibraryError.invalidFile
            }
            return AVPlayerItem(asset: asset)
        case .composed:
            guard let audioURL = video.localAudioFileURL, validLocalURL(audioURL) else {
                throw OfflineLibraryError.invalidFile
            }
            return AVPlayerItem(
                asset: try await composition(video: asset, sound: [AVURLAsset(url: audioURL)]).composition)
        }
    }

    /// A saved audio file alone, cut to where its samples really end: YouTube's fragmented audio reports an
    /// inflated length like its video (see `mediaDuration`), and the player would show that length.
    @MainActor static func audioOnlyItem(_ asset: AVURLAsset) async throws -> AVPlayerItem {
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw OfflineLibraryError.missingAudio
        }
        let composition = AVMutableComposition()
        guard
            let composed = composition.addMutableTrack(
                withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw OfflineLibraryError.invalidFile }
        let duration = try await mediaDuration(of: track, in: asset)
        try composed.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: track, at: .zero)
        return AVPlayerItem(asset: composition)
    }

    /// Picture from `video` and the first audio track of each `sound` asset on one timeline, each cut to the
    /// picture's length. Playback and file export build their media the same way.
    @MainActor static func composition(
        video asset: AVURLAsset, sound: [AVURLAsset]
    ) async throws -> (composition: AVMutableComposition, sound: [AVMutableCompositionTrack]) {
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw OfflineLibraryError.invalidFile
        }
        let composition = AVMutableComposition()
        let videoDuration = try await mediaDuration(of: videoTrack, in: asset)
        guard
            let composedVideo = composition.addMutableTrack(
                withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw OfflineLibraryError.invalidFile }
        try composedVideo.insertTimeRange(CMTimeRange(start: .zero, duration: videoDuration), of: videoTrack, at: .zero)
        composedVideo.preferredTransform = try await videoTrack.load(.preferredTransform)
        var composedSound: [AVMutableCompositionTrack] = []
        for audio in sound {
            guard let audioTrack = try await audio.loadTracks(withMediaType: .audio).first,
                let composedAudio = composition.addMutableTrack(
                    withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw OfflineLibraryError.invalidFile }
            let audioDuration = try await mediaDuration(of: audioTrack, in: audio)
            try composedAudio.insertTimeRange(
                CMTimeRange(start: .zero, duration: CMTimeMinimum(videoDuration, audioDuration)), of: audioTrack,
                at: .zero)
            composedSound.append(composedAudio)
        }
        return (composition, composedSound)
    }

    /// YouTube's fragmented MP4 files carry the full length in `mdhd`, and AVFoundation adds the fragments to it:
    /// the asset reports twice the real length. The last sample shows where the media really ends.
    @MainActor static func mediaDuration(of track: AVAssetTrack, in asset: AVURLAsset) async throws -> CMTime {
        let reported = try await asset.load(.duration)
        guard try await track.load(.canProvideSampleCursors),
            let last = track.makeSampleCursor(presentationTimeStamp: reported)
        else { return reported }
        let end = CMTimeAdd(last.presentationTimeStamp, last.currentSampleDuration)
        guard end.isNumeric, end > .zero else { return reported }
        return CMTimeMinimum(reported, end)
    }

    static func validLocalURL(_ url: URL) -> Bool {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return OfflineLibraryStore.contains(url, in: documents.appendingPathComponent("SmartTubeOffline"))
            || OfflineLibraryStore.contains(url, in: documents.appendingPathComponent("SmartTubeDownloads"))
            || OfflineLibraryStore.isSystemPackage(url)
    }
}
