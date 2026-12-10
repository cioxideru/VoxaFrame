import AVFoundation
import Foundation
import Testing

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

// PLAN-0057: after mediaplaybackd dies every AVPlayer fails with -11819 until it is replaced.
// The view model rebuilds its players and reloads the current video at its position.

/// A player the media services reset has killed: AVPlayer's status and error are read-only.
private final class ResetFailedPlayer: AVPlayer {
    override var status: AVPlayer.Status { .failed }
    override var error: (any Error)? {
        NSError(domain: AVFoundationErrorDomain, code: PlaybackViewModel.mediaServicesResetErrorCode)
    }
}

private final class ReadyLocalItem: AVPlayerItem {
    override var status: AVPlayerItem.Status { .readyToPlay }
}

/// A fresh item per request, as the real offline media does: an item never moves between players.
@MainActor
private final class FreshLocalMedia: OfflineMediaPreparing {
    var items: [AVPlayerItem] = []
    var latest: AVPlayerItem? { items.last }
    func item(video: Video) throws -> AVPlayerItem {
        let item = ReadyLocalItem(asset: AVMutableComposition())
        items.append(item)
        return item
    }
}

@MainActor
private final class PlayerFactoryProbe {
    var made: [AVPlayer] = []
    var make: @MainActor () -> AVPlayer {
        {
            let player = AVPlayer()
            self.made.append(player)
            return player
        }
    }
}

