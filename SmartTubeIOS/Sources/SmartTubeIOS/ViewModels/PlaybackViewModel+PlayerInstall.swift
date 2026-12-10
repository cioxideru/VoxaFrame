import AVFoundation

// MARK: - Player configuration and replacement

extension PlaybackViewModel {
    /// The one place a video player gets its routing options: the initial player, a prepared Shorts
    /// player and the player rebuilt after a media services reset all pass through here.
    static func configureVideoPlayer(_ player: AVPlayer) {
        player.allowsExternalPlayback = true
        player.preventsDisplaySleepDuringVideoPlayback = true
        #if os(iOS)
        // A wired (HDMI/USB-C) display shows the video full screen instead of mirroring the
        // whole interface. AirPlay video and Picture in Picture don't depend on this flag.
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        #endif
    }

    /// Moves every observer and manager from the current player to `newPlayer`.
    /// The caller has already stopped the outgoing session's tasks and item.
    func installPlayer(_ newPlayer: AVPlayer) {
        let wasMuted = player.isMuted
        let volume = player.volume
        if let timeObserver { timeObserver.player.removeTimeObserver(timeObserver.token) }
        timeObserver = nil
        rateObserver?.invalidate()
        airPlayObserver?.invalidate()
        invalidateBufferedRangeObservers()
        player = newPlayer
        updatePlaybackDemand()
        player.isMuted = wasMuted
        player.volume = volume
        Self.configureVideoPlayer(player)
        qualityManager.player = player
        audioManager.player = player
        sponsorBlockManager.player = player
        shortsPreloader?.player = player
        setupTimeObserver()
        setupRateObserver()
        setupBufferedRangeObserver()
        refreshBufferedSpan()
        observeMediaServicesFailures(of: player)
        #if canImport(UIKit)
        setupAirPlayObserver()
        #endif
    }
}
