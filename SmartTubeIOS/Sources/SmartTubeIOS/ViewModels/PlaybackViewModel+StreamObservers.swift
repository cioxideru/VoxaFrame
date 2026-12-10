import AVFoundation
import SmartTubeIOSCore
import os

#if canImport(UIKit)
import UIKit
import MediaPlayer
#endif

private let playerLog = ViewModelLogger(category: "Player")

// MARK: - Playback Item Observers

extension PlaybackViewModel {

    func observeInitialPlayerItem(
        _ item: AVPlayerItem, info: PlayerInfo, isHLS: Bool,
        timeout: Duration = PlaybackTuning.itemReadinessTimeout
    ) {
        itemObserverTask?.cancel()
        itemObserverTask = Task { [weak self] in
            for await status in item.statusStream(timeout: timeout) {
                guard let self, !Task.isCancelled, self.player.currentItem === item else { return }
                switch status {
                case .readyToPlay:
                    self.initialPlayerItemBecameReady(item, info: info, isHLS: isHLS)
                case .failed:
                    let err = ViewModelLogger.errorSummary(item.error)
                    playerLog.error("❌ AVPlayerItem failed: \(err)")
                    // Retry the video that owned this item; a stale item is ignored.
                    if self.player.currentItem === item {
                        self.startExhaustiveRetry(video: info.video, item: item, originalError: item.error)
                    }
                case .unknown:
                    playerLog.notice("AVPlayerItem status: unknown (loading)")
                @unknown default:
                    break
                }
            }
            guard let self, !Task.isCancelled, self.player.currentItem === item, item.status == .unknown else {
                return
            }
            playerLog.error("Initial AVPlayerItem readiness timed out — trying another source")
            self.startExhaustiveRetry(video: info.video, item: item, originalError: URLError(.timedOut))
        }

    }

    private func initialPlayerItemBecameReady(_ item: AVPlayerItem, info: PlayerInfo, isHLS: Bool) {
        let elapsedMs = Int(Date().timeIntervalSince(self.videoLoadStartedAt) * 1000)
        self.timeToPlayMs = elapsedMs
        playerLog.notice(
            "✅ AVPlayerItem readyToPlay — video=\(self.currentVideo?.id ?? "nil") rate=\(self.player.rate) timeControlStatus=\(self.player.timeControlStatus.rawValue) isAudioOnlyMode=\(self.isAudioOnlyMode)"
        )
        playerLog.notice(
            "[benchmark] readyToPlay in \(elapsedMs) ms since load() — videoId=\(self.currentVideo?.id ?? "nil") title=\(self.currentVideo?.title ?? "nil")"
        )
        // Only set the stream type here if a fallback path hasn't already set it
        // (fallback paths set it in attemptURL/tryWebViewHLS readyToPlay handlers).
        if self.lastSuccessfulStreamType == "unknown" {
            self.lastSuccessfulStreamType = isHLS ? "primaryHLS" : "primaryDirect"
        }
        // Refresh duration from the AVPlayerItem now that it is
        // ready — the API metadata may have been absent (nil) or
        // inaccurate, which would leave duration=0 and break scrubbing
        // (every seekBar drag computes fraction*0 = 0).
        updateInitialItemDuration(item)

        self.seekToSavedPositionIfNeeded()
        // Load alternate audio renditions (dubbed / translated tracks).
        self.loadAudioTracks(from: item)  // Dismiss the spinner: the first frame is ready to display.
        // Previously this was done after player.rate was set, which
        // dismissed the spinner before buffering completed on slow
        // networks (GitHub issue #53).
        self.isLoading = false
        // After the first frame every streamed item buffers minutes ahead (HLS or direct): scrubbing has
        // lookahead and a weak network can refill during playback.
        Task { [weak item] in
            try? await Task.sleep(for: PlaybackTuning.qualityRampDelay)
            guard !Task.isCancelled else { return }
            item?.releaseStartupForwardBuffer()
        }
        // Fast-start quality ramp: first frame is visible now. Upgrade
        // ABR hints to the user's preferred quality so AVPlayer switches
        // to a higher-quality variant during continued playback. This is
        // a hint update only — no item replacement, no stutter.
        if info.hlsURL != nil {
            let targetMaxH = self.qualityManager.resolvedHeight(for: self.effectiveQuality)
            Task { [weak self, weak item] in
                try? await Task.sleep(for: PlaybackTuning.qualityRampDelay)
                guard let self, !Task.isCancelled else { return }
                self.timeToHighQualityMs = Int(Date().timeIntervalSince(self.videoLoadStartedAt) * 1000)
                if let height = targetMaxH {
                    let hf = CGFloat(height)
                    item?.preferredMaximumResolution = CGSize(width: hf * 4, height: hf)
                    item?.preferredPeakBitRate = self.peakBitRate(for: height)
                    playerLog.notice("[fast-start] ABR ramp → \(height)p")
                } else {
                    item?.preferredMaximumResolution = .zero
                    item?.preferredPeakBitRate = 0
                    playerLog.notice(
                        "[fast-start] ABR ramp → Auto (unconstrained)")
                }
            }
        }
    }

