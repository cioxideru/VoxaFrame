import AVFoundation
import Foundation
import Testing

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

/// A fake clock, network path and loading progress for stall recovery. `sleep` advances the clock. Past
/// `sleepLimit` sleeps it records an issue and throws, so a wait that should end fails fast instead of hanging;
/// with `parksAtLimit` (tests of an endless wait) it suspends until the test cancels the task.
@MainActor
private final class FakeStallWorld {
    var time: TimeInterval = 0
    var sleeps = 0
    var sleepLimit = 1_000
    var parksAtLimit = false
    /// Never yields; kept alive so waiting on it lasts until cancellation.
    private let gate = AsyncStream<Never>.makeStream()
    var online: (TimeInterval) -> Bool = { _ in true }
    var sample: (TimeInterval) -> StallProgressSample = { _ in
        StallProgressSample(loadedSeconds: 0, bytesTransferred: 0)
    }

    var environment: StallRecoveryEnvironment {
        StallRecoveryEnvironment(
            now: { [unowned self] in self.time },
            sleep: { [unowned self] duration in
                self.sleeps += 1
                if self.sleeps > self.sleepLimit {
                    guard self.parksAtLimit else {
                        Issue.record("stall recovery still waiting after \(self.sleepLimit) sleeps")
                        throw CancellationError()
                    }
                    for await _ in self.gate.stream {}
                    throw CancellationError()
                }
                let parts = duration.components
                self.time += Double(parts.seconds) + Double(parts.attoseconds) / 1e18
            },
            isNetworkAvailable: { [unowned self] in self.online(self.time) },
            progress: { [unowned self] _ in self.sample(self.time) }
        )
    }

    /// Yields until the recovery has slept past `sleepLimit`, with a deadline instead of an endless spin.
    func reachSleepLimit(within limit: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while sleeps <= sleepLimit {
            guard ContinuousClock.now < deadline else { return false }
            await Task.yield()
        }
        return true
    }

    func wait(isStreamed: Bool = true) async -> Bool {
        let environment = environment
        let tracker = StallWaitTracker(now: time, sample: sample(time))
        return await environment.waitOutStall(tracker: tracker, isStreamed: isStreamed) { [unowned self] in
            self.sample(self.time)
        }
    }
}

private func sample(loaded: TimeInterval = 0, bytes: Int64 = 0) -> StallProgressSample {
    StallProgressSample(loadedSeconds: loaded, bytesTransferred: bytes)
}

@Suite("Stall recovery waits on weak networks")
@MainActor
struct WeakNetworkStallRecoveryTests {

    @Test("No data on a working network: act after the no-progress timeout")
    func actsAfterNoProgressTimeout() async {
        let world = FakeStallWorld()
        #expect(await world.wait())
        #expect(world.time == PlaybackTuning.stallNoProgressTimeout)
    }

    @Test("Offline: wait for the path, then give it the full no-progress window")
    func waitsWhileOffline() async {
        let world = FakeStallWorld()
        world.online = { $0 >= 30 }
        #expect(await world.wait())
        // The last offline poll is at t=29; the path is back at t=30.
        #expect(world.time == 29 + PlaybackTuning.stallNoProgressTimeout)
    }

    @Test("Offline for good: never acts")
    func neverActsOffline() async {
        let world = FakeStallWorld()
        world.online = { _ in false }
        world.sleepLimit = 300
        world.parksAtLimit = true
        let task = Task { await world.wait() }
        #expect(await world.reachSleepLimit())
        task.cancel()
        #expect(await task.value == false)
        #expect(world.time >= 290)
    }

    @Test("Bytes still arriving: wait until they stop for the timeout")
    func waitsWhileBytesArrive() async {
        let world = FakeStallWorld()
        world.sample = { sample(bytes: Int64(min($0, 60)) * 10_000) }
        #expect(await world.wait())
        #expect(world.time == 60 + PlaybackTuning.stallNoProgressTimeout)
    }

