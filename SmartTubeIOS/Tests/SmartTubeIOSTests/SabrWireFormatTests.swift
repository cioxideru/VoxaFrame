import Foundation
import Testing

@testable import SmartTubeIOSCore

@Suite("SABR wire format (PLAN-0060)")
struct SabrWireFormatTests {
    @Test("UMP varints use the leading 1 bits as extra byte count")
    func umpVarints() {
        // 0x05 → 5; 0x81 0x02 → 1 | 2 << 6 = 129; 0xC0 0x10 0x00 → 0 | 0x10 << 5 = 512
        var reader = SabrUMPReader(Data([0x05, 0x81, 0x02, 0xC0, 0x10, 0x00]))
        #expect(reader.readVarint() == 5)
        #expect(reader.readVarint() == 129)
        #expect(reader.readVarint() == 512)
        #expect(reader.readVarint() == nil)
    }

    @Test("UMP parts are read whole and a truncated part is left unread")
    func umpParts() {
        var reader = SabrUMPReader(Data([21, 3, 7, 8, 9, 22, 4, 1]))
        let part = reader.readPart()
        #expect(part?.type == 21)
        #expect(part?.data == Data([7, 8, 9]))
        #expect(reader.readPart() == nil)
        #expect(reader.remaining == 3)
    }

    @Test("Protobuf writer output reads back field by field")
    func protobufRoundTrip() throws {
        var writer = SabrProtoWriter()
        writer.int(1, 137)
        writer.int(2, -1)
        writer.string(3, "xtags")
        writer.message(4) { $0.int(1, 300) }
        writer.float(5, 1)
        let message = try SabrProtoMessage(writer.data)
        #expect(message.int(1) == 137)
        #expect(message.int(2) == -1)
        #expect(message.string(3) == "xtags")
        #expect(message.message(4)?.int(1) == 300)
        #expect(message.fields[5]?.count == 1)
    }

    @Test("Packed repeated ints are decoded")
    func packedInts() throws {
        // field 1, wire type 2, length 3: 1, 150 (0x96 0x01)
        let message = try SabrProtoMessage(Data([0x0A, 0x03, 0x01, 0x96, 0x01]))
        #expect(message.repeatedInts(1) == [1, 150])
    }

    @Test("sidx gives subsegment durations in seconds")
    func sidxDurations() {
        var box = Data()
        func be32(_ value: UInt32) { withUnsafeBytes(of: value.bigEndian) { box.append(contentsOf: $0) } }
        let size: UInt32 = 32 + 2 * 12
        be32(size)
        box.append(contentsOf: Array("sidx".utf8))
        be32(0)  // version 0, flags
        be32(1)  // reference_ID
        be32(1000)  // timescale
        be32(0)  // earliest_presentation_time
        be32(0)  // first_offset
        box.append(contentsOf: [0, 0, 0, 2])  // reserved, reference_count = 2
        for duration in [5000, 2500] as [UInt32] {
            be32(100)  // referenced size
            be32(duration)
            be32(0x9000_0000)  // SAP flags
        }
        #expect(SabrMP4Boxes.sidxDurations(box) == [5, 2.5])
    }

    @Test("Player response gives a manifest without DRM formats")
    func manifest() throws {
        let json: [String: Any] = [
            "playabilityStatus": ["status": "OK"],
            "videoDetails": ["lengthSeconds": "60"],
            "streamingData": [
                "serverAbrStreamingUrl": "https://rr1.googlevideo.com/videoplayback?id=1",
                "adaptiveFormats": [
                    [
                        "itag": 137, "lastModified": "1700", "mimeType": "video/mp4; codecs=\"avc1.640028\"",
                        "bitrate": 4_000_000, "width": 1920, "height": 1080, "fps": 30, "approxDurationMs": "59000",
                    ],
                    [
                        "itag": 140, "lastModified": "1700", "mimeType": "audio/mp4; codecs=\"mp4a.40.2\"",
                        "bitrate": 128_000, "approxDurationMs": "59100",
                    ],
                    ["itag": 999, "lastModified": "1", "mimeType": "video/mp4", "drmFamilies": ["WIDEVINE"]],
                ],
            ],
            "playerConfig": [
                "mediaCommonConfig": ["mediaUstreamerRequestConfig": ["videoPlaybackUstreamerConfig": "AQID"]]
            ],
        ]
        let manifest = try SabrManifestParser.manifest(
            from: json, videoId: "abc", poToken: "", client: InnerTubeAPI.visionOSSabrClient)
        #expect(manifest.formats.map(\.itag) == [137, 140])
        #expect(manifest.formats[0].codecs == "avc1.640028")
        #expect(manifest.formats[1].isAudio)
        #expect(manifest.ustreamerConfig == Data([1, 2, 3]))
        #expect(manifest.durationMs == 59100)
        #expect(SabrSession.defaultAudio(in: manifest.formats)?.itag == 140)
    }

    @Test("A response without a SABR URL is refused")
    func noSabr() {
        let json: [String: Any] = ["playabilityStatus": ["status": "OK"], "streamingData": [:] as [String: Any]]
        #expect(throws: SabrStreamError.self) {
            try SabrManifestParser.manifest(
                from: json, videoId: "abc", poToken: "", client: InnerTubeAPI.visionOSSabrClient)
        }
    }

    @Test("A SABR-only player response keeps its captions and drops its URL-less formats")
    func sabrOnlyPlayerInfo() async throws {
        let api = InnerTubeAPI()
        await #expect(throws: (any Error).self) {
            try await api.parsePlayerInfo(from: Self.sabrOnlyResponse(), videoId: "v")
        }
        let parsed = try await api.parsePlayerInfo(
            from: Self.sabrOnlyResponse(), videoId: "v", requiresStreamURL: false)
        let info = PlayerInfo.localStream(from: parsed)
        #expect(info.formats.isEmpty && info.hlsURL == nil)
        #expect(info.originalAudioLanguageCandidates == ["de"])
    }

    private static func sabrOnlyResponse() -> [String: Any] {
        [
            "playabilityStatus": ["status": "OK"],
            "videoDetails": ["title": "T", "author": "A", "lengthSeconds": "60"],
            "streamingData": [
                "serverAbrStreamingUrl": "https://example.invalid/sabr",
                "adaptiveFormats": [["itag": 140, "mimeType": "audio/mp4; codecs=\"mp4a.40.2\""]],
            ],
            "captions": [
                "playerCaptionsTracklistRenderer": [
                    "captionTracks": [
                        ["baseUrl": "https://example.invalid/c", "languageCode": "de", "vssId": "a.de", "kind": "asr"]
                    ]
                ]
            ],
        ]
    }
}
