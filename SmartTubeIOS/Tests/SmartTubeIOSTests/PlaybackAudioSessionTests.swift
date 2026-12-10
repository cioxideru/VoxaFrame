import AVFoundation
import Foundation
import Testing

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

// NSLock protects the event log and one-shot hook used by the synchronous fake driver.
private final class AudioSessionDriverProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    private var mainThreadCalls = 0
    private var activationHook: (@Sendable () -> Void)?

    var driver: PlaybackAudioSession.Driver {
        .init(configure: { self.record("configure") }, setActive: { self.setActive($0) })
    }

    var snapshot: [String] { lock.withLock { events } }
    var calledOnMain: Bool { lock.withLock { mainThreadCalls > 0 } }

    func onNextActivation(_ hook: @escaping @Sendable () -> Void) {
        lock.withLock { activationHook = hook }
    }

    private func record(_ event: String) {
        lock.withLock {
            events.append(event)
            if Thread.isMainThread { mainThreadCalls += 1 }
        }
    }

    private func setActive(_ active: Bool) {
        record(active ? "activate" : "deactivate")
        if active {
            let hook = lock.withLock {
                let hook = activationHook
                activationHook = nil
                return hook
            }
            hook?()
        }
    }
}

/// Stands in for the background quality upgrade: unless cancelled, it restarts the paused item.
@MainActor
private func startPendingQualityUpgrade(on vm: PlaybackViewModel) -> AsyncStream<Void>.Continuation {
    let (gate, release) = AsyncStream<Void>.makeStream()
    vm.backgroundQualityUpgradeTask = Task { @MainActor [weak vm] in
        for await _ in gate {}
        guard !Task.isCancelled else { return }
        vm?.resumePreparedItem()
    }
    return release
}

@Suite("Serialized playback audio session (PLAN-0011)")
struct PlaybackAudioSessionTests {
    @Test @MainActor func shortsTranslationScopeSurvivesSettingsUpdates() {
        var settings = AppSettings()
        settings.preferredAudioLanguage = "ru"
        settings.shortsPreferredAudioLanguage = "en"
        settings.shortsYandexVOTEnabled = true
        settings.shortsYandexVOTLivelyVoice = true
        settings.shortsYandexVOTKeepOriginalAudio = false
        settings.playbackSpeed = 1.5
        settings.shortsPlaybackSpeed = 0.75
        settings.videoGravityMode = .fill
        let regular = PlaybackViewModel(settings: settings)
        let shorts = PlaybackViewModel(settings: settings, isShortsPlayer: true)
        defer {
            regular.stop()
            shorts.stop()
        }
        #expect(regular.voiceOverTargetLanguage == "ru")
        #expect(!regular.settings.yandexVOTEnabled)
        #expect(shorts.voiceOverTargetLanguage == "en")
        #expect(shorts.settings.yandexVOTEnabled)
        #expect(shorts.settings.yandexVOTLivelyVoice)
        #expect(!shorts.settings.yandexVOTKeepOriginalAudio)
        #expect(regular.settings.playbackSpeed == 1.5)
        #expect(shorts.settings.playbackSpeed == 0.75)
        #expect(shorts.settings.videoGravityMode == .fill)

        settings.preferredAudioLanguage = "kk"
        settings.yandexVOTEnabled = true
        settings.shortsYandexVOTEnabled = false
        settings.playbackSpeed = 1.25
        settings.shortsPlaybackSpeed = 2
        regular.updateSettings(settings)
        shorts.updateSettings(settings)
        #expect(regular.voiceOverTargetLanguage == "kk")
        #expect(regular.settings.yandexVOTEnabled)
        #expect(shorts.voiceOverTargetLanguage == "en")
        #expect(!shorts.settings.yandexVOTEnabled)
        #expect(regular.settings.playbackSpeed == 1.25)
        #expect(shorts.settings.playbackSpeed == 2)
    }

