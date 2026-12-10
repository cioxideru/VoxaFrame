import AVFoundation
import Foundation
import MediaPlayer
import Testing

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

/// Suites that make a player the owner of `RemoteCommandRegistry.shared` run under this parent.
@Suite(.serialized) enum NowPlayingSuites {}

@MainActor
final class FakeNowPlayingCenter: NowPlayingInfoPublishing {
    var nowPlayingInfo: [String: Any]? {
        didSet { writes += 1 }
    }
    var playbackState: MPNowPlayingPlaybackState = .unknown
    private(set) var writes = 0

    func number(_ key: String) -> Double? { (nowPlayingInfo?[key] as? NSNumber)?.doubleValue }
    var elapsed: Double? { number(MPNowPlayingInfoPropertyElapsedPlaybackTime) }
    var rate: Double? { number(MPNowPlayingInfoPropertyPlaybackRate) }
    var duration: Double? { number(MPMediaItemPropertyPlaybackDuration) }
    var chapterTitle: String? { nowPlayingInfo?[MPMediaItemPropertyAlbumTitle] as? String }
}

private final class NowPlayingReadyItem: AVPlayerItem {
    override var status: AVPlayerItem.Status { .readyToPlay }
}

/// An HLS item whose length is unknown at readyToPlay and arrives later through KVO.
private final class LateDurationItem: AVPlayerItem {
    // Written only by the test on the main actor; KVO reads it synchronously inside that same write.
    nonisolated(unsafe) private var reported = CMTime.invalid
    override var duration: CMTime { reported }

    func deliver(seconds: Double) {
        willChangeValue(forKey: "duration")
        reported = CMTime(seconds: seconds, preferredTimescale: 600)
        didChangeValue(forKey: "duration")
    }
}

// MARK: - The published dictionary

struct NowPlayingInfoBuilderTests {
    private let chapters = [
        Chapter(title: "Intro", startTime: 0),
        Chapter(title: "Setup", startTime: 60),
        Chapter(title: "Results", startTime: 300),
    ]

    @Test func durationComesFromMetadataUntilTheItemHasOne() {
        let video = Video(id: "v", title: "T", channelTitle: "C", duration: 1022)
        #expect(NowPlayingInfo.duration(itemDuration: 0, video: video) == 1022)
        #expect(NowPlayingInfo.duration(itemDuration: .nan, video: video) == 1022)
        #expect(NowPlayingInfo.duration(itemDuration: 1021.6, video: video) == 1021.6)
    }

    @Test func liveStreamAndUnknownLengthPublishNoDuration() {
        let live = Video(id: "l", title: "T", channelTitle: "C", duration: 3600, isLive: true)
        #expect(NowPlayingInfo.duration(itemDuration: 0, video: live) == nil)
        let unknown = Video(id: "u", title: "T", channelTitle: "C")
        #expect(NowPlayingInfo.duration(itemDuration: 0, video: unknown) == nil)
    }

    @Test func rateIsZeroUnlessPlayingAndAdvancing() {
        #expect(NowPlayingInfo.rate(isPlaying: true, isAdvancing: true, playerRate: 1.5) == 1.5)
        #expect(NowPlayingInfo.rate(isPlaying: true, isAdvancing: false, playerRate: 1) == 0)
        #expect(NowPlayingInfo.rate(isPlaying: false, isAdvancing: true, playerRate: 1) == 0)
    }

    @Test func playbackStateFollowsInfoInterruptionAndPlaying() {
        #expect(NowPlayingInfo.playbackState(hasInfo: false, isPlaying: true, isInterrupted: false) == .stopped)
        #expect(NowPlayingInfo.playbackState(hasInfo: true, isPlaying: false, isInterrupted: true) == .interrupted)
        #expect(NowPlayingInfo.playbackState(hasInfo: true, isPlaying: true, isInterrupted: false) == .playing)
        #expect(NowPlayingInfo.playbackState(hasInfo: true, isPlaying: false, isInterrupted: false) == .paused)
    }

    @Test func metadataKeepsTitleAndChannelAndAddsTheChapter() {
        let video = Video(id: "v", title: "Title", channelTitle: "Channel", duration: 600)
        let info = NowPlayingInfo.metadata(video: video, elapsed: 75, rate: 1, itemDuration: 0, chapters: chapters)
        #expect(info[MPMediaItemPropertyTitle] as? String == "Title")
        #expect(info[MPMediaItemPropertyArtist] as? String == "Channel")
        #expect(info[MPMediaItemPropertyAlbumTitle] as? String == "Setup")
        #expect(NowPlayingInfo.publishedChapterNumber(in: info) == 1)
        #expect((info[MPNowPlayingInfoPropertyChapterCount] as? NSNumber)?.intValue == 3)
        #expect(NowPlayingInfo.publishedDuration(in: info) == 600)
        #expect((info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? NSNumber)?.doubleValue == 75)
    }

