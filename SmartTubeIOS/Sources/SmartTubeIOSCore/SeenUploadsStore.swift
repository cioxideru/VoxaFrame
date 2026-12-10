import Foundation

// MARK: - SeenUploadsStore
//
// Persists `SeenUploads` (recent video IDs per channel and the last check time) for the
// new-upload notifications. Local to this device: never synced over iCloud, so two devices
// each announce a video once.

public actor SeenUploadsStore: UserDefaultsBackedStore {
    public static let shared = SeenUploadsStore()

    static let defaultsKey = "st_seen_uploads_v1"

    let defaults: UserDefaults
    private var value = SeenUploads()

    private init() {
        defaults = .standard
        if let loaded = Self.loadFrom(.standard) { value = loaded }
    }

    /// Tests pass an isolated suite name.
    public init(suiteName: String) {
        defaults = UserDefaults(suiteName: suiteName) ?? .standard
        if let loaded = Self.loadFrom(defaults) { value = loaded }
    }

    func encodedValue() -> SeenUploads { value }
    func decodeValue(_ decoded: SeenUploads) { value = decoded }

    public func current() -> SeenUploads { value }

    public func replace(with state: SeenUploads) {
        value = state
        persist()
    }

    public func delivered(_ videoID: String) {
        value.delivered(videoID)
        persist()
    }

    public func deliveryFailed(_ videoID: String) {
        value.deliveryFailed(videoID)
        persist()
    }

    /// Forgets everything, so the next check seeds again (used when the feature is turned off).
    public func reset() {
        value = SeenUploads()
        persist()
    }
}
