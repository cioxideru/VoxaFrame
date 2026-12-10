import AVFoundation
import MediaPlayer
import SmartTubeIOSCore
import os

#if canImport(UIKit)
import UIKit
#endif

private let playerLog = ViewModelLogger(category: "Player")

// File-scope factory — deliberately nonisolated so MPMediaItemArtwork can invoke the
// returned closure from MediaPlayer's internal serial queue without triggering the
// Swift 6 actor-isolation assertion (_swift_task_checkIsolatedSwift → EXC_BREAKPOINT).
// An inline closure defined inside a @MainActor method inherits @MainActor isolation
// even when it only captures a value-type snapshot; extracting it here breaks that.
#if canImport(UIKit)
private func makeNonisolatedArtworkProvider(image: UIImage) -> (CGSize) -> UIImage {
    { _ in image }
}
#endif

// MARK: - Audio interruption state

extension PlaybackViewModel {
    /// Marks an audio interruption as started. The system can send a second `.began` (a call during Siri) while the
    /// first is still being handled; by then `isPlaying` is already false, so only the first one records it.
    func beginAudioInterruption() {
        if !isHandlingAudioInterruption {
            wasPlayingBeforeInterruption = isPlaying
        }
        isHandlingAudioInterruption = true
    }

    /// `stop()` removes the interruption and route-change observers and `init` adds them only once, so every
    /// playback start adds them again; an observer that is still installed stays as it is.
    func installAudioSessionObservers() {
        #if canImport(UIKit)
        if audioSessionObserver == nil { setupAudioSessionObserver(center: audioSessionNotificationCenter) }
        if routeChangeObserver == nil { setupRouteChangeObserver() }
        #endif
    }
}

// MARK: - Now Playing (lock screen + Dynamic Island)

#if canImport(UIKit)
extension PlaybackViewModel {

    func setupAudioSessionObserver(center: NotificationCenter = .default) {
        if let audioSessionObserver { audioSessionNotificationCenter.removeObserver(audioSessionObserver) }
        // The route-change observer lives on the same center, so it moves with it.
        let movesRouteObserver = routeChangeObserver != nil && audioSessionNotificationCenter !== center
        if movesRouteObserver, let routeChangeObserver {
            audioSessionNotificationCenter.removeObserver(routeChangeObserver)
            self.routeChangeObserver = nil
        }
        audioSessionNotificationCenter = center
        if movesRouteObserver { setupRouteChangeObserver() }
        audioSessionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            guard let self,
                let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                let type = AVAudioSession.InterruptionType(rawValue: typeValue)
            else { return }
            switch type {
            case .began:
                // System (phone call, Siri, etc.) took the audio session — note we
                // were playing so we can resume when it ends.
                playerLog.notice("[interruption] began — pausing player")
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.beginAudioInterruption()
                    self.cancelStallRecovery()
                    self.cancelBackgroundQualityUpgrade()
                    self.playbackDemand.pause()
                    self.cancelPendingAudioPlayback()
                    self.player.pause()
                    self.isPlaying = false
                    self.updateNowPlayingPlayback()
                }
            case .ended:
                let optionsValue = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                playerLog.notice("[interruption] ended — shouldResume=\(options.contains(.shouldResume))")
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if options.contains(.shouldResume) && self.wasPlayingBeforeInterruption {
                        self.requestAudioPlayback()
                    }
                    self.isHandlingAudioInterruption = false
                    self.wasPlayingBeforeInterruption = false
                    // Leaves the interrupted state on the lock screen whether or not playback resumes.
                    self.updateNowPlayingPlayback()
                }
            @unknown default:
                break
            }
        }
    }

    /// Headphones unplugged (or another output vanished): AVPlayer pauses itself. Treat it as
    /// a deliberate pause so stall recovery doesn't resume playback on the speaker.
    /// Needs a device check: the Simulator has no wired/Bluetooth route to remove.
    func setupRouteChangeObserver() {
        if let routeChangeObserver { audioSessionNotificationCenter.removeObserver(routeChangeObserver) }
        routeChangeObserver = audioSessionNotificationCenter.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            guard self != nil,
                let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable
            else { return }
            playerLog.notice("[routeChange] old output device unavailable — pausing without stall recovery")
            Task { @MainActor [weak self] in
                self?.handleAudioOutputLost()
            }
        }
    }

    /// Adds the thumbnail to `nowPlayingInfoCache`; the caller publishes it.
    func updateNowPlayingArtwork(for video: Video) {
        // Artwork — capture the current image by value so the MPMediaItemArtwork closure
        // never captures self. MediaPlayer calls the closure on its private serial queue;
        // capturing self (a @MainActor-isolated type) causes Swift 6 to assert actor
        // isolation via dispatch_assert_queue and throw EXC_BREAKPOINT (fix238).
        // NowPlayingArtwork: a local start uses only the cover saved with the entry, under its own identity.
        let source = NowPlayingArtwork.source(for: video)
        if source == nil, video.isDownloaded {
            cachedArtwork = nil
            cachedArtworkVideoID = nil
        }
        guard let source else { return }
        let artworkKey = source.key
        let thumbURL = source.url
        let snapshot: UIImage = cachedArtworkVideoID == artworkKey ? cachedArtwork ?? UIImage() : UIImage()
        nowPlayingInfoCache[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(
            boundsSize: CGSize(width: 600, height: 600),
            requestHandler: makeNonisolatedArtworkProvider(image: snapshot))

        // Kick off fetch only when the artwork changes to avoid redundant network hits.
        // URLSession reads a saved file:// cover off the main actor too.
        guard cachedArtworkVideoID != artworkKey else { return }
        cachedArtworkVideoID = artworkKey
        cachedArtwork = nil
        Task { [weak self, url = thumbURL, videoID = artworkKey] in
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                let image = UIImage(data: data)
            else { return }
            await MainActor.run { [weak self] in
                guard let self, self.cachedArtworkVideoID == videoID else { return }
                self.cachedArtwork = image
                // Update the artwork key in the cache with the real image. Use the
                // nonisolated factory so MediaPlayer can call the closure from its
                // internal background queue without hitting the Swift 6 actor-isolation
                // assertion (same fix as the initial artwork registration above).
                self.nowPlayingInfoCache[MPMediaItemPropertyArtwork] =
                    MPMediaItemArtwork(
                        boundsSize: image.size,
                        requestHandler: makeNonisolatedArtworkProvider(image: image))
                self.setNowPlayingInfo(self.nowPlayingInfoCache)
            }
        }
    }
}
#endif

