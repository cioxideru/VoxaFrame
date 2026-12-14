import Foundation

// Wire formats of SABR responses and requests (PLAN-0060), ported from szymboro/Mobius (GPL-3.0).

/// UMP part ids used by SABR (LibreTube `ump_part_id.proto`).
enum SabrUMPPartType: Int {
    case mediaHeader = 20
    case media = 21
    case mediaEnd = 22
    case nextRequestPolicy = 35
    case formatInitializationMetadata = 42
    case sabrRedirect = 43
    case sabrError = 44
    case sabrSeek = 45
    case reloadPlayerResponse = 46
    case sabrContextUpdate = 57
    case streamProtectionStatus = 58
    case sabrContextSendingPolicy = 59
}

/// Reader for YouTube's UMP container (https://github.com/gsuberland/UMP_Format).
struct SabrUMPReader {
    struct Part {
        let type: Int
        let data: Data
    }

    private let bytes: [UInt8]
    private(set) var position = 0

    init(_ data: Data) {
        bytes = [UInt8](data)
    }

    var remaining: Int { bytes.count - position }

    /// UMP variable-size integer: the leading 1 bits of the first byte (max 4) give the extra byte count.
    mutating func readVarint() -> UInt64? {
        guard position < bytes.count else { return nil }
        let prefix = bytes[position]
        position += 1
        var size = 1
        while size < 5, prefix & (0x80 >> (size - 1)) != 0 { size += 1 }
        var result: UInt64 = 0
        var shift: UInt64 = 0
        if size != 5 {
            shift = UInt64(8 - size)
            result = UInt64(prefix) & ((1 << shift) - 1)
        }
        for _ in 1..<size {
            guard position < bytes.count else { return nil }
            result |= UInt64(bytes[position]) << shift
            position += 1
            shift += 8
        }
        return result
    }

    mutating func readPart() -> Part? {
        let start = position
        guard let type = readVarint(), let size = readVarint(), position + Int(size) <= bytes.count else {
            position = start
            return nil
        }
        let data = Data(bytes[position..<position + Int(size)])
        position += Int(size)
        return Part(type: Int(type), data: data)
    }

    /// Bytes after the current position.
    func rest() -> Data { Data(bytes[position...]) }
}

/// Minimal protobuf wire-format writer: enough to build a `VideoPlaybackAbrRequest`.
struct SabrProtoWriter {
    private(set) var data = Data()

    private mutating func rawVarint(_ value: UInt64) {
        var rest = value
        while rest >= 0x80 {
            data.append(UInt8(rest & 0x7F) | 0x80)
            rest >>= 7
        }
        data.append(UInt8(rest))
    }

    private mutating func tag(_ field: Int, _ wireType: UInt64) {
        rawVarint(UInt64(field) << 3 | wireType)
    }

    mutating func varint(_ field: Int, _ value: UInt64) {
        tag(field, 0)
        rawVarint(value)
    }

    /// int32/int64; negative values are sign-extended to 10 bytes, as protobuf requires.
    mutating func int(_ field: Int, _ value: Int) {
        varint(field, UInt64(bitPattern: Int64(value)))
    }

    mutating func bool(_ field: Int, _ value: Bool) {
        varint(field, value ? 1 : 0)
    }

    mutating func float(_ field: Int, _ value: Float) {
        tag(field, 5)
        withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
    }

    mutating func bytes(_ field: Int, _ value: Data) {
        tag(field, 2)
        rawVarint(UInt64(value.count))
        data.append(value)
    }

    mutating func string(_ field: Int, _ value: String) {
        bytes(field, Data(value.utf8))
    }

    mutating func message(_ field: Int, _ build: (inout SabrProtoWriter) -> Void) {
        var nested = SabrProtoWriter()
        build(&nested)
        bytes(field, nested.data)
    }
}

/// Minimal protobuf wire-format reader: one message level, field → values.
struct SabrProtoMessage {
    enum Value {
        case varint(UInt64)
        case fixed64(UInt64)
        case fixed32(UInt32)
        case bytes(Data)
    }

    private(set) var fields: [Int: [Value]] = [:]

