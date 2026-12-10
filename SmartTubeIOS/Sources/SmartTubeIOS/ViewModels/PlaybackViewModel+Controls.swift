import AVFoundation
import SmartTubeIOSCore
import os

#if canImport(UIKit)
import MediaPlayer
#endif

private let playerLog = ViewModelLogger(category: "Player")

// MARK: - Transport Controls & Scrubbing

extension PlaybackViewModel {

    public func togglePlayPause() {
        if audioPlaybackTask != nil, audioSessionID != nil, !isPlaying {
            playbackDemand.pause()
            cancelPendingAudioPlayback()
            return
        }
        if isPlaying { cancelBackgroundQualityUpgrade() }
        // Restarting a parked item (stop() keeps it, fix12) un-stops it without load(),
        // so resume() must work again afterwards.
        if videoEnded || !isPlaying {
            guard player.currentItem != nil else { return }
            parkedResourceCleanup.cancel()
            parkedVideoId = nil
        }
        if videoEnded {
            videoEnded = false
            seek(to: 0)
            requestAudioPlayback()
            showControls()
            #if canImport(UIKit)
            updateNowPlayingPlayback()
            #endif
            return
        }
        if isPlaying {
            playbackDemand.pause()
            cancelPendingAudioPlayback()
            player.pause()
            isPlaying = false
        } else {
            requestAudioPlayback()
        }
        showControls()
        #if canImport(UIKit)
        updateNowPlayingPlayback()
        #endif
    }

    // MARK: - Scrubbing (slider drag)

    /// Called when the user starts dragging the progress slider.
    public func beginScrubbing() {
        // Guard against the spurious onEditingChanged(true) that SwiftUI's Slider
        // fires right after commitScrub() triggers a binding re-evaluation.
        let sinceCommit = Date.now.timeIntervalSince(lastCommitScrubTime)
        guard sinceCommit > 0.5 else {
            playerLog.debug(
                "[scrub] beginScrubbing IGNORED (spurious, \(String(format: "%.3f", sinceCommit))s since commit — threshold=0.5s)"
            )
            return
        }
        playerLog.debug(
            "[scrub] beginScrubbing at \(String(format: "%.1f", self.currentTime))s — sinceCommit=\(String(format: "%.3f", sinceCommit))s isScrubbing=\(self.isScrubbing) controlsVisible=\(self.controlsVisible)"
        )
        seekDebounceTask?.cancel()
        isScrubbing = true
        scrubTime = currentTime
        playerLog.debug("[scrub] beginScrubbing done — isScrubbing=\(self.isScrubbing)")
    }

    /// Called on every incremental slider position update while dragging.
    /// Only updates the local `scrubTime` — does NOT seek AVPlayer, preventing
    /// rapid-seek stalls. Seeking happens only on `commitScrub`.
    public func updateScrub(to time: TimeInterval) {
        scrubTime = time
    }

    /// Called when the user releases the slider. Issues a single precise seek.
    public func commitScrub() {
        // SwiftUI's Slider fires onEditingChanged(false) on initialization (when the
        // view first renders), before the user has ever touched it. Guard here so that
        // spurious call doesn't (a) call showControls() at load time, or (b) poison
        // lastCommitScrubTime and block the user's first real scrub attempt via the
        // debounce guard in beginScrubbing().
        guard isScrubbing else { return }
        seekDebounceTask?.cancel()  // release-seek supersedes any pending debounce
        let target = scrubTime
        playerLog.debug(
            "[scrub] commitScrub to \(String(format: "%.1f", target))s — isScrubbing=\(self.isScrubbing) controlsVisible=\(self.controlsVisible)"
        )
        lastCommitScrubTime = .now
        isScrubbing = false
        seek(to: target)
        showControls()
        playerLog.debug(
            "[scrub] commitScrub done — isScrubbing=\(self.isScrubbing) controlsVisible=\(self.controlsVisible)")
    }

    /// Issues a seek to the given time. Does NOT show controls — callers that
    /// want the overlay to appear (user-initiated gestures) must call
    /// `showControls()` themselves after this.
    public func seek(to time: TimeInterval) {
        guard let item = player.currentItem else { return }
        pendingSeek = PendingSeek(item: item, target: time)
        player.seek(
            to: CMTime(seconds: time, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self, weak item] finished in
            Task { @MainActor [weak self, weak item] in
                guard let self else { return }
                // A newer seek owns the pending target; only the latest one clears it.
                if self.pendingSeek?.item === item, self.pendingSeek?.target == time { self.pendingSeek = nil }
                guard finished, let item, self.player.currentItem === item else { return }
                self.currentTime = time
                self.refreshBufferedSpan()
            }
        }
    }

    /// Rapid presses add up: while a seek is in flight the next one starts from its target, not from the
    /// `currentTime` it has not reached yet.
    public func seekRelative(seconds: TimeInterval) {
        let base = pendingSeek.flatMap { $0.item === player.currentItem ? $0.target : nil } ?? currentTime
        var target = max(0, base + seconds)
        if duration > 0 { target = min(target, duration) }
        seek(to: target)
        showControls()
    }

    public func setPlaybackSpeed(_ speed: Double) {
        settings.playbackSpeed = speed
        // Setting player.rate to a non-zero value on a paused AVPlayer restarts
        // playback — only apply the rate while actively playing.
        if isPlaying {
            player.rate = Float(speed)
        }
        voiceOver.sync()
    }

    /// Called when the user begins a long-press on the video surface (controls hidden).
    /// Temporarily boosts playback to 2× until `endHoldSpeed()` is called.
    public func beginHoldSpeed() {
        guard isPlaying, !isHoldingToSpeed else { return }
        isHoldingToSpeed = true
        player.rate = 2.0
        playerLog.notice("[hold-speed] began — boosting to 2×")
    }

    /// Called when the user lifts their finger after a long-press speed boost.
    /// Restores playback to the configured speed.
    public func endHoldSpeed() {
        guard isHoldingToSpeed else { return }
        isHoldingToSpeed = false
        if isPlaying {
            player.rate = Float(settings.playbackSpeed)
        }
        playerLog.notice("[hold-speed] ended — restored to \(self.settings.playbackSpeed)×")
    }
}

/// A `seek(to:)` on `item` that has not completed yet.
struct PendingSeek {
    weak var item: AVPlayerItem?
    let target: TimeInterval
}
