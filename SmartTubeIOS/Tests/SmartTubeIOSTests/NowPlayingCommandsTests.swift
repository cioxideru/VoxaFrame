import Foundation
import Testing

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

#if canImport(UIKit)
import MediaPlayer

// Shares RemoteCommandRegistry.shared with the other Now Playing suites.
extension NowPlayingSuites {
    /// Tests that setupRemoteCommandCenter registers next/previous track commands and
    /// that updateNowPlayingInfo correctly reflects hasNext/hasPrevious in the enabled
    /// state of those commands.
    ///
    /// Regression test for Task #233: lock screen Now Playing widget was missing
    /// next/previous buttons because nextTrackCommand / previousTrackCommand were never
    /// registered in setupRemoteCommandCenter().
    @Suite(.serialized)
    @MainActor
    struct NowPlayingCommandsTests {

        // MARK: - Next/previous command registration

        /// After setupRemoteCommandCenter(), nextTrackCommand must be registered and
        /// isEnabled must start false (no queue yet).
        @Test func nextTrackCommandRegisteredAfterSetup() {
            let vm = PlaybackViewModel()
            vm.setupRemoteCommandCenter()
            let cmd = MPRemoteCommandCenter.shared().nextTrackCommand
            // The command should exist (non-nil isEnabled is always accessible).
            // The key assertion: we successfully called addTarget without crashing —
            // verified by the fact we reached this line — and isEnabled is false
            // because hasNext defaults to false.
            #expect(cmd.isEnabled == false)
        }

        @Test func previousTrackCommandRegisteredAfterSetup() {
            let vm = PlaybackViewModel()
            vm.setupRemoteCommandCenter()
            let cmd = MPRemoteCommandCenter.shared().previousTrackCommand
            #expect(cmd.isEnabled == false)
        }

        // MARK: - isEnabled reflects hasNext / hasPrevious

        /// When hasNext is true and updateNowPlayingInfo() is called,
        /// nextTrackCommand.isEnabled must be true.
        @Test func nextTrackCommandEnabledWhenHasNext() {
            let vm = PlaybackViewModel()
            vm.setupRemoteCommandCenter()

            // Provide a minimal video so updateNowPlayingInfo() doesn't bail early.
            let video = Video(id: "testVideo", title: "Test", channelTitle: "Chan")
            vm.currentVideo = video
            vm.hasNext = true
            vm.hasPrevious = false

            vm.updateNowPlayingInfo()

            #expect(MPRemoteCommandCenter.shared().nextTrackCommand.isEnabled == true)
            #expect(MPRemoteCommandCenter.shared().previousTrackCommand.isEnabled == false)
        }

        @Test func previousTrackCommandEnabledWhenHasPrevious() {
            let vm = PlaybackViewModel()
            vm.setupRemoteCommandCenter()

            let video = Video(id: "testVideo2", title: "Test 2", channelTitle: "Chan")
            vm.currentVideo = video
            vm.hasNext = false
            vm.hasPrevious = true

            vm.updateNowPlayingInfo()

            #expect(MPRemoteCommandCenter.shared().nextTrackCommand.isEnabled == false)
            #expect(MPRemoteCommandCenter.shared().previousTrackCommand.isEnabled == true)
        }

        // MARK: - Owner-scoped handlers (PLAN-0056)

        /// Stopping the Shorts player after the main player took over must leave the main player's handlers.
        @Test func stoppingAnotherPlayerKeepsOwnerHandlers() {
            let main = PlaybackViewModel()
            let shorts = PlaybackViewModel(isShortsPlayer: true)
            shorts.setupRemoteCommandCenter()
            main.setupRemoteCommandCenter()
            shorts.stop()
            #expect(RemoteCommandRegistry.shared.owner == main.remoteCommandOwner)
            main.stop()
            #expect(RemoteCommandRegistry.shared.owner == nil)
        }

        /// Creating a player (SwiftUI may build throwaway ones) does not take over the playing player's handlers.
        @Test func creatingPlayerKeepsOwnerHandlers() {
            let main = PlaybackViewModel()
            main.setupRemoteCommandCenter()
            _ = PlaybackViewModel(isShortsPlayer: true)
            #expect(RemoteCommandRegistry.shared.owner == main.remoteCommandOwner)
            main.stop()
        }

        /// Stopping or suspending a player that does not own the lock screen keeps the owner's published metadata.
        @Test(arguments: [false, true])
        func otherPlayerKeepsOwnerNowPlayingInfo(suspends: Bool) {
            let main = PlaybackViewModel()
            let shorts = PlaybackViewModel(isShortsPlayer: true)
            shorts.currentVideo = Video(id: "shortsVideo", title: "Short", channelTitle: "Chan")
            shorts.setupRemoteCommandCenter()
            shorts.updateNowPlayingInfo()
            main.currentVideo = Video(id: "mainVideo", title: "Main", channelTitle: "Chan")
            main.setupRemoteCommandCenter()
            main.updateNowPlayingInfo()
            shorts.updateNowPlayingInfo()
            if suspends { shorts.suspend() } else { shorts.stop() }

            let published = MPNowPlayingInfoCenter.default().nowPlayingInfo
            #expect(published?[MPMediaItemPropertyTitle] as? String == "Main")
            main.stop()
            #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo == nil)
        }

        // MARK: - Artwork fetch starts on new video

        /// updateNowPlayingInfo() should set cachedArtworkVideoID when a video with a
        /// thumbnailURL is first seen, signalling a fetch was kicked off.
        @Test func artworkFetchStartedForNewVideo() {
            let vm = PlaybackViewModel()
            vm.setupRemoteCommandCenter()

            let thumbURL = URL(fileURLWithPath: "/dev/null")
            let video = Video(id: "artworkVideo", title: "Art", channelTitle: "Chan", thumbnailURL: thumbURL)
            vm.currentVideo = video
            vm.updateNowPlayingInfo()

            // cachedArtworkVideoID should be set after the first updateNowPlayingInfo call.
            #expect(vm.cachedArtworkVideoID == "artworkVideo")
        }

        /// Calling updateNowPlayingInfo() again for the same video must NOT reset
        /// cachedArtworkVideoID (i.e. the redundant-fetch guard works).
        @Test func artworkFetchNotRestartedForSameVideo() {
            let vm = PlaybackViewModel()
            vm.setupRemoteCommandCenter()

            let thumbURL = URL(fileURLWithPath: "/dev/null")
            let video = Video(id: "sameVideo", title: "Same", channelTitle: "Chan", thumbnailURL: thumbURL)
            vm.currentVideo = video

            vm.updateNowPlayingInfo()
            // Simulate the fetch completing and setting cachedArtwork.
            vm.cachedArtwork = UIImage()

            vm.updateNowPlayingInfo()
            // cachedArtwork must still be non-nil (was not reset to nil on the second call).
            #expect(vm.cachedArtwork != nil)
            #expect(vm.cachedArtworkVideoID == "sameVideo")
        }
    }
}
#endif
