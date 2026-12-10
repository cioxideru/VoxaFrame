import Testing

@testable import SmartTubeIOSCore

@Suite("Channels list name filter")
struct ChannelSearchFilterTests {
    private let channels = [
        Channel(id: "c1", title: "Café Música"),
        Channel(id: "c2", title: "Linus Tech Tips"),
        Channel(id: "c3", title: "Kurzgesagt"),
    ]

    @Test("A blank query keeps every channel in order", arguments: ["", "   "])
    func blankQueryKeepsAll(query: String) {
        #expect(ChannelSearchFilter.filter(channels, query: query).map(\.id) == ["c1", "c2", "c3"])
    }

    @Test("Matching ignores case and diacritics", arguments: ["cafe", "MUSICA", "café mú", " tech "])
    func ignoresCaseAndDiacritics(query: String) {
        #expect(ChannelSearchFilter.filter(channels, query: query).count == 1)
    }

    @Test("No channel matches an unrelated query")
    func noMatches() {
        #expect(ChannelSearchFilter.filter(channels, query: "veritasium").isEmpty)
    }
}
