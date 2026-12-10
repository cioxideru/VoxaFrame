import Foundation

/// Why an offline file cannot be used; the text tells the user what to do next.
public enum OfflineLibraryError: Error, LocalizedError {
    case invalidFile, unavailable, missingAudio
    public var errorDescription: String? {
        switch self {
        case .invalidFile: "The downloaded file is missing or invalid. Retry the download."
        case .unavailable: "This variant is unavailable for offline download. Refresh the available variants."
        case .missingAudio: "Download an original audio track before playing this video variant."
        }
    }
}
