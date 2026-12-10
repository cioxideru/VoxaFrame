import AVFoundation
import Foundation
import Testing

@testable import SmartTubeIOS

@Suite("Relative seeks")
@MainActor
struct PlaybackSeekRelativeTests {

    @Test("Rapid relative seeks add up before the first seek lands")
    func rapidPressesAccumulate() throws {
        let vm = PlaybackViewModel()
        vm.player.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
        defer { vm.stop() }
        vm.currentTime = 50

        vm.seekRelative(seconds: 10)
        vm.seekRelative(seconds: 10)
        vm.seekRelative(seconds: 10)

        // The completions cannot run yet: they need the main actor this test holds.
        #expect(try #require(vm.pendingSeek).target == 80)
        #expect(vm.currentTime == 50)

        vm.seekRelative(seconds: -10)
        #expect(try #require(vm.pendingSeek).target == 70)
    }

    @Test("A relative seek is clamped to the video's length and start")
    func clampsToBounds() throws {
        let vm = PlaybackViewModel()
        vm.player.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
        defer { vm.stop() }
        vm.duration = 95
        vm.currentTime = 90

        vm.seekRelative(seconds: 10)
        #expect(try #require(vm.pendingSeek).target == 95)

        vm.currentTime = 5
        vm.pendingSeek = nil
        vm.seekRelative(seconds: -10)
        #expect(try #require(vm.pendingSeek).target == 0)
    }

    @Test("A pending seek on a replaced item is not the base for the next one")
    func pendingSeekOnOldItemIgnored() throws {
        let vm = PlaybackViewModel()
        let old = AVPlayerItem(asset: AVMutableComposition())
        vm.player.replaceCurrentItem(with: old)
        defer { vm.stop() }
        vm.pendingSeek = PendingSeek(item: old, target: 200)
        vm.player.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
        vm.currentTime = 20

        vm.seekRelative(seconds: 10)
        #expect(try #require(vm.pendingSeek).target == 30)
    }
}
