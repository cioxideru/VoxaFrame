import AVFoundation
import Foundation
import Testing
import UniformTypeIdentifiers

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

@Suite("Offline audio-only downloads")
struct OfflineAudioOnlyTests {
    private static func audio(
        _ id: String, language: String, bitrate: Int, original: Bool = true, bytes: Int64? = nil
    ) -> OfflineTrack {
        var track = OfflineTrack(id: id, kind: .audio, label: id, language: language)
        track.bitrate = bitrate
        track.isOriginalAudio = original
        track.estimatedBytes = bytes
        return track
    }
    private static let muxed = OfflineTrack(id: "muxed", kind: .video, label: "360p", hasAudio: true)
    private static let hls: OfflineTrack = {
        var track = OfflineTrack(id: "hls-ru", kind: .hls, label: "HLS", language: "ru")
        track.videoSize = OfflineVideoSize(width: 1280, height: 720)
        track.codec = .h264
        return track
    }()

    // MARK: Selection

    @Test func audioOnlyChoicesAreDirectAudioFilesOnly() {
        let english = Self.audio("en-low", language: "en", bitrate: 48_000)
        let catalog = [Self.muxed, Self.hls, english, .translation("ru")]
        #expect(OfflineSelection.audioOnlyChoices(in: catalog) == [english])
    }

    @Test func audioOnlyDefaultIsTheSmallestFileInThePreferredLanguage() {
        let catalog = [
            Self.muxed,
            Self.audio("en-high", language: "en", bitrate: 128_000),
            Self.audio("en-low", language: "en", bitrate: 48_000),
            Self.audio("ru-high", language: "ru", bitrate: 128_000, original: false),
            Self.audio("ru-low", language: "ru", bitrate: 64_000, original: false),
        ]
        let choices = OfflineSelection.audioOnlyChoices(in: catalog)
        #expect(OfflineSelection.preferredAudio(in: choices, language: "ru")?.id == "ru-low")
        #expect(OfflineSelection.preferredAudio(in: choices, language: nil)?.id == "en-low")
    }

    @Test func audioOnlyTracksHaveNoPictureAndKeepTheVoiceOver() throws {
        let english = Self.audio("en", language: "en", bitrate: 48_000, bytes: 4_000_000)
        let catalog = [Self.muxed, english]
        let tracks = try OfflineSelection.audioOnlyTracks(audio: english, translation: "ru", catalog: catalog)
        #expect(tracks.map(\.id) == ["en", "vot-ru"])
        #expect(!tracks.contains { [.video, .hls].contains($0.kind) })
        #expect(OfflineSelection.estimatedBytes(for: tracks) == 4_000_000)
        #expect(try OfflineSelection.audioOnlyTracks(audio: english, translation: nil, catalog: catalog) == [english])
    }

