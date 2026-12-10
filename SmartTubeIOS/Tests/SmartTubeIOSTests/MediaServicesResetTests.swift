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

/// Healthy until `isDead`: lets a test deliver transport callbacks for a player the reset just killed.
private final class DyingPlayer: AVPlayer {
    // Set once by the test on MainActor before the overrides are read there.
    nonisolated(unsafe) var isDead = false
    override var status: AVPlayer.Status { isDead ? .failed : super.status }
    override var error: (any Error)? {
        isDead ? NSError(domain: AVFoundationErrorDomain, code: PlaybackViewModel.mediaServicesResetErrorCode) : nil
    }
}

/// Never really plays and reports no periodic time. An empty test item would reach its end at once
/// (a rate drop the view model rightly settles as a pause) and its playhead stays at 0, overwriting a
/// restored position; here `rate` is only what the view model set and `currentTime` only moves by seeks.
private class QuietPlayer: AVPlayer {
    private final class Token {}
    // Written and read only on MainActor by the view model.
    nonisolated(unsafe) private var storedRate: Float = 0
    override var rate: Float {
        get { storedRate }
        set { storedRate = newValue }
    }
    override func play() { rate = 1 }
    override func pause() { rate = 0 }
    override func addPeriodicTimeObserver(
        forInterval interval: CMTime, queue: dispatch_queue_t?, using block: @escaping @Sendable (CMTime) -> Void
    ) -> Any { Token() }
    override func removeTimeObserver(_ observer: Any) {}
}

/// Holds its seeks until the test completes them, as a restoring seek still in flight.
private final class HeldSeekPlayer: QuietPlayer {
    // Written and read only on MainActor by the test and the view model.
    nonisolated(unsafe) var held: [@Sendable (Bool) -> Void] = []
    override func seek(
        to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime,
        completionHandler: @escaping @Sendable (Bool) -> Void
    ) {
        held.append(completionHandler)
    }
}

/// The first preparation answers at once; later ones wait until `release()`.
@MainActor
private final class GatedLocalMedia: OfflineMediaPreparing {
    var items: [AVPlayerItem] = []
    private(set) var isWaiting = false
    private var gate: CheckedContinuation<Void, Never>?
    func item(video: Video) async throws -> AVPlayerItem {
        if !items.isEmpty {
            isWaiting = true
            await withCheckedContinuation { gate = $0 }
            isWaiting = false
        }
        let item = ReadyLocalItem(asset: AVMutableComposition())
        items.append(item)
        return item
    }
    func release() { gate?.resume() }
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
    /// Handed out before plain players, in order.
    var queued: [AVPlayer] = []
    var make: @MainActor () -> AVPlayer {
        {
            let player = self.queued.isEmpty ? QuietPlayer() : self.queued.removeFirst()
            self.made.append(player)
            return player
        }
    }
}

/// Counts native configure/activate calls of the fake audio session driver.
private final class SessionDriverLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    var snapshot: [String] { lock.withLock { events } }
    var driver: PlaybackAudioSession.Driver {
        .init(
            configure: { self.lock.withLock { self.events.append("configure") } },
            setActive: { active in self.lock.withLock { self.events.append(active ? "activate" : "deactivate") } })
    }
}

@MainActor
private struct Playing {
    let model: PlaybackViewModel
    let media: FreshLocalMedia
    let store: VideoStateStore

    /// The latest local item is on the player and playback was started.
    @MainActor var isPlayingLatest: Bool {
        model.player.currentItem != nil && model.player.currentItem === media.latest && !model.isLoading
            && model.isPlaying
    }
}

/// Shared setup of the media services reset suites.
@MainActor
private protocol MediaServicesResetFixtures {}