    @Test @MainActor func changingSpeedWhilePausedOrAwaitingTranslationDoesNotResumeEarly() async throws {
        let vm = PlaybackViewModel(isShortsPlayer: true)
        vm.audioSession = PlaybackAudioSession(driver: AudioSessionDriverProbe().driver)
        let item = AVPlayerItem(asset: AVMutableComposition())
        vm.player.replaceCurrentItem(with: item)
        vm.beginPlaybackAudioSession()
        #expect(await vm.activatePlaybackAudioSession())
        vm.setPlaybackSpeed(0.5)
        #expect(vm.settings.playbackSpeed == 0.5)
        #expect(!vm.isPlaying)
        #expect(vm.player.rate == 0)
        #expect(vm.player.currentItem === item)

        vm.voiceOver.start(
            .init(
                videoId: "short", duration: 30, sourceLanguage: "en", targetLanguage: "ru",
                livelyVoiceToken: nil, originalAudioURL: nil, originalAudioHLSURL: nil,
                originalAudioUserAgent: "test"),
            mainPlayer: vm.player, setVideoPlaying: { [weak vm] in vm?.setPlayingForVoiceOver($0) })
        vm.setPlaybackSpeed(1.75)
        #expect(!vm.isPlaying)
        #expect(vm.player.rate == 0)
        // Cancel before the translation task can perform I/O, then exercise its normal resume path.
        vm.voiceOver.cancelAndResume()
        #expect(vm.isPlaying)
        #expect(vm.player.rate == 1.75)
        #expect(vm.player.currentItem === item)
        vm.stop()
        await vm.audioPlaybackTask?.value
    }

    @Test @MainActor func voiceOverMuteSurvivesCancellationAndReplacement() {
        let translation = VoiceOverTranslationController()
        let player = AVPlayer()
        player.volume = 0.7
        var playbackIntents: [Bool] = []
        translation.isMuted = true
        for id in ["first-short", "next-short"] {
            translation.start(
                .init(
                    videoId: id, duration: 30, sourceLanguage: "en", targetLanguage: "ru",
                    livelyVoiceToken: nil, originalAudioURL: nil, originalAudioHLSURL: nil,
                    originalAudioUserAgent: "test"),
                mainPlayer: player, setVideoPlaying: { playbackIntents.append($0) })
            #expect(translation.videoId == id)
            #expect(translation.isMuted)
            // Cancel synchronously before the translation task can start network work.
            translation.cancelAndResume()
            #expect(translation.state == .idle)
            #expect(translation.videoId == nil)
            #expect(player.volume == 0.7)
        }
        #expect(playbackIntents == [false, true, false, true])
        translation.isMuted = false
        #expect(!translation.isMuted)
    }

    @Test("Native stall recovery restores controls unless a deliberate hold intervened", arguments: [false, true])
    @MainActor func nativeResumeAfterStall(deliberateHold: Bool) async {
        let vm = PlaybackViewModel(isShortsPlayer: true)
        vm.audioSession = PlaybackAudioSession(driver: AudioSessionDriverProbe().driver)
        let item = AVPlayerItem(asset: AVMutableComposition())
        vm.player.replaceCurrentItem(with: item)
        vm.beginPlaybackAudioSession()
        #expect(await vm.activatePlaybackAudioSession())
        vm.isPlaying = true
        vm.handlePlayerRateChange(0, timeControlStatus: .waitingToPlayAtSpecifiedRate)
        #expect(!vm.isPlaying)
        #expect(vm.stallRecoveryTask != nil)
        if deliberateHold {
            vm.setPlayingForVoiceOver(false)
            #expect(vm.stallRecoveryTask == nil)
        }
        // After a hold the player only plays again when someone outside our transport starts it
        // (the Picture-in-Picture window); either way the view follows the player.
        vm.player.rate = 1
        vm.handlePlayerRateChange(1)
        #expect(vm.isPlaying)
        #expect(vm.stallRecoveryTask == nil)
        if !deliberateHold {
            vm.setPlaybackSpeed(1.5)
            #expect(vm.player.rate == 1.5)
        }
        vm.stop()
        await vm.audioPlaybackTask?.value
    }

