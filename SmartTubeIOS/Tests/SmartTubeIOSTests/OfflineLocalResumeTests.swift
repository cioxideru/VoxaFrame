import AVFoundation
import Foundation
import Testing

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

// PLAN-0056: a downloaded video resumes from the position saved for it, with the streaming path's rules.

@Suite("Downloaded video resumes from its saved position (PLAN-0056)")
@MainActor
struct OfflineLocalResumeTests {

    private func video(id: String, watchProgress: Double? = nil) -> Video {
        var video = Video(id: id, title: "Saved", channelTitle: "Test", duration: 60, watchProgress: watchProgress)
        video.localFileURL = URL(fileURLWithPath: "/saved/\(id).mp4")
        return video
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        return condition()
    }

    private func play(_ video: Video, savedPosition: TimeInterval) async -> (PlaybackViewModel, LocalMediaProbe) {
        let store = VideoStateStore(suiteName: "test-\(UUID().uuidString)")
        await store.save(videoId: video.id, position: savedPosition, duration: 60)
        let model = PlaybackViewModel()
        let media = LocalMediaProbe()
        model.offlineMedia = media
        model.offlineSponsor = NoStoredSponsorSegments()
        model.videoStates = store
        model.audioSession = PlaybackAudioSession(driver: .init(configure: {}, setActive: { _ in }))
        model.load(video: video, incognito: true)
        return (model, media)
    }

    @Test("A downloaded video seeks to its saved position once the local item is ready")
    func resumesSavedPosition() async {
        let (model, media) = await play(video(id: "localresume1"), savedPosition: 30)
        defer { model.stop() }
        #expect(await eventually { model.player.currentItem === media.prepared && !model.isLoading })
        #expect(await eventually { model.currentTime == 30 })
        #expect(model.savedPositionToRestore == nil)
    }

    @Test("A downloaded video YouTube reports as fully watched starts from the beginning")
    func fullYouTubeWatchStartsOver() async {
        let (model, media) = await play(video(id: "localresume2", watchProgress: 1), savedPosition: 30)
        defer { model.stop() }
        #expect(await eventually { model.player.currentItem === media.prepared && !model.isLoading })
        #expect(model.savedPositionToRestore == nil)
        #expect(model.currentTime == 0)
        #expect(await model.videoStates.state(for: "localresume2") == nil)
    }
}
