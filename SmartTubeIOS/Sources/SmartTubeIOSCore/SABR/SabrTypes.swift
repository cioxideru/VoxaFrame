import Foundation

// SABR (server ABR) playback, PLAN-0060. Ported from szymboro/Mobius (GPL-3.0), whose SABR client
// is a Swift port of LibreTube Android's `SabrClient.kt`; protocol details follow yt-dlp's
// `_streaming/sabr` and LuanRT/googlevideo (MIT).

/// One adaptive format of a SABR stream, from the player response's `adaptiveFormats`.
public struct SabrFormat: Sendable, Hashable {
    public let itag: Int
    /// `lastModified` from `adaptiveFormats` (a string of digits), echoed back in format ids.
    public let lastModified: String
    public let xtags: String?
    /// Base MIME type, e.g. `video/mp4`.
    public let mimeType: String
    /// Codec string, e.g. `avc1.640028`.
    public let codecs: String
    public let bitrate: Int
    public let width: Int?
    public let height: Int?
    public let fps: Int?
    public let isAudio: Bool
    public let audioTrackId: String?
    public let isDefaultAudio: Bool
    public let approxDurationMs: Int

    public init(
        itag: Int, lastModified: String, xtags: String?, mimeType: String, codecs: String, bitrate: Int,
        width: Int?, height: Int?, fps: Int?, isAudio: Bool, audioTrackId: String?, isDefaultAudio: Bool,
        approxDurationMs: Int
    ) {
        self.itag = itag
        self.lastModified = lastModified
        self.xtags = xtags
        self.mimeType = mimeType
        self.codecs = codecs
        self.bitrate = bitrate
        self.width = width
        self.height = height
        self.fps = fps
        self.isAudio = isAudio
        self.audioTrackId = audioTrackId
        self.isDefaultAudio = isDefaultAudio
        self.approxDurationMs = approxDurationMs
    }
}

/// Everything a `SabrSession` needs, taken from one player response.
public struct SabrManifest: Sendable {
    public let videoId: String
    public let serverURL: URL
    /// base64url-decoded `videoPlaybackUstreamerConfig`.
    public let ustreamerConfig: Data
    /// Streaming PO token (base64url); empty when none was minted.
    public let poToken: String
    public let formats: [SabrFormat]
    public let durationMs: Int
    /// The client identity the player request used; SABR requests must carry the same one.
    public let client: SabrClientIdentity

    public init(
        videoId: String, serverURL: URL, ustreamerConfig: Data, poToken: String, formats: [SabrFormat],
        durationMs: Int, client: SabrClientIdentity
    ) {
        self.videoId = videoId
        self.serverURL = serverURL
        self.ustreamerConfig = ustreamerConfig
        self.poToken = poToken
        self.formats = formats
        self.durationMs = durationMs
        self.client = client
    }
}

/// The InnerTube client a SABR stream belongs to, as `StreamerContext.ClientInfo` describes it.
public struct SabrClientIdentity: Sendable, Hashable {
    public let nameID: Int
    public let version: String
    public let userAgent: String
    public let deviceMake: String?
    public let deviceModel: String?
    public let osName: String
    public let osVersion: String

    public init(
        nameID: Int, version: String, userAgent: String, deviceMake: String?, deviceModel: String?,
        osName: String, osVersion: String
    ) {
        self.nameID = nameID
        self.version = version
        self.userAgent = userAgent
        self.deviceMake = deviceMake
        self.deviceModel = deviceModel
        self.osName = osName
        self.osVersion = osVersion
    }
}

/// Exact segment layout of one format, needed up front to write HLS playlists.
public struct SabrSegmentIndex: Sendable {
    public let format: SabrFormat
    /// fMP4 init segment (ftyp + moov).
    public let initSegment: Data
    /// Seconds; segment numbers are 1...count.
    public let segmentDurations: [Double]

    public init(format: SabrFormat, initSegment: Data, segmentDurations: [Double]) {
        self.format = format
        self.initSegment = initSegment
        self.segmentDurations = segmentDurations
    }
}

public enum SabrStreamError: Error, Sendable, LocalizedError {
    case noSabrStream(String)
    case http(Int)
    case protocolError(String)
    case server(type: String, code: Int)
    case reloadRequired
    case attestationRequired
    case unsupportedFormat(Int)
    case segmentUnavailable(itag: Int, segment: Int)