extension MediaServicesResetFixtures {
    func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        return condition()
    }

    func model(
        factory: PlayerFactoryProbe,
        session: PlaybackAudioSession = PlaybackAudioSession(driver: .init(configure: {}, setActive: { _ in }))
    ) -> PlaybackViewModel {
        let model = PlaybackViewModel()
        model.installPlayer(QuietPlayer())
        model.audioSession = session
        model.mediaServicesReset.makePlayer = factory.make
        return model
    }

    func downloadedVideo(_ id: String) -> Video {
        var video = Video(id: id, title: "Saved", channelTitle: "Test", duration: 60)
        video.localFileURL = URL(fileURLWithPath: "/saved/\(id).mp4")
        return video
    }

    /// Plays a downloaded video from `position` through the local path (no network).
    func playing(
        _ video: Video, at position: TimeInterval, factory: PlayerFactoryProbe,
        session: PlaybackAudioSession = PlaybackAudioSession(driver: .init(configure: {}, setActive: { _ in }))
    ) async -> Playing {
        let store = VideoStateStore(suiteName: "test-\(UUID().uuidString)")
        await store.save(videoId: video.id, position: position, duration: 60)
        let model = model(factory: factory, session: session)
        let media = FreshLocalMedia()
        model.offlineMedia = media
        model.offlineSponsor = NoStoredSponsorSegments()
        model.videoStates = store
        model.load(video: video, incognito: true)
        let started = Playing(model: model, media: media, store: store)
        _ = await eventually { started.isPlayingLatest && model.currentTime == position }
        return started
    }
}

/// The suites share VideoPreloadCache and other app-wide caches through load, retry and stop.
@Suite("Media services reset (PLAN-0057)", .serialized)
@MainActor
struct MediaServicesResetSuites {}

extension MediaServicesResetSuites {
    @Suite("Recovery")
    @MainActor
    struct Recovery: MediaServicesResetFixtures {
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

        @Test("A reset marks the audio session: the next activation configures and activates again")
        func resetReconfiguresAudioSession() async throws {
            let log = SessionDriverLog()
            let session = PlaybackAudioSession(driver: log.driver)
            let id = session.begin()
            #expect(try await session.activate(id))
            session.markMediaServicesReset()
            #expect(try await session.activate(id))
            #expect(log.snapshot == ["configure", "activate", "configure", "activate"])
            // The mark is consumed: an ordinary repeat activation is still a no-op.
            #expect(try await session.activate(id))
            #expect(log.snapshot.count == 4)
        }

        @Test("A playing player's error replaces it and the voice-over player, then reloads at its position")
        func playingPlayerRecoversAtPosition() async {
            let factory = PlayerFactoryProbe()
            let video = downloadedVideo("mediareset1")
            let started = await playing(video, at: 30, factory: factory)
            let model = started.model
            defer { model.stop() }
            #expect(started.isPlayingLatest)
            let voicePlayer = model.voiceOver.testVoicePlayer
            // The stored watch state differs: the reload must resume where playback was, not there.
            await started.store.save(videoId: video.id, position: 50, duration: 60)

            model.handleMediaServicesReset(failedPlayer: model.player)

            #expect(model.player === factory.made.first)
            #expect(model.player.allowsExternalPlayback)
            #expect(model.qualityManager.player === model.player)
            #expect(model.voiceOver.testVoicePlayer !== voicePlayer)
            #expect(await eventually { started.isPlayingLatest })
            #expect(await eventually { model.currentTime == 30 })
            #expect(started.media.items.count == 2)
            #expect(model.error == nil)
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
            #expect(!model.mediaServicesReset.needsRebuild)
        }

        @Test(
            "The notification and the player's error of one reset recover once, in either order",
            arguments: [true, false])
        func oneResetRecoversOnce(errorFirst: Bool) async {
            let factory = PlayerFactoryProbe()
            let started = await playing(downloadedVideo("mediareset-order-\(errorFirst)"), at: 30, factory: factory)
            let model = started.model
            defer { model.stop() }
            let dead = model.player

            if errorFirst {
                model.handleMediaServicesReset(failedPlayer: dead)
                model.handleMediaServicesReset(failedPlayer: nil)
            } else {
                model.handleMediaServicesReset(failedPlayer: nil)
                model.handleMediaServicesReset(failedPlayer: dead)
            }

            #expect(factory.made.count == 1)
            #expect(model.player === factory.made.first)
            #expect(model.error == nil)
            #expect(await eventually { started.isPlayingLatest })
            #expect(started.media.items.count == 2)
            #expect(model.mediaServicesReset.unconfirmedRecoveries == 0)
        }

