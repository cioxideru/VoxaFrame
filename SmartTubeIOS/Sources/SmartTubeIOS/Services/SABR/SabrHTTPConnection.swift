import Foundation
import Network

// Minimal HTTP/1.1 for the local SABR HLS server (PLAN-0060), ported from szymboro/Mobius (GPL-3.0).
// Network.framework delivers its callbacks on a DispatchQueue, so the connection state is confined to
// the server's queue; that queue is the only GCD use and the API requires it.

struct SabrHTTPRequest: Sendable {
    let method: String
    let path: String
    /// Header names lower-cased.
    let headers: [String: String]
    let keepAlive: Bool
}

struct SabrHTTPResponse: Sendable {
    var status: Int
    var contentType: String
    var body: Data

    static func text(_ status: Int, _ message: String) -> SabrHTTPResponse {
        .init(status: status, contentType: "text/plain; charset=utf-8", body: Data(message.utf8))
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 206: "Partial Content"
        case 400: "Bad Request"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 416: "Range Not Satisfiable"
        case 431: "Request Header Fields Too Large"
        case 502: "Bad Gateway"
        default: "Status"
        }
    }
}

/// One keep-alive TCP connection; requests are handled one at a time, in order.
final class SabrHTTPConnection: @unchecked Sendable {
    typealias Handler = (SabrHTTPRequest, @escaping @Sendable (SabrHTTPResponse) -> Void) -> Void

    private static let maxHeaderBytes = 32 * 1024
    private static let headerTerminator = Data("\r\n\r\n".utf8)

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let handler: Handler
    var onClose: (() -> Void)?

    private var buffer = Data()
    private var busy = false
    private var receiving = false
    private var peerClosed = false
    private var closed = false

    init(connection: NWConnection, queue: DispatchQueue, handler: @escaping Handler) {
        self.connection = connection
        self.queue = queue
        self.handler = handler
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.process()
            case .failed, .cancelled: self.cancel()
            default: break
            }
        }
        connection.start(queue: queue)
    }

    func cancel() {
        guard !closed else { return }
        closed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        let onClose = self.onClose
        self.onClose = nil
        onClose?()
    }

    private func receive() {
        guard !receiving, !closed, !peerClosed else { return }
        receiving = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self else { return }
            self.receiving = false
            if let data, !data.isEmpty { self.buffer.append(data) }
            if done || error != nil { self.peerClosed = true }
            self.process()
        }
    }

    /// Parses and dispatches the next buffered request, or reads more.
    private func process() {
        guard !closed, !busy else { return }
        switch parseRequest() {
        case .incomplete:
            if peerClosed { cancel() } else { receive() }
        case .invalid(let status):
            busy = true
            send(.text(status, SabrHTTPResponse.reason(status)), for: nil, keepAlive: false)
        case .request(let request):
            busy = true
            handler(request) { [weak self] response in
                guard let self else { return }
                self.queue.async { self.send(response, for: request, keepAlive: request.keepAlive) }
            }
        }
    }

    private enum ParseResult {
        case incomplete
        case invalid(Int)
        case request(SabrHTTPRequest)
    }

    private func parseRequest() -> ParseResult {
        guard let end = buffer.range(of: Self.headerTerminator) else {
            return buffer.count > Self.maxHeaderBytes ? .invalid(431) : .incomplete
        }
        guard let head = String(data: buffer[buffer.startIndex..<end.lowerBound], encoding: .utf8) else {
            return .invalid(400)
        }
        var lines = head.components(separatedBy: "\r\n")
        while lines.first?.isEmpty == true { lines.removeFirst() }
        let requestLine = lines.first?.split(separator: " ", omittingEmptySubsequences: true) ?? []
        guard requestLine.count == 3 else { return .invalid(400) }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        // Only GET/HEAD are served; wait for and drop any body.
        let bodyLength = headers["content-length"].flatMap { Int($0) } ?? 0
        let total = buffer.distance(from: buffer.startIndex, to: end.upperBound) + max(bodyLength, 0)
        guard buffer.count >= total else { return .incomplete }
        buffer = Data(buffer.dropFirst(total))
        let version = String(requestLine[2]).uppercased()
        let connectionHeader = headers["connection"]?.lowercased() ?? ""
        let keepAlive =
            version == "HTTP/1.0" ? connectionHeader.contains("keep-alive") : !connectionHeader.contains("close")
        var target = String(requestLine[1])
        if let scheme = target.range(of: "://"), let slash = target[scheme.upperBound...].firstIndex(of: "/") {
            target = String(target[slash...])
        }
        if let query = target.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            target = String(target[..<query])
        }
        return .request(
            SabrHTTPRequest(
                method: String(requestLine[0]).uppercased(), path: target.removingPercentEncoding ?? target,
                headers: headers, keepAlive: keepAlive))
    }

    private func send(_ response: SabrHTTPResponse, for request: SabrHTTPRequest?, keepAlive: Bool) {
        guard !closed else { return }
        var status = response.status
        var body = response.body
        var extraHeaders: [String] = []
        if status == 200, let range = request?.headers["range"] {
            switch Self.byteRange(range, length: body.count) {
            case .none:
                break
            case .some(.unsatisfiable):
                status = 416
                extraHeaders.append("Content-Range: bytes */\(body.count)")
                body = Data()
            case .some(.range(let bounds)):
                status = 206
                extraHeaders.append("Content-Range: bytes \(bounds.lowerBound)-\(bounds.upperBound)/\(body.count)")
                body = body.subdata(
                    in: (body.startIndex + bounds.lowerBound)..<(body.startIndex + bounds.upperBound + 1))
            }
        }
        var head = "HTTP/1.1 \(status) \(SabrHTTPResponse.reason(status))\r\n"
        head += "Content-Type: \(status == 416 ? "text/plain" : response.contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Accept-Ranges: bytes\r\n"
        head += "Cache-Control: no-cache\r\n"
        for header in extraHeaders { head += header + "\r\n" }
        head += keepAlive ? "Connection: keep-alive\r\n" : "Connection: close\r\n"
        head += "\r\n"
        let payload = request?.method == "HEAD" ? Data(head.utf8) : Data(head.utf8) + body
        connection.send(
            content: payload,
            completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                self.busy = false
                if error != nil || !keepAlive { self.cancel() } else { self.process() }
            })
    }

    private enum RangeResult {
        case range(ClosedRange<Int>)
        case unsatisfiable
    }

    /// A single `bytes=` range; nil means "ignore the header".
    private static func byteRange(_ header: String, length: Int) -> RangeResult? {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
        guard !spec.contains(","), let dash = spec.firstIndex(of: "-") else { return nil }
        let startText = spec[..<dash].trimmingCharacters(in: .whitespaces)
        let endText = spec[spec.index(after: dash)...].trimmingCharacters(in: .whitespaces)
        if startText.isEmpty {
            guard let suffix = Int(endText) else { return nil }
            guard suffix > 0, length > 0 else { return .unsatisfiable }
            return .range(max(length - suffix, 0)...(length - 1))
        }
        guard let start = Int(startText), start >= 0 else { return nil }
        guard start < length else { return .unsatisfiable }
        var end = length - 1
        if !endText.isEmpty {
            guard let parsed = Int(endText), parsed >= start else { return nil }
            end = min(parsed, length - 1)
        }
        return .range(start...end)
    }
}