    @Test func audioOnlyTracksRefuseAPictureOrAnUnknownTrack() {
        let english = Self.audio("en", language: "en", bitrate: 48_000)
        #expect(throws: OfflineLibraryError.self) {
            try OfflineSelection.audioOnlyTracks(audio: Self.muxed, translation: nil, catalog: [Self.muxed, english])
        }
        #expect(throws: OfflineLibraryError.self) {
            try OfflineSelection.audioOnlyTracks(audio: Self.hls, translation: nil, catalog: [Self.hls])
        }
        #expect(throws: OfflineLibraryError.self) {
            try OfflineSelection.audioOnlyTracks(audio: english, translation: nil, catalog: [Self.muxed])
        }
    }

    // MARK: Local playback decision

    @Test func localSourceDecision() throws {
        #expect(
            try OfflineLocalSource.decide(isPackage: false, hasSeparateAudio: false, isAudioOnly: true) == .audioOnly)
        #expect(try OfflineLocalSource.decide(isPackage: false, hasSeparateAudio: false, isAudioOnly: false) == .file)
        #expect(
            try OfflineLocalSource.decide(isPackage: false, hasSeparateAudio: true, isAudioOnly: false) == .composed)
        #expect(try OfflineLocalSource.decide(isPackage: true, hasSeparateAudio: false, isAudioOnly: false) == .package)
        #expect(throws: OfflineLibraryError.self) {
            try OfflineLocalSource.decide(isPackage: true, hasSeparateAudio: true, isAudioOnly: false)
        }
        #expect(throws: OfflineLibraryError.self) {
            try OfflineLocalSource.decide(isPackage: false, hasSeparateAudio: true, isAudioOnly: true)
        }
        #expect(throws: OfflineLibraryError.self) {
            try OfflineLocalSource.decide(isPackage: true, hasSeparateAudio: false, isAudioOnly: true)
        }
    }

    @Test func audioOnlyFlagIsPartOfThePlaybackSource() {
        var picture = Video(id: "same", title: "Same", channelTitle: "Test")
        picture.localFileURL = URL(fileURLWithPath: "/tmp/a.m4a")
        var sound = picture
        sound.localFileIsAudioOnly = true
        #expect(sound.isLocalAudioOnly)
        #expect(!picture.isLocalAudioOnly)
        #expect(!picture.hasSamePlaybackSource(as: sound))
        var online = Video(id: "same", title: "Same", channelTitle: "Test")
        online.localFileIsAudioOnly = true
        #expect(!online.isLocalAudioOnly)
    }

    // MARK: Library presentation

    private static func entry(_ tracks: [OfflineTrack]) -> OfflineEntry {
        var entry = OfflineEntry(video: Video(id: "song", title: "Song", channelTitle: "Test"))
        entry.assets = tracks.map { OfflineAsset(track: $0, filename: "\($0.id).m4a", systemRelativePath: nil) }
        return entry
    }

    @Test func audioOnlyEntryIsPlayableAndShowsItsSize() {
        let english = Self.audio("en", language: "en", bitrate: 48_000)
        let entry = Self.entry([english, .translation("ru")])
        #expect(entry.isAudioOnly)
        #expect(OfflinePresentation.isPlayable(entry))
        #expect(OfflinePresentation.entryStatus(entry, jobs: []) == .ready)
        #expect(OfflinePresentation.savedVideoIDs([entry]) == ["song"])
        var sizes = OfflineDiskSizes()
        sizes.assets[OfflineSizes.key(videoID: "song", trackID: "en")] = 3_000_000
        sizes.assets[OfflineSizes.key(videoID: "song", trackID: "vot-ru")] = 1_000_000
        let text = OfflinePresentation.audioOnlyText(entry, sizes: sizes)
        #expect(text?.hasSuffix(OfflinePresentation.bytesText(4_000_000)) == true)
        #expect(OfflinePresentation.audioOnlyText(entry, sizes: OfflineDiskSizes()) != nil)
    }

    @Test func entryWithAPictureOrOnlyAVoiceOverIsNotAudioOnly() {
        let english = Self.audio("en", language: "en", bitrate: 48_000)
        let withPicture = Self.entry([english, Self.muxed])
        #expect(!withPicture.isAudioOnly)
        #expect(OfflinePresentation.audioOnlyText(withPicture, sizes: OfflineDiskSizes()) == nil)
        let voiceOnly = Self.entry([.translation("ru")])
        #expect(!voiceOnly.isAudioOnly)
        #expect(!OfflinePresentation.isPlayable(voiceOnly))
    }

    @Test func selectionPlaysTheChosenAudioOnlyWithoutAPicture() {
        let english = Self.audio("en", language: "en", bitrate: 48_000)
        let russian = Self.audio("ru", language: "ru", bitrate: 48_000, original: false)
        let entry = Self.entry([english, russian])
        var selection = OfflineDetailPresentation.Selection()
        selection.update(entry: entry)
        #expect(selection.video(in: entry.assets) == nil)
        #expect(selection.audioOnly(in: entry.assets)?.id == "en")
        selection.audioID = "ru"
        #expect(selection.audioOnly(in: entry.assets)?.id == "ru")
        let upgraded = Self.entry([english, russian, Self.muxed])
        #expect(selection.audioOnly(in: upgraded.assets) == nil)
        #expect(selection.video(in: upgraded.assets)?.id == "muxed")
    }

    @Test func audioOnlyPickerTellsTwoOriginalEncodingsApart() {
        let english = Locale(identifier: "en_US")
        var low = OfflineTrack(id: "low", kind: .audio, label: "English · Original · AAC 48 kbps", language: "en")
        low.isOriginalAudio = true
        var high = OfflineTrack(id: "high", kind: .audio, label: "English · Original · AAC 128 kbps", language: "en")
        high.isOriginalAudio = true
        let options = OfflineDetailPresentation.savedAudioOptions([low, high], locale: english)
        #expect(!options.contains { $0.id == nil })
        #expect(options.first { $0.id == "low" }?.label == "English · AAC 48 kbps")
        #expect(options.first { $0.id == "high" }?.label == "English · AAC 128 kbps")
        let single = OfflineDetailPresentation.savedAudioOptions([low], locale: english)
        #expect(single.map(\.label) == ["English"])
    }

    // MARK: Store, validation and playback video

    @Test func storeKeepsAnAudioOnlyEntryAndAcceptsAVideoQualityLater() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OfflineLibraryStore(directory: directory)
        let video = Video(id: "song", title: "Song", channelTitle: "Test", duration: 60)
        let english = Self.audio("en", language: "en", bitrate: 48_000)
        func save(_ tracks: [OfflineTrack]) async throws {
            let jobs = try await store.enqueue(video: video, tracks: tracks).jobs.filter { $0.state == .queued }
            for job in jobs {
                try await store.update(attempt: job.attempt, state: .downloading)
                let staged = directory.appendingPathComponent(job.attempt.uuidString + ".m4a")
                try Data([1]).write(to: staged)
                try await store.finish(attempt: job.attempt, staged: staged)
            }
        }
        try await save([english])
        let saved = try #require(try await store.snapshot().entries.first)
        #expect(saved.isAudioOnly)
        #expect(OfflinePresentation.isPlayable(saved))
        try await save([Self.muxed])
        let upgraded = try #require(try await store.snapshot().entries.first)
        #expect(!upgraded.isAudioOnly)
        #expect(Set(upgraded.assets.map(\.id)) == ["en", "muxed"])
        try await store.beginRemoval(videoID: "song", jobID: nil)
        try await store.completeRemovals()
        #expect(try await store.snapshot().entries.isEmpty)
    }

    @Test func audioFileValidatesAsAnAudioTrackButNotAsVideo() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("sound.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
        buffer.frameLength = 8_000
        try #require(buffer.floatChannelData?.pointee).initialize(repeating: 0, count: 8_000)
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        let english = Self.audio("en", language: "en", bitrate: 48_000)
        try await OfflineMedia.validate(url, track: english, systemPackage: false)
        let picture = OfflineTrack(id: "picture", kind: .video, label: "720p")
        await #expect(throws: OfflineLibraryError.self) {
            try await OfflineMedia.validate(url, track: picture, systemPackage: false)
        }
    }

    @MainActor @Test func playbackVideoForAudioOnlyCarriesTheVoiceOverAndNoPicture() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OfflineLibraryStore(directory: directory)
        let video = Video(id: "song", title: "Song", channelTitle: "Test", duration: 60)
        let english = Self.audio("en", language: "en", bitrate: 48_000)
        let jobs = try await store.enqueue(video: video, tracks: [english, .translation("ru")]).jobs
        for job in jobs {
            try await store.update(attempt: job.attempt, state: .downloading)
            let staged = directory.appendingPathComponent(job.attempt.uuidString + ".m4a")
            try Data([1]).write(to: staged)
            try await store.finish(attempt: job.attempt, staged: staged)
        }
        let entry = try #require(try await store.snapshot().entries.first)
        let sound = try #require(entry.assets.first { $0.track.kind == .audio })
        let voice = try #require(entry.assets.first { $0.track.kind == .translation })
        let transport = OfflineFakeTransport()
        defer { transport.continuation.finish() }
        let coordinator = OfflineCoordinator(
            store: store, transport: transport, resolver: OfflineFakeResolver(),
            notifications: OfflineFakeNotifications(),
            demand: PlaybackDemandCoordinator(waitForRecovery: {}, waitForBudget: {}))
        let playing = try await coordinator.playbackVideo(entry: entry, audioOnly: sound, translation: voice)
        #expect(playing.isLocalAudioOnly)
        #expect(playing.localFileURL == (try await store.fileURL(sound)))
        #expect(playing.localAudioFileURL == nil)
        #expect(playing.localTranslationLanguage == "ru")
        #expect(playing.localTranslationFileURL == (try await store.fileURL(voice)))
        let plain = try await coordinator.playbackVideo(entry: entry, audioOnly: sound, translation: nil)
        #expect(plain.localTranslationFileURL == nil)
        await #expect(throws: OfflineLibraryError.self) {
            try await coordinator.playbackVideo(entry: entry, audioOnly: voice, translation: nil)
        }
    }

    // MARK: Duration of fragmented audio

    /// YouTube's fragmented audio keeps the full length in `mdhd`; played as is, the timeline shows about twice it.
    @MainActor @Test func audioOnlyItemKeepsTheRealLengthOfFragmentedAudio() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("fragmented.m4a")
        try await FragmentedAudioFixture.write(to: url, seconds: 2, in: directory)
        let asset = AVURLAsset(url: url)
        let reported = try await asset.load(.duration).seconds
        #expect(reported > 3.5, "fixture no longer reproduces the inflated length: \(reported)")

        let item = try await OfflineMedia.audioOnlyItem(asset)

        let length = try await item.asset.load(.duration).seconds
        #expect(abs(length - 2) < 0.2, "item length \(length)")
        #expect(try await item.asset.loadTracks(withMediaType: .video).isEmpty)
    }
}