// MARK: - Now Playing info (every platform with MediaPlayer, so the package tests cover it)

extension PlaybackViewModel {

    func setupRemoteCommandCenter() {
        let center = MPRemoteCommandCenter.shared()
        center.nextTrackCommand.isEnabled = hasNext
        center.previousTrackCommand.isEnabled = hasPrevious
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.preferredIntervals = [10]
        // Installing replaces the handlers of whichever player owned them (this one included), so calling this
        // again (early in loadAsync and at readyToPlay) never accumulates duplicates.
        remoteCommands.install(owner: remoteCommandOwner) {
            [
                Self.register(center.playCommand) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, player.currentItem != nil else { return }
                        parkedResourceCleanup.cancel()
                        parkedVideoId = nil
                        requestAudioPlayback()
                    }
                    return .success
                },
                Self.register(center.pauseCommand) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.cancelStallRecovery()
                        self?.cancelBackgroundQualityUpgrade()
                        self?.playbackDemand.pause()
                        self?.cancelPendingAudioPlayback()
                        self?.player.pause()
                        self?.isPlaying = false
                        self?.updateNowPlayingPlayback()
                    }
                    return .success
                },
                Self.register(center.togglePlayPauseCommand) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.togglePlayPause() }
                    return .success
                },
                Self.register(center.skipForwardCommand) { [weak self] event in
                    let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
                    Task { @MainActor [weak self] in self?.seekRelative(seconds: interval) }
                    return .success
                },
                Self.register(center.skipBackwardCommand) { [weak self] event in
                    let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
                    Task { @MainActor [weak self] in self?.seekRelative(seconds: -interval) }
                    return .success
                },
                Self.register(center.changePlaybackPositionCommand) { [weak self] event in
                    let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime ?? 0
                    Task { @MainActor [weak self] in self?.seek(to: position) }
                    return .success
                },
                Self.register(center.nextTrackCommand) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.playNext() }
                    return .success
                },
                Self.register(center.previousTrackCommand) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.playPrevious() }
                    return .success
                },
            ]
        }
        // Metadata written while another player owned the lock screen stayed in the cache.
        if !nowPlayingInfoCache.isEmpty { setNowPlayingInfo(nowPlayingInfoCache) }
    }

    // Nonisolated: MediaPlayer calls handlers off the main actor; each one hops to it with a Task.
    nonisolated private static func register(
        _ command: MPRemoteCommand,
        handler: @escaping @Sendable (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus
    ) -> RemoteCommandRegistration {
        let target = command.addTarget(handler: handler)
        return RemoteCommandRegistration { command.removeTarget(target) }
    }

    /// Only the player whose handlers are installed shows on the lock screen; the others keep their cache.
    var ownsLockScreen: Bool { remoteCommands.owner == remoteCommandOwner }

    /// Removes this player's lock-screen handlers; another player's handlers stay.
    nonisolated func releaseRemoteCommands() {
        remoteCommands.release(owner: remoteCommandOwner)
    }

    /// The position the player is heading to: a seek in flight counts as already there. Otherwise the item's own
    /// playhead (`currentTime` lags it by up to one tick), except while a stream switch holds `currentTime`.
    var nowPlayingElapsed: TimeInterval {
        if let pendingSeek, pendingSeek.item === player.currentItem { return pendingSeek.target }
        if !isQualityChangePending, !isSwappingItem, let item = player.currentItem, item.status == .readyToPlay {
            let playhead = item.currentTime().seconds
            if playhead.isFinite { return playhead }
        }
        return currentTime
    }

    var nowPlayingRate: Double {
        NowPlayingInfo.rate(
            isPlaying: isPlaying, isAdvancing: player.timeControlStatus == .playing, playerRate: player.rate)
    }

    func updateNowPlayingInfo() {
        let video = playerInfo?.video ?? currentVideo
        guard let video else {
            nowPlayingInfoCache = [:]
            setNowPlayingInfo(nil)
            return
        }
        nowPlayingInfoCache = NowPlayingInfo.metadata(
            video: video, elapsed: nowPlayingElapsed, rate: nowPlayingRate, itemDuration: duration, chapters: chapters)
        #if canImport(UIKit)
        updateNowPlayingArtwork(for: video)
        #endif

        // Update next/previous button enabled state.
        if ownsLockScreen {
            let center = MPRemoteCommandCenter.shared()
            center.nextTrackCommand.isEnabled = hasNext
            center.previousTrackCommand.isEnabled = hasPrevious
        }

        setNowPlayingInfo(nowPlayingInfoCache)
    }

    /// Publishes position, rate, duration and chapter after a play, pause, seek or stream switch. Does nothing once
    /// the info is cleared (stop), so no entry without a title comes back.
    func updateNowPlayingPlayback() {
        guard !nowPlayingInfoCache.isEmpty else { return }
        let elapsed = nowPlayingElapsed
        NowPlayingInfo.setPosition(elapsed: elapsed, rate: nowPlayingRate, in: &nowPlayingInfoCache)
        if let video = playerInfo?.video ?? currentVideo {
            nowPlayingInfoCache[MPMediaItemPropertyPlaybackDuration] = NowPlayingInfo.duration(
                itemDuration: duration, video: video
            ).map { NSNumber(value: $0) }
        }
        NowPlayingInfo.setChapter(in: chapters, at: elapsed, in: &nowPlayingInfoCache)
        setNowPlayingInfo(nowPlayingInfoCache)
    }

    /// The player's rate changed (playback started, a stall, a stream switch, a speed change): publish it only when
    /// it differs from what the lock screen has, so our own play/pause echoes cost no second write.
    func syncNowPlayingRate() {
        guard !nowPlayingInfoCache.isEmpty, NowPlayingInfo.publishedRate(in: nowPlayingInfoCache) != nowPlayingRate
        else { return }
        updateNowPlayingPlayback()
    }

    /// AVPlayer reported the item's length: it replaces the one from the video's metadata.
    func nowPlayingDurationDidChange() {
        guard !nowPlayingInfoCache.isEmpty, let video = playerInfo?.video ?? currentVideo,
            NowPlayingInfo.duration(itemDuration: duration, video: video)
                != NowPlayingInfo.publishedDuration(in: nowPlayingInfoCache)
        else { return }
        updateNowPlayingPlayback()
    }

    /// Called on every time tick: publishes only when playback entered another chapter.
    func nowPlayingTimeDidChange() {
        guard !chapters.isEmpty, !nowPlayingInfoCache.isEmpty else { return }
        let index = NowPlayingInfo.chapter(in: chapters, at: currentTime)?.index
        guard index != NowPlayingInfo.publishedChapterNumber(in: nowPlayingInfoCache) else { return }
        updateNowPlayingPlayback()
    }

    func clearNowPlayingInfo() {
        #if canImport(UIKit)
        cachedArtwork = nil
        cachedArtworkVideoID = nil
        #endif
        nowPlayingInfoCache = [:]
        setNowPlayingInfo(nil)
    }

    /// Writes to the info center directly on `@MainActor` (= main thread).
    /// Do NOT use DispatchQueue.main.async here — dispatching async from @MainActor
    /// creates a new GCD block that may lack the proper queue-specific context that
    /// MediaPlayer's internal accessQueue asserts, causing EXC_BREAKPOINT.
    /// The shared center is written only by the lock-screen owner, so stopping another player keeps it.
    /// `playbackState` is separate from the dictionary: without it the system shows a paused glyph and does not
    /// move the progress bar, and macOS shows no Now Playing widget.
    private func setNowPlayingInfo(_ info: [String: Any]?) {
        guard ownsLockScreen else { return }
        nowPlayingCenter.nowPlayingInfo = info
        nowPlayingCenter.playbackState = NowPlayingInfo.playbackState(
            hasInfo: info != nil, isPlaying: isPlaying, isInterrupted: isHandlingAudioInterruption)
    }
}