    @Test("A pause from outside our controls stays paused; a play from outside syncs isPlaying")
    @MainActor func externalPauseAndPlay() async throws {
        let vm = PlaybackViewModel(isShortsPlayer: true)
        vm.audioSession = PlaybackAudioSession(driver: AudioSessionDriverProbe().driver)
        vm.player.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
        vm.beginPlaybackAudioSession()
        #expect(await vm.activatePlaybackAudioSession())
        vm.isPlaying = true

        let release = startPendingQualityUpgrade(on: vm)
        let upgrade = try #require(vm.backgroundQualityUpgradeTask)

        // The Picture-in-Picture pause button pauses AVPlayer directly.
        vm.player.pause()
        vm.handlePlayerRateChange(0, timeControlStatus: .paused)
        #expect(!vm.isPlaying)
        #expect(vm.stallCount == 0)
        #expect(vm.stallRecoveryTask == nil)

        // The quality upgrade is cancelled and cannot restart the paused player.
        #expect(vm.backgroundQualityUpgradeTask == nil)
        release.finish()
        await upgrade.value
        #expect(vm.player.rate == 0)
        #expect(!vm.isPlaying)

        // Its play button starts AVPlayer directly too.
        vm.player.rate = 1
        vm.handlePlayerRateChange(1)
        #expect(vm.isPlaying)
        #expect(vm.stallCount == 0)

        vm.stop()
        await vm.audioPlaybackTask?.value
    }

    @Test("A pause from outside our controls in the last second still syncs isPlaying")
    @MainActor func externalPauseNearEnd() async {
        let vm = PlaybackViewModel(isShortsPlayer: true)
        vm.audioSession = PlaybackAudioSession(driver: AudioSessionDriverProbe().driver)
        vm.player.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
        vm.beginPlaybackAudioSession()
        #expect(await vm.activatePlaybackAudioSession())
        vm.duration = 100
        vm.currentTime = 99.5
        vm.isPlaying = true

        vm.player.pause()
        vm.handlePlayerRateChange(0, timeControlStatus: .paused)
        #expect(!vm.isPlaying)
        #expect(vm.stallCount == 0)

        // A player waiting for data in the last second is the natural end, not a stall.
        vm.isPlaying = true
        vm.handlePlayerRateChange(0, timeControlStatus: .waitingToPlayAtSpecifiedRate)
        #expect(vm.isPlaying)
        #expect(vm.stallCount == 0)

        vm.stop()
        await vm.audioPlaybackTask?.value
    }

    @Test("A pause from outside our controls during a stall recovery keeps playback paused")
    @MainActor func externalPauseDuringStallRecovery() async throws {
        let vm = PlaybackViewModel(isShortsPlayer: true)
        vm.audioSession = PlaybackAudioSession(driver: AudioSessionDriverProbe().driver)
        let item = AVPlayerItem(asset: AVMutableComposition())
        vm.player.replaceCurrentItem(with: item)
        vm.beginPlaybackAudioSession()
        #expect(await vm.activatePlaybackAudioSession())
        vm.isPlaying = true

        vm.handlePlayerRateChange(0, timeControlStatus: .waitingToPlayAtSpecifiedRate)
        #expect(!vm.isPlaying)
        let recovery = try #require(vm.stallRecoveryTask)
        let recoveryGeneration = vm.stallRecoveryGeneration
        let release = startPendingQualityUpgrade(on: vm)
        let upgrade = try #require(vm.backgroundQualityUpgradeTask)

        // The Picture-in-Picture pause leaves the rate at 0; only the status changes.
        vm.player.pause()
        vm.handleTimeControlStatusChange(.paused)
        #expect(vm.stallRecoveryTask == nil)
        #expect(recovery.isCancelled)
        #expect(vm.backgroundQualityUpgradeTask == nil)
        release.finish()
        await upgrade.value

        // The recovery's deadline passes, and a seek it already issued completes.
        await recovery.value
        vm.completeStallRecoverySeek(
            generation: recoveryGeneration, item: item, expectedIsPlaying: false, recoveryCount: 1, trigger: "test")
        #expect(vm.player.rate == 0)
        #expect(!vm.isPlaying)

        vm.stop()
        await vm.audioPlaybackTask?.value
    }

    @Test("Only a player waiting for data counts as stalled")
    func rateDropIsStallOnlyWhileWaiting() {
        #expect(PlaybackViewModel.rateDropIsStall(.waitingToPlayAtSpecifiedRate))
        #expect(!PlaybackViewModel.rateDropIsStall(.paused))
        #expect(!PlaybackViewModel.rateDropIsStall(.playing))
    }

