import Foundation
import Testing

@testable import SmartTubeIOSCore

// MARK: - ChannelWatchProgressTests (PLAN-0058)
//
// Channel pages show YouTube's own watch progress: the WEB `lockupViewModel` carries it as a progress bar on the
// thumbnail once the channel browse is signed with the account's web session (SAPISIDHASH); videos still without it
// take the account History's progress. Fixture shapes follow live channel Videos-tab captures (one metadata row
// [views, age], `image.sources` thumbnails).

/// Answers WEB requests on www.youtube.com with `channelBody` and TV requests (History) with `historyBody`, and
/// records every request. Shared statics: the suite is `.serialized`.
private final class ChannelRoutingURLProtocol: URLProtocol, @unchecked Sendable {
    struct Recorded: Sendable {
        let host: String
        let headers: [String: String]
    }

    private static let lock = NSLock()
    // Read and written only under `lock`.
    nonisolated(unsafe) private static var recorded: [Recorded] = []
    // Read and written only under `lock`.
    nonisolated(unsafe) private static var channelBody = Data("{}".utf8)
    // Read and written only under `lock`.
    nonisolated(unsafe) private static var historyBody = Data("{}".utf8)
    // Read and written only under `lock`; called before a History reply is sent (an account switch while the
    // request is in flight).
    nonisolated(unsafe) private static var beforeHistoryReply: (@Sendable () -> Void)?

    static func reset(
        channel: [String: Any], history: [String: Any] = [:], beforeHistoryReply hook: (@Sendable () -> Void)? = nil
    ) throws {
        let channelData = try JSONSerialization.data(withJSONObject: channel)
        let historyData = try JSONSerialization.data(withJSONObject: history)
        lock.withLock {
            recorded = []
            channelBody = channelData
            historyBody = historyData
            beforeHistoryReply = hook
        }
    }

    static func requests() -> [Recorded] { lock.withLock { recorded } }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let host = url.host ?? ""
        let (reply, hook) = Self.lock.withLock {
            Self.recorded.append(Recorded(host: host, headers: request.allHTTPHeaderFields ?? [:]))
            return host == "www.youtube.com" ? (Self.channelBody, nil) : (Self.historyBody, Self.beforeHistoryReply)
        }
        hook?()
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private enum ChannelFixtures {
    static func lockup(id: String, overlays: [[String: Any]] = [], age: String = "3 weeks ago") -> [String: Any] {
        [
            "contentId": id,
            "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
            "rendererContext": [
                "commandContext": ["onTap": ["innertubeCommand": ["watchEndpoint": ["videoId": id]]]]
            ],
            "metadata": [
                "lockupMetadataViewModel": [
                    "title": ["content": "Video \(id)"],
                    "metadata": [
                        "contentMetadataViewModel": [
                            "metadataRows": [
                                [
                                    "metadataParts": [
                                        ["text": ["content": "12K views"]],
                                        ["text": ["content": age]],
                                    ]
                                ]
                            ]
                        ]
                    ],
                ]
            ],
            "contentImage": [
                "thumbnailViewModel": [
                    "image": [
                        "sources": [
                            ["url": "https://i.ytimg.com/vi/\(id)/hqdefault.jpg?small", "width": 168, "height": 94],
                            ["url": "https://i.ytimg.com/vi/\(id)/hqdefault.jpg?large", "width": 336, "height": 188],
                        ]
                    ],
                    "overlays": overlays,
                ]
            ],
        ]
    }

    /// The bar as channel pages nest it: `thumbnailBottomOverlayViewModel.progressBar`.
    static func bottomBar(_ percent: Int) -> [String: Any] {
        [
            "thumbnailBottomOverlayViewModel": [
                "progressBar": ["thumbnailOverlayProgressBarViewModel": ["startPercent": percent]]
            ]
        ]
    }

    static func channelVideosPage(_ lockups: [[String: Any]]) -> [String: Any] {
        [
            "contents": [
                "sectionListRenderer": [
                    "contents": [["itemSectionRenderer": ["contents": lockups.map { ["lockupViewModel": $0] }]]]
                ]
            ]
        ]
    }

    /// A TV History page: tiles with `thumbnailOverlayResumePlaybackRenderer` where YouTube shows progress.
    static func historyPage(_ entries: [(id: String, percent: Int?)]) -> [String: Any] {
        let tiles: [[String: Any]] = entries.map { entry in
            var header: [String: Any] = [:]
            if let percent = entry.percent {
                header["tileHeaderRenderer"] = [
                    "thumbnailOverlays": [
                        ["thumbnailOverlayResumePlaybackRenderer": ["percentDurationWatched": percent]]
                    ]
                ]
            }
            return [
                "tileRenderer": [
                    "contentType": "TILE_CONTENT_TYPE_VIDEO",
                    "onSelectCommand": ["watchEndpoint": ["videoId": entry.id]],
                    "header": header,
                    "metadata": ["tileMetadataRenderer": ["title": ["simpleText": "History \(entry.id)"]]],
                ]
            ]
        }
        return ["contents": ["sectionListRenderer": ["contents": [["itemSectionRenderer": ["contents": tiles]]]]]]
    }
}

@Suite("Channel watch progress (PLAN-0058)", .serialized)
struct ChannelWatchProgressTests {
    private func makeAPI(activeChannel: ActiveChannel = ActiveChannel()) -> InnerTubeAPI {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChannelRoutingURLProtocol.self]
        return InnerTubeAPI(authToken: nil, session: URLSession(configuration: config), activeChannel: activeChannel)
    }

