/// Where the player goes when it leaves full screen or Picture in Picture without the user picking a destination:
/// the mini-player bar when the setting allows it, otherwise the player closes the way its close button does.
enum MiniPlayerPolicy {
    enum Outcome: Equatable {
        /// Collapse to the mini-player bar (or stay in Picture in Picture); playback continues.
        case minimize
        /// Stop playback and hide the player.
        case close
    }

    /// A system dismissal of the full-screen cover (swipe down, interactive dismiss). While Picture in Picture is
    /// active or starting the cover leaves for PiP, so playback must go on there.
    static func afterCoverDismissal(miniPlayerEnabled: Bool, pictureInPictureActiveOrStarting: Bool) -> Outcome {
        miniPlayerEnabled || pictureInPictureActiveOrStarting ? .minimize : .close
    }

    /// Picture in Picture ended without restoring the full-screen player.
    static func afterPictureInPictureEnds(miniPlayerEnabled: Bool) -> Outcome {
        miniPlayerEnabled ? .minimize : .close
    }

    /// The setting changed; only a video sitting in the mini-player bar is affected.
    static func afterSettingChange(miniPlayerEnabled: Bool, isInMiniPlayer: Bool) -> Outcome? {
        isInMiniPlayer && !miniPlayerEnabled ? .close : nil
    }
}
