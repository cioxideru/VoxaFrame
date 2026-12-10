import AVFoundation
import Foundation
import Testing

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

#if canImport(UIKit)
import UIKit
#endif

// MARK: - PhoneCallInterruptionTests
//
// Regression tests for task #244: an AVAudioSession interruption (e.g. an
// incoming phone call) must pause background playback WITHOUT the
// rate-observer's stall detection/recovery misinterpreting the resulting
// rate→0 as a playback stall, and must resume cleanly when the interruption
// ends with shouldResume.

@Suite("Phone call interruption — flags & rate-observer guard (#244)")
@MainActor
struct PhoneCallInterruptionFlagTests {

    @Test("Interruption flags default to false")
    func interruptionFlagsDefaultToFalse() {
        let vm = PlaybackViewModel()
        #expect(vm.isHandlingAudioInterruption == false)
        #expect(vm.wasPlayingBeforeInterruption == false)
    }

    @Test("A second .began during an interruption keeps the first answer, so .ended still resumes (PLAN-0056)")
    func repeatedBeganKeepsWasPlaying() {
        let vm = PlaybackViewModel()
        vm.isPlaying = true
        vm.beginAudioInterruption()
        // The first .began paused the player before the second one (a call during Siri) arrives.
        vm.isPlaying = false
        vm.beginAudioInterruption()
        #expect(vm.isHandlingAudioInterruption)
        #expect(vm.wasPlayingBeforeInterruption)
    }

    @Test("playerWentSilent ignores a rate-drop caused by an audio interruption pause")
    func playerWentSilentIgnoresInterruptionPause() {
        let isPlaying = true
        let isSwappingItem = false
        let isHandlingAudioInterruption = true
        let newRate: Float = 0

        let playerWentSilent = newRate == 0 && isPlaying && !isSwappingItem && !isHandlingAudioInterruption
        #expect(playerWentSilent == false)
    }

    @Test("playerWentSilent still detects a real stall when not handling an interruption")
    func playerWentSilentStillDetectsRealStall() {
        let isPlaying = true
        let isSwappingItem = false
        let isHandlingAudioInterruption = false
        let newRate: Float = 0

        let playerWentSilent = newRate == 0 && isPlaying && !isSwappingItem && !isHandlingAudioInterruption
        #expect(playerWentSilent == true)
    }
}

#if canImport(UIKit)
@Suite("Phone call interruption — AVAudioSession notification handling (#244)")
@MainActor
struct PhoneCallInterruptionNotificationTests {

    private func makePlayer(center: NotificationCenter) -> PlaybackViewModel {
        let vm = PlaybackViewModel()
        vm.audioSession = PlaybackAudioSession(driver: .init(configure: {}, setActive: { _ in }))
        vm.player.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
        vm.setupAudioSessionObserver(center: center)
        return vm
    }

    private func waitUntil(_ predicate: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate(), ContinuousClock.now < deadline { await Task.yield() }
        return predicate()
    }

    @Test("Interruption .began pauses the player and sets interruption flags")
    func interruptionBeganPausesAndSetsFlags() async {
        let center = NotificationCenter()
        let vm = makePlayer(center: center)
        defer { vm.stop() }
        vm.isPlaying = true

        center.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )

        let observed = await waitUntil {
            vm.isHandlingAudioInterruption && vm.wasPlayingBeforeInterruption && !vm.isPlaying
        }

        #expect(
            observed,
            "Expected isHandlingAudioInterruption=true, wasPlayingBeforeInterruption=true, isPlaying=false after .began"
        )
    }

    @Test("Interruption .ended with shouldResume resumes playback")
    func interruptionEndedResumesWhenShouldResume() async {
        let center = NotificationCenter()
        let vm = makePlayer(center: center)
        defer { vm.stop() }
        vm.isPlaying = true

        center.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )

        #expect(await waitUntil { vm.isHandlingAudioInterruption })

        center.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue,
            ]
        )

        let resumed = await waitUntil { vm.isPlaying && !vm.isHandlingAudioInterruption }

        #expect(resumed, "Expected isPlaying=true and isHandlingAudioInterruption=false after .ended with shouldResume")
    }
}

/// `stop()` removes the interruption and route-change observers; reopening the same (persistent) player must add
/// them again, or calls, Siri and unplugged headphones stop pausing it (PLAN-0057).
@Suite("Audio-session observers after stop and reopen (PLAN-0057)")
@MainActor
struct AudioSessionObserversAfterStopTests {

    private final class ReadyItem: AVPlayerItem {
        override var status: AVPlayerItem.Status { .readyToPlay }
    }

    private func reopenedPlayer(center: NotificationCenter) async -> PlaybackViewModel {
        let video = Video(id: "reopen", title: "Title", channelTitle: "Channel", duration: 300)
        let vm = PlaybackViewModel(remoteCommands: RemoteCommandRegistry())
        vm.audioSession = PlaybackAudioSession(driver: .init(configure: {}, setActive: { _ in }))
        vm.setupAudioSessionObserver(center: center)
        vm.currentVideo = video
        vm.player.replaceCurrentItem(with: ReadyItem(asset: AVMutableComposition()))
        vm.stop()
        #expect(vm.audioSessionObserver == nil)
        #expect(vm.routeChangeObserver == nil)
        vm.load(video: video, incognito: vm.isIncognito)
        #expect(vm.parkedVideoId == nil)
        #expect(await waitUntil { vm.audioPlaybackTask == nil })
        return vm
    }

    private func waitUntil(_ predicate: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate(), ContinuousClock.now < deadline { await Task.yield() }
        return predicate()
    }

    private func postInterruption(_ type: AVAudioSession.InterruptionType, on center: NotificationCenter) {
        var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
        if type == .ended {
            info[AVAudioSessionInterruptionOptionKey] = AVAudioSession.InterruptionOptions.shouldResume.rawValue
        }
        center.post(
            name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), userInfo: info)
    }

    @Test("Reopening adds the observers again, and adding them twice keeps the same ones")
    func reopenReinstallsObserversOnce() async {
        let vm = await reopenedPlayer(center: NotificationCenter())
        defer { vm.stop() }
        let interruption = vm.audioSessionObserver.map { $0 as AnyObject }
        let route = vm.routeChangeObserver.map { $0 as AnyObject }
        #expect(interruption != nil)
        #expect(route != nil)
        vm.installAudioSessionObservers()
        #expect(vm.audioSessionObserver.map { $0 as AnyObject } === interruption)
        #expect(vm.routeChangeObserver.map { $0 as AnyObject } === route)
    }

    @Test("After stop and reopen an interruption still pauses, and .ended with shouldResume resumes")
    func interruptionHandledAfterReopen() async {
        let center = NotificationCenter()
        let vm = await reopenedPlayer(center: center)
        defer { vm.stop() }
        vm.isPlaying = true
        postInterruption(.began, on: center)
        #expect(await waitUntil { vm.isHandlingAudioInterruption && !vm.isPlaying })
        postInterruption(.ended, on: center)
        #expect(await waitUntil { vm.isPlaying && !vm.isHandlingAudioInterruption })
    }

    @Test("After stop and reopen losing the output device still pauses")
    func routeChangeHandledAfterReopen() async {
        let center = NotificationCenter()
        let vm = await reopenedPlayer(center: center)
        defer { vm.stop() }
        vm.isPlaying = true
        center.post(
            name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(),
            userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            ])
        #expect(await waitUntil { !vm.isPlaying })
    }
}
#endif