    @Test func noChapterBeforeTheFirstOneStartsOrWithoutChapters() {
        var info: [String: Any] = [:]
        NowPlayingInfo.setChapter(in: chapters, at: 400, in: &info)
        #expect(info[MPMediaItemPropertyAlbumTitle] as? String == "Results")
        NowPlayingInfo.setChapter(in: [Chapter(title: "Late", startTime: 30)], at: 10, in: &info)
        #expect(info[MPMediaItemPropertyAlbumTitle] == nil)
        #expect(info[MPNowPlayingInfoPropertyChapterNumber] == nil)
        NowPlayingInfo.setChapter(in: [], at: 10, in: &info)
        #expect(info[MPNowPlayingInfoPropertyChapterCount] == nil)
    }
}

// MARK: - What the player publishes and when

extension NowPlayingSuites {
    @Suite(.serialized)
    @MainActor
    struct PlayerNowPlayingTests {
        private func makeOwner(
            video: Video = Video(id: "v", title: "Title", channelTitle: "Channel", duration: 900)
        ) -> (PlaybackViewModel, FakeNowPlayingCenter) {
            let model = PlaybackViewModel(remoteCommands: RemoteCommandRegistry())
            let center = FakeNowPlayingCenter()
            model.nowPlayingCenter = center
            model.currentVideo = video
            model.remoteCommands.install(owner: model.remoteCommandOwner) { [] }
            return (model, center)
        }

        private func release(_ model: PlaybackViewModel) {
            model.remoteCommands.release(owner: model.remoteCommandOwner)
        }

        @Test func startPublishesMetadataLengthPositionAndPausedState() {
            let (model, center) = makeOwner()
            defer { release(model) }
            model.updateNowPlayingInfo()
            #expect(center.duration == 900)
            #expect(center.elapsed == 0)
            #expect(center.rate == 0)
            #expect(center.playbackState == .paused)
        }

        @Test func itemLengthReplacesMetadataLengthWhenItArrives() {
            let (model, center) = makeOwner()
            defer { release(model) }
            model.updateNowPlayingInfo()
            model.duration = 897.4
            #expect(center.duration == 897.4)
        }

        @Test func lateItemDurationReplacesTheMetadataLength() async {
            let (model, center) = makeOwner()
            defer { release(model) }
            let item = LateDurationItem(url: URL(fileURLWithPath: "/nonexistent/late.m3u8"))
            model.player.replaceCurrentItem(with: item)
            model.duration = 900  // loading starts with the metadata length
            model.updateNowPlayingInfo()
            model.updateInitialItemDuration(item)
            #expect(center.duration == 900)
            item.deliver(seconds: 897.4)
            #expect(await eventually { center.duration == 897.4 })
            #expect(model.duration == 897.4)
        }

        @Test func completedSeekPublishesTheNewPosition() {
            let (model, center) = makeOwner()
            defer { release(model) }
            let item = AVPlayerItem(url: URL(fileURLWithPath: "/nonexistent/now-playing.mp4"))
            model.player.replaceCurrentItem(with: item)
            model.updateNowPlayingInfo()
            model.seekGeneration += 1
            model.completeSeek(generation: model.seekGeneration, item: item, time: 42, finished: true)
            #expect(center.elapsed == 42)
        }

        @Test func sponsorSkipPublishesTheNewPosition() {
            let (model, center) = makeOwner()
            defer { release(model) }
            model.updateNowPlayingInfo()
            model.snapCurrentTime(to: 135)
            #expect(center.elapsed == 135)
        }

        @Test func chapterIsPublishedOnlyWhenItChanges() {
            let (model, center) = makeOwner()
            defer { release(model) }
            model.updateNowPlayingInfo()
            model.chapters = [Chapter(title: "Intro", startTime: 0), Chapter(title: "Main", startTime: 60)]
            #expect(center.chapterTitle == "Intro")
            let writes = center.writes
            model.currentTime = 10
            model.currentTime = 30
            #expect(center.writes == writes)
            model.currentTime = 61
            #expect(center.chapterTitle == "Main")
            #expect(center.writes == writes + 1)
        }