    @Test("Loaded ranges still growing: wait until they stop for the timeout")
    func waitsWhileRangesGrow() async {
        let world = FakeStallWorld()
        world.sample = { sample(loaded: min($0, 45) * 0.5) }
        #expect(await world.wait())
        #expect(world.time == 45 + PlaybackTuning.stallNoProgressTimeout)
    }

    @Test("A minute already buffered while bytes still arrive: wait for the no-progress timeout")
    func waitsWithLargeBufferWhileBytesArrive() async {
        let world = FakeStallWorld()
        // 60 s of media loaded around the playhead; the connection keeps delivering until t=40.
        world.sample = { sample(loaded: 60, bytes: Int64(min($0, 40)) * 1_000) }
        #expect(await world.wait())
        #expect(world.time == 40 + PlaybackTuning.stallNoProgressTimeout)
    }

    @Test("Loaded ranges shrink, then refill without byte counts: still waiting while they grow")
    func waitsWhileRangesRefillAfterShrinking() async {
        let world = FakeStallWorld()
        // 60 s loaded, evicted down to 20 s at t=3, then refilled by 1 s per second until t=40.
        world.sample = { time in
            guard time >= 3 else { return sample(loaded: 60) }
            return sample(loaded: 20 + min(time, 40) - 3)
        }
        #expect(await world.wait())
        #expect(world.time == 40 + PlaybackTuning.stallNoProgressTimeout)
    }

    @Test("A downloaded file stalling offline recovers right after the self-heal delay")
    func localFileIgnoresNetwork() async {
        let world = FakeStallWorld()
        world.online = { _ in false }
        #expect(await world.wait(isStreamed: false))
        #expect(world.time == 2)
    }

    @Test("A recovery that no longer applies is abandoned")
    func abandonsWhenStateChanged() async {
        let world = FakeStallWorld()
        let environment = world.environment
        let tracker = StallWaitTracker(now: 0, sample: sample())
        #expect(await environment.waitOutStall(tracker: tracker) { nil } == false)
    }

    @Test("The tracker counts progress made while offline once the path returns")
    func trackerDecisions() {
        var tracker = StallWaitTracker(now: 0, sample: sample())
        #expect(tracker.decide(now: 5, networkAvailable: false, sample: sample()) == .wait)
        #expect(tracker.decide(now: 14, networkAvailable: true, sample: sample()) == .wait)
        #expect(tracker.decide(now: 15, networkAvailable: true, sample: sample()) == .act)
        var growing = StallWaitTracker(now: 0, sample: sample(bytes: 1))
        #expect(growing.decide(now: 9, networkAvailable: true, sample: sample(bytes: 2)) == .wait)
        #expect(growing.decide(now: 18, networkAvailable: true, sample: sample(bytes: 2)) == .wait)
        #expect(growing.decide(now: 19, networkAvailable: true, sample: sample(bytes: 2)) == .act)
    }

    // MARK: - The view model's recovery

    private func makeStalledModel(world: FakeStallWorld) -> (PlaybackViewModel, AVPlayerItem) {
        let vm = PlaybackViewModel()
        // The real transport observer would see the test item's paused status and cancel the recovery.
        vm.rateObserver?.invalidate()
        vm.rateObserver = nil
        vm.stallRecoveryEnvironment = world.environment
        let item = AVPlayerItem(url: URL(fileURLWithPath: "/dev/null"))
        vm.player.replaceCurrentItem(with: item)
        return (vm, item)
    }

    @Test("A rapid stall loop does not reload while offline")
    func offlineStallLoopDoesNotReload() async throws {
        let world = FakeStallWorld()
        world.online = { _ in false }
        world.sleepLimit = 20
        world.parksAtLimit = true
        let (vm, item) = makeStalledModel(world: world)
        let video = Video(id: "weak", title: "Weak", channelTitle: "C")
        vm.scheduleStallRecovery(
            item: item, recoveryCount: PlaybackTuning.maxStallRecoveryAttempts, trigger: "test",
            action: .reload(video: video, error: URLError(.networkConnectionLost)))
        let task = try #require(vm.stallRecoveryTask)
        #expect(await world.reachSleepLimit())
        #expect(vm.stallEscalationCount == 0)
        #expect(vm.exhaustiveRetryTask == nil)
        #expect(!task.isCancelled)
        vm.cancelStallRecovery()
        task.cancel()
        await task.value
    }