    @Test @MainActor func deferredConfigurationAndOffMainOrdering() async throws {
        let probe = AudioSessionDriverProbe()
        let session = PlaybackAudioSession(driver: probe.driver)
        #expect(probe.snapshot.isEmpty)
        let id = session.begin()
        #expect(try await session.activate(id))
        #expect(try await session.activate(id))
        #expect(probe.snapshot == ["configure", "activate"])
        #expect(try await session.activate(id, force: true))
        session.invalidate(id)
        await session.release(id)
        #expect(probe.snapshot == ["configure", "activate", "activate", "deactivate"])
        #expect(!probe.calledOnMain)
    }

    @Test("A media services reset reconfigures and reactivates the session for the same owner (PLAN-0057)")
    func mediaServicesResetReconfiguresSession() async throws {
        let probe = AudioSessionDriverProbe()
        let session = PlaybackAudioSession(driver: probe.driver)
        let id = session.begin()
        #expect(try await session.activate(id))
        session.markMediaServicesReset()
        #expect(try await session.activate(id))
        #expect(probe.snapshot == ["configure", "activate", "configure", "activate"])
        // The flag is consumed: an ordinary repeat activation is still a no-op.
        #expect(try await session.activate(id))
        #expect(probe.snapshot.count == 4)
    }

    @Test func delayedOldStopAndActivationCannotAffectNewOwner() async throws {
        let probe = AudioSessionDriverProbe()
        let session = PlaybackAudioSession(driver: probe.driver)
        let old = session.begin()
        #expect(try await session.activate(old))
        session.invalidate(old)
        let new = session.begin()
        #expect(try await session.activate(new))
        await session.release(old)
        #expect(try await session.activate(old) == false)
        #expect(session.isCurrent(new))
        #expect(probe.snapshot == ["configure", "activate", "activate"])
        await session.release(new)
    }