    public var errorDescription: String? {
        switch self {
        case .noSabrStream(let reason): "YouTube returned no SABR stream: \(reason)"
        case .http(let code): "SABR request failed (HTTP \(code))"
        case .protocolError(let reason): "Malformed SABR response: \(reason)"
        case .server(let type, let code): "SABR server error \(type) (\(code))"
        case .reloadRequired: "The stream expired, reload the video"
        case .attestationRequired: "YouTube rejected the PO token (attestation required)"
        case .unsupportedFormat(let itag): "Format \(itag) can't be streamed over SABR"
        case .segmentUnavailable(let itag, let segment): "Segment \(segment) of format \(itag) is unavailable"
        }
    }
}

extension Data {
    /// Decodes base64url or standard base64, with or without padding.
    init?(sabrBase64: String) {
        var text = sabrBase64.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text = text.replacingOccurrences(of: "%3D", with: "").replacingOccurrences(of: "=", with: "")
        while !text.count.isMultiple(of: 4) { text += "=" }
        self.init(base64Encoded: text)
    }
}

// MARK: - Player response → manifest

public enum SabrManifestParser {
    /// Builds a manifest from a player response, or throws when it carries no SABR stream.
    public static func manifest(
        from json: [String: Any], videoId: String, poToken: String, client: SabrClientIdentity
    ) throws -> SabrManifest {
        let playability = json["playabilityStatus"] as? [String: Any]
        let status = playability?["status"] as? String ?? "UNKNOWN"
        guard status == "OK" else {
            throw SabrStreamError.noSabrStream("\(status): \(playability?["reason"] as? String ?? "")")
        }
        let streaming = json["streamingData"] as? [String: Any] ?? [:]
        let playerConfig = json["playerConfig"] as? [String: Any]
        let mediaConfig =
            (playerConfig?["mediaCommonConfig"] as? [String: Any])?["mediaUstreamerRequestConfig"] as? [String: Any]
        guard let serverString = streaming["serverAbrStreamingUrl"] as? String,
            let url = URL(string: serverString),
            let configString = mediaConfig?["videoPlaybackUstreamerConfig"] as? String,
            let config = Data(sabrBase64: configString)
        else {
            throw SabrStreamError.noSabrStream("missing serverAbrStreamingUrl or videoPlaybackUstreamerConfig")
        }
        let formats = formats(streaming["adaptiveFormats"] as? [[String: Any]] ?? [])
        guard !formats.isEmpty else { throw SabrStreamError.noSabrStream("no adaptive formats") }
        let lengthSeconds = Int((json["videoDetails"] as? [String: Any])?["lengthSeconds"] as? String ?? "") ?? 0
        let longest = formats.map(\.approxDurationMs).max() ?? 0
        return SabrManifest(
            videoId: videoId, serverURL: url, ustreamerConfig: config, poToken: poToken, formats: formats,
            durationMs: longest > 0 ? longest : lengthSeconds * 1000, client: client)
    }

    static func formats(_ adaptive: [[String: Any]]) -> [SabrFormat] {
        adaptive.compactMap { format in
            guard let itag = format["itag"] as? Int, let lastModified = format["lastModified"] as? String,
                format["drmFamilies"] == nil
            else { return nil }
            let mime = format["mimeType"] as? String ?? ""
            let baseMime = String(mime.prefix { $0 != ";" }).trimmingCharacters(in: .whitespaces)
            let codecs =
                mime.range(of: "codecs=\"").map { String(mime[$0.upperBound...].prefix { $0 != "\"" }) } ?? ""
            let track = format["audioTrack"] as? [String: Any]
            return SabrFormat(
                itag: itag, lastModified: lastModified, xtags: format["xtags"] as? String, mimeType: baseMime,
                codecs: codecs, bitrate: number(format["bitrate"]), width: format["width"] as? Int,
                height: format["height"] as? Int, fps: format["fps"] as? Int, isAudio: baseMime.hasPrefix("audio/"),
                audioTrackId: track?["id"] as? String,
                isDefaultAudio: track.map { $0["audioIsDefault"] as? Bool ?? false } ?? true,
                approxDurationMs: number(format["approxDurationMs"]))
        }
    }

    private static func number(_ value: Any?) -> Int {
        if let int = value as? Int { return int }
        if let text = value as? String { return Int(text) ?? 0 }
        return 0
    }
}
