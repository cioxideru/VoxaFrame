import Foundation
import MediaPlayer
import SmartTubeIOSCore

/// The shared Now Playing center as the player writes it; tests pass a fake.
@MainActor
protocol NowPlayingInfoPublishing: AnyObject {
    var nowPlayingInfo: [String: Any]? { get set }
    var playbackState: MPNowPlayingPlaybackState { get set }
}

extension MPNowPlayingInfoCenter: NowPlayingInfoPublishing {}

/// What the lock screen, Control Center and the macOS Now Playing widget show for the playing video.
/// The system moves the progress bar on its own from the last elapsed time and rate, so both are published
/// on every change of position or speed, and `playbackState` with them (without it the system shows a
/// paused glyph and does not move the bar).
enum NowPlayingInfo {
    @MainActor static func systemCenter() -> any NowPlayingInfoPublishing { MPNowPlayingInfoCenter.default() }

    /// AVPlayer's length once the item has a finite one; until then the length from the video's metadata, so the
    /// progress bar shows from the first second. A live stream has none.
    static func duration(itemDuration: TimeInterval, video: Video) -> TimeInterval? {
        guard !video.isLive else { return nil }
        if itemDuration.isFinite, itemDuration > 0 { return itemDuration }
        guard let length = video.duration, length.isFinite, length > 0 else { return nil }
        return length
    }

    /// The rate the bar moves at: zero unless the player is meant to play and is actually advancing (not waiting
    /// for data during a stall, a seek or a stream switch).
    static func rate(isPlaying: Bool, isAdvancing: Bool, playerRate: Float) -> Double {
        isPlaying && isAdvancing ? Double(playerRate) : 0
    }

    /// The chapter at `time` and its position in the list, or nil before the first chapter starts.
    static func chapter(in chapters: [Chapter], at time: TimeInterval) -> (index: Int, chapter: Chapter)? {
        guard let index = chapters.lastIndex(where: { $0.startTime <= time }) else { return nil }
        return (index, chapters[index])
    }

    static func playbackState(hasInfo: Bool, isPlaying: Bool, isInterrupted: Bool) -> MPNowPlayingPlaybackState {
        guard hasInfo else { return .stopped }
        if isInterrupted { return .interrupted }
        return isPlaying ? .playing : .paused
    }

    /// Title, channel, live flag, position, rate, duration and the current chapter; artwork is added by the caller.
    static func metadata(
        video: Video, elapsed: TimeInterval, rate: Double, itemDuration: TimeInterval, chapters: [Chapter]
    ) -> [String: Any] {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: video.title,
            MPMediaItemPropertyArtist: video.channelTitle,
            // A saved audio-only entry has no picture; the lock screen presents it as audio.
            MPNowPlayingInfoPropertyMediaType: NSNumber(
                value: (video.isLocalAudioOnly ? MPNowPlayingInfoMediaType.audio : .video).rawValue),
            MPNowPlayingInfoPropertyIsLiveStream: NSNumber(value: video.isLive),
        ]
        setPosition(elapsed: elapsed, rate: rate, in: &info)
        info[MPMediaItemPropertyPlaybackDuration] = duration(itemDuration: itemDuration, video: video).map {
            NSNumber(value: $0)
        }
        setChapter(in: chapters, at: elapsed, in: &info)
        return info
    }

    static func setPosition(elapsed: TimeInterval, rate: Double, in info: inout [String: Any]) {
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = NSNumber(value: elapsed.isFinite ? max(0, elapsed) : 0)
        info[MPNowPlayingInfoPropertyPlaybackRate] = NSNumber(value: rate)
    }

    /// The chapter name goes on the album line, under the title and channel; number and count go with it.
    static func setChapter(in chapters: [Chapter], at time: TimeInterval, in info: inout [String: Any]) {
        let current = chapter(in: chapters, at: time)
        info[MPMediaItemPropertyAlbumTitle] = current?.chapter.title
        info[MPNowPlayingInfoPropertyChapterNumber] = current.map { NSNumber(value: $0.index) }
        info[MPNowPlayingInfoPropertyChapterCount] = chapters.isEmpty ? nil : NSNumber(value: chapters.count)
    }

    /// The chapter number already published, to publish again only when the chapter changes.
    static func publishedChapterNumber(in info: [String: Any]) -> Int? {
        (info[MPNowPlayingInfoPropertyChapterNumber] as? NSNumber)?.intValue
    }

    static func publishedRate(in info: [String: Any]) -> Double? {
        (info[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber)?.doubleValue
    }

    static func publishedDuration(in info: [String: Any]) -> Double? {
        (info[MPMediaItemPropertyPlaybackDuration] as? NSNumber)?.doubleValue
    }
}
