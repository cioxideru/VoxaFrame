import Foundation

/// How the tracks chosen in Playback options become one file the user can share or save.
public enum OfflineFileExport: Equatable, Sendable {
    /// The saved MP4 already holds picture and sound: it is shared as it is.
    case savedFile
    /// Picture and a separately saved sound track are copied into one file without re-encoding.
    case remux
    /// A Yandex voice-over is mixed over the original sound; mixing re-encodes the file.
    case mixVoiceOver

    /// A saved MP4 variant can leave the app as a file; an HLS package (`.movpkg`) cannot.
    public static func canShare(_ track: OfflineTrack) -> Bool { track.kind == .video }

    /// `video` comes from `OfflineCoordinator.playbackVideo`, which already guarantees a sound source.
    public static func plan(for video: Video) throws(OfflineFileExportError) -> Self {
        guard let file = video.localFileURL, file.isFileURL else { throw .invalidFile }
        guard file.pathExtension.lowercased() != "movpkg" else { throw .systemPackage }
        if video.localTranslationFileURL != nil { return .mixVoiceOver }
        return video.localAudioFileURL == nil ? .savedFile : .remux
    }

    /// Longest file name stem; leaves room for the extension inside the common 255-byte limit.
    static let maximumStemLength = 120

    /// A file name from the video title that every share target and file system accepts.
    public static func filename(title: String, fallback: String, fileExtension: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        let cleaned = title.unicodeScalars.map { forbidden.contains($0) ? " " : String($0) }.joined()
        var stem = cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if stem.count > maximumStemLength { stem = String(stem.prefix(maximumStemLength)) }
        stem = stem.trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespaces))
        if stem.isEmpty { stem = fallback }
        return "\(stem).\(fileExtension)"
    }
}

public enum OfflineFileExportError: Error, LocalizedError, Equatable {
    case invalidFile, systemPackage, unsupportedFormat, failed

    public var errorDescription: String? {
        switch self {
        case .invalidFile: "The downloaded file is missing or invalid. Retry the download."
        case .systemPackage:
            "This quality is saved as an HLS package, which cannot be exported as a file. Download an MP4 variant to share it."
        case .unsupportedFormat: "This video format cannot be written to a shareable file."
        case .failed: "The file could not be prepared. Try again."
        }
    }
}