        @Test("The reset's own rate drop is not taken for a pause from outside")
        func rateDropBeforeResetStillRecovers() async {
            let factory = PlayerFactoryProbe()
            let started = await playing(downloadedVideo("mediareset-rate"), at: 30, factory: factory)
            let model = started.model
            defer { model.stop() }
            let dying = DyingPlayer()
            model.installPlayer(dying)
            dying.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
            model.isPlaying = true
            dying.isDead = true

            // The transport callback runs before the reset's status callback.
            model.handlePlayerRateChange(0, timeControlStatus: .paused)

            #expect(!model.playbackDemand.isPaused)
            #expect(factory.made.count == 1)
            #expect(await eventually { started.isPlayingLatest })
            #expect(await eventually { model.currentTime == 30 })
        }

        @Test(
            "Backgrounded with background playback off, a loading player waits for Try Again",
            arguments: [false, true])
        func backgroundedLoadingDefers(pauseLiftedInBackground: Bool) async {
            let factory = PlayerFactoryProbe()
            let model = model(factory: factory)
            defer { model.stop() }
            let media = FreshLocalMedia()
            model.offlineMedia = media
            model.offlineSponsor = NoStoredSponsorSegments()
            model.videoStates = VideoStateStore(suiteName: "test-\(UUID().uuidString)")
            model.settings.backgroundPlaybackEnabled = false
            model.load(video: downloadedVideo("mediareset-bg-\(pauseLiftedInBackground)"), incognito: true)
            #expect(model.isLoading)

            model.handleBackground()
            // A request in the background (an interruption ending) lifts the in-app pause, not the background one.
            if pauseLiftedInBackground { model.playbackDemand.resume() }
            model.handleMediaServicesReset(failedPlayer: nil)

            #expect(factory.made.isEmpty)
            #expect(model.mediaServicesReset.needsRebuild)
            #expect(!model.isLoading && !model.isPlaying)
            #expect(model.error is MediaServicesResetError)

            model.handleForeground()
            #expect(factory.made.isEmpty)
            model.retryLoad()

            #expect(factory.made.count == 1)
            #expect(
                await eventually { model.player.currentItem === media.latest && model.isPlaying && !model.isLoading })
        }

        @Test(
            "A translation hold recovers at once, but not after the app went to the background",
            arguments: [false, true])
        func translationHold(backgrounded: Bool) async {
            let factory = PlayerFactoryProbe()
            let started = await playing(downloadedVideo("mediareset-hold-\(backgrounded)"), at: 30, factory: factory)
            let model = started.model
            defer { model.stop() }
            model.settings.backgroundPlaybackEnabled = false
            // Yandex is preparing the translation: the video is held, not paused by the user.
            model.setPlayingForVoiceOver(false)
            if backgrounded { model.handleBackground() }

            model.handleMediaServicesReset(failedPlayer: nil)

            if backgrounded {
                #expect(factory.made.isEmpty)
                #expect(!model.isPlaying && !model.isLoading)
                #expect(model.error == nil)
                model.handleForeground()
                #expect(factory.made.isEmpty)
                model.togglePlayPause()
            }
            #expect(factory.made.count == 1)
            #expect(await eventually { started.isPlayingLatest })
            #expect(await eventually { model.currentTime == 30 })
        }

