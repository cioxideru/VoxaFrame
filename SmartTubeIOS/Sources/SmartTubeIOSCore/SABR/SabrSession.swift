import Foundation
import os

private let sabrLog = Logger(subsystem: appSubsystem, category: "SABR")

/// SABR/UMP streaming client (PLAN-0060), ported from szymboro/Mobius (GPL-3.0), itself a port of
/// LibreTube Android's `SabrClient.kt` cross-checked against yt-dlp's `_streaming/sabr/stream.py`.
///
/// The per-format API hides SABR's stateful, batched nature: every request goes through one serial
/// queue (playback cookie, SABR contexts, redirects and backoff are sequential), the current audio and
/// video formats are always both selected, and the format not asked for is reported as fully buffered
/// so the server sends media only for the requested one. Segments the server sends ahead are cached.
public actor SabrSession {
    struct FormatKey: Hashable {
        let itag: Int
        let xtags: String

        init(itag: Int, xtags: String?) {
            self.itag = itag
            self.xtags = xtags ?? ""
        }
    }

    struct FormatState {
        /// FormatId echoed back to the server (from FORMAT_INITIALIZATION_METADATA).
        var itag: Int
        var lastModified: UInt64
        var xtags: String?
        var isAudio: Bool
        var endSegmentNumber: Int?
        var endTimeMs: Int?
        /// Raw init segment as sent (ftyp + moov, usually followed by sidx).
        var initRaw: Data?
        var index: SabrSegmentIndex?
        /// Start time (ms) of each media segment; index 0 is segment 1.
        var startTimesMs: [Int] = []
        var segments: [Int: Data] = [:]
    }

    struct PartialSegment {
        let key: FormatKey
        let isInit: Bool
        let sequenceNumber: Int
        let contentLength: Int?
        var data = Data()
    }

    struct Target {
        let format: SabrFormat
        /// 0 is the init segment.
        let segment: Int
    }

    let manifest: SabrManifest
    private let urlSession: URLSession
    private let poTokenRefresher: (@Sendable () async throws -> String)?

    private var serverURL: URL
    private var requestNumber = 0
    var poToken: Data
    private var lastPoTokenRefresh: Date?
    private var lastProtectionStatus = 0
    var playbackCookie: Data?
    private var backoffMs = 0
    var sabrContexts: [Int: Data] = [:]
    var sabrContextsToSend: Set<Int> = []

    var states: [FormatKey: FormatState] = [:]
    private var partials: [Int: PartialSegment] = [:]
    var selectedAudio: SabrFormat?
    var selectedVideo: SabrFormat?
    var lastRequestDate: Date?
    var lastSeekDate: Date?
    private var lastTarget: [FormatKey: Int] = [:]

    private var inflight: (id: Int, task: Task<Void, Error>)?
    private var nextTaskId = 0
    private var failure: (any Error)?

    /// Media segments kept per format around the most recent request.
    private let maxCachedSegments = 48
    private static let maxAttempts = 8
    /// A fresh PO token is minted at most this often (seconds); a refusal inside it is final.
    private static let poTokenRetryInterval: TimeInterval = 30
    private static let transientCodes: Set<URLError.Code> = [
        .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
        .notConnectedToInternet,
    ]

    /// - Parameter poTokenRefresher: mints a fresh streaming PO token when the server asks for attestation.
    public init(
        manifest: SabrManifest, session: URLSession = .shared,
        poTokenRefresher: (@Sendable () async throws -> String)? = nil
    ) {
        self.manifest = manifest
        self.urlSession = session
        self.poTokenRefresher = poTokenRefresher
        self.serverURL = manifest.serverURL
        self.poToken = Data(sabrBase64: manifest.poToken) ?? Data()
    }

    // MARK: - Public API

    /// The init segment and the full segment list (duration of every segment) of `format`.
    public func index(for format: SabrFormat) async throws -> SabrSegmentIndex {
        let key = Self.key(format)
        var attempts = 0
        while true {
            if let failure { throw failure }
            if let index = states[key]?.index { return index }
            if let state = states[key], state.initRaw != nil {
                return try buildIndex(key: key, format: format)
            }
            try await run(Target(format: format, segment: 0), attempts: &attempts)
        }
    }

    /// Media segment `number` (1-based) as a complete fMP4 fragment (moof + mdat).
    public func segment(_ number: Int, of format: SabrFormat) async throws -> Data {
        let index = try await index(for: format)
        guard (1...index.segmentDurations.count).contains(number) else {
            throw SabrStreamError.segmentUnavailable(itag: format.itag, segment: number)
        }
        let key = Self.key(format)
        if let previous = lastTarget[key], number != previous + 1, number != previous {
            lastSeekDate = Date()
        }
        lastTarget[key] = number
        var attempts = 0
        while true {
            if let failure { throw failure }
            if let data = states[key]?.segments[number] {
                evict(key: key, around: number)
                return data
            }
            try await run(Target(format: format, segment: number), attempts: &attempts)
        }
    }

    // MARK: - Request queue

    /// Runs one SABR request for `target`, or waits for the request already in flight.
    private func run(_ target: Target, attempts: inout Int) async throws {
        if let inflight {
            _ = try? await inflight.task.value
            return
        }
        attempts += 1
        if attempts > Self.maxAttempts {
            // ATTESTATION_PENDING without media: the PO token is not accepted (about a minute plays without one).
            if lastProtectionStatus == 2 { throw SabrStreamError.attestationRequired }
            throw SabrStreamError.segmentUnavailable(itag: target.format.itag, segment: target.segment)
        }
        nextTaskId += 1
        let id = nextTaskId
        let task = Task {
            defer { self.finish(id) }
            try await self.request(target)
        }
        inflight = (id, task)
        try await task.value
    }

    private func finish(_ id: Int) {
        if inflight?.id == id { inflight = nil }
    }

    // MARK: - SABR request

    private func request(_ target: Target) async throws {
        if backoffMs > 0 {
            let wait = backoffMs
            backoffMs = 0
            try await Task.sleep(for: .milliseconds(wait))
        }
        let format = target.format
        if format.isAudio { selectedAudio = format } else { selectedVideo = format }
        if selectedAudio == nil, selectedVideo != nil {
            // Always select audio with video: otherwise the server picks one and treats it as delivered.
            selectedAudio = Self.defaultAudio(in: manifest.formats)
        }
        let targetKey = Self.key(format)
        var playerTimeMs = 0
        if target.segment >= 1, let starts = states[targetKey]?.startTimesMs, target.segment <= starts.count {
            playerTimeMs = starts[target.segment - 1]
        }
        requestNumber += 1
        let urlRequest = makeURLRequest(body: buildRequest(targetKey: targetKey, playerTimeMs: playerTimeMs))
        lastRequestDate = Date()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await urlSession.data(for: urlRequest)
        } catch let error as URLError where Self.transientCodes.contains(error.code) {
            sabrLog.notice("rn=\(self.requestNumber) transient \(error.code.rawValue), retrying")
            return  // retried by the caller, bounded by maxAttempts
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            if (500..<600).contains(http.statusCode) { return }  // transient: retried by the caller
            throw SabrStreamError.http(http.statusCode)
        }
        var reader = SabrUMPReader(data)
        partials.removeAll()
        while let part = reader.readPart() {
            try await process(part)
        }
        sabrLog.debug(
            "rn=\(self.requestNumber) target=\(format.itag)#\(target.segment) t=\(playerTimeMs) -> \(data.count) B")
    }

    private func makeURLRequest(body: Data) -> URLRequest {
        var components = URLComponents(url: serverURL, resolvingAgainstBaseURL: false)
        var items = components?.percentEncodedQueryItems ?? []
        items.removeAll { $0.name == "rn" }
        items.append(URLQueryItem(name: "rn", value: String(requestNumber)))
        components?.percentEncodedQueryItems = items
        var request = URLRequest(url: components?.url ?? serverURL)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 30
        request.setValue("application/x-protobuf", forHTTPHeaderField: "Content-Type")
        request.setValue("application/vnd.yt-ump", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue("https://www.youtube.com/", forHTTPHeaderField: "Referer")
        request.setValue(manifest.client.userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    // MARK: - UMP parts

    private func process(_ part: SabrUMPReader.Part) async throws {
        guard let type = SabrUMPPartType(rawValue: part.type) else { return }
        switch type {
        case .formatInitializationMetadata: try handleFormatInitialization(part.data)
        case .mediaHeader: try handleMediaHeader(part.data)
        case .media:
            var reader = SabrUMPReader(part.data)
            guard let headerId = reader.readVarint().map(Int.init) else { return }
            partials[headerId]?.data.append(reader.rest())
        case .mediaEnd: try handleMediaEnd(part.data)
        case .nextRequestPolicy:
            let message = try SabrProtoMessage(part.data)
            backoffMs = message.int(4) ?? 0
            if let cookie = message.bytes(7) { playbackCookie = cookie }
        case .sabrRedirect:
            let message = try SabrProtoMessage(part.data)
            if let string = message.string(1), let url = URL(string: string) { serverURL = url }
        case .sabrContextUpdate: try handleContextUpdate(part.data)
        case .sabrContextSendingPolicy:
            let message = try SabrProtoMessage(part.data)
            for type in message.repeatedInts(1) { sabrContextsToSend.insert(type) }
            for type in message.repeatedInts(2) { sabrContextsToSend.remove(type) }
            for type in message.repeatedInts(3) { sabrContexts.removeValue(forKey: type) }
        case .streamProtectionStatus: try await handleProtectionStatus(part.data)
        case .reloadPlayerResponse:
            failure = SabrStreamError.reloadRequired
            throw SabrStreamError.reloadRequired
        case .sabrError:
            let message = try SabrProtoMessage(part.data)
            let error = SabrStreamError.server(type: message.string(1) ?? "unknown", code: message.int(2) ?? 0)
            sabrLog.error("server error \(error.localizedDescription, privacy: .public)")
            failure = error
            throw error
        case .sabrSeek:
            break  // the next request always states the position it wants
        }
    }

    private func handleFormatInitialization(_ data: Data) throws {
        let message = try SabrProtoMessage(data)
        if let videoId = message.string(1), videoId != manifest.videoId {
            throw SabrStreamError.protocolError("metadata for unexpected video \(videoId)")
        }
        guard let id = message.message(2), let itag = id.int(1) else { return }
        let key = FormatKey(itag: itag, xtags: id.string(3))
        var state =
            states[key]
            ?? FormatState(
                itag: itag, lastModified: id.uint(2) ?? 0, xtags: id.string(3),
                isAudio: (message.string(5) ?? "").hasPrefix("audio"))
        state.endSegmentNumber = message.int(4)
        state.endTimeMs = message.int(3)
        states[key] = state
    }

    private func handleMediaHeader(_ data: Data) throws {
        let message = try SabrProtoMessage(data)
        if let videoId = message.string(2), videoId != manifest.videoId {
            throw SabrStreamError.protocolError("media for unexpected video \(videoId)")
        }
        guard let headerId = message.int(1) else { return }
        let id = message.message(13)
        guard let itag = id?.int(1) ?? message.int(3) else { return }
        let key = resolveKey(FormatKey(itag: itag, xtags: id?.string(3) ?? message.string(5)))
        partials[headerId] = PartialSegment(
            key: key, isInit: message.bool(8), sequenceNumber: message.int(9) ?? 0, contentLength: message.int(14))
    }

    private func handleMediaEnd(_ data: Data) throws {
        var reader = SabrUMPReader(data)
        guard let headerId = reader.readVarint().map(Int.init), let segment = partials.removeValue(forKey: headerId)
        else { return }
        if let expected = segment.contentLength, expected != segment.data.count {
            throw SabrStreamError.protocolError(
                "content length mismatch for itag \(segment.key.itag) (\(segment.data.count) of \(expected))")
        }
        guard var state = states[segment.key] else { return }
        if segment.isInit {
            if state.initRaw == nil { state.initRaw = segment.data }
        } else if segment.sequenceNumber > 0 {
            state.segments[segment.sequenceNumber] = segment.data
        }
        states[segment.key] = state
    }

    private func handleContextUpdate(_ data: Data) throws {
        let message = try SabrProtoMessage(data)
        guard let type = message.int(1), let value = message.bytes(3) else { return }
        if message.int(5) == 2, sabrContexts[type] != nil { return }  // KEEP_EXISTING
        sabrContexts[type] = value
        if message.bool(4) { sabrContextsToSend.insert(type) }
    }

    private func handleProtectionStatus(_ data: Data) async throws {
        let status = try SabrProtoMessage(data).int(1) ?? 0
        lastProtectionStatus = status
        switch status {
        case 2:  // attestation pending: mint a fresh streaming token for the next request
            try await regeneratePoToken()
        case 3:  // attestation required: a token minted moments ago was refused too
            if let lastPoTokenRefresh, Date().timeIntervalSince(lastPoTokenRefresh) < Self.poTokenRetryInterval {
                failure = SabrStreamError.attestationRequired
                throw SabrStreamError.attestationRequired
            }
            try await regeneratePoToken()
        default:
            break
        }
    }

    private func regeneratePoToken() async throws {
        guard let poTokenRefresher else { return }
        if let lastPoTokenRefresh, Date().timeIntervalSince(lastPoTokenRefresh) < Self.poTokenRetryInterval { return }
        lastPoTokenRefresh = Date()
        let token = try await poTokenRefresher()
        if let data = Data(sabrBase64: token) { poToken = data }
        sabrLog.notice("streaming PO token refreshed (\(self.poToken.count) bytes)")
    }

    /// Falls back to matching by itag when the server's FormatId omits or changes xtags.
    private func resolveKey(_ key: FormatKey) -> FormatKey {
        if states[key] != nil { return key }
        return states.keys.first { $0.itag == key.itag } ?? key
    }

    /// The default-language AAC track with the highest bitrate, else any audio format.
    static func defaultAudio(in formats: [SabrFormat]) -> SabrFormat? {
        let audio = formats.filter(\.isAudio)
        let preferred = audio.filter { $0.isDefaultAudio && $0.mimeType == "audio/mp4" }
        return (preferred.isEmpty ? audio.filter(\.isDefaultAudio) : preferred).max { $0.bitrate < $1.bitrate }
            ?? audio.max { $0.bitrate < $1.bitrate }
    }

    static func key(_ format: SabrFormat) -> FormatKey {
        FormatKey(itag: format.itag, xtags: format.xtags)
    }

    // MARK: - Index & cache

    private func buildIndex(key: FormatKey, format: SabrFormat) throws -> SabrSegmentIndex {
        guard var state = states[key], let raw = state.initRaw else {
            throw SabrStreamError.segmentUnavailable(itag: format.itag, segment: 0)
        }
        let boxes = SabrMP4Boxes.topLevel(raw)
        guard boxes.contains(where: { $0.type == "moov" }) else { throw SabrStreamError.unsupportedFormat(format.itag) }
        var initSegment = Data()
        for box in boxes where box.type != "sidx" { initSegment.append(raw[box.range]) }
        guard let durations = SabrMP4Boxes.sidxDurations(raw), !durations.isEmpty else {
            throw SabrStreamError.unsupportedFormat(format.itag)
        }
        var starts: [Int] = []
        var elapsed = 0.0
        for duration in durations {
            starts.append(Int((elapsed * 1000).rounded()))
            elapsed += duration
        }
        let index = SabrSegmentIndex(format: format, initSegment: initSegment, segmentDurations: durations)
        state.index = index
        state.startTimesMs = starts
        states[key] = state
        return index
    }

    private func evict(key: FormatKey, around number: Int) {
        guard var state = states[key], state.segments.count > maxCachedSegments else { return }
        let farthest = state.segments.keys.sorted { abs($0 - number) > abs($1 - number) }
        for segment in farthest.prefix(state.segments.count - maxCachedSegments) {
            state.segments.removeValue(forKey: segment)
        }
        states[key] = state
    }
}
