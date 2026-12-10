import Foundation
import Testing

@testable import SmartTubeIOS

// PLAN-0056: every player shares one lock-screen command center; only the current owner may remove its handlers.

@Suite("Lock-screen command handlers are owner-scoped (PLAN-0056)")
struct RemoteCommandRegistryTests {

    /// Counts how many of the handlers added for one player are still attached.
    private final class Handlers: @unchecked Sendable {
        private let lock = NSLock()
        private var attached = 0
        var attachedHandlers: Int { lock.withLock { attached } }

        func register(_ count: Int = 3) -> [RemoteCommandRegistration] {
            (0..<count).map { _ in
                lock.withLock { attached += 1 }
                return RemoteCommandRegistration { [self] in lock.withLock { attached -= 1 } }
            }
        }
    }

    @Test("Stopping a player that is no longer the owner keeps the current owner's handlers")
    func staleOwnerCannotRemove() {
        let registry = RemoteCommandRegistry()
        let main = UUID()
        let shorts = UUID()
        let mainHandlers = Handlers()
        let shortsHandlers = Handlers()
        registry.install(owner: shorts) { shortsHandlers.register() }
        registry.install(owner: main) { mainHandlers.register() }

        #expect(!registry.release(owner: shorts))
        #expect(mainHandlers.attachedHandlers == 3)
        #expect(registry.owner == main)
    }

    @Test("Installing replaces the previous owner's handlers, so only one player answers a button")
    func installReplacesPreviousOwner() {
        let registry = RemoteCommandRegistry()
        let main = UUID()
        let shorts = UUID()
        let mainHandlers = Handlers()
        let shortsHandlers = Handlers()
        registry.install(owner: main) { mainHandlers.register() }
        registry.install(owner: shorts) { shortsHandlers.register() }

        #expect(mainHandlers.attachedHandlers == 0)
        #expect(shortsHandlers.attachedHandlers == 3)
        #expect(registry.owner == shorts)
    }

    @Test("Reinstalling for the same owner does not accumulate handlers; releasing removes them")
    func ownerReinstallAndRelease() {
        let registry = RemoteCommandRegistry()
        let main = UUID()
        let handlers = Handlers()
        registry.install(owner: main) { handlers.register() }
        registry.install(owner: main) { handlers.register() }
        #expect(handlers.attachedHandlers == 3)

        #expect(registry.release(owner: main))
        #expect(handlers.attachedHandlers == 0)
        #expect(registry.owner == nil)
    }
}
