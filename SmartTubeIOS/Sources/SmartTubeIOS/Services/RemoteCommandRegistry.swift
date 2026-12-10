import Foundation
import Synchronization

/// One handler attached to a shared lock-screen command; `remove` detaches exactly that handler.
struct RemoteCommandRegistration: @unchecked Sendable {
    // The command and its target token are not Sendable; they are only touched through `remove`.
    let remove: () -> Void
}

/// Owner of the process-wide lock-screen command handlers (`MPRemoteCommandCenter` is shared by every player).
/// Installing replaces the previous owner's handlers, so only one player answers a button; releasing is
/// owner-scoped, so stopping the Shorts player cannot strip the main player's handlers.
final class RemoteCommandRegistry: Sendable {
    static let shared = RemoteCommandRegistry()

    private struct State {
        var owner: UUID?
        var registrations: [RemoteCommandRegistration] = []
    }

    private let state = Mutex(State())

    /// The player whose handlers are installed, if any.
    var owner: UUID? { state.withLock { $0.owner } }

    /// Removes the current handlers, whoever owns them, and makes `owner` the owner of the ones `register` adds.
    func install(owner: UUID, _ register: () -> [RemoteCommandRegistration]) {
        let previous = state.withLock { state in
            defer {
                state.owner = owner
                state.registrations = []
            }
            return state.registrations
        }
        previous.forEach { $0.remove() }
        let added = register()
        let orphaned = state.withLock { state in
            guard state.owner == owner else { return added }
            state.registrations += added
            return []
        }
        orphaned.forEach { $0.remove() }
    }

    /// Removes `owner`'s handlers; does nothing when another player installed its handlers since.
    @discardableResult
    func release(owner: UUID) -> Bool {
        let removed: [RemoteCommandRegistration]? = state.withLock { state in
            guard state.owner == owner else { return nil }
            defer {
                state.owner = nil
                state.registrations = []
            }
            return state.registrations
        }
        removed?.forEach { $0.remove() }
        return removed != nil
    }
}
