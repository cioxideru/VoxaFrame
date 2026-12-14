import Foundation

/// Shared timing values for initial playback, fallback attempts and quality changes.
enum PlaybackTuning {
    /// SABR waits this long for BotGuard to prepare a PO token before streaming without one (Mobius waits 8 s).
    static let sabrPoTokenWait: Duration = .seconds(8)
    /// The SponsorBlock skip button takes the tvOS remote's focus; like Skip Intro, it leaves after this
    /// much playback inside the segment.
    static let sponsorSkipButtonDuration: TimeInterval = 5
    /// Time observer ticks are 0.5 s apart (1 s of video at the top 2× speed); a larger jump is a seek.
    static let sponsorSeekDetectionStep: TimeInterval = 2.5
    static let voiceAlignmentTolerance: TimeInterval = 0.35
    static let voiceSeekTolerance: TimeInterval = 0.1
    static let voiceDriftThreshold: TimeInterval = 1.5
    static let voiceDriftCorrectionInterval: Duration = .seconds(10)
    static let voiceDriftCorrectionLimit = 3
    static let offlineTranslationReuploadPolls = 3
    static let offlineTranslationUploadLimit = 2
    static let levelFeedbackDuration: Duration = .seconds(1.5)
    static let macControlsHoverThrottle: Duration = .milliseconds(500)
    static let playbackDemandRecovery: Duration = .seconds(1)
    static let playbackDemandBufferBudget: Duration = .seconds(10)
    static let shortsPreparationSeconds: TimeInterval = 30
    static let shortsPreloadRetention: Duration = .seconds(300)
    static let shortsForwardBufferSeconds: TimeInterval = 3
    static let shortsPreloadMaximumHeight = 720
    static let idleResourceRetention: Duration = .seconds(60)
    /// Re-read the queue after reselection without keeping an action alive through endless changes.
    static let maxQueueContextAttempts = 3
    /// A stream that never reports readiness must yield to the next playback source.
    static let itemReadinessTimeout: Duration = .seconds(15)
    static let bufferReleaseDelay: Duration = .seconds(5)
    static let qualityRampDelay: Duration = .milliseconds(800)
    static let qualityUpgradeDelayNanoseconds: UInt64 = 700_000_000
    static let poTokenPrefetchTimeoutNanoseconds: UInt64 = 2_000_000_000
    /// After start-up, a streamed item buffers minutes ahead so a weak network can refill it during playback.
    static let steadyForwardBufferSeconds: TimeInterval = 240
    /// A stall first waits this long for the player to heal itself.
    static let stallRecoveryDelay: Duration = .seconds(2)
    /// How often a waiting stall recovery re-reads the network path and the item's loading progress.
    static let stallRecoveryPollInterval: Duration = .seconds(1)
    /// A stalled item that receives no data for this long is nudged (or reloaded after a rapid stall loop).
    static let stallNoProgressTimeout: TimeInterval = 10
    /// Stalls closer together than this on one item count as a rapid stall loop.
    static let rapidStallWindow: TimeInterval = 30
    /// Seek-in-place recoveries attempted per stall sequence before giving up or escalating.
    static let maxStallRecoveryAttempts = 3
    /// Rapid-stall-loop escalations to exhaustiveRetry allowed per video (reset by load()).
    static let maxStallEscalationsPerVideo = 2
    static let botGuardTimeoutNanoseconds: UInt64 = 6_000_000_000
    static let botGuardPreparationTimeout: Duration = .seconds(45)
    static let adaptiveTVTimeoutNanoseconds: UInt64 = 3_000_000_000
    static let adaptiveStartupTimeoutNanoseconds: UInt64 = 1_500_000_000
    static let adaptiveTimeoutNanoseconds: UInt64 = 8_000_000_000
    static let qualityTrackTimeout: Duration = .seconds(10)
    static let prefetchTrackTimeout: Duration = .seconds(60)
    static let botGuardProbeTimeout: TimeInterval = 1
    static let hlsManifestTimeout: TimeInterval = 20
    static let playlistProbeTimeout: TimeInterval = 8
    static let segmentProbeTimeout: TimeInterval = 5
    /// A hidden-WKWebView HLS extraction gives up after this long. A warm extraction takes
    /// 2–5 s; a cold one used to run to 40 s, which kept "Still loading…" on screen for
    /// videos no source can play (OQ-0031).
    static let webViewExtractionTimeout: TimeInterval = 10
    /// Once the legacy fallbacks have run this long, the serial WKWebView retry and the
    /// second and third client rounds are skipped and the error is shown.
    static let legacyFallbackBudget: Duration = .seconds(12)
}
