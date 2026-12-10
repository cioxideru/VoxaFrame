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

    @Test("A resize that shortens the chain starts the new chain at its primary instead of past its end")
    func cursorRestartsOnChainChange() {
        let wide = video().thumbnailChain(pixelWidth: 800, highResolution: false)
        var cursor = ThumbnailFallbackCursor()
        for _ in 0..<3 { cursor = cursor.advanced(in: wide) }
        #expect(cursor.url(in: wide)?.lastPathComponent == "mqdefault.jpg")
        #expect(!cursor.hasFallback(in: wide))

        let narrower = video().thumbnailChain(pixelWidth: 600, highResolution: false)
        #expect(cursor.index(in: narrower) == -1)
        #expect(cursor.url(in: narrower)?.lastPathComponent == "sddefault.jpg")
        #expect(cursor.hasFallback(in: narrower))
    }

    @Test("Another video in the same card slot starts at its primary, a DeArrow thumbnail first")
    func cursorRestartsForAnotherVideo() {
        let first = video().thumbnailChain(pixelWidth: 800, highResolution: false)
        let cursor = ThumbnailFallbackCursor().advanced(in: first)
        let other = video(id: "xyz").thumbnailChain(pixelWidth: 800, highResolution: false)
        let deArrow = URL(string: "https://i.ytimg.com/vi/xyz/42.jpg")!

        #expect(cursor.url(in: other, primaryOverride: deArrow) == deArrow)
        #expect(cursor.advanced(in: other).url(in: other)?.lastPathComponent == "sddefault.jpg")
    }

    @Test("A CDN 404 (the grey placeholder for a missing size) is not a usable thumbnail", arguments: [404, 500, 302])
    func errorAnswerIsNotUsable(status: Int) throws {
        let url = try #require(URL(string: "https://i.ytimg.com/vi/abc/hq720.jpg"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        #expect(!ThumbnailResponse.isUsable(response))
    }

    @Test("A 200 answer and a file are usable thumbnails")
    func successAnswerIsUsable() throws {
        let url = try #require(URL(string: "https://i.ytimg.com/vi/abc/hq720.jpg"))
        let ok = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        #expect(ThumbnailResponse.isUsable(ok))
        let file = URLResponse(
            url: URL(fileURLWithPath: "/tmp/a.jpg"), mimeType: "image/jpeg", expectedContentLength: 1,
            textEncodingName: nil)
        #expect(ThumbnailResponse.isUsable(file))
    }
}