/// A fragmented AAC file whose `mvhd` and `mdhd` carry the full length, as YouTube's DASH audio does.
private enum FragmentedAudioFixture {
    static func write(to url: URL, seconds: Double, in directory: URL) async throws {
        let plain = directory.appendingPathComponent("plain.m4a")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        do {
            let file = try AVAudioFile(
                forWriting: plain,
                settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1])
            let frames = AVAudioFrameCount(44_100 * seconds)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            try file.write(from: buffer)
        }
        let source = AVURLAsset(url: plain)
        let track = try #require(try await source.loadTracks(withMediaType: .audio).first)
        let hint = try await track.load(.formatDescriptions).first
        let reader = try AVAssetReader(asset: source)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)

        let writer = AVAssetWriter(contentType: UTType.mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: 0.5, preferredTimescale: 600)
        writer.initialSegmentStartTime = .zero
        let segments = AudioSegmentCollector()
        writer.delegate = segments
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        #expect(reader.startReading())
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        while let sample = output.copyNextSampleBuffer() {
            while !input.isReadyForMoreMediaData { await Task.yield() }
            #expect(input.append(sample))
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
        var data = segments.data
        for box in ["mvhd", "mdhd"] {
            // Version 0 header: version/flags, creation, modification, timescale, then the duration.
            let body = try #require(data.range(of: Data(box.utf8))).upperBound
            #expect(data[body] == 0)
            let timescale = data[(body + 12)..<(body + 16)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let duration = UInt32(seconds * Double(timescale)).bigEndian
            data.replaceSubrange((body + 16)..<(body + 20), with: withUnsafeBytes(of: duration) { Data($0) })
        }
        try data.write(to: url)
    }
}

/// AVAssetWriter calls the delegate on its own queue; `lock` guards the collected bytes.
private final class AudioSegmentCollector: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    var data: Data { lock.withLock { bytes } }

    func assetWriter(
        _ writer: AVAssetWriter, didOutputSegmentData segmentData: Data, segmentType: AVAssetSegmentType
    ) {
        lock.withLock { bytes.append(segmentData) }
    }
}
