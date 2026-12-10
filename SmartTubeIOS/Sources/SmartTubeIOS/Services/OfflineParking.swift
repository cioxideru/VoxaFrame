import Foundation

/// What pausing one attempt did to its transfer.
enum OfflinePauseOutcome: Equatable, Sendable {
    /// Suspended in place (an HLS package, or no running task): nothing was cancelled.
    case held
    /// A direct file was cancelled for resume data, which is on disk; its completion has been handled.
    case parked
    /// The job was cancelled while it parked; nothing of it is kept.
    case cancelled
    /// The task ended on its own before the cancel took effect; its normal completion reports the result.
    case finished
}

/// Hands a pause's outcome from the task's completion callback (delegate queue) to the pause that cancelled it
/// (async), in either order. All state is guarded by `lock`; continuations are resumed inside it.
final class OfflineParkingLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var parking: Set<UUID> = []
    private var results: [UUID: OfflinePauseOutcome] = [:]
    private var waiters: [UUID: CheckedContinuation<OfflinePauseOutcome, Never>] = [:]

    func begin(_ attempt: UUID) {
        lock.withLock {
            parking.insert(attempt)
            results[attempt] = nil
        }
    }

    /// Called from the completion callback. Nil when the attempt was not parking (an ordinary completion).
    @discardableResult func complete(_ attempt: UUID, error: Error?, cancelled: Bool) -> OfflinePauseOutcome? {
        lock.withLock {
            guard parking.remove(attempt) != nil else { return nil }
            let outcome: OfflinePauseOutcome =
                cancelled ? .cancelled : (error as? URLError)?.code == .cancelled ? .parked : .finished
            if let waiter = waiters.removeValue(forKey: attempt) {
                waiter.resume(returning: outcome)
            } else {
                results[attempt] = outcome
            }
            return outcome
        }
    }

    /// The outcome of the parking started with `begin`, whether its completion arrived before or after this call.
    func wait(_ attempt: UUID) async -> OfflinePauseOutcome {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if let result = results.removeValue(forKey: attempt) {
                    continuation.resume(returning: result)
                } else if parking.contains(attempt) {
                    waiters[attempt] = continuation
                } else {
                    continuation.resume(returning: .finished)
                }
            }
        }
    }
}
