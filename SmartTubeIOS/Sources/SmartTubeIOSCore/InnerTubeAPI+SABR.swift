import Foundation

// MARK: - SABR manifest (PLAN-0060)

extension InnerTubeAPI {
    /// The VISIONOS client as SABR requests must describe it (`StreamerContext.ClientInfo`).
    package static var visionOSSabrClient: SabrClientIdentity {
        SabrClientIdentity(
            nameID: Int(InnerTubeClients.VisionOS.nameID) ?? 101, version: InnerTubeClients.VisionOS.version,
            userAgent: InnerTubeClients.VisionOS.userAgent, deviceMake: "Apple",
            deviceModel: InnerTubeClients.VisionOS.deviceModel, osName: "visionOS",
            osVersion: InnerTubeClients.VisionOS.osVersion)
    }

    /// A SABR manifest from the VISIONOS player response, as LibreTube and Mobius stream it: no
    /// `n` challenge on its server URL, and the streaming PO token only matters once YouTube asks for
    /// attestation. `visitorData` is the session the PO token was minted for; without it the API's own
    /// visionOS visitorData is used. Throws `SabrStreamError.noSabrStream` when there is no SABR stream.
    public func fetchSabrManifestVisionOS(
        videoId: String, visitorData: String? = nil, poToken: String = ""
    ) async throws -> SabrManifest {
        var clientFields = (visionOSClientContext["client"] as? [String: Any]) ?? [:]
        if let visitorData, !visitorData.isEmpty {
            clientFields["visitorData"] = visitorData
        } else if let visitor = await visionOSVisitorDataIfNeeded() {
            clientFields["visitorData"] = visitor
        }
        var body = makeBody(client: ["client": clientFields])
        body["videoId"] = videoId
        body["cpn"] = randomInnerTubeNonce(length: 16)
        body["racyCheckOk"] = true
        body["contentCheckOk"] = true
        let json = try await postVisionOS(body: body, videoId: videoId)
        return try SabrManifestParser.manifest(
            from: json, videoId: videoId, poToken: poToken, client: Self.visionOSSabrClient)
    }
}

extension PlayerInfo {
    /// Metadata-only info for a stream played from a local server (SABR): no formats, manifests or tracks.
    public static func localStream(video: Video) -> PlayerInfo {
        PlayerInfo(
            video: video, formats: [], hlsURL: nil, dashURL: nil, captionTracks: [], trackingURLs: nil, endCards: [])
    }
}
