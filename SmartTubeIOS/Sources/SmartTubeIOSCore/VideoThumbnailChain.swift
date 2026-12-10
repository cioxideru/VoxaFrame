import Foundation

// MARK: - VideoThumbnailChain
//
// Which thumbnail a video card asks for first, and what it steps down to when that image fails.
// The card's width in device pixels (points × display scale) picks the size: a card wider than the
// API thumbnail is usually drawn (an iPad or Mac grid card) starts at the smallest CDN size that covers
// it, so it is sharp without High Resolution. Narrow cards (iPhone list rows) keep the light API image.

public struct VideoThumbnailChain: Equatable, Sendable {
    /// Tried first.
    public let primary: URL?
    /// Tried in order after `primary` fails.
    public let fallbacks: [URL]
}

extension Video {
    /// Pixel widths of YouTube's static 16:9 thumbnail sizes (`mqdefault` … `hq720`).
    public enum ThumbnailWidth {
        public static let mq: Double = 320
        public static let hq: Double = 480
        public static let sd: Double = 640
        public static let hq720: Double = 1280
    }

    /// The thumbnail chain for a card `pixelWidth` device pixels wide.
    /// `highResolution` is Settings › High Resolution: `maxresdefault` first, as before.
    /// Sized CDN URLs are built from `/vi/<id>/`, so they only make sense for real videos: playlist placeholder
    /// cards (`id == playlistId`) would walk them against a playlist ID and end on a grey box, and Shorts would
    /// swap their portrait thumbnail for a landscape one. Those keep the API thumbnail.
    public func thumbnailChain(pixelWidth: Double, highResolution: Bool) -> VideoThumbnailChain {
        let standard = VideoThumbnailChain(
            primary: thumbnailURL ?? thumbnailFallbackURLs.first, fallbacks: thumbnailFallbackURLs)
        guard playlistId != id, !isShort else { return standard }
        if highResolution {
            return VideoThumbnailChain(primary: maxResThumbnailURL, fallbacks: highResThumbnailFallbackURLs)
        }
        guard pixelWidth > ThumbnailWidth.hq else { return standard }
        let sizes: [(width: Double, url: URL?)] = [
            (ThumbnailWidth.mq, mqThumbnailURL),
            (ThumbnailWidth.hq, highQualityThumbnailURL),
            (ThumbnailWidth.sd, sdThumbnailURL),
            (ThumbnailWidth.hq720, hq720ThumbnailURL),
        ]
        let covering = sizes.firstIndex { $0.width >= pixelWidth } ?? sizes.count - 1
        let chain = sizes[...covering].reversed().compactMap(\.url)
        return VideoThumbnailChain(primary: chain.first, fallbacks: Array(chain.dropFirst()))
    }
}

// MARK: - ThumbnailFallbackCursor
//
// How far a card has stepped down its thumbnail chain after failed loads. The position belongs to the chain it
// was reached in: a new chain (another video, or a resize that changes the size) starts again at its primary,
// so an index left over from a longer chain never points past a shorter one.

public struct ThumbnailFallbackCursor: Equatable, Sendable {
    private var chain: VideoThumbnailChain?
    /// -1 = the primary; 0… = `chain.fallbacks`.
    private var position = -1

    public init() {}

    public func index(in chain: VideoThumbnailChain) -> Int {
        self.chain == chain ? position : -1
    }

    /// The URL to load now; `primaryOverride` (a DeArrow thumbnail) replaces the chain's primary.
    public func url(in chain: VideoThumbnailChain, primaryOverride: URL? = nil) -> URL? {
        let index = index(in: chain)
        if index < 0 { return primaryOverride ?? chain.primary }
        return index < chain.fallbacks.count ? chain.fallbacks[index] : nil
    }

    public func hasFallback(in chain: VideoThumbnailChain) -> Bool {
        index(in: chain) + 1 < chain.fallbacks.count
    }

    /// The cursor after the current URL failed.
    public func advanced(in chain: VideoThumbnailChain) -> ThumbnailFallbackCursor {
        var next = ThumbnailFallbackCursor()
        next.chain = chain
        next.position = index(in: chain) + 1
        return next
    }
}

// MARK: - ThumbnailResponse

public enum ThumbnailResponse {
    /// YouTube's image CDN answers a size a video does not have (`hq720`, `sddefault`) with 404 and a grey
    /// placeholder JPEG, so only a 2xx answer is the thumbnail; a non-HTTP answer (a file) counts as usable.
    public static func isUsable(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse else { return true }
        return (200..<300).contains(http.statusCode)
    }
}
