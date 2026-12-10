import Foundation
import Testing

@testable import SmartTubeIOSCore

@Suite("Card thumbnail size from the rendered width")
struct VideoThumbnailChainTests {
    private let apiURL = URL(string: "https://i.ytimg.com/vi/abc/hqdefault.jpg?sqp=api")!

    private func video(isShort: Bool = false, playlistId: String? = nil, id: String = "abc") -> Video {
        Video(id: id, title: "T", channelTitle: "C", thumbnailURL: apiURL, isShort: isShort, playlistId: playlistId)
    }

    private func names(_ urls: [URL]) -> [String] { urls.map(\.lastPathComponent) }

    @Test("A narrow card (iPhone list row, 148 pt at 3x) keeps the API thumbnail")
    func narrowCardKeepsAPIThumbnail() {
        let chain = video().thumbnailChain(pixelWidth: 148 * 3, highResolution: false)
        #expect(chain.primary == apiURL)
        #expect(names(chain.fallbacks) == ["sddefault.jpg", "hqdefault.jpg", "mqdefault.jpg"])
    }

    @Test("An iPad grid card (300 pt at 2x) starts at sddefault and steps down")
    func iPadCardStartsAtSD() {
        let chain = video().thumbnailChain(pixelWidth: 300 * 2, highResolution: false)
        #expect(chain.primary?.lastPathComponent == "sddefault.jpg")
        #expect(names(chain.fallbacks) == ["hqdefault.jpg", "mqdefault.jpg"])
    }

    @Test("A card wider than sddefault starts at hq720", arguments: [700.0, 1280, 2400])
    func wideCardStartsAtHQ720(pixelWidth: Double) {
        let chain = video().thumbnailChain(pixelWidth: pixelWidth, highResolution: false)
        #expect(chain.primary?.lastPathComponent == "hq720.jpg")
        #expect(names(chain.fallbacks) == ["sddefault.jpg", "hqdefault.jpg", "mqdefault.jpg"])
    }

    @Test("High Resolution starts at maxresdefault whatever the width", arguments: [100.0, 2400])
    func highResolutionStartsAtMaxRes(pixelWidth: Double) {
        let chain = video().thumbnailChain(pixelWidth: pixelWidth, highResolution: true)
        #expect(chain.primary?.lastPathComponent == "maxresdefault.jpg")
        #expect(names(chain.fallbacks) == ["hq720.jpg", "sddefault.jpg", "hqdefault.jpg", "mqdefault.jpg"])
    }

    @Test("Playlist placeholder cards and Shorts keep the API thumbnail on wide cards", arguments: [false, true])
    func placeholdersAndShortsKeepAPIThumbnail(highResolution: Bool) {
        let playlist = video(playlistId: "PL1", id: "PL1")
        let short = video(isShort: true)
        for card in [playlist, short] {
            let chain = card.thumbnailChain(pixelWidth: 1600, highResolution: highResolution)
            #expect(chain.primary == apiURL)
            #expect(names(chain.fallbacks) == ["sddefault.jpg", "hqdefault.jpg", "mqdefault.jpg"])
        }
    }

    @Test("Without an API thumbnail a narrow card starts at the first fallback")
    func missingAPIThumbnail() {
        let bare = Video(id: "abc", title: "T", channelTitle: "C")
        #expect(
            bare.thumbnailChain(pixelWidth: 200, highResolution: false).primary?.lastPathComponent == "sddefault.jpg")
    }
}
