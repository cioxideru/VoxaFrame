import Foundation
import Network
import SmartTubeIOSCore
import os

private let serverLog = Logger(subsystem: appSubsystem, category: "SABRServer")

/// A localhost HTTP server exposing a `SabrSession` to AVPlayer as fMP4 HLS (PLAN-0060), ported from
/// szymboro/Mobius (GPL-3.0).
///
/// Routes: `/main.m3u8` (H.264 variants up to 1080p plus the default AAC track as an audio group),
/// `/<itag>.m3u8` (VOD media playlist with exact segment durations), `/<itag>/init.mp4` and
/// `/<itag>/<n>.m4s` (1-based media segments). Bound to 127.0.0.1 on an ephemeral port. Listener and
/// connection state live on `queue` (Network.framework requires one); SABR work runs in Swift concurrency.
final class SabrHLSServer: @unchecked Sendable {
    enum ServerError: Error, LocalizedError {
        case noPlayableFormats
        case listenerFailed(String)

        var errorDescription: String? {
            switch self {
            case .noPlayableFormats: "YouTube offered no H.264/AAC formats over SABR."
            case .listenerFailed(let detail): "Couldn't start the local streaming server: \(detail)"
            }
        }
    }

    /// Auto lists every variant up to this height.
    static let autoMaxQuality = 1080

    let manifest: SabrManifest
    let session: SabrSession
    /// Every H.264 variant, best first.
    let videoFormats: [SabrFormat]
    let audioFormat: SabrFormat
    private let formatsByItag: [Int: SabrFormat]
    private let indexes: SabrIndexStore

