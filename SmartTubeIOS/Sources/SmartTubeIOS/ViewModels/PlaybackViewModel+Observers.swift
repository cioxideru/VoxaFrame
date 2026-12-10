import AVFoundation
import SmartTubeIOSCore
import os

#if canImport(UIKit)
import MediaPlayer
#endif

private let playerLog = ViewModelLogger(category: "Player")

// MARK: - AVPlayer Observers

extension PlaybackViewModel {

    /// A live HLS item never reports a length (PLAN-0048). Every item's duration is indefinite until it is ready to
    /// play, so only a ready item counts: on the iPad a 15-minute video was marked live 1 s before readyToPlay.
    nonisolated static func isLiveStreamItem(status: AVPlayerItem.Status, duration: CMTime) -> Bool {
        status == .readyToPlay && duration.isIndefinite
    }

    func setupTimeObserver() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        let source = player
        let token = player.addPeriodicTimeObserver(forInterval: interval, queue: nil) { [weak self, weak source] time in
            guard let self else { return }
            let seconds = time.seconds
            Task { @MainActor [weak self, weak source] in
                guard let self, self.player === source else { return }
                // Measured from the item's own playhead, so it holds while scrubbing too (PLAN-0051).
                self.refreshBufferedSpan()
                // Don't overwrite the slider position or trigger SponsorBlock auto-seeks
                // while the user is scrubbing. Auto-seeks call seek() → showControls() →
                // scheduleControlsHide(), which cancels and restarts the 4 s hide-timer
                // every 0.5 s, preventing controls from ever auto-hiding post-scrub.
                guard !self.isScrubbing else { return }
                guard !self.sponsorBlockManager.isSkippingSegment else { return }
                // Suspend time updates during a quality-change transition: the new
                // AVPlayerItem is not yet ready and player.currentTime() may return 0
                // or a stale value. currentTime is restored by qualityItemDidBecomeReady.
                guard !self.isQualityChangePending else { return }
                self.currentTime = seconds
                self.checkSponsorSkip(at: seconds)
                self.updateCaptionCue(for: seconds)
                if self.statsForNerdsVisible { self.updateStatsSnapshot() }
                if let item = self.player.currentItem,
                    Self.isLiveStreamItem(status: item.status, duration: item.duration)
                {
                    self.tracker.markLiveStream()
                }
                if self.isPlaying, self.tracksWatchTime {
                    await self.tracker.checkpointIfDue(position: seconds, duration: self.duration)
                }
            }
        }
        timeObserver = (player, token)
    }

    func setupRateObserver() {
        // KVO on player.rate so isPlaying stays in sync when the system externally
        // pauses the player (e.g. headphones removed, audio session interruption ends
        // without shouldResume). Without this, isPlaying stays true while the player
        // is actually silent, causing handleForeground() to re-start a ghost session.
        let rate = player.observe(\.rate, options: [.new]) { [weak self] source, change in
            guard let self, let newRate = change.newValue else { return }
            Task { @MainActor [weak self, weak source] in
                guard self?.player === source else { return }
                self?.handlePlayerRateChange(newRate)
            }
        }
        // A pause during a stall leaves the rate at 0; only the status shows it.
        let status = player.observe(\.timeControlStatus, options: [.new]) { [weak self] source, change in
            guard let self, let newStatus = change.newValue else { return }
            Task { @MainActor [weak self, weak source] in
                guard self?.player === source else { return }
                self?.handleTimeControlStatusChange(newStatus)
            }
        }
        rateObserver = PlayerTransportObservation([rate, status])
    }

    /// A pause from outside our controls while a stall recovery waits (the rate is already 0, so the rate
    /// observer sees nothing): keep it paused instead of letting the recovery restart playback.
    func handleTimeControlStatusChange(_ newStatus: AVPlayer.TimeControlStatus) {
        syncNowPlayingRate()
        guard player.timeControlStatus == newStatus, newStatus == .paused, player.rate == 0,
            stallRecoveryTask != nil
        else { return }
        playerLog.notice("[rateObserver] paused outside our controls during stall recovery — cancelling it")
        syncPauseFromOutside()
    }

    /// The player was paused without our transport: settle the pause as the in-app pause does.
    func syncPauseFromOutside() {
        settlePause()
        voiceOver.sync()
        #if canImport(UIKit)
        updateNowPlayingPlayback()
        #endif
    }

    /// A rate drop to 0 is a stall only while the player waits for data. A `.paused` player was paused on
    /// purpose, possibly by controls outside the app (the Picture-in-Picture window, the system player).
    nonisolated static func rateDropIsStall(_ status: AVPlayer.TimeControlStatus) -> Bool {
        status == .waitingToPlayAtSpecifiedRate
    }

    /// `timeControlStatus` is the player's own unless a test passes one: the Simulator cannot stall a stream.
    func handlePlayerRateChange(_ newRate: Float, timeControlStatus: AVPlayer.TimeControlStatus? = nil) {
        // KVO delivery hops to MainActor. A deliberate pause may already have
        // been followed by resume while this event was waiting to be handled.
        guard player.rate == newRate else { return }
        syncNowPlayingRate()
        // AVPlayer can recover before our delayed nudge, including when voice-over attaches.
        // Deliberate holds cancel recovery, so only the outstanding stall may resume the UI state.
        if newRate > 0, !isPlaying, stallRecoveryTask != nil,
            player.currentItem === stallItem, canResumeInAudioSession
        {
            cancelStallRecovery()
            isPlaying = true
            #if canImport(UIKit)
            updateNowPlayingPlayback()
            #endif
        } else if newRate > 0, !isPlaying, stallRecoveryTask == nil, player.currentItem != nil, !videoEnded,
            !isSwappingItem, !isQualityChangePending, canResumeInAudioSession
        {
            // Play from controls outside the app (the Picture-in-Picture window) bypasses our transport.
            playerLog.notice("[rateObserver] playback started outside our controls — syncing isPlaying=true")
            playbackDemand.resume()
            isPlaying = true
            voiceOver.sync()
            #if canImport(UIKit)
            updateNowPlayingPlayback()
            #endif
        }
        // Ignore rate changes that we ourselves triggered (load/pause/resume/stop)
        // by only acting when the player goes silent unexpectedly while we
        // believed it was playing.
        //
        // Also ignore rate→0 when currentTime is within 1 s of the total
        // duration: that's the video naturally reaching its end, not a stall.
        // In that case AVFoundation will post didPlayToEndTimeNotification
        // immediately after, which calls handlePlaybackEnd() correctly.
        // Without this guard the recovery logic seeks back by ~1 s and fights
        // the natural ending, causing repeated spurious stall reports and
        // blocking the end-of-video / autoplay-next flow (crash log confirmed
        // via Crashlytics: stall #1–4 at t=15s for a 15.3 s video).
        let nearEnd = self.duration > 0 && self.currentTime >= self.duration - 1.0
        let playerWentSilent =
            newRate == 0 && self.isPlaying && !self.isSwappingItem && !self.isHandlingAudioInterruption
        // A player without an item was torn down by us (load, stop), not paused from outside.
        if playerWentSilent, player.currentItem != nil,
            !Self.rateDropIsStall(timeControlStatus ?? player.timeControlStatus)
        {
            // A pause from outside our controls, in the last second too: keep it, don't seek back and restart.
            // A natural end lands here as well; the end notification still runs handlePlaybackEnd().
            playerLog.notice("[rateObserver] paused outside our controls — syncing isPlaying=false")
            syncPauseFromOutside()
            return
        }
        if playerWentSilent, !nearEnd {
            self.isPlaying = false
            playerLog.notice("[rateObserver] player.rate→0 while isPlaying=true — syncing isPlaying=false")
            let stalledItem = self.player.currentItem
            self.registerStall(on: stalledItem)
            playerLog.error(
                "[stall] rateObserver at t=\(Int(self.currentTime))s stall#\(self.stallCount) video=\(self.currentVideo?.id ?? "unknown") duration=\(Int(self.duration))s"
            )
            #if canImport(UIKit)
            self.updateNowPlayingPlayback()
            #endif
            // Stall recovery: mirror the AVPlayerItemPlaybackStalled path (#193).
            // Wait 2 s for the system to self-heal (audio route change, interruption
            // resume, etc.), then nudge the pipeline if still stalled. Guard on
            // !isPlaying (already set above) rather than isPlaying, and also on
            // !isSwappingItem to avoid interfering with intentional item swaps.
            // Capped at PlaybackTuning.maxStallRecoveryAttempts per stall sequence, same as
            // the notification-based path; escalations are capped per video.
            let recoveryCount = self.stallCount
            let elapsed = self.firstRapidStallTime.map { Date().timeIntervalSince($0) } ?? 0
            let isRapidRepeat = elapsed < PlaybackTuning.rapidStallWindow
            let canEscalate =
                self.exhaustiveRetryTask == nil
                && self.stallEscalationCount < PlaybackTuning.maxStallEscalationsPerVideo
            if recoveryCount >= PlaybackTuning.maxStallRecoveryAttempts && isRapidRepeat && canEscalate {
                // Rapid stall loop: seeks are re-stalling immediately because the
                // format URL is expired or rate-limited (CDN returns the same broken
                // URL after each seek). Escalate to exhaustiveRetry instead of
                // another wasted seek. Guard on exhaustiveRetryTask == nil to avoid
                // launching duplicate retries if further stalls fire during retry.
                if let video = self.currentVideo {
                    playerLog.notice(
                        "[rateObserver] rapid stall loop — \(recoveryCount) stalls in \(Int(elapsed))s — escalating to exhaustiveRetry"
                    )
                    let loopError = NSError(
                        domain: "SmartTube.PlaybackStall",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Stall loop \(recoveryCount)× in \(Int(elapsed))s — format unrecoverable, escalating"
                        ]
                    )
                    self.stallEscalationCount += 1
                    self.startExhaustiveRetry(video: video, item: stalledItem, originalError: loopError)
                }
            } else if recoveryCount <= PlaybackTuning.maxStallRecoveryAttempts {
                self.scheduleStallRecovery(
                    item: stalledItem, recoveryCount: recoveryCount, trigger: "rateObserver")
            }
        }
    }

    /// After a stall, waits for the system to self-heal, then seeks in place to flush the
    /// pipeline and restores the rate. The single recovery path for both the rate observer
    /// and `AVPlayerItemPlaybackStalled`; a newer stall replaces a pending recovery.
    /// Does nothing if the video, the item or `isPlaying` changed in the meantime. The rate
    /// observer has already set `isPlaying = false`, so a later deliberate pause leaves
    /// `isPlaying` unchanged; every deliberate pause (suspend, background, interruption,
    /// remote/sleep-timer pause, voice-over hold, output-device loss) therefore calls
    /// `cancelStallRecovery()` explicitly. A user resume during the wait still skips the nudge.
    func scheduleStallRecovery(item: AVPlayerItem?, recoveryCount: Int, trigger: String) {
        let videoId = currentVideo?.id
        let expectedIsPlaying = isPlaying
        stallRecoveryTask?.cancel()
        stallRecoveryGeneration += 1
        let generation = stallRecoveryGeneration
        stallRecoveryTask = Task { @MainActor [weak self, weak item] in
            try? await Task.sleep(nanoseconds: PlaybackTuning.stallRecoveryDelayNanoseconds)
            guard let self, !Task.isCancelled, let item,
                self.player.currentItem === item, self.currentVideo?.id == videoId,
                self.isPlaying == expectedIsPlaying, self.player.rate == 0,
                !self.isQualityChangePending, !self.isSwappingItem
            else { return }
            let seekT = self.currentTime
            playerLog.notice("[\(trigger)] recovery#\(recoveryCount): seeking to \(seekT)s to flush pipeline")
            self.player.seek(
                to: CMTime(seconds: seekT, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600)
            ) { [weak self, weak item] _ in
                Task { @MainActor [weak self, weak item] in
                    self?.completeStallRecoverySeek(
                        generation: generation, item: item, expectedIsPlaying: expectedIsPlaying,
                        recoveryCount: recoveryCount, trigger: trigger)
                }
            }
        }
    }

    /// Restores the rate after a recovery seek, unless that recovery was cancelled or replaced meanwhile.
    func completeStallRecoverySeek(
        generation: Int, item: AVPlayerItem?, expectedIsPlaying: Bool, recoveryCount: Int, trigger: String
    ) {
        guard generation == stallRecoveryGeneration, let item, player.currentItem === item,
            isPlaying == expectedIsPlaying, player.rate == 0, canResumeInAudioSession
        else { return }
        player.rate = Float(settings.playbackSpeed)
        isPlaying = true
        playerLog.notice("[\(trigger)] recovery#\(recoveryCount): rate restored, isPlaying=true")
    }

    /// Counts one stall on `item`. A stall on a different item, or after the rapid-stall
    /// window has elapsed, starts a new sequence so recovery is not capped forever.
    func registerStall(on item: AVPlayerItem?, now: Date = Date()) {
        let windowExpired =
            firstRapidStallTime.map { now.timeIntervalSince($0) >= PlaybackTuning.rapidStallWindow } ?? false
        if item !== stallItem || windowExpired {
            stallCount = 0
            firstRapidStallTime = nil
            stallItem = item
        }
        stallCount += 1
        if firstRapidStallTime == nil { firstRapidStallTime = now }
    }

    /// Starts `exhaustiveRetry` for the video that owned `item`. Skips it when `item` is no
    /// longer current, and clears `exhaustiveRetryTask` when it finishes so later stall loops
    /// can escalate again.
    func startExhaustiveRetry(video: Video, item: AVPlayerItem?, originalError: Error?) {
        cancelStallRecovery()
        exhaustiveRetryTask?.cancel()
        exhaustiveRetryTask = Task { [weak self, weak item] in
            guard let self else { return }
            if let item, self.player.currentItem === item {
                await self.exhaustiveRetry(video: video, originalError: originalError)
            }
            if !Task.isCancelled { self.exhaustiveRetryTask = nil }
        }
    }

    func cancelStallRecovery() {
        stallRecoveryTask?.cancel()
        stallRecoveryTask = nil
        stallRecoveryGeneration += 1
    }

    /// The audio output went away (e.g. headphones unplugged) and AVPlayer paused itself.
    /// Record it as a deliberate pause so neither stall path resumes on the speaker.
    func handleAudioOutputLost() {
        playbackDemand.pause()
        cancelPendingAudioPlayback()
        cancelBackgroundQualityUpgrade()
        cancelStallRecovery()
        guard isPlaying else { return }
        isPlaying = false
        player.pause()
        #if canImport(UIKit)
        updateNowPlayingPlayback()
        #endif
    }

    #if canImport(UIKit)
    func setupAirPlayObserver() {
        airPlayObserver = player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] source, change in
            guard let self, let active = change.newValue else { return }
            Task { @MainActor [weak self, weak source] in
                guard self?.player === source else { return }
                self?.isAirPlaying = active
            }
        }
    }
    #endif
}

/// Several KVO observations of one player that share a lifecycle.
final class PlayerTransportObservation {
    private let observations: [NSKeyValueObservation]

    init(_ observations: [NSKeyValueObservation]) { self.observations = observations }

    func invalidate() { observations.forEach { $0.invalidate() } }
}