    func updateInitialItemDuration(_ item: AVPlayerItem) {
        adoptItemDuration(item, source: "AVPlayerItem")
    }

    /// The item's own length replaces the one from the video's metadata (set when loading starts) as soon as it is
    /// known. Some HLS items report an invalid duration at readyToPlay and deliver it later via KVO (#183), so then
    /// the first valid value is awaited, whatever stand-in `duration` holds meanwhile.
    func adoptItemDuration(_ item: AVPlayerItem, source: String) {
        let itemDur = item.duration.seconds
        if itemDur.isFinite && itemDur > 0 {
            let prevDur = duration
            duration = itemDur
            playerLog.notice(
                "[duration] updated from \(source): \(String(format: "%.1f", itemDur))s (was \(String(format: "%.1f", prevDur))s)"
            )
            return
        }
        durationObserverTask?.cancel()
        durationObserverTask = Task { [weak self, weak item] in
            guard let item else { return }
            for await seconds in item.firstValidDurationStream {
                guard let self, !Task.isCancelled, self.player.currentItem === item else { return }
                let prev = self.duration
                self.duration = seconds
                playerLog.notice(
                    "[duration] deferred KVO update (\(source)): \(String(format: "%.1f", seconds))s (was \(String(format: "%.1f", prev))s)"
                )
                break
            }
        }
    }

    func observePlaybackEndAndStalls(for item: AVPlayerItem) {
        // Observe end-of-item using NotificationCenter async sequence
        endObserverTask?.cancel()
        let endNotifications = NotificationCenter.default.notifications(
            named: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        endObserverTask = Task { [weak self] in
            for await _ in endNotifications {
                guard let self, !Task.isCancelled, self.player.currentItem === item else { return }
                self.handlePlaybackEnd()
            }
        }

        // Observe playback stalls, log them and attempt recovery (bug #193).
        stallObserverTask?.cancel()
        let stallNotifications = NotificationCenter.default.notifications(
            named: AVPlayerItem.playbackStalledNotification, object: item)
        stallObserverTask = Task { @MainActor [weak self] in
            for await _ in stallNotifications {
                guard let self, !Task.isCancelled, self.player.currentItem === item else { return }
                self.registerStall(on: item)
                let stallTime = Int(self.currentTime)
                playerLog.notice(
                    "[stall] AVPlayerItemPlaybackStalled at t=\(stallTime)s stall#\(self.stallCount) video=\(self.currentVideo?.id ?? "unknown")"
                )
                // Stall recovery (#193): wait 2 s for AVPlayer to self-heal;
                // if still stalled, nudge the pipeline with a near-zero seek
                // + explicit rate restore. Capped per stall sequence.
                let recoveryCount = self.stallCount
                if recoveryCount <= PlaybackTuning.maxStallRecoveryAttempts {
                    self.scheduleStallRecovery(
                        item: item, recoveryCount: recoveryCount, trigger: "stall")
                }
            }
        }

    }
}