        @Test("A stopped player stays stopped while the active one recovers; it is rebuilt on its next load")
        func stoppedPlayerWaitsWhileActiveRecovers() async {
            let shared = PlaybackAudioSession(driver: .init(configure: {}, setActive: { _ in }))
            let stoppedFactory = PlayerFactoryProbe()
            let activeFactory = PlayerFactoryProbe()
            let regular = downloadedVideo("mediareset-stopped")
            let stopped = await playing(regular, at: 30, factory: stoppedFactory, session: shared)
            stopped.model.stop()
            let active = await playing(
                downloadedVideo("mediareset-active"), at: 20, factory: activeFactory, session: shared)
            defer {
                stopped.model.stop()
                active.model.stop()
            }
            #expect(active.isPlayingLatest)
            let stoppedPlayer = stopped.model.player

            stopped.model.handleMediaServicesReset(failedPlayer: nil)
            active.model.handleMediaServicesReset(failedPlayer: nil)

            #expect(stoppedFactory.made.isEmpty)
            #expect(stopped.model.player === stoppedPlayer)
            #expect(stopped.model.mediaServicesReset.needsRebuild)
            #expect(!stopped.model.isLoading && !stopped.model.isPlaying)
            #expect(stopped.media.items.count == 1)
            #expect(await eventually { active.isPlayingLatest })
            #expect(active.model.ownsPlaybackAudioSession)
            #expect(!stopped.model.ownsPlaybackAudioSession)
            #expect(stopped.media.items.count == 1)

            stopped.model.load(video: regular, incognito: true)

            #expect(stoppedFactory.made.count == 1)
            #expect(stopped.model.player === stoppedFactory.made.first)
            #expect(await eventually { stopped.isPlayingLatest })
            #expect(await eventually { stopped.model.currentTime == 30 })
            #expect(!active.model.ownsPlaybackAudioSession)
        }

        @Test("A paused player stays paused at its position; Play rebuilds it and resumes there")
        func pausedPlayerResumesOnPlay() async {
            let factory = PlayerFactoryProbe()
            let started = await playing(downloadedVideo("mediareset-paused"), at: 30, factory: factory)
            let model = started.model
            defer { model.stop() }
            model.togglePlayPause()
            #expect(!model.isPlaying)
            let pausedItem = model.player.currentItem

            model.handleMediaServicesReset(failedPlayer: nil)

            #expect(factory.made.isEmpty)
            #expect(model.player.currentItem === pausedItem)
            #expect(!model.isPlaying && !model.isLoading)
            #expect(model.currentTime == 30)

            model.togglePlayPause()

            #expect(factory.made.count == 1)
            #expect(await eventually { started.isPlayingLatest })
            #expect(await eventually { model.currentTime == 30 })
            #expect(started.media.items.count == 2)
        }

        @Test("Recovery and Try Again keep the per-video translation choice", arguments: [true, false])
        func translationChoiceSurvives(choice: Bool) async {
            let factory = PlayerFactoryProbe()
            let started = await playing(downloadedVideo("mediareset-vot-\(choice)"), at: 30, factory: factory)
            let model = started.model
            defer { model.stop() }
            model.voiceOverOverride = choice

            model.handleMediaServicesReset(failedPlayer: model.player)

            #expect(model.voiceOverOverride == choice)
            #expect(await eventually { started.isPlayingLatest })
            #expect(model.voiceOverOverride == choice)

            model.error = MediaServicesResetError()
            model.retryLoad()

            #expect(model.voiceOverOverride == choice)
            #expect(factory.made.count == 2)
        }

        @Test("Without a video the rebuild waits until the player is used")
        func idleModelDefersRebuild() {
            let factory = PlayerFactoryProbe()
            let model = model(factory: factory)
            defer { model.stop() }
            model.installPlayer(ResetFailedPlayer())

            model.mediaServicesStatusChanged(of: model.player)

            #expect(factory.made.isEmpty)
            #expect(model.mediaServicesReset.needsRebuild)
            #expect(!model.isLoading)
            #expect(model.error == nil)
        }

        #if canImport(UIKit)
        @Test("The audio session's reset notification reaches the player")
        func notificationReachesPlayer() async {
            let factory = PlayerFactoryProbe()
            let model = model(factory: factory)
            defer { model.stop() }
            let center = NotificationCenter()
            model.setupMediaServicesResetObserver(center: center)

            center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)

            #expect(await eventually { model.mediaServicesReset.needsRebuild })
            #expect(factory.made.isEmpty)
        }
        #endif
    }
}

