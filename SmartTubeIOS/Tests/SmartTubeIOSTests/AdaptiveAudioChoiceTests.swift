import Foundation
import Testing

@testable import SmartTubeIOSCore

/// The adaptive merge fallback picks one audio format; on a video with auto-dubbed
/// tracks it must keep the original voice.
@Suite("Adaptive audio choice")
struct AdaptiveAudioChoiceTests {
    private static let host = "https://rr1---sn-foo.googlevideo.com/videoplayback"

    private func audio(itag: Int, client: String, bitrate: Int, isOriginal: Bool?) -> VideoFormat {
        VideoFormat(
            label: "Audio", width: 0, height: 0, fps: 0,
            mimeType: "audio/mp4; codecs=\"mp4a.40.2\"",
            url: URL(string: "\(Self.host)?itag=\(itag)&c=\(client)&rqh=1&lang=\(isOriginal == true ? "ru" : "en")"),
            bitrate: bitrate, isOriginalAudio: isOriginal)
    }

    private func video(client: String) -> VideoFormat {
        VideoFormat(
            label: "1080p", width: 1920, height: 1080, fps: 30,
            mimeType: "video/mp4; codecs=\"avc1.640028\"",
            url: URL(string: "\(Self.host)?itag=137&c=\(client)&rqh=1"), bitrate: 3_000_000)
    }

    private func info(_ formats: [VideoFormat]) -> PlayerInfo {
        PlayerInfo(
            video: Video(id: "WamfG5QiDqQ", title: "Test", channelTitle: "Channel"),
            formats: formats, hlsURL: nil, dashURL: nil, captionTracks: [], trackingURLs: nil, endCards: [])
    }

    @Test("Original audio wins over a louder auto-dubbed track")
    func prefersOriginalAudio() {
        let dubbed = audio(itag: 140, client: "VISIONOS", bitrate: 130_000, isOriginal: false)
        let original = audio(itag: 140, client: "VISIONOS", bitrate: 129_000, isOriginal: true)
        #expect(info([video(client: "VISIONOS"), dubbed, original]).bestAdaptiveAudioURL == original.url)
    }

    @Test("Dubbed audio is used when it is the only audio")
    func fallsBackToDubbedAudio() {
        let dubbed = audio(itag: 140, client: "VISIONOS", bitrate: 130_000, isOriginal: false)
        #expect(info([video(client: "VISIONOS"), dubbed]).bestAdaptiveAudioURL == dubbed.url)
    }
}