    // MARK: Parser

    @Test("lockupViewModel reads the progress bar, image.sources thumbnail, age text and views")
    func lockupParsesChannelVideoFields() async throws {
        let response = ChannelFixtures.channelVideosPage([
            ChannelFixtures.lockup(id: "nested", overlays: [ChannelFixtures.bottomBar(42)]),
            ChannelFixtures.lockup(
                id: "direct", overlays: [["thumbnailOverlayProgressBarViewModel": ["startPercent": 100]]]),
            ChannelFixtures.lockup(id: "zero", overlays: [ChannelFixtures.bottomBar(0)]),
            ChannelFixtures.lockup(id: "none"),
        ])
        let videos = try await InnerTubeAPI().parseVideoGroupForTesting(response, title: nil).videos
        let byID = Dictionary(uniqueKeysWithValues: videos.map { ($0.id, $0) })

        #expect(byID["nested"]?.watchProgress == 0.42)
        #expect(byID["direct"]?.watchProgress == 1)
        #expect(byID["zero"]?.watchProgress == nil)
        #expect(byID["none"]?.watchProgress == nil)

        let video = try #require(byID["nested"])
        #expect(video.thumbnailURL?.absoluteString == "https://i.ytimg.com/vi/nested/hqdefault.jpg?large")
        #expect(video.publishedTimeText == "3 weeks ago")
        #expect(video.publishedAt != nil)
        #expect(video.viewCount == 12_000)
    }

    @Test("a lone age part is not read as the view count")
    func ageDigitsAreNotViews() async throws {
        var lockup = ChannelFixtures.lockup(id: "ageonly")
        lockup["metadata"] = [
            "lockupMetadataViewModel": [
                "title": ["content": "Age only"],
                "metadata": [
                    "contentMetadataViewModel": [
                        "metadataRows": [["metadataParts": [["text": ["content": "2 years ago"]]]]]
                    ]
                ],
            ]
        ]
        let response = ChannelFixtures.channelVideosPage([lockup])
        let video = try #require(try await InnerTubeAPI().parseVideoGroupForTesting(response, title: nil).videos.first)
        #expect(video.viewCount == nil)
        #expect(video.publishedTimeText == "2 years ago")
    }

    // MARK: Signing

    @Test("channel browse is signed with SAPISIDHASH and the Brand Account only when signed in with a SAPISID")
    func signatureOnlyWhenSignedInWithSAPISID() async throws {
        let brand = ActiveChannel()
        brand.set(pageId: "brand-page")
        let api = makeAPI(activeChannel: brand)
        let page = ChannelFixtures.channelVideosPage([
            ChannelFixtures.lockup(id: "a", overlays: [ChannelFixtures.bottomBar(10)])
        ])

        // Anonymous: no Authorization, no page ID.
        try ChannelRoutingURLProtocol.reset(channel: page)
        _ = try await api.fetchChannelVideos(channelId: "UCchannel")
        let anonymous = try #require(ChannelRoutingURLProtocol.requests().first)
        #expect(anonymous.headers["Authorization"] == nil)
        #expect(anonymous.headers["X-Goog-Pageid"] == nil)

        // Signed in without a SAPISID: the WEB client rejects Bearer, so the request stays unsigned.
        await api.setSession(token: "oauth-token", sapisid: nil, sessionID: 1, revision: 1)
        try ChannelRoutingURLProtocol.reset(channel: page)
        _ = try await api.fetchChannelVideos(channelId: "UCchannel")
        let noSAPISID = try #require(ChannelRoutingURLProtocol.requests().first { $0.host == "www.youtube.com" })
        #expect(noSAPISID.headers["Authorization"] == nil)

        // Signed in with a SAPISID: SAPISIDHASH plus the Brand Account.
        await api.setSession(token: "oauth-token", sapisid: "sapisid-value", sessionID: 2, revision: 2)
        try ChannelRoutingURLProtocol.reset(channel: page)
        _ = try await api.fetchChannelVideos(channelId: "UCchannel")
        let signed = try #require(ChannelRoutingURLProtocol.requests().first { $0.host == "www.youtube.com" })
        #expect(signed.headers["Authorization"]?.hasPrefix("SAPISIDHASH ") == true)
        #expect(signed.headers["X-Goog-Pageid"] == "brand-page")
        #expect(signed.headers["X-Origin"] == "1")

        // Signed out: anonymous again, even though the SAPISID was published before.
        await api.setSession(token: nil, sapisid: "sapisid-value", sessionID: 3, revision: 3)
        try ChannelRoutingURLProtocol.reset(channel: page)
        _ = try await api.fetchChannelVideos(channelId: "UCchannel")
        let signedOut = try #require(ChannelRoutingURLProtocol.requests().first)
        #expect(signedOut.headers["Authorization"] == nil)
        #expect(await api.hasSAPISID == false)
    }

