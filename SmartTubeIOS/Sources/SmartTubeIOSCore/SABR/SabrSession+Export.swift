import Foundation

extension SabrSession {
    /// Writes the whole of `format` to `fileURL` as one fragmented MP4: the init segment, then every
    /// media segment in order. Yandex voice-over uploads the original audio this way when SABR is the
    /// only source of it (PLAN-0060).
    public func writeTrack(of format: SabrFormat, to fileURL: URL) async throws {
        let index = try await index(for: format)
        guard !index.segmentDurations.isEmpty else {
            throw SabrStreamError.segmentUnavailable(itag: format.itag, segment: 1)
        }
        try index.initSegment.write(to: fileURL)
        let file = try FileHandle(forWritingTo: fileURL)
        defer { try? file.close() }
        try file.seekToEnd()
        for number in 1...index.segmentDurations.count {
            try Task.checkCancellation()
            try file.write(contentsOf: try await segment(number, of: format))
        }
        try file.close()
    }
}
