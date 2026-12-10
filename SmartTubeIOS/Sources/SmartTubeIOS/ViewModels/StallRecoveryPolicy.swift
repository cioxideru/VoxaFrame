import AVFoundation
import Foundation
import SmartTubeIOSCore

/// How much of a stalled item has arrived: media seconds loaded, bytes the access log counted, and media
/// buffered ahead of the playhead.
struct StallProgressSample: Equatable, Sendable {
    var loadedSeconds: TimeInterval
    var bytesTransferred: Int64
    var bufferedAhead: TimeInterval

    /// Data arrived since `earlier`: more media loaded or more bytes transferred.
    func showsProgress(since earlier: StallProgressSample) -> Bool {
        loadedSeconds > earlier.loadedSeconds + 0.01 || bytesTransferred > earlier.bytesTransferred
    }
}

extension StallProgressSample {
    @MainActor
    init(item: AVPlayerItem) {
        let playhead = item.currentTime().seconds
        var loaded: TimeInterval = 0
        var ahead: TimeInterval = 0
        for range in item.loadedTimeRanges.map(\.timeRangeValue) {
            let start = range.start.seconds
            let end = range.end.seconds
            guard start.isFinite, end.isFinite, start <= end else { continue }
            loaded += end - start
            if playhead.isFinite, start <= playhead + 0.5, playhead < end { ahead = max(ahead, end - playhead) }
        }
        let bytes = item.accessLog()?.events.reduce(Int64(0)) { $0 + max(0, $1.numberOfBytesTransferred) } ?? 0
        self.init(loadedSeconds: loaded, bytesTransferred: bytes, bufferedAhead: ahead)
    }
}

/// Decides when a waiting stall recovery acts. Offline it waits for the path to return; while data keeps
/// arriving it waits for the player to resume on its own. It acts after `stallNoProgressTimeout` without data,
/// or at once when enough media is buffered ahead and the player still does not move.
struct StallWaitTracker: Sendable {
    enum Decision: Equatable, Sendable { case wait, act }

    private var lastProgressAt: TimeInterval
    private var lastSample: StallProgressSample

    init(now: TimeInterval, sample: StallProgressSample) {
        lastProgressAt = now
        lastSample = sample
    }

    mutating func decide(now: TimeInterval, networkAvailable: Bool, sample: StallProgressSample) -> Decision {
        if sample.showsProgress(since: lastSample) {
            lastSample = sample
            lastProgressAt = now
        }
        guard networkAvailable else {
            // The no-progress window restarts when the path comes back.
            lastProgressAt = now
            return .wait
        }
        if sample.bufferedAhead >= PlaybackTuning.stallStuckBufferedAhead { return .act }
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

    /// Waits out a stall: the initial self-heal delay, then polls until `tracker` says to act.
    /// `sample` returns nil once the recovery no longer applies (item, video or transport changed).
    /// Returns true when the caller should nudge or reload, false when the wait was abandoned or cancelled.
    @MainActor
    func waitOutStall(
        tracker: StallWaitTracker, sample: @MainActor () -> StallProgressSample?
    ) async -> Bool {
        var tracker = tracker
        do { try await sleep(PlaybackTuning.stallRecoveryDelay) } catch { return false }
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
