import Foundation
import Testing

@testable import SmartTubeIOSCore

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func video(
    _ id: String, channel: String? = "UC1", title: String = "Channel", short: Bool = false, live: Bool = false,
    upcoming: Bool = false, published: Date? = nil
) -> Video {
    Video(
        id: id, title: "Video \(id)", channelTitle: title, channelId: channel, publishedAt: published, isLive: live,
        isUpcoming: upcoming, isShort: short)
}

private func seeded(_ ids: [String: [String]]) -> SeenUploads {
    SeenUploads(channels: ids.mapValues { .init(videoIDs: $0, updatedAt: now.addingTimeInterval(-3600)) })
}

@Suite("NewUploadDetector")
struct NewUploadDetectorTests {
    @Test("the first sight of a channel only seeds the store")
    func firstRunSeeds() {
        let result = NewUploadDetector.evaluate(
            feeds: [[video("a"), video("b"), video("c", channel: "UC2")]], state: SeenUploads(), now: now)
        #expect(result.toNotify.isEmpty)
        #expect(result.state.channels["UC1"]?.videoIDs == ["a", "b"])
        #expect(result.state.channels["UC2"]?.videoIDs == ["c"])
        #expect(result.state.lastCheck == now)
    }

    @Test("an unseen video of a known channel is announced, and seen ones are not")
    func diff() {
        let result = NewUploadDetector.evaluate(
            feeds: [[video("new"), video("a"), video("b")]], state: seeded(["UC1": ["a", "b"]]), now: now)
        #expect(result.toNotify.map(\.id) == ["new"])
        #expect(result.state.channels["UC1"]?.videoIDs == ["new", "a", "b"])
    }

    @Test("a newly followed channel is seeded while known channels still announce")
    func newChannelSeedsAlongsideKnown() {
        let result = NewUploadDetector.evaluate(
            feeds: [[video("x", channel: "UC9"), video("n")]], state: seeded(["UC1": ["a"]]), now: now)
        #expect(result.toNotify.map(\.id) == ["n"])
        #expect(result.state.channels["UC9"]?.videoIDs == ["x"])
    }

    @Test("a video in two sources is announced once")
    func dedupAcrossSources() {
        let rss = [video("n")]
        let subscriptions = [video("n"), video("m")]
        let result = NewUploadDetector.evaluate(
            feeds: [rss, subscriptions], state: seeded(["UC1": ["a"]]), now: now)
        #expect(result.toNotify.map(\.id) == ["n", "m"])
        #expect(result.state.channels["UC1"]?.videoIDs == ["n", "m", "a"])
    }

    @Test("a video already seen under another channel key is not announced again")
    func dedupAcrossChannelKeys() {
        // The subscriptions page may lack a channel ID; the RSS feed remembered the video under the ID.
        let untitled = video("a", channel: nil, title: "Channel")
        let result = NewUploadDetector.evaluate(
            feeds: [[untitled]], state: seeded(["UC1": ["a"], "title:Channel": ["z"]]), now: now)
        #expect(result.toNotify.isEmpty)
    }

    @Test("an empty feed changes nothing but the check time")
    func emptyFeed() {
        let state = seeded(["UC1": ["a"]])
        let result = NewUploadDetector.evaluate(feeds: [[], []], state: state, now: now)
        #expect(result.toNotify.isEmpty)
        #expect(result.state.channels == state.channels)
    }

    @Test("Shorts, live streams and premieres are remembered but not announced")
    func filters() {
        let result = NewUploadDetector.evaluate(
            feeds: [[video("s", short: true), video("l", live: true), video("u", upcoming: true), video("v")]],
            state: seeded(["UC1": ["a"]]), now: now)
        #expect(result.toNotify.map(\.id) == ["v"])
        #expect(Set(result.state.channels["UC1"]?.videoIDs ?? []) == ["s", "l", "u", "v", "a"])
    }

    @Test("a video older than the age limit is not announced")
    func maxAge() {
        let old = video("old", published: now.addingTimeInterval(-NewUploadDetector.maxAge - 60))
        let fresh = video("fresh", published: now.addingTimeInterval(-60))
        let result = NewUploadDetector.evaluate(feeds: [[fresh, old]], state: seeded(["UC1": ["a"]]), now: now)
        #expect(result.toNotify.map(\.id) == ["fresh"])
    }