extension MediaServicesResetSuites {
    @Suite("Resume position")
    @MainActor
    struct ResumePosition: MediaServicesResetFixtures {
        @Test("A replacement that fails before its seek keeps the position; Try Again resumes there")
        func twoFailuresKeepPosition() async {
            let factory = PlayerFactoryProbe()
            let video = downloadedVideo("mediareset2")
            let started = await playing(video, at: 30, factory: factory)
            let model = started.model
            defer { model.stop() }
            await started.store.save(videoId: video.id, position: 50, duration: 60)

            model.handleMediaServicesReset(failedPlayer: model.player)
            // The reload has cleared currentTime and has not restored the position yet.
            #expect(model.currentTime == 0)
            model.handleMediaServicesReset(failedPlayer: model.player)

            #expect(factory.made.count == 2)
            #expect(model.error is MediaServicesResetError)
            #expect(!model.isLoading)

            model.retryLoad()

            #expect(factory.made.count == 3)
            #expect(model.mediaServicesReset.unconfirmedRecoveries == 0)
            #expect(await eventually { started.isPlayingLatest })
            #expect(await eventually { model.currentTime == 30 })
            #expect(model.error == nil)
        }

        @Test(
            "A reset that interrupts the restoring seek keeps the position for the next reload",
            arguments: [false, true])
        func interruptedRestoringSeek(seekReportsFailureFirst: Bool) async {
            let factory = PlayerFactoryProbe()
            let held = HeldSeekPlayer()
            factory.queued = [held]
            let video = downloadedVideo("mediareset-seek-\(seekReportsFailureFirst)")
            let started = await playing(video, at: 30, factory: factory)
            let model = started.model
            defer { model.stop() }
            await started.store.save(videoId: video.id, position: 50, duration: 60)

            model.handleMediaServicesReset(failedPlayer: model.player)
            #expect(model.player === held)
            #expect(await eventually { !held.held.isEmpty })
            #expect(model.currentTime == 0)
            #expect(model.savedPositionToRestore == nil)
            // The dying item cancels the seek; its completion may run before or after the reset is handled.
            if seekReportsFailureFirst {
                held.held.forEach { $0(false) }
                #expect(await eventually { model.pendingSeek == nil })
            }
            model.handleMediaServicesReset(failedPlayer: held)
            if !seekReportsFailureFirst { held.held.forEach { $0(false) } }

            #expect(factory.made.count == 2)
            #expect(model.error == nil)
            #expect(await eventually { started.isPlayingLatest })
            #expect(await eventually { model.currentTime == 30 })
        }

        @Test("A restoring seek that fails after a small playhead update still resumes at the recovery position")
        func failedRestoringSeekAfterTimeUpdate() async {
            let factory = PlayerFactoryProbe()
            let held = HeldSeekPlayer()
            factory.queued = [held]
            let video = downloadedVideo("mediareset-seekfail")
            let started = await playing(video, at: 30, factory: factory)
            let model = started.model
            defer { model.stop() }
            await started.store.save(videoId: video.id, position: 50, duration: 60)

            model.handleMediaServicesReset(failedPlayer: model.player)
            #expect(await eventually { !held.held.isEmpty })
            // The periodic observer publishes the pre-seek playhead, then the dying item fails the seek.
            model.currentTime = 0.4
            held.held.forEach { $0(false) }
            #expect(await eventually { model.pendingSeek == nil })
            model.handleMediaServicesReset(failedPlayer: held)

            #expect(factory.made.count == 2)
            #expect(await eventually { started.isPlayingLatest })
            #expect(await eventually { model.currentTime == 30 })
        }

        @Test("A seek that lands confirms the position: the user's own seek replaces the recovery position")
        func landedSeekSupersedesRecoveryPosition() async {
            let factory = PlayerFactoryProbe()
            let video = downloadedVideo("mediareset-userseek")
            let started = await playing(video, at: 30, factory: factory)
            let model = started.model
            defer { model.stop() }

            model.handleMediaServicesReset(failedPlayer: model.player)
            #expect(await eventually { started.isPlayingLatest && model.currentTime == 30 })
            #expect(model.mediaServicesReset.resumePosition == nil)
            model.seek(to: 45)
            #expect(await eventually { model.currentTime == 45 && model.pendingSeek == nil })
            model.handleMediaServicesReset(failedPlayer: model.player)

            #expect(factory.made.count == 2)
            #expect(await eventually { started.isPlayingLatest })
            #expect(await eventually { model.currentTime == 45 })
        }

