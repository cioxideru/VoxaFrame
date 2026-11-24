import AVFoundation
import CoreVideo
import Foundation
import Testing
import UniformTypeIdentifiers

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

@Suite("Offline file export")
struct OfflineFileExportTests {
    private func video(file: String? = "/tmp/v.mp4", audio: String? = nil, voice: String? = nil) -> Video {
        var video = Video(id: "abc", title: "Title", channelTitle: "Channel")
        video.localFileURL = file.map { URL(fileURLWithPath: $0) }
        video.localAudioFileURL = audio.map { URL(fileURLWithPath: $0) }
        video.localTranslationFileURL = voice.map { URL(fileURLWithPath: $0) }
        return video
    }

    @Test func savedFileWithSoundIsSharedAsItIs() throws {
        #expect(try OfflineFileExport.plan(for: video()) == .savedFile)
    }

    @Test func separateAudioIsRemuxed() throws {
        #expect(try OfflineFileExport.plan(for: video(audio: "/tmp/a.mp4")) == .remux)
    }

    @Test func voiceOverIsMixedWithOrWithoutSeparateAudio() throws {
        #expect(try OfflineFileExport.plan(for: video(voice: "/tmp/t.mp3")) == .mixVoiceOver)
        #expect(try OfflineFileExport.plan(for: video(audio: "/tmp/a.mp4", voice: "/tmp/t.mp3")) == .mixVoiceOver)
    }

    @Test func hlsPackageAndMissingFileAreRefused() {
        #expect(throws: OfflineFileExportError.systemPackage) {
            try OfflineFileExport.plan(for: video(file: "/tmp/v.movpkg"))
        }
        #expect(throws: OfflineFileExportError.invalidFile) { try OfflineFileExport.plan(for: video(file: nil)) }
    }

    @Test func onlyFinishedMP4VideoVariantsAreMarkedShareable() {
        func track(_ kind: OfflineTrack.Kind) -> OfflineTrack {
            OfflineTrack(id: "\(kind)", kind: kind, label: "720p", language: nil, hasAudio: kind == .hls)
        }
        #expect(OfflineFileExport.canShare(track(.video)))
        #expect(!OfflineFileExport.canShare(track(.hls)))
        #expect(OfflinePresentation.TrackBadge(track: track(.video), status: .completed).isShareable)
        #expect(!OfflinePresentation.TrackBadge(track: track(.video), status: .downloading(0.5)).isShareable)
        #expect(!OfflinePresentation.TrackBadge(track: track(.hls), status: .completed).isShareable)
        #expect(!OfflinePresentation.TrackBadge(track: track(.audio), status: .completed).isShareable)
    }

    @Test func filenameDropsForbiddenCharactersAndKeepsTheTitle() {
        #expect(
            OfflineFileExport.filename(title: "A/B: \"C\"?\n  D*|<E>", fallback: "id", fileExtension: "mp4")
                == "A B C D E.mp4")
        #expect(
            OfflineFileExport.filename(title: "Привет, мир!", fallback: "id", fileExtension: "mov")
                == "Привет, мир!.mov")
    }

    @Test func filenameFallsBackAndStaysShort() {
        #expect(OfflineFileExport.filename(title: " ... /// ", fallback: "abc", fileExtension: "mp4") == "abc.mp4")
        let long = OfflineFileExport.filename(
            title: String(repeating: "x", count: 500), fallback: "abc", fileExtension: "mp4")
        #expect(long.count == OfflineFileExport.maximumStemLength + 4)
    }
}

@MainActor @Suite("Offline file export media")
struct OfflineFileExportMediaTests {
    @Test func separateAudioIsJoinedIntoOneFileWithPictureAndSound() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pictureURL = directory.appendingPathComponent("picture.mp4")
        let soundURL = directory.appendingPathComponent("sound.m4a")
        try await Self.writePicture(to: pictureURL, frames: 30)
        try Self.writeSound(to: soundURL, seconds: 2)
        var video = Video(id: "joined", title: "Joined: video", channelTitle: "Test")
        video.localFileURL = pictureURL
        video.localAudioFileURL = soundURL
        let output = directory.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let url = try await OfflineFileExporter.write(
            video, plan: .remux, keepsOriginalAudio: true, into: output, progress: { _ in })