    @Test("one check announces at most the limit and remembers the rest")
    func perCheckLimit() {
        let feed = (0..<12).map { video("v\($0)") }
        let result = NewUploadDetector.evaluate(feeds: [feed], state: seeded(["UC1": ["a"]]), now: now, limit: 3)
        #expect(result.toNotify.map(\.id) == ["v0", "v1", "v2"])
        #expect(result.state.channels["UC1"]?.videoIDs.count == 13)
    }

    @Test("each channel keeps only its newest IDs")
    func perChannelCap() {
        let cap = NewUploadDetector.maxIDsPerChannel
        let old = (0..<cap).map { "old\($0)" }
        let result = NewUploadDetector.evaluate(
            feeds: [[video("n1"), video("n2")]], state: seeded(["UC1": old]), now: now)
        let ids = result.state.channels["UC1"]?.videoIDs ?? []
        #expect(ids.count == cap)
        #expect(Array(ids.prefix(2)) == ["n1", "n2"])
        #expect(!ids.contains("old\(cap - 1)"))
    }

    @Test("the least recently updated channels are dropped past the channel cap")
    func channelCap() {
        var state = SeenUploads()
        for index in 0..<NewUploadDetector.maxChannels {
            state.channels["C\(index)"] = .init(
                videoIDs: ["x\(index)"], updatedAt: now.addingTimeInterval(Double(index)))
        }
        let result = NewUploadDetector.evaluate(
            feeds: [[video("n", channel: "NEW")]], state: state, now: now.addingTimeInterval(1e6))
        #expect(result.state.channels.count == NewUploadDetector.maxChannels)
        #expect(result.state.channels["C0"] == nil)
        #expect(result.state.channels["NEW"] != nil)
    }

    @Test("detected videos are queued; delivery removes them, failures drop them after the limit")
    func pendingQueue() {
        var state = NewUploadDetector.evaluate(
            feeds: [[video("n"), video("m")]], state: seeded(["UC1": ["a"]]), now: now
        ).state
        #expect(state.pending.map(\.video.id) == ["n", "m"])
        state.delivered("n")
        #expect(state.pending.map(\.video.id) == ["m"])
        for _ in 1..<NewUploadDetector.maxDeliveryAttempts { state.deliveryFailed("m") }
        #expect(state.pending.first?.attempts == NewUploadDetector.maxDeliveryAttempts - 1)
        state.deliveryFailed("m")
        #expect(state.pending.isEmpty)
    }

    @Test("subscription alerts are queued with their account and dropped when it is no longer active")
    func pendingAccount() {
        var state = NewUploadDetector.evaluate(
            sources: [
                .init(videos: [video("n")]),
                .init(videos: [video("n"), video("s", channel: "UC2")], account: "acct"),
            ],
            state: seeded(["UC1": ["a"], "UC2": ["z"]]), now: now
        ).state
        #expect(state.pending.map(\.account) == [nil, "acct"])
        state.dropPending(notFrom: "acct")
        #expect(state.pending.count == 2)
        state.dropPending(notFrom: "other")
        #expect(state.pending.map(\.video.id) == ["n"])
        state.dropPending(notFrom: nil)
        #expect(state.pending.map(\.video.id) == ["n"])
    }

    @Test("an unknown account identity drops every account-derived alert, including its own")
    func pendingUnknownAccount() {
        var state = SeenUploads(pending: [
            .init(video: video("n")), .init(video: video("a"), account: "acct"), .init(video: video("u"), account: ""),
        ])
        state.dropPending(notFrom: "")
        #expect(state.pending.map(\.video.id) == ["n"])
    }

    @Test("the queue keeps only the newest undelivered notifications")
    func pendingCap() {
        let old = (0..<NewUploadDetector.maxPending).map { SeenUploads.Pending(video: video("p\($0)")) }
        var state = seeded(["UC1": ["a"]])
        state.pending = old
        let result = NewUploadDetector.evaluate(feeds: [[video("n")]], state: state, now: now)
        #expect(result.state.pending.count == NewUploadDetector.maxPending)
        #expect(result.state.pending.last?.video.id == "n")
        #expect(result.state.pending.first?.video.id == "p1")
    }

