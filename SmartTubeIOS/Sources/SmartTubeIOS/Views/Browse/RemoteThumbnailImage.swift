import SmartTubeIOSCore
import SwiftUI

#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Loads a card thumbnail like `AsyncImage`, except that an HTTP error answer is a failure. YouTube's image CDN
/// answers a missing size with 404 and a grey placeholder JPEG, which `AsyncImage` shows as the thumbnail; here the
/// phase is `.failure`, so the card steps down its `VideoThumbnailChain`.
struct RemoteThumbnailImage<Content: View>: View {
    let url: URL?
    @ViewBuilder let content: (AsyncImagePhase) -> Content
    @State private var loaded: Loaded?

    private struct Loaded {
        let url: URL
        let phase: AsyncImagePhase
    }

    private struct UnusableThumbnail: Error {}

    var body: some View {
        content(phase)
            .task(id: url) { await load() }
    }

    /// `.empty` until the current URL answered; an answer for an earlier URL is never shown.
    private var phase: AsyncImagePhase {
        guard let url, let loaded, loaded.url == url else { return .empty }
        return loaded.phase
    }

    private func load() async {
        guard let url else { return }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard !Task.isCancelled else { return }
            if ThumbnailResponse.isUsable(response), let image = Self.image(data) {
                loaded = Loaded(url: url, phase: .success(image))
            } else {
                loaded = Loaded(url: url, phase: .failure(UnusableThumbnail()))
            }
        } catch {
            // A cancelled load (the card left the screen or changed URL) is not a failure.
            guard !Task.isCancelled else { return }
            loaded = Loaded(url: url, phase: .failure(error))
        }
    }

    private static func image(_ data: Data) -> Image? {
        #if canImport(UIKit)
        UIImage(data: data).map { Image(uiImage: $0) }
        #else
        NSImage(data: data).map { Image(nsImage: $0) }
        #endif
    }
}