        @Test func rateChangeIsPublishedOnlyWhenTheLockScreenDiffers() {
            let (model, center) = makeOwner()
            defer { release(model) }
            model.updateNowPlayingInfo()
            let writes = center.writes
            model.handlePlayerRateChange(0, timeControlStatus: .paused)
            #expect(center.writes == writes)
            model.nowPlayingInfoCache[MPNowPlayingInfoPropertyPlaybackRate] = NSNumber(value: 1.0)
            model.handlePlayerRateChange(0, timeControlStatus: .paused)
            #expect(center.writes == writes + 1)
            #expect(center.rate == 0)
        }

        @Test func interruptionStateIsPublishedAndClearedOnStop() {
            let (model, center) = makeOwner()
            defer { release(model) }
            model.updateNowPlayingInfo()
            model.beginAudioInterruption()
            model.updateNowPlayingPlayback()
            #expect(center.playbackState == .interrupted)
            model.clearNowPlayingInfo()
            #expect(center.nowPlayingInfo == nil)
            #expect(center.playbackState == .stopped)
        }

        @Test func nothingIsPublishedAfterClearing() {
            let (model, center) = makeOwner()
            defer { release(model) }
            model.updateNowPlayingInfo()
            model.clearNowPlayingInfo()
            let writes = center.writes
            model.updateNowPlayingPlayback()
            model.snapCurrentTime(to: 5)
            #expect(center.writes == writes)
            #expect(center.nowPlayingInfo == nil)
        }

        @Test func reopeningAParkedVideoPublishesItsInfoAgain() {
            let video = Video(id: "parked", title: "Parked", channelTitle: "Channel", duration: 300)
            let (model, center) = makeOwner(video: video)
            defer {
                model.stop()
                release(model)
            }
            model.audioSession = PlaybackAudioSession(driver: .init(configure: {}, setActive: { _ in }))
            model.player.replaceCurrentItem(with: NowPlayingReadyItem(url: URL(fileURLWithPath: "/nonexistent/p.mp4")))
            model.updateNowPlayingInfo()
            model.stop()
            #expect(model.parkedVideoId == video.id)
            #expect(center.nowPlayingInfo == nil)
            model.load(video: video, incognito: model.isIncognito)
            #expect(model.parkedVideoId == nil)
            #expect(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String == "Parked")
            #expect(center.duration == 300)
        }

        /// A parked reopen skips the loading path, so it must restore the rate observer `stop()` removed: player
        /// rate changes (playback starting after buffering, speed changes) and play/pause still reach the lock screen.
        @Test func reopeningAParkedVideoKeepsPublishingRateChanges() async {
            let video = Video(id: "parked-rate", title: "Parked", channelTitle: "Channel", duration: 300)
            let (model, center) = makeOwner(video: video)
            defer {
                model.stop()
                release(model)
            }
            model.audioSession = PlaybackAudioSession(driver: .init(configure: {}, setActive: { _ in }))
            model.player.replaceCurrentItem(with: NowPlayingReadyItem(url: URL(fileURLWithPath: "/nonexistent/r.mp4")))
            model.updateNowPlayingInfo()
            model.stop()
            #expect(model.rateObserver == nil)
            model.load(video: video, incognito: model.isIncognito)
            #expect(model.rateObserver != nil)
            // Let the reopen's own audio-session start finish (it publishes too) before checking the observer.
            #expect(await eventually { model.audioPlaybackTask == nil })

            // A rate the lock screen no longer matches (published before the player changed speed or started):
            // the player's own rate change must republish it.
            model.nowPlayingInfoCache[MPNowPlayingInfoPropertyPlaybackRate] = NSNumber(value: 1.5)
            let writes = center.writes
            model.player.rate = 2
            model.player.rate = 0
            #expect(await eventually { center.writes > writes && center.rate == model.nowPlayingRate })

            model.isPlaying = true
            model.togglePlayPause()
            #expect(center.playbackState == .paused)
            #expect(center.rate == 0)
        }

        private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(3)
            while !condition(), ContinuousClock.now < deadline { await Task.yield() }
            return condition()
        }

        @Test func onlyTheLockScreenOwnerWritesTheSharedInfo() {
            let (owner, center) = makeOwner()
            defer { release(owner) }
            let other = PlaybackViewModel(remoteCommands: owner.remoteCommands)
            let otherCenter = FakeNowPlayingCenter()
            other.nowPlayingCenter = otherCenter
            other.currentVideo = Video(id: "s", title: "Short", channelTitle: "C", duration: 30)
            owner.updateNowPlayingInfo()
            other.updateNowPlayingInfo()
            other.snapCurrentTime(to: 12)
            #expect(otherCenter.writes == 0)
            #expect(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String == "Title")
        }
    }
}