    @Test("the store state decodes with missing keys")
    func stateDecoding() throws {
        let empty = try JSONDecoder().decode(SeenUploads.self, from: Data("{}".utf8))
        #expect(empty == SeenUploads())
        let state = seeded(["UC1": ["a"]])
        let roundTrip = try JSONDecoder().decode(SeenUploads.self, from: JSONEncoder().encode(state))
        #expect(roundTrip == state)
    }

    @Test("the store persists across instances")
    func storePersists() async {
        let suite = "seen-uploads-\(UUID().uuidString)"
        await SeenUploadsStore(suiteName: suite).replace(with: seeded(["UC1": ["a"]]))
        #expect(await SeenUploadsStore(suiteName: suite).current().channels["UC1"]?.videoIDs == ["a"])
        await SeenUploadsStore(suiteName: suite).reset()
        #expect(await SeenUploadsStore(suiteName: suite).current() == SeenUploads())
    }
}

@Suite("UploadCheckPolicy")
struct UploadCheckPolicyTests {
    private func decide(
        _ trigger: UploadCheckPolicy.Trigger, enabled: Bool = true, authorized: Bool = true, yielding: Bool = false,
        lastCheck: Date? = nil
    ) -> UploadCheckPolicy.Decision {
        UploadCheckPolicy.decide(
            trigger: trigger,
            context: .init(enabled: enabled, authorized: authorized, playbackYielding: yielding, lastCheck: lastCheck),
            now: now)
    }

    @Test("off or without permission nothing runs")
    func gates() {
        #expect(decide(.background, enabled: false) == .skip(.disabled))
        #expect(decide(.enabled, authorized: false) == .skip(.notAuthorized))
    }

    @Test("foreground checks are throttled and yield to playback; background and enabling are not")
    func foreground() {
        let recent = now.addingTimeInterval(-60)
        let old = now.addingTimeInterval(-UploadCheckPolicy.minimumForegroundInterval - 1)
        #expect(decide(.foreground, lastCheck: recent) == .skip(.tooSoon))
        #expect(decide(.foreground, lastCheck: old) == .run)
        #expect(decide(.foreground, lastCheck: nil) == .run)
        #expect(decide(.foreground, yielding: true) == .skip(.playbackPriority))
        #expect(decide(.background, yielding: true, lastCheck: recent) == .run)
        #expect(decide(.enabled, lastCheck: recent) == .run)
    }

    @Test("a last check in the future (clock change) does not block checks")
    func futureLastCheck() {
        #expect(decide(.foreground, lastCheck: now.addingTimeInterval(3600)) == .run)
    }

    @Test("the next background refresh is an hour out while enabled, cancelled otherwise")
    func nextRefresh() {
        #expect(
            UploadCheckPolicy.nextBackgroundRefresh(enabled: true, now: now)
                == now.addingTimeInterval(UploadCheckPolicy.backgroundInterval))
        #expect(UploadCheckPolicy.nextBackgroundRefresh(enabled: false, now: now) == nil)
    }
}

@Suite("AppSettings new-upload notifications")
struct AppSettingsNewUploadTests {
    @Test("off by default and when the stored settings predate the key")
    func defaultsOff() throws {
        #expect(AppSettings().newUploadNotificationsEnabled == false)
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"settingsVersion":1}"#.utf8))
        #expect(old.newUploadNotificationsEnabled == false)
    }

    @Test("round-trips when on, and a wrong type falls back to off")
    func roundTrip() throws {
        var settings = AppSettings()
        settings.newUploadNotificationsEnabled = true
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded.newUploadNotificationsEnabled)
        let wrong = try JSONDecoder().decode(
            AppSettings.self, from: Data(#"{"newUploadNotificationsEnabled":"yes"}"#.utf8))
        #expect(wrong.newUploadNotificationsEnabled == false)
    }
}