    init(_ data: Data) throws {
        let bytes = [UInt8](data)
        var pos = 0
        func readVarint() throws -> UInt64 {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while true {
                guard pos < bytes.count, shift < 64 else { throw SabrStreamError.protocolError("truncated varint") }
                let byte = bytes[pos]
                pos += 1
                result |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return result }
                shift += 7
            }
        }
        func readFixed(_ count: Int) throws -> UInt64 {
            guard pos + count <= bytes.count else { throw SabrStreamError.protocolError("truncated fixed") }
            var value: UInt64 = 0
            for offset in 0..<count { value |= UInt64(bytes[pos + offset]) << (8 * UInt64(offset)) }
            pos += count
            return value
        }
        while pos < bytes.count {
            let key = try readVarint()
            let value: Value
            switch key & 7 {
            case 0: value = .varint(try readVarint())
            case 1: value = .fixed64(try readFixed(8))
            case 2:
                let length = Int(try readVarint())
                guard length >= 0, pos + length <= bytes.count else {
                    throw SabrStreamError.protocolError("truncated bytes")
                }
                value = .bytes(Data(bytes[pos..<pos + length]))
                pos += length
            case 5: value = .fixed32(UInt32(try readFixed(4)))
            default: throw SabrStreamError.protocolError("unsupported wire type \(key & 7)")
            }
            fields[Int(key >> 3), default: []].append(value)
        }
    }

    func uint(_ field: Int) -> UInt64? {
        guard case .varint(let value)? = fields[field]?.last else { return nil }
        return value
    }

    func int(_ field: Int) -> Int? {
        uint(field).map { Int(Int64(bitPattern: $0)) }
    }

    func bool(_ field: Int) -> Bool { (uint(field) ?? 0) != 0 }

    func bytes(_ field: Int) -> Data? {
        guard case .bytes(let value)? = fields[field]?.last else { return nil }
        return value
    }

    func string(_ field: Int) -> String? {
        bytes(field).flatMap { String(data: $0, encoding: .utf8) }
    }

    func message(_ field: Int) -> SabrProtoMessage? {
        bytes(field).flatMap { try? SabrProtoMessage($0) }
    }

    /// Repeated int32, packed or unpacked.
    func repeatedInts(_ field: Int) -> [Int] {
        var result: [Int] = []
        for value in fields[field] ?? [] {
            switch value {
            case .varint(let number):
                result.append(Int(Int64(bitPattern: number)))
            case .bytes(let packed):
                var reader = SabrProtoVarintStream([UInt8](packed))
                while let number = reader.next() { result.append(Int(Int64(bitPattern: number))) }
            default:
                break
            }
        }
        return result
    }
}

/// Plain protobuf varints in a packed field.
private struct SabrProtoVarintStream {
    private let bytes: [UInt8]
    private var pos = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    mutating func next() -> UInt64? {
        guard pos < bytes.count else { return nil }
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while pos < bytes.count {
            let byte = bytes[pos]
            pos += 1
            value |= UInt64(byte & 0x7F) << shift
            shift += 7
            if byte & 0x80 == 0 { break }
        }
        return value
    }
}

/// Tiny ISO-BMFF helpers: top-level boxes and `sidx` durations.
enum SabrMP4Boxes {
    struct Box {
        let type: String
        let range: Range<Int>
    }

    /// Top-level boxes of `data`, up to the first malformed header.
    static func topLevel(_ data: Data) -> [Box] {
        let bytes = [UInt8](data)
        var boxes: [Box] = []
        var pos = 0
        while pos + 8 <= bytes.count {
            var size = Int(be32(bytes, pos))
            let type = String(bytes: bytes[pos + 4..<pos + 8], encoding: .ascii) ?? "????"
            if size == 1, pos + 16 <= bytes.count {
                size = Int(be64(bytes, pos + 8))
            } else if size == 0 {
                size = bytes.count - pos
            }
            guard size >= 8, pos + size <= bytes.count else { break }
            boxes.append(Box(type: type, range: pos..<pos + size))
            pos += size
        }
        return boxes
    }

    /// Subsegment durations (seconds) from the first `sidx` box.
    static func sidxDurations(_ data: Data) -> [Double]? {
        guard let box = topLevel(data).first(where: { $0.type == "sidx" }) else { return nil }
        let bytes = [UInt8](data[box.range])
        guard bytes.count >= 32 else { return nil }
        let version = bytes[8]
        var pos = 12 + 4  // full box header + reference_ID
        let timescale = Double(be32(bytes, pos))
        pos += 4
        pos += version == 0 ? 8 : 16  // earliest_presentation_time + first_offset
        pos += 2  // reserved
        guard pos + 2 <= bytes.count, timescale > 0 else { return nil }
        let count = Int(be16(bytes, pos))
        pos += 2
        guard pos + count * 12 <= bytes.count else { return nil }
        return (0..<count).map { index in Double(be32(bytes, pos + index * 12 + 4)) / timescale }
    }

    private static func be16(_ bytes: [UInt8], _ pos: Int) -> UInt16 {
        UInt16(bytes[pos]) << 8 | UInt16(bytes[pos + 1])
    }

    private static func be32(_ bytes: [UInt8], _ pos: Int) -> UInt32 {
        UInt32(bytes[pos]) << 24 | UInt32(bytes[pos + 1]) << 16 | UInt32(bytes[pos + 2]) << 8 | UInt32(bytes[pos + 3])
    }

    private static func be64(_ bytes: [UInt8], _ pos: Int) -> UInt64 {
        UInt64(be32(bytes, pos)) << 32 | UInt64(be32(bytes, pos + 4))
    }
}
