#if !os(tvOS)
import Foundation
import Testing

@testable import SmartTubeIOS
@testable import SmartTubeIOSCore

private func feed(_ ids: [String]) -> Data {
    let entries = ids.map { id in
        """
          <entry>
            <yt:videoId>\(id)</yt:videoId>
            <title>Video \(id)</title>
            <published>2026-12-01T12:00:00+00:00</published>
            <author><name>RSS Channel</name></author>
          </entry>
        """
    }
    return Data(
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns="http://www.w3.org/2005/Atom">
          <title>RSS Channel</title>
          <author><name>RSS Channel</name></author>
        \(entries.joined(separator: "\n"))
        </feed>
        """.utf8)
}

@Suite("New uploads: RSS channel feeds")
struct NewUploadRSSSourceTests {
    @Test("a video listed in the channel's Shorts feed is marked as a Short, so it is not announced")
    func marksShorts() async throws {
        let channel = "UCrssOnly"
        let feeds = RSSFeedStore(suiteName: "rss-\(UUID().uuidString)")
        await feeds.addFeed(RSSFeedInfo(title: "RSS", feedURL: try #require(RSSFeedInfo.feedURL(for: channel))))
        let uploadsURL = YouTubeRSS.feedURL(for: channel)
        let shortsURL = YouTubeRSS.shortsFeedURL(for: channel)
        let source = RSSChannelFeedsUploadSource(
            feeds: feeds, followed: LocalSubscriptionStore(suiteName: "follow-\(UUID().uuidString)"),
            load: { url in
                switch url {
                case uploadsURL: feed(["long1", "short1"])
                case shortsURL: feed(["short1"])
                default: nil
                }
            })

        let videos = await source.latestUploads()
        #expect(videos.map(\.id) == ["long1", "short1"])
        #expect(videos.first { $0.id == "short1" }?.isShort == true)
        #expect(videos.first { $0.id == "long1" }?.isShort == false)
        #expect(videos.filter(NewUploadDetector.isAnnounceable).map(\.id) == ["long1"])
    }

    @Test("a channel that is also followed is not fetched twice")
    func skipsFollowed() async throws {
        let channel = "UCfollowed"
        let feeds = RSSFeedStore(suiteName: "rss-\(UUID().uuidString)")
        await feeds.addFeed(RSSFeedInfo(title: "RSS", feedURL: try #require(RSSFeedInfo.feedURL(for: channel))))
        let followed = LocalSubscriptionStore(suiteName: "follow-\(UUID().uuidString)")
        await followed.follow(LocalChannel(id: channel, title: "Followed"))
        let source = RSSChannelFeedsUploadSource(
            feeds: feeds, followed: followed, load: { _ in feed(["x"]) })
        #expect(await source.latestUploads().isEmpty)
    }

    @Test("RSS entries carry no live or premiere flag, so channel feeds announce them (Settings says so)")
    func liveAndPremieresAreNotClassified() async throws {
        let channel = "UClive"
        let feeds = RSSFeedStore(suiteName: "rss-\(UUID().uuidString)")
        await feeds.addFeed(RSSFeedInfo(title: "RSS", feedURL: try #require(RSSFeedInfo.feedURL(for: channel))))
        let uploadsURL = YouTubeRSS.feedURL(for: channel)
        let source = RSSChannelFeedsUploadSource(
            feeds: feeds, followed: LocalSubscriptionStore(suiteName: "follow-\(UUID().uuidString)"),
            load: { url in url == uploadsURL ? feed(["stream1", "premiere1"]) : nil })

        let videos = await source.latestUploads()
        #expect(videos.map(\.id) == ["stream1", "premiere1"])
        #expect(videos.allSatisfy { !$0.isLive && !$0.isUpcoming })
        #expect(videos.allSatisfy(NewUploadDetector.isAnnounceable))
    }
}
#endif