    @Test("a late, older token and SAPISID pair does not replace the newer one")
    func staleSessionRevisionIsIgnored() async {
        let api = makeAPI()
        await api.setSession(token: "token", sapisid: "sapisid", sessionID: 2, revision: 2)
        await api.setSession(token: nil, sapisid: nil, sessionID: 1, revision: 1)
        #expect(await api.authToken == "token")
        #expect(await api.hasSAPISID)
    }

    // MARK: History fallback

    @Test("videos without YouTube's progress take History's; the response's own progress wins")
    func historyFillsMissingProgress() async throws {
        let api = makeAPI()
        await api.setSession(token: "oauth-token", sapisid: "sapisid-value", sessionID: 1, revision: 1)
        try ChannelRoutingURLProtocol.reset(
            channel: ChannelFixtures.channelVideosPage([
                ChannelFixtures.lockup(id: "own", overlays: [ChannelFixtures.bottomBar(30)]),
                ChannelFixtures.lockup(id: "fromHistory"),
                ChannelFixtures.lockup(id: "noBar"),
                ChannelFixtures.lockup(id: "unwatched"),
            ]),
            history: ChannelFixtures.historyPage([
                (id: "fromHistory", percent: 75),
                (id: "own", percent: 90),
                (id: "fromHistory", percent: 10),
                (id: "noBar", percent: nil),
            ]))

        let videos = try await api.fetchChannelVideos(channelId: "UCchannel").videos
        let byID = Dictionary(uniqueKeysWithValues: videos.map { ($0.id, $0.watchProgress) })
        #expect(byID["own"] == 0.3)
        #expect(byID["fromHistory"] == 0.75)
        #expect(byID["noBar"] == .some(nil))
        #expect(byID["unwatched"] == .some(nil))

        // The map is reused: a second channel page reads History no more.
        try ChannelRoutingURLProtocol.reset(
            channel: ChannelFixtures.channelVideosPage([ChannelFixtures.lockup(id: "fromHistory")]))
        let again = try await api.fetchChannelVideos(channelId: "UCchannel").videos
        #expect(again.first?.watchProgress == 0.75)
        #expect(ChannelRoutingURLProtocol.requests().allSatisfy { $0.host == "www.youtube.com" })
    }

    @Test("signed out, History is neither read nor applied, and a sign-out drops the stored map")
    func noHistoryWhenSignedOut() async throws {
        let api = makeAPI()
        let channel = ChannelFixtures.channelVideosPage([ChannelFixtures.lockup(id: "v")])
        let history = ChannelFixtures.historyPage([(id: "v", percent: 50)])

        try ChannelRoutingURLProtocol.reset(channel: channel, history: history)
        let anonymous = try await api.fetchChannelVideos(channelId: "UCchannel").videos
        #expect(anonymous.first?.watchProgress == nil)
        #expect(ChannelRoutingURLProtocol.requests().allSatisfy { $0.host == "www.youtube.com" })

        await api.setSession(token: "oauth-token", sapisid: nil, sessionID: 1, revision: 1)
        _ = try await api.fetchChannelVideos(channelId: "UCchannel")
        await api.setSession(token: nil, sapisid: nil, sessionID: 2, revision: 2)
        await api.setSession(token: "other-token", sapisid: nil, sessionID: 3, revision: 3)
        try ChannelRoutingURLProtocol.reset(channel: channel, history: ChannelFixtures.historyPage([]))
        let afterSwitch = try await api.fetchChannelVideos(channelId: "UCchannel").videos
        #expect(afterSwitch.first?.watchProgress == nil)
    }

