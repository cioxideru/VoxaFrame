import AVFoundation
import Foundation
import SmartTubeIOSCore

/// How much of a stalled item has arrived: media seconds loaded and bytes the access log counted.
struct StallProgressSample: Equatable, Sendable {
    var loadedSeconds: TimeInterval
    var bytesTransferred: Int64

    /// Data arrived since `earlier`: more media loaded or more bytes transferred.
    func showsProgress(since earlier: StallProgressSample) -> Bool {
        loadedSeconds > earlier.loadedSeconds + 0.01 || bytesTransferred > earlier.bytesTransferred
    }
}

extension StallProgressSample {
    @MainActor
    init(item: AVPlayerItem) {
        var loaded: TimeInterval = 0
        for range in item.loadedTimeRanges.map(\.timeRangeValue) {
            let start = range.start.seconds
            let end = range.end.seconds
            guard start.isFinite, end.isFinite, start <= end else { continue }
            loaded += end - start
        }
        let bytes = item.accessLog()?.events.reduce(Int64(0)) { $0 + max(0, $1.numberOfBytesTransferred) } ?? 0
        self.init(loadedSeconds: loaded, bytesTransferred: bytes)
    }
}

/// Decides when a waiting stall recovery acts. Offline it waits for the path to return; while data keeps
/// arriving it waits for the player to resume on its own. It acts only after `stallNoProgressTimeout` without
/// data, however much media is already buffered: a weak connection still loading is not a stuck pipeline.
struct StallWaitTracker: Sendable {
    enum Decision: Equatable, Sendable { case wait, act }

    private var lastProgressAt: TimeInterval
    private var lastSample: StallProgressSample

    init(now: TimeInterval, sample: StallProgressSample) {
        lastProgressAt = now
        lastSample = sample
    }

    mutating func decide(now: TimeInterval, networkAvailable: Bool, sample: StallProgressSample) -> Decision {
        if sample.showsProgress(since: lastSample) { lastProgressAt = now }
        // Compare the next sample with this one, even when it shrank (a seek or an evicted range): refilling
        // from a lower level is still progress.
        lastSample = sample
        guard networkAvailable else {
            // The no-progress window restarts when the path comes back.
            lastProgressAt = now
            return .wait
        }
        return now - lastProgressAt >= PlaybackTuning.stallNoProgressTimeout ? .act : .wait
    }
}

/// The clock, sleep, network path and item progress a stall recovery reads; tests replace them with fakes.
struct StallRecoveryEnvironment: Sendable {
    var now: @MainActor @Sendable () -> TimeInterval
    var sleep: @MainActor @Sendable (Duration) async throws -> Void
    var isNetworkAvailable: @MainActor @Sendable () async -> Bool
    var progress: @MainActor @Sendable (AVPlayerItem) -> StallProgressSample

    static let live = StallRecoveryEnvironment(
        now: { ProcessInfo.processInfo.systemUptime },
        sleep: { try await Task.sleep(for: $0) },
        isNetworkAvailable: { await VideoPreloadCache.shared.isNetworkPathUsable },
        progress: { StallProgressSample(item: $0) }
    )

    /// Waits out a stall: the initial self-heal delay, then, for streamed playback, polls until `tracker` says
    /// to act. A downloaded file needs no network and loads nothing more, so it acts right after the delay.
    /// `sample` returns nil once the recovery no longer applies (item, video or transport changed).
    /// Returns true when the caller should nudge or reload, false when the wait was abandoned or cancelled.
    @MainActor
    func waitOutStall(
        tracker: StallWaitTracker, isStreamed: Bool = true, sample: @MainActor () -> StallProgressSample?
    ) async -> Bool {
        var tracker = tracker
        do { try await sleep(PlaybackTuning.stallRecoveryDelay) } catch { return false }
        guard isStreamed else { return !Task.isCancelled && sample() != nil }
        while !Task.isCancelled {
            let online = await isNetworkAvailable()
            guard !Task.isCancelled, let current = sample() else { return false }
            if tracker.decide(now: now(), networkAvailable: online, sample: current) == .act { return true }
            do { try await sleep(PlaybackTuning.stallRecoveryPollInterval) } catch { return false }
        }
        return false
    }
}

extension AVPlayerItem {
    /// Ends the start-up buffer limit: a streamed item keeps minutes of media ahead for weak networks.
    func releaseStartupForwardBuffer() {
        preferredForwardBufferDuration = PlaybackTuning.steadyForwardBufferSeconds
    }
}
