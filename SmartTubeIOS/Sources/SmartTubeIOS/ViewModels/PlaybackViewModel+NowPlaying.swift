import AVFoundation
import SmartTubeIOSCore
import os

#if canImport(UIKit)
import UIKit
import MediaPlayer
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
}

// MARK: - Now Playing (lock screen + Dynamic Island)

#if canImport(UIKit)
extension PlaybackViewModel {

    func setupAudioSessionObserver(center: NotificationCenter = .default) {
        if let audioSessionObserver { audioSessionNotificationCenter.removeObserver(audioSessionObserver) }
        audioSessionNotificationCenter = center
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
        routeChangeObserver = NotificationCenter.default.addObserver(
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

    func setupRemoteCommandCenter() {
        let center = MPRemoteCommandCenter.shared()
        center.nextTrackCommand.isEnabled = hasNext
        center.previousTrackCommand.isEnabled = hasPrevious
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.preferredIntervals = [10]
        // Installing replaces the handlers of whichever player owned them (this one included), so calling this
        // again (early in loadAsync and at readyToPlay) never accumulates duplicates.
        RemoteCommandRegistry.shared.install(owner: remoteCommandOwner) {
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

    /// Only the player whose handlers are installed shows on the lock screen; the others keep their cache.
    var ownsLockScreen: Bool { RemoteCommandRegistry.shared.owner == remoteCommandOwner }

    /// Removes this player's lock-screen handlers; another player's handlers stay.
    nonisolated func releaseRemoteCommands() {
        RemoteCommandRegistry.shared.release(owner: remoteCommandOwner)
    }

    // Nonisolated: MediaPlayer calls handlers off the main actor; each one hops to it with a Task.
    nonisolated private static func register(
        _ command: MPRemoteCommand,
        handler: @escaping @Sendable (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus
    ) -> RemoteCommandRegistration {
        let target = command.addTarget(handler: handler)
        return RemoteCommandRegistration { command.removeTarget(target) }
    }

    func updateNowPlayingInfo() {
        let video = playerInfo?.video ?? currentVideo
        guard let video else {
            nowPlayingInfoCache = [:]
            setNowPlayingInfo(nil)
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: video.title,
            MPMediaItemPropertyArtist: video.channelTitle,
            // A saved audio-only entry has no picture; the lock screen presents it as audio.
            MPNowPlayingInfoPropertyMediaType: NSNumber(
                value: (video.isLocalAudioOnly ? MPNowPlayingInfoMediaType.audio : .video).rawValue),
            MPNowPlayingInfoPropertyIsLiveStream: NSNumber(value: video.isLive),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: NSNumber(value: currentTime),
            MPNowPlayingInfoPropertyPlaybackRate: NSNumber(value: isPlaying ? Double(player.rate) : 0.0),
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = NSNumber(value: duration)
        }
        nowPlayingInfoCache = info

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
        if let source {
            let artworkKey = source.key
            let thumbURL = source.url
            let snapshot: UIImage = cachedArtworkVideoID == artworkKey ? cachedArtwork ?? UIImage() : UIImage()
            let artwork = MPMediaItemArtwork(
                boundsSize: CGSize(width: 600, height: 600),
                requestHandler: makeNonisolatedArtworkProvider(image: snapshot))
            nowPlayingInfoCache[MPMediaItemPropertyArtwork] = artwork

            // Kick off fetch only when the video changes to avoid redundant network hits.
            // URLSession reads a saved file:// cover off the main actor too.
            if cachedArtworkVideoID != artworkKey {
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

        // Update next/previous button enabled state.
        if ownsLockScreen {
            let center = MPRemoteCommandCenter.shared()
            center.nextTrackCommand.isEnabled = hasNext
            center.previousTrackCommand.isEnabled = hasPrevious
        }

        setNowPlayingInfo(nowPlayingInfoCache)
    }

    func updateNowPlayingPlayback() {
        nowPlayingInfoCache[MPNowPlayingInfoPropertyElapsedPlaybackTime] = NSNumber(value: currentTime)
        nowPlayingInfoCache[MPNowPlayingInfoPropertyPlaybackRate] = NSNumber(
            value: isPlaying ? Double(player.rate) : 0.0)
        setNowPlayingInfo(nowPlayingInfoCache)
    }

    func clearNowPlayingInfo() {
        cachedArtwork = nil
        cachedArtworkVideoID = nil
        nowPlayingInfoCache = [:]
        setNowPlayingInfo(nil)
    }

    /// Writes to `MPNowPlayingInfoCenter` directly on `@MainActor` (= main thread).
    /// Do NOT use DispatchQueue.main.async here — dispatching async from @MainActor
    /// creates a new GCD block that may lack the proper queue-specific context that
    /// MediaPlayer's internal accessQueue asserts, causing EXC_BREAKPOINT.
    /// Since every caller is already @MainActor-isolated this call is always
    /// synchronous on the main thread.
    /// The shared center is written only by the lock-screen owner, so stopping another player keeps it.
    private func setNowPlayingInfo(_ info: [String: Any]?) {
        guard ownsLockScreen else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
#endif
