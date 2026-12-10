import SwiftUI

#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// A cover saved with an offline entry, read off the main actor; the placeholder stays until it decodes.
struct OfflineArtworkImage<Placeholder: View>: View {
    let url: URL
    @ViewBuilder let placeholder: Placeholder
    @State private var image: Image?

    var body: some View {
        Group {
            if let image {
                image.resizable().scaledToFit()
            } else {
                placeholder
            }
        }
        .task(id: url) {
            image = await Self.read(url).flatMap(Self.image)
        }
    }

    /// The file read runs off the main actor.
    @concurrent nonisolated static func read(_ url: URL) async -> Data? {
        try? Data(contentsOf: url)
    }

    static func image(_ data: Data) -> Image? {
        #if canImport(UIKit)
        UIImage(data: data).map { Image(uiImage: $0) }
        #else
        NSImage(data: data).map { Image(nsImage: $0) }
        #endif
    }
}