        #expect(url.lastPathComponent == "Joined video.mp4")
        let asset = AVURLAsset(url: url)
        #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
        #expect(try await asset.loadTracks(withMediaType: .audio).count == 1)
    }

    @Test func voiceOverIsMixedIntoTheOnlySoundTrack() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pictureURL = directory.appendingPathComponent("picture.mp4")
        let soundURL = directory.appendingPathComponent("sound.m4a")
        let voiceURL = directory.appendingPathComponent("voice.m4a")
        try await Self.writePicture(to: pictureURL, frames: 30)
        try Self.writeSound(to: soundURL, seconds: 2)
        try Self.writeSound(to: voiceURL, seconds: 2)
        var video = Video(id: "mixed", title: "Mixed", channelTitle: "Test")
        video.localFileURL = pictureURL
        video.localAudioFileURL = soundURL
        video.localTranslationFileURL = voiceURL
        let output = directory.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let url = try await OfflineFileExporter.write(
            video, plan: .mixVoiceOver, keepsOriginalAudio: true, into: output, progress: { _ in })

        let asset = AVURLAsset(url: url)
        #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
        #expect(try await asset.loadTracks(withMediaType: .audio).count == 1)
    }

    /// YouTube's fragmented MP4 keeps the full length in `mdhd`; AVFoundation then reports twice the real length.
    @Test func youTubeFragmentedVideoKeepsItsRealLength() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pictureURL = directory.appendingPathComponent("fragmented.mp4")
        let soundURL = directory.appendingPathComponent("sound.m4a")
        try await Self.writeFragmentedPicture(to: pictureURL, frames: 30)
        try Self.writeSound(to: soundURL, seconds: 2)
        let reported = try await AVURLAsset(url: pictureURL).load(.duration).seconds
        #expect(reported > 3.5, "fixture no longer reproduces the doubled length: \(reported)")
        var video = Video(id: "fragmented", title: "Fragmented", channelTitle: "Test")
        video.localFileURL = pictureURL
        video.localAudioFileURL = soundURL
        let output = directory.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let url = try await OfflineFileExporter.write(
            video, plan: .remux, keepsOriginalAudio: true, into: output, progress: { _ in })

        let asset = AVURLAsset(url: url)
        let length = try await asset.load(.duration).seconds
        #expect(abs(length - 2) < 0.2, "exported length \(length)")
        let picture = try #require(try await asset.loadTracks(withMediaType: .video).first)
        #expect(abs(try await picture.load(.timeRange).duration.seconds - 2) < 0.2)
    }

    private static func writePicture(to url: URL, frames: Int) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64,
            ])
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { await Task.yield() }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try #require(buffer)
            #expect(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 15)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }

    /// Joins AVAssetWriter's fragments into one fragmented MP4 and writes the full length into `mvhd` and `mdhd`, as
    /// YouTube's DASH files do.
    private static func writeFragmentedPicture(to url: URL, frames: Int) async throws {
        let writer = AVAssetWriter(contentType: UTType.mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: 0.5, preferredTimescale: 600)
        writer.initialSegmentStartTime = .zero
        let segments = SegmentCollector()
        writer.delegate = segments
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { await Task.yield() }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try #require(buffer)
            #expect(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 15)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
        var data = segments.data
        let seconds = Double(frames) / 15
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

    private static func writeSound(to url: URL, seconds: Double) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let file = try AVAudioFile(
            forWriting: url,
            settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1])
        let frames = AVAudioFrameCount(44_100 * seconds)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        try file.write(from: buffer)
    }
}

/// AVAssetWriter calls the delegate on its own queue; `lock` guards the collected bytes.
private final class SegmentCollector: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    var data: Data { lock.withLock { bytes } }

    func assetWriter(
        _ writer: AVAssetWriter, didOutputSegmentData segmentData: Data, segmentType: AVAssetSegmentType
    ) {
        lock.withLock { bytes.append(segmentData) }
    }
}