    @Test("a History reply that arrives after switching accounts A → B → A is discarded")
    func historyAcrossAccountSwitchIsDiscarded() async throws {
        let brand = ActiveChannel()
        brand.set(pageId: "account-a")
        let api = makeAPI(activeChannel: brand)
        await api.setSession(token: "oauth-token", sapisid: nil, sessionID: 1, revision: 1)
        let channel = ChannelFixtures.channelVideosPage([ChannelFixtures.lockup(id: "v")])
        try ChannelRoutingURLProtocol.reset(
            channel: channel, history: ChannelFixtures.historyPage([(id: "v", percent: 60)]),
            beforeHistoryReply: {
                brand.set(pageId: "account-b")
                brand.set(pageId: "account-a")
            })

        let delayed = try await api.fetchChannelVideos(channelId: "UCchannel").videos
        #expect(delayed.first?.watchProgress == nil)

        // Nothing was kept: the next page reads History again, now without a switch.
        try ChannelRoutingURLProtocol.reset(
            channel: channel, history: ChannelFixtures.historyPage([(id: "v", percent: 60)]))
        let fresh = try await api.fetchChannelVideos(channelId: "UCchannel").videos
        #expect(fresh.first?.watchProgress == 0.6)
        #expect(ChannelRoutingURLProtocol.requests().contains { $0.host != "www.youtube.com" })
    }

    @Test("the publisher's newest pair wins whatever order its hops run in")
    func publisherKeepsNewestPair() async {
        let api = makeAPI()
        let publisher = await AuthSessionPublisher(api: api)
        let signIn = await publisher.publish(token: "token", sapisid: "sapisid", sessionID: 1)
        let signOut = await publisher.publish(token: nil, sapisid: "sapisid", sessionID: 2)
        await signOut.value
        await signIn.value
        #expect(await api.authToken == nil)
        #expect(await api.hasSAPISID == false)
    }

    @Test("single-value setters cannot bring a SAPISID or History back to another session")
    func legacySettersCannotBypassPublishedSession() async throws {
        let api = makeAPI()
        let publisher = await AuthSessionPublisher(api: api)
        await publisher.publish(token: "token-b", sapisid: "sapisid-b", sessionID: 2).value

        // A late SAPISID from an earlier session is ignored.
        await api.setSAPISID("sapisid-a")
        #expect(await api.sapisid == "sapisid-b")

        // A late token from an earlier session is ignored as well.
        await api.setAuthToken("token-a")
        #expect(await api.authToken == "token-b")

        // After sign-out a late SAPISID is ignored too.
        await publisher.publish(token: nil, sapisid: nil, sessionID: 3).value
        await api.setSAPISID("sapisid-b")
        #expect(await api.hasSAPISID == false)
    }

    @Test("after a published sign-out, a late token update stays out and TV requests go unauthenticated")
    func lateTokenAfterSignOutIsIgnored() async throws {
        let api = makeAPI()
        let publisher = await AuthSessionPublisher(api: api)
        await publisher.publish(token: "old-token", sapisid: "old-sapisid", sessionID: 1).value
        await publisher.publish(token: nil, sapisid: nil, sessionID: 2).value

        // What a delayed view-model update from the earlier session does.
        await api.setAuthToken("old-token")
        #expect(await api.authToken == nil)

        try ChannelRoutingURLProtocol.reset(channel: [:], history: ChannelFixtures.historyPage([]))
        _ = try await api.fetchHistory()
        let request = try #require(ChannelRoutingURLProtocol.requests().first)
        #expect(request.headers["Authorization"] == nil)
    }

    @Test("a signed-in session published without a SAPISID may adopt a recovered one")
    func recoveredSAPISIDIsAdopted() async {
        let api = makeAPI()
        let publisher = await AuthSessionPublisher(api: api)
        await publisher.publish(token: "token", sapisid: nil, sessionID: 1).value
        await api.setSAPISID("recovered")
        #expect(await api.webSessionSAPISID == "recovered")
    }

    @Test("History map keeps the first entry per video and skips entries without progress")
    func progressMapDeduplicates() {
        let pages: [[Video]] = [
            [
                Video(id: "a", title: "", channelTitle: "", watchProgress: 0.5),
                Video(id: "b", title: "", channelTitle: ""),
            ],
            [
                Video(id: "a", title: "", channelTitle: "", watchProgress: 0.1),
                Video(id: "c", title: "", channelTitle: "", watchProgress: 0),
            ],
        ]
        #expect(HistoryProgressCache.progressMap(from: pages) == ["a": 0.5])
    }
}
