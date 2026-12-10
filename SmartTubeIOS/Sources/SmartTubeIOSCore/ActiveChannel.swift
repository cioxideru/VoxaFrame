import Foundation
import os

// MARK: - ActiveChannel
//
// The Brand Account the signed-in user selected. Process-wide rather than set per instance like
// `setAuthToken`: many InnerTubeAPI instances exist, and one that missed the change would silently
// act as the wrong channel. InnerTubeAPI reads it while building each authenticated request.

public final class ActiveChannel: Sendable {
    public static let shared = ActiveChannel()

    static let headerField = "X-Goog-Pageid"

    private let state = OSAllocatedUnfairLock<(pageId: String?, generation: Int)>(initialState: (nil, 0))

    public init() {}

    /// nil = the primary account (no header).
    public var pageId: String? { state.withLock { $0.pageId } }

    /// Grows with every selection, so work started for one selection can tell that the account changed even
    /// when it changed back (A → B → A) before the work ended (PLAN-0058).
    public var generation: Int { state.withLock { $0.generation } }

    public func set(pageId: String?) {
        state.withLock { $0 = (pageId, $0.generation + 1) }
    }

    /// Adds `X-Goog-Pageid` when a Brand Account is selected. Call only on requests that carry the
    /// account's authorization (Bearer or SAPISIDHASH); the OAuth token stays the primary account's.
    public func apply(to request: inout URLRequest) {
        guard let pageId else { return }
        request.setValue(pageId, forHTTPHeaderField: Self.headerField)
    }
}
