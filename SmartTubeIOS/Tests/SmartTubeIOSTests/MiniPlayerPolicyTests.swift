import Testing

@testable import SmartTubeIOS

/// With the mini player turned off, the player closes instead of collapsing to the bar.
@Suite("Mini-player policy")
struct MiniPlayerPolicyTests {
    @Test("A swipe-down dismissal minimizes only when the mini player is on")
    func coverDismissal() {
        #expect(
            MiniPlayerPolicy.afterCoverDismissal(miniPlayerEnabled: true, pictureInPictureActiveOrStarting: false)
                == .minimize)
        #expect(
            MiniPlayerPolicy.afterCoverDismissal(miniPlayerEnabled: false, pictureInPictureActiveOrStarting: false)
                == .close)
    }

    @Test("A cover leaving for Picture in Picture keeps playing even with the mini player off")
    func coverDismissalIntoPictureInPicture() {
        #expect(
            MiniPlayerPolicy.afterCoverDismissal(miniPlayerEnabled: false, pictureInPictureActiveOrStarting: true)
                == .minimize)
    }

    @Test("Leaving Picture in Picture lands in the mini player only when it is on")
    func pictureInPictureEnds() {
        #expect(MiniPlayerPolicy.afterPictureInPictureEnds(miniPlayerEnabled: true) == .minimize)
        #expect(MiniPlayerPolicy.afterPictureInPictureEnds(miniPlayerEnabled: false) == .close)
    }

    @Test("Turning the setting off closes only a video sitting in the mini player")
    func settingChange() {
        #expect(MiniPlayerPolicy.afterSettingChange(miniPlayerEnabled: false, isInMiniPlayer: true) == .close)
        #expect(MiniPlayerPolicy.afterSettingChange(miniPlayerEnabled: false, isInMiniPlayer: false) == nil)
        #expect(MiniPlayerPolicy.afterSettingChange(miniPlayerEnabled: true, isInMiniPlayer: true) == nil)
    }
}

#if os(iOS)
@testable import SmartTubeIOSCore

/// The store applies the policy at its three entry points (runs in the iOS Simulator only).
@MainActor
@Suite("PlayerStateStore with the mini player off")
struct PlayerStateStoreMiniPlayerTests {
    private func makeStore(miniPlayerEnabled: Bool) -> PlayerStateStore {
        let store = PlayerStateStore(api: InnerTubeAPI())
        store.vm.resetPlaybackForLoad(video: Video(id: "a", title: "a", channelTitle: "C"), incognito: false)
        store.miniPlayerEnabled = miniPlayerEnabled
        return store
    }

    @Test("A system dismissal of the full-screen player closes it", arguments: [true, false])
    func coverDismissed(miniPlayerEnabled: Bool) {
        let store = makeStore(miniPlayerEnabled: miniPlayerEnabled)
        store.expand()
        store.fullScreenCoverDismissed(requestID: store.fullScreenRequestID)
        #expect(store.presentation == (miniPlayerEnabled ? .miniPlayer : .hidden))
    }

    @Test("Leaving Picture in Picture closes the player", arguments: [true, false])
    func pictureInPictureEnded(miniPlayerEnabled: Bool) {
        let store = makeStore(miniPlayerEnabled: miniPlayerEnabled)
        store.presentation = .pictureInPicture
        store.pictureInPictureChanged(active: false)
        #expect(store.presentation == (miniPlayerEnabled ? .miniPlayer : .hidden))
    }

    @Test("Turning the setting off closes a minimized video")
    func settingTurnedOff() {
        let store = makeStore(miniPlayerEnabled: true)
        store.presentation = .miniPlayer
        store.miniPlayerEnabled = false
        #expect(store.presentation == .hidden)
    }

    @Test("Turning the setting off leaves a full-screen video alone")
    func settingTurnedOffInFullScreen() {
        let store = makeStore(miniPlayerEnabled: true)
        store.expand()
        store.miniPlayerEnabled = false
        #expect(store.presentation == .fullScreen)
    }
}
#endif