        @Test("A repeated load of the video being recovered is ignored and keeps the recovery position")
        func duplicateLoadDuringRecovery() async {
            let factory = PlayerFactoryProbe()
            let store = VideoStateStore(suiteName: "test-\(UUID().uuidString)")
            let video = downloadedVideo("mediareset-dup")
            await store.save(videoId: video.id, position: 30, duration: 60)
            let model = model(factory: factory)
            defer { model.stop() }
            let media = GatedLocalMedia()
            model.offlineMedia = media
            model.offlineSponsor = NoStoredSponsorSegments()
            model.videoStates = store
            model.load(video: video, incognito: true)
            #expect(await eventually { model.isPlaying && !model.isLoading && model.currentTime == 30 })
            await store.save(videoId: video.id, position: 50, duration: 60)

            model.handleMediaServicesReset(failedPlayer: model.player)
            #expect(await eventually { media.isWaiting })
            // SwiftUI re-evaluates the selection and repeats the load while the recovery prepares its item.
            model.load(video: video, incognito: true)
            #expect(model.mediaServicesReset.resumePosition?.position == 30)
            media.release()

            #expect(factory.made.count == 1)
            #expect(await eventually { model.isPlaying && !model.isLoading })
            #expect(await eventually { model.currentTime == 30 })
        }

        @Test("Loading another video drops a recovery position: returning to the first uses its saved state")
        func recoveryPositionDoesNotOutliveTheVideo() async {
            let factory = PlayerFactoryProbe()
            let held = HeldSeekPlayer()
            factory.queued = [held]
            let first = downloadedVideo("mediareset-a")
            let started = await playing(first, at: 30, factory: factory)
            let model = started.model
            defer { model.stop() }

            model.handleMediaServicesReset(failedPlayer: model.player)
            #expect(await eventually { !held.held.isEmpty })
            // The restoring seek never finished; the user moves on, and A's state changes meanwhile.
            model.load(video: downloadedVideo("mediareset-b"), incognito: true)
            #expect(await eventually { started.isPlayingLatest })
            await started.store.save(videoId: first.id, position: 50, duration: 60)
            model.load(video: first, incognito: true)

            #expect(await eventually { started.isPlayingLatest })
            #expect(await eventually { model.pendingSeek?.target == 50 })
            #expect(model.mediaServicesReset.resumePosition == nil)
        }

        @Test("Offline preparation released after recovery gave up installs nothing and plays nothing")
        func preparationAfterTerminalFailure() async {
            let factory = PlayerFactoryProbe()
            let store = VideoStateStore(suiteName: "test-\(UUID().uuidString)")
            let video = downloadedVideo("mediareset-gated")
            await store.save(videoId: video.id, position: 30, duration: 60)
            let model = model(factory: factory)
            defer { model.stop() }
            let media = GatedLocalMedia()
            model.offlineMedia = media
            model.offlineSponsor = NoStoredSponsorSegments()
            model.videoStates = store
            model.load(video: video, incognito: true)
            #expect(await eventually { model.player.currentItem != nil && model.isPlaying && !model.isLoading })

            model.handleMediaServicesReset(failedPlayer: model.player)
            #expect(await eventually { media.isWaiting })
            model.handleMediaServicesReset(failedPlayer: model.player)
            #expect(model.error is MediaServicesResetError)

            media.release()
            #expect(await eventually { media.items.count == 2 })
            // Give the released preparation every chance to continue.
            for _ in 0..<50 { await Task.yield() }

            #expect(model.player.currentItem == nil)
            #expect(!model.isPlaying && !model.isLoading)
            #expect(model.error is MediaServicesResetError)
        }

    }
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