    private let queue = DispatchQueue(label: "VoxaFrame.SabrHLSServer", qos: .userInitiated)
    // queue-confined
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: SabrHTTPConnection] = [:]
    private var currentPort: UInt16?
    private var stopped = true

    init(manifest: SabrManifest, session: SabrSession) throws {
        self.manifest = manifest
        self.session = session
        self.indexes = SabrIndexStore(session: session)
        guard let audio = Self.pickAudio(manifest.formats) else { throw ServerError.noPlayableFormats }
        let videos = Self.pickVideos(manifest.formats).filter { Self.quality(of: $0) <= Self.autoMaxQuality }
        guard !videos.isEmpty else { throw ServerError.noPlayableFormats }
        audioFormat = audio
        videoFormats = videos
        var byItag: [Int: SabrFormat] = [:]
        for format in videos + [audio] { byItag[format.itag] = format }
        formatsByItag = byItag
    }

    deinit {
        let listener = self.listener
        let connections = self.connections.values
        listener?.cancel()
        for connection in connections { connection.cancel() }
    }

    // MARK: Lifecycle

    /// Starts listening and returns the multivariant playlist URL; also starts fetching the indexes
    /// AVPlayer asks for first.
    func start() async throws -> URL {
        let port = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            queue.async { self.startListener(continuation: continuation) }
        }
        prefetch()
        guard let url = URL(string: "http://127.0.0.1:\(port)/main.m3u8") else {
            throw ServerError.listenerFailed("bad URL")
        }
        serverLog.notice("SABR HLS server on port \(port) for \(self.manifest.videoId, privacy: .public)")
        return url
    }

    private func startListener(continuation: CheckedContinuation<UInt16, Error>) {
        if !stopped, let currentPort {
            continuation.resume(returning: currentPort)
            return
        }
        do {
            let parameters = NWParameters.tcp
            parameters.acceptLocalOnly = true
            parameters.allowLocalEndpointReuse = true
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            let listener = try NWListener(using: parameters)
            let once = SabrOnceFlag()
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self else { return }
                switch state {
                case .ready:
                    guard let port = listener?.port?.rawValue, once.claim() else { return }
                    self.currentPort = port
                    self.stopped = false
                    continuation.resume(returning: port)
                case .failed(let error), .waiting(let error):
                    listener?.cancel()
                    if once.claim() {
                        continuation.resume(throwing: ServerError.listenerFailed(error.localizedDescription))
                    } else {
                        self.stopOnQueue()
                    }
                case .cancelled:
                    if once.claim() { continuation.resume(throwing: ServerError.listenerFailed("cancelled")) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            continuation.resume(throwing: ServerError.listenerFailed(error.localizedDescription))
        }
    }

    /// Stops listening and drops every connection; safe to call repeatedly.
    func stop() {
        queue.async { self.stopOnQueue() }
    }

    private func stopOnQueue() {
        stopped = true
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
    }

    private func accept(_ nwConnection: NWConnection) {
        guard !stopped else {
            nwConnection.cancel()
            return
        }
        let connection = SabrHTTPConnection(connection: nwConnection, queue: queue) { [weak self] request, reply in
            self?.handle(request, reply: reply)
        }
        let id = ObjectIdentifier(connection)
        connection.onClose = { [weak self] in self?.connections.removeValue(forKey: id) }
        connections[id] = connection
        connection.start()
    }

    private func prefetch() {
        let indexes = self.indexes
        let first = [audioFormat] + videoFormats.prefix(1)
        Task {
            await withTaskGroup(of: Void.self) { group in
                for format in first {
                    group.addTask { _ = try? await indexes.index(for: format) }
                }
            }
        }
    }

    // MARK: Routing

    private func handle(_ request: SabrHTTPRequest, reply: @escaping @Sendable (SabrHTTPResponse) -> Void) {
        guard request.method == "GET" || request.method == "HEAD" else {
            reply(.text(405, "Method Not Allowed"))
            return
        }
        let path = request.path
        if path == "/main.m3u8" {
            reply(.init(status: 200, contentType: Self.playlistType, body: Data(multivariantPlaylist().utf8)))
            return
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        let indexes = self.indexes
        let session = self.session
        if parts.count == 1, parts[0].hasSuffix(".m3u8"), let itag = Int(parts[0].dropLast(5)),
            let format = formatsByItag[itag]
        {
            respondAsync(reply) {
                let index = try await indexes.index(for: format)
                return .init(status: 200, contentType: Self.playlistType, body: Data(Self.mediaPlaylist(index).utf8))
            }
            return
        }
        if parts.count == 2, let itag = Int(parts[0]), let format = formatsByItag[itag] {
            let contentType = format.isAudio ? "audio/mp4" : "video/mp4"
            if parts[1] == "init.mp4" {
                respondAsync(reply) {
                    .init(status: 200, contentType: contentType, body: try await indexes.index(for: format).initSegment)
                }
                return
            }
            if parts[1].hasSuffix(".m4s"), let number = Int(parts[1].dropLast(4)), number >= 1 {
                respondAsync(reply) {
                    let index = try await indexes.index(for: format)
                    guard number <= index.segmentDurations.count else { return .text(404, "No such segment") }
                    return .init(
                        status: 200, contentType: contentType, body: try await session.segment(number, of: format))
                }
                return
            }
        }
        reply(.text(404, "Not Found"))
    }

    private static let playlistType = "application/vnd.apple.mpegurl"

    private func respondAsync(
        _ reply: @escaping @Sendable (SabrHTTPResponse) -> Void,
        _ work: @escaping @Sendable () async throws -> SabrHTTPResponse
    ) {
        Task {
            do {
                reply(try await work())
            } catch {
                serverLog.error("SABR request failed: \(error.localizedDescription, privacy: .public)")
                reply(.text(502, "SABR error: \(error.localizedDescription)"))
            }
        }
    }

    // MARK: Playlists

    func multivariantPlaylist() -> String {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-INDEPENDENT-SEGMENTS"]
        let audioName = audioFormat.audioTrackId.map { String($0.prefix { $0 != "." }) } ?? "Default"
        lines.append(
            "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"audio\",NAME=\"\(audioName)\",DEFAULT=YES,AUTOSELECT=YES,URI=\"\(audioFormat.itag).m3u8\""
        )
        for video in videoFormats {
            var attributes = [
                "BANDWIDTH=\(max(video.bitrate, 1) + max(audioFormat.bitrate, 0))",
                "CODECS=\"\(video.codecs),\(audioFormat.codecs)\"",
            ]
            if let width = video.width, let height = video.height { attributes.append("RESOLUTION=\(width)x\(height)") }
            if let fps = video.fps, fps > 0 { attributes.append("FRAME-RATE=\(String(format: "%.3f", Double(fps)))") }
            attributes.append("AUDIO=\"audio\"")
            lines.append("#EXT-X-STREAM-INF:" + attributes.joined(separator: ","))
            lines.append("\(video.itag).m3u8")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func mediaPlaylist(_ index: SabrSegmentIndex) -> String {
        let target = Int((index.segmentDurations.max() ?? 1).rounded(.up))
        var lines = [
            "#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:\(max(target, 1))", "#EXT-X-MEDIA-SEQUENCE:1",
            "#EXT-X-PLAYLIST-TYPE:VOD", "#EXT-X-INDEPENDENT-SEGMENTS",
            "#EXT-X-MAP:URI=\"\(index.format.itag)/init.mp4\"",
        ]
        for (offset, duration) in index.segmentDurations.enumerated() {
            lines.append("#EXTINF:\(String(format: "%.6f", duration)),")
            lines.append("\(index.format.itag)/\(offset + 1).m4s")
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Format selection

    /// The default (original-language) AAC track, plain before DRC/xtag variants, then the highest bitrate.
    static func pickAudio(_ formats: [SabrFormat]) -> SabrFormat? {
        formats.filter { $0.isAudio && $0.mimeType == "audio/mp4" && $0.codecs.hasPrefix("mp4a") }.max { lhs, rhs in
            // Default track first, then the plain variant (no DRC/xtags), then the bitrate (always < 10^9).
            func rank(_ format: SabrFormat) -> Int {
                let isDefault = format.isDefaultAudio || format.audioTrackId == nil
                return (isDefault ? 2_000_000_000 : 0) + (format.xtags == nil ? 1_000_000_000 : 0) + format.bitrate
            }
            return rank(lhs) < rank(rhs)
        }
    }

    /// The short side, so portrait videos are labelled as YouTube does.
    static func quality(of format: SabrFormat) -> Int {
        if let width = format.width, let height = format.height, width > 0, height > 0 { return min(width, height) }
        return format.height ?? 0
    }

    /// Every H.264 variant, one per height and frame rate, best first.
    static func pickVideos(_ formats: [SabrFormat]) -> [SabrFormat] {
        var best: [String: SabrFormat] = [:]
        for format in formats where !format.isAudio && format.mimeType == "video/mp4" && format.codecs.hasPrefix("avc1")
        {
            let key = "\(format.height ?? 0)p\(format.fps ?? 0)"
            if let existing = best[key], existing.bitrate >= format.bitrate { continue }
            best[key] = format
        }
        return best.values.sorted {
            (quality(of: $0), $0.fps ?? 0, $0.bitrate) > (quality(of: $1), $1.fps ?? 0, $1.bitrate)
        }
    }
}

/// Set-once flag for callbacks that all run on the server queue.
private final class SabrOnceFlag: @unchecked Sendable {
    private var done = false

    func claim() -> Bool {
        guard !done else { return false }
        done = true
        return true
    }
}

/// Fetches each format's `SabrSegmentIndex` once, sharing in-flight requests.
actor SabrIndexStore {
    private let session: SabrSession
    private var tasks: [Int: Task<SabrSegmentIndex, Error>] = [:]

    init(session: SabrSession) {
        self.session = session
    }

    func index(for format: SabrFormat) async throws -> SabrSegmentIndex {
        if let task = tasks[format.itag] { return try await task.value }
        let session = self.session
        let task = Task { try await session.index(for: format) }
        tasks[format.itag] = task
        do {
            return try await task.value
        } catch {
            tasks[format.itag] = nil  // let the next request retry
            throw error
        }
    }
}