@Suite("Media services reset recovery (PLAN-0057)")
@MainActor
struct MediaServicesResetTests {

    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        return condition()
    }

    private func model(factory: PlayerFactoryProbe) -> PlaybackViewModel {
        let model = PlaybackViewModel()
        model.audioSession = PlaybackAudioSession(driver: .init(configure: {}, setActive: { _ in }))
        model.mediaServicesReset.makePlayer = factory.make
        return model
    }

    private func downloadedVideo(_ id: String) -> Video {
        var video = Video(id: id, title: "Saved", channelTitle: "Test", duration: 60)
        video.localFileURL = URL(fileURLWithPath: "/saved/\(id).mp4")
        return video
    }

    private struct Playing {
        let model: PlaybackViewModel
        let media: FreshLocalMedia
        let store: VideoStateStore
    }

    /// Plays a downloaded video from `position` through the local path (no network).
    private func playing(
        _ video: Video, at position: TimeInterval, factory: PlayerFactoryProbe
    ) async -> Playing {
        let store = VideoStateStore(suiteName: "test-\(UUID().uuidString)")
        await store.save(videoId: video.id, position: position, duration: 60)
        let model = model(factory: factory)
        let media = FreshLocalMedia()
        model.offlineMedia = media
        model.offlineSponsor = NoStoredSponsorSegments()
        model.videoStates = store
        model.load(video: video, incognito: true)
        return Playing(model: model, media: media, store: store)
    }

    @Test("The reset error is recognised directly and as an underlying error")
    func recognisesResetError() {
        let reset = NSError(domain: AVFoundationErrorDomain, code: PlaybackViewModel.mediaServicesResetErrorCode)
        let wrapped = NSError(
            domain: AVFoundationErrorDomain, code: -11800,
            userInfo: [NSUnderlyingErrorKey: reset])
        #expect(PlaybackViewModel.isMediaServicesReset(reset))
        #expect(PlaybackViewModel.isMediaServicesReset(wrapped))
        #expect(PlaybackViewModel.isMediaServicesReset(MediaServicesResetError()))
        #expect(!PlaybackViewModel.isMediaServicesReset(NSError(domain: AVFoundationErrorDomain, code: -11800)))
        #expect(!PlaybackViewModel.isMediaServicesReset(URLError(.timedOut)))
        #expect(!PlaybackViewModel.isMediaServicesReset(nil))
    }

    @Test("A player failed by the reset is replaced, with a fresh voice-over player")
    func failedPlayerIsReplaced() {
        let factory = PlayerFactoryProbe()
        let model = model(factory: factory)
        defer { model.stop() }
        model.installPlayer(ResetFailedPlayer())
        let voicePlayer = model.voiceOver.testVoicePlayer

        model.mediaServicesStatusChanged(of: model.player)

        #expect(factory.made.count == 1)
        #expect(model.player === factory.made.first)
        #expect(model.player.allowsExternalPlayback)
        #expect(model.qualityManager.player === model.player)
        #expect(model.voiceOver.testVoicePlayer !== voicePlayer)
        #expect(model.voiceOver.state == .idle)
    }

    @Test("A late report from a player already replaced changes nothing")
    func stalePlayerIsIgnored() {
        let factory = PlayerFactoryProbe()
        let model = model(factory: factory)
        defer { model.stop() }
        let current = model.player

        model.mediaServicesStatusChanged(of: ResetFailedPlayer())

        #expect(factory.made.isEmpty)
        #expect(model.player === current)
    }

    @Test("Recovery reloads the current video on the new player at the position it had reached")
    func reloadsAtCurrentPosition() async {
        let factory = PlayerFactoryProbe()
        let video = downloadedVideo("mediareset1")
        let session = await playing(video, at: 30, factory: factory)
        let (model, media, store) = (session.model, session.media, session.store)
        defer { model.stop() }
        #expect(
            await eventually {
                model.player.currentItem != nil && model.player.currentItem === media.latest && model.currentTime == 30
            })
        // The stored watch state differs: the reload must resume where playback was, not there.
        await store.save(videoId: video.id, position: 50, duration: 60)

        model.handleMediaServicesReset(failedPlayer: nil)

        #expect(model.player === factory.made.first)
        #expect(
            await eventually {
                model.player.currentItem != nil && model.player.currentItem === media.latest && !model.isLoading
            })
        #expect(await eventually { model.currentTime == 30 })
        #expect(media.items.count == 2)
        #expect(model.error == nil)
    }

    @Test("A second reset before playback recovers shows Try Again, which rebuilds and reloads")
    func repeatedResetAsksTheUser() async {
        let factory = PlayerFactoryProbe()
        let video = downloadedVideo("mediareset2")
        let session = await playing(video, at: 30, factory: factory)
        let (model, media) = (session.model, session.media)
        defer { model.stop() }
        #expect(
            await eventually {
                model.player.currentItem != nil && model.player.currentItem === media.latest && !model.isLoading
            })
        model.mediaServicesReset.unconfirmedRecoveries = MediaServicesResetRecovery.maxAutomaticRecoveries

        model.handleMediaServicesReset(failedPlayer: nil)

        #expect(model.error is MediaServicesResetError)
        #expect(!model.isLoading)
        #expect(model.player.currentItem == nil)
        #expect(factory.made.count == 1)

        model.retryLoad()

        #expect(factory.made.count == 2)
        #expect(model.player === factory.made.last)
        #expect(model.mediaServicesReset.unconfirmedRecoveries == 0)
        #expect(
            await eventually {
                model.player.currentItem != nil && model.player.currentItem === media.latest && !model.isLoading
            })
        #expect(await eventually { model.currentTime == 30 })
        #expect(model.error == nil)
    }

    @Test("Without a video the reset only rebuilds the player")
    func idleModelOnlyRebuilds() {
        let factory = PlayerFactoryProbe()
        let model = model(factory: factory)
        defer { model.stop() }

        model.handleMediaServicesReset(failedPlayer: nil)

        #expect(model.player === factory.made.first)
        #expect(!model.isLoading)
        #expect(model.error == nil)
    }

    #if canImport(UIKit)
    @Test("The audio session's reset notification triggers the rebuild")
    func notificationTriggersRebuild() async {
        let factory = PlayerFactoryProbe()
        let model = model(factory: factory)
        defer { model.stop() }
        let center = NotificationCenter()
        model.setupMediaServicesResetObserver(center: center)

        center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)

        #expect(await eventually { factory.made.count == 1 })
        #expect(model.player === factory.made.first)
    }
    #endif
}

@Suite("Video player routing (PLAN-0057)")
@MainActor
struct VideoPlayerRoutingTests {
    @Test("The initial player and every replacement allow external playback")
    func everyPlayerIsConfigured() {
        let model = PlaybackViewModel()
        defer { model.stop() }
        #expect(model.player.allowsExternalPlayback)
        let replacement = AVPlayer()
        replacement.allowsExternalPlayback = false
        model.installPlayer(replacement)
        #expect(model.player === replacement)
        #expect(replacement.allowsExternalPlayback)
        #if os(iOS)
        #expect(replacement.usesExternalPlaybackWhileExternalScreenIsActive)
        #endif
    }

    #if os(iOS)
    @Test("A wired external display shows the video full screen instead of mirroring")
    func initialPlayerUsesExternalScreen() {
        let model = PlaybackViewModel()
        defer { model.stop() }
        #expect(model.player.usesExternalPlaybackWhileExternalScreenIsActive)
    }
    #endif
}