    @Test func cancelledBeforeNativeCallDoesNotConfigure() async throws {
        let probe = AudioSessionDriverProbe()
        let session = PlaybackAudioSession(driver: probe.driver)
        let id = session.begin()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await session.activate(id)
        }
        #expect(try await task.value == false)
        #expect(probe.snapshot.isEmpty)
    }

    @Test func stoppedReplacementBeforeActivationReleasesPreviousNativeOwner() async throws {
        let probe = AudioSessionDriverProbe()
        let session = PlaybackAudioSession(driver: probe.driver)
        let old = session.begin()
        #expect(try await session.activate(old))
        let replacement = session.begin()
        session.invalidate(replacement)
        await session.release(replacement)
        #expect(probe.snapshot == ["configure", "activate", "deactivate"])
    }

    @Test func cancellationDuringNativeActivationReleasesBeforeReplacement() async throws {
        let probe = AudioSessionDriverProbe()
        let session = PlaybackAudioSession(driver: probe.driver)
        let old = session.begin()
        probe.onNextActivation {
            withUnsafeCurrentTask { $0?.cancel() }
            session.invalidate(old)
        }
        let task = Task { try await session.activate(old) }
        #expect(try await task.value == false)
        let new = session.begin()
        #expect(try await session.activate(new))
        #expect(probe.snapshot == ["configure", "activate", "deactivate", "activate"])
        await session.release(old)
        #expect(probe.snapshot.last == "activate")
        await session.release(new)
    }

    @Test @MainActor func stoppedPendingActivationCannotResumeSameVideo() async throws {
        let probe = AudioSessionDriverProbe()
        let vm = PlaybackViewModel()
        vm.audioSession = PlaybackAudioSession(driver: probe.driver)
        vm.currentVideo = Video(id: "same", title: "Same", channelTitle: "Test")
        vm.isIncognito = true
        vm.player.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
        vm.requestAudioPlayback()
        let old = try #require(vm.audioPlaybackTask)
        #expect(!vm.isPlaying)
        vm.stop()
        let release = vm.audioPlaybackTask
        await old.value
        await release?.value
        #expect(!vm.isPlaying)
        #expect(vm.player.rate == 0)
        #expect(probe.snapshot.isEmpty)
        vm.togglePlayPause()
        await vm.audioPlaybackTask?.value
        #expect(vm.isPlaying)
        vm.stop()
        await vm.audioPlaybackTask?.value
    }

    @Test @MainActor func pauseCancelsPendingResume() async throws {
        let probe = AudioSessionDriverProbe()
        let vm = PlaybackViewModel()
        vm.audioSession = PlaybackAudioSession(driver: probe.driver)
        vm.player.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
        vm.requestAudioPlayback()
        let task = try #require(vm.audioPlaybackTask)
        vm.togglePlayPause()
        await task.value
        #expect(!vm.isPlaying)
        #expect(vm.player.rate == 0)
        #expect(probe.snapshot.isEmpty)
    }

    @Test @MainActor func cancellationInsideNativeDriverCannotStartPlayer() async {
        let probe = AudioSessionDriverProbe()
        let vm = PlaybackViewModel()
        vm.audioSession = PlaybackAudioSession(driver: probe.driver)
        vm.player.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
        probe.onNextActivation { withUnsafeCurrentTask { $0?.cancel() } }
        vm.requestAudioPlayback()
        await vm.audioPlaybackTask?.value
        #expect(!vm.isPlaying)
        #expect(vm.player.rate == 0)
        #expect(probe.snapshot == ["configure", "activate", "deactivate"])
        vm.stop()
        await vm.audioPlaybackTask?.value
    }

    @Test func replacementIntentDuringNativeCallRejectsStaleCompletion() async throws {
        let probe = AudioSessionDriverProbe()
        let session = PlaybackAudioSession(driver: probe.driver)
        let old = session.begin()
        probe.onNextActivation { _ = session.begin() }
        #expect(try await session.activate(old) == false)
        #expect(probe.snapshot == ["configure", "activate", "deactivate"])
        let latest = session.begin()
        #expect(try await session.activate(latest))
        await session.release(old)
        #expect(probe.snapshot.last == "activate")
        await session.release(latest)
    }

    @Test @MainActor func nativeFailureDoesNotPlayOrLeaveLoadingSpinner() async {
        let vm = PlaybackViewModel()
        vm.audioSession = PlaybackAudioSession(
            driver: .init(configure: {}, setActive: { _ in throw CocoaError(.featureUnsupported) }))
        vm.player.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
        vm.isLoading = true
        vm.requestAudioPlayback()
        await vm.audioPlaybackTask?.value
        #expect(vm.error != nil)
        #expect(!vm.isLoading)
        #expect(!vm.isPlaying)
        #expect(vm.audioPlaybackTask == nil)
    }

    @Test @MainActor func voiceOverCannotBypassPendingActivationOrSuspension() async {
        let probe = AudioSessionDriverProbe()
        let vm = PlaybackViewModel()
        vm.audioSession = PlaybackAudioSession(driver: probe.driver)
        vm.player.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
        vm.requestAudioPlayback()
        vm.setPlayingForVoiceOver(true)
        #expect(!vm.isPlaying)
        #expect(vm.player.rate == 0)
        await vm.audioPlaybackTask?.value
        #expect(vm.isPlaying)
        vm.suspend()
        vm.setPlayingForVoiceOver(true)
        #expect(!vm.isPlaying)
        #expect(vm.player.rate == 0)
        vm.stop()
        await vm.audioPlaybackTask?.value
    }

    @Test @MainActor func sameIntentItemReplacementPlaysAfterPendingActivation() async {
        let probe = AudioSessionDriverProbe()
        let vm = PlaybackViewModel()
        vm.audioSession = PlaybackAudioSession(driver: probe.driver)
        let video = Video(id: "replacement", title: "Replacement", channelTitle: "Test")
        vm.currentVideo = video
        vm.isIncognito = true
        vm.duration = 1
        vm.player.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
        vm.requestAudioPlayback()
        let replacement = AVPlayerItem(asset: AVMutableComposition())
        vm.player.replaceCurrentItem(with: replacement)
        vm.isLoading = true
        let info = PlayerInfo(
            video: video, formats: [], hlsURL: URL(fileURLWithPath: "/dev/null"), dashURL: nil,
            captionTracks: [], trackingURLs: nil, endCards: [])
        vm.attemptItemBecameReady(replacement, video: video, info: info, label: "test", isMuxedFallback: false)
        vm.phase2Task?.cancel()  // Cancel before yielding; the ready callback must not reach the network.
        #expect(!vm.isLoading)
        #expect(vm.lastSuccessfulStreamType == "test")
        #expect(!vm.canResumeInAudioSession)
        #expect(!vm.isPlaying)
        await vm.audioPlaybackTask?.value
        #expect(vm.player.currentItem === replacement)
        #expect(vm.isPlaying)
        #expect(vm.canResumeInAudioSession)
        vm.stop()
        await vm.audioPlaybackTask?.value
    }
}