    @Test("An outside pause during a patient wait cancels the recovery")
    func outsidePauseCancelsPatientWait() async throws {
        let world = FakeStallWorld()
        world.online = { _ in false }
        world.sleepLimit = 5
        world.parksAtLimit = true
        let (vm, item) = makeStalledModel(world: world)
        vm.scheduleStallRecovery(item: item, recoveryCount: 1, trigger: "test")
        let task = try #require(vm.stallRecoveryTask)
        #expect(await world.reachSleepLimit())
        vm.handleTimeControlStatusChange(.paused)
        #expect(task.isCancelled)
        #expect(vm.stallRecoveryTask == nil)
        task.cancel()
        await task.value
    }

    @Test("A downloaded item stalling in airplane mode is recovered, not held for the network")
    func offlineLocalItemDoesNotWait() async throws {
        let world = FakeStallWorld()
        world.online = { _ in false }
        world.sleepLimit = 20
        let (vm, item) = makeStalledModel(world: world)
        vm.localPlaybackItem = item
        vm.scheduleStallRecovery(item: item, recoveryCount: 1, trigger: "test")
        let task = try #require(vm.stallRecoveryTask)
        // A regression that waits for the network hits the sleep limit, records an issue and ends.
        await task.value
        // Only the self-heal delay ran: no network polls.
        #expect(world.sleeps == 1)
    }

    // MARK: - Steady buffer for the active item

    private func makeActiveModel(video: Video) -> PlaybackViewModel {
        let vm = PlaybackViewModel()
        vm.audioSession = PlaybackAudioSession(driver: .init(configure: {}, setActive: { _ in }))
        vm.currentVideo = video
        vm.isIncognito = true
        vm.duration = 1
        vm.player.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
        vm.requestAudioPlayback()
        return vm
    }

    private func preparedShort(for video: Video) -> (AVPlayerItem, PlayerInfo) {
        let item = AVPlayerItem(asset: AVMutableComposition())
        item.preferredForwardBufferDuration = PlaybackTuning.shortsForwardBufferSeconds
        let info = PlayerInfo(
            video: video, formats: [], hlsURL: URL(fileURLWithPath: "/dev/null"), dashURL: nil,
            captionTracks: [], trackingURLs: nil, endCards: [])
        return (item, info)
    }

    @Test("A promoted Shorts preload gets the steady buffer once it is the ready, active item")
    func promotedShortGetsSteadyBuffer() async {
        let video = Video(id: "short", title: "Short", channelTitle: "C")
        let vm = makeActiveModel(video: video)
        let (item, info) = preparedShort(for: video)
        vm.player.replaceCurrentItem(with: item)
        vm.attemptItemBecameReady(item, video: video, info: info, label: "test", isMuxedFallback: false)
        vm.phase2Task?.cancel()  // The ready callback must not reach the network.
        #expect(item.preferredForwardBufferDuration == PlaybackTuning.steadyForwardBufferSeconds)
        vm.stop()
        await vm.audioPlaybackTask?.value
    }

    @Test("A speculative preload outside the active session keeps its small buffer")
    func speculativePreloadKeepsSmallBuffer() {
        let video = Video(id: "next", title: "Next", channelTitle: "C")
        let vm = PlaybackViewModel()  // Never requested playback: owns no audio session.
        let (item, info) = preparedShort(for: video)
        vm.attemptItemBecameReady(item, video: video, info: info, label: "test", isMuxedFallback: false)
        #expect(item.preferredForwardBufferDuration == PlaybackTuning.shortsForwardBufferSeconds)
    }
}
