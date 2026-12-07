import Foundation

/// The XPC object encoding RemoteXPC carries (all little-endian): a 32-bit type tag, then the value. Strings, data and
/// dictionary keys are padded to 4 bytes; arrays and dictionaries are prefixed with their byte length and count.
indirect enum XPC: Equatable {
    case null
    case bool(Bool)
    case int64(Int64)
    case uint64(UInt64)
    case double(Double)
    case date(Int64)            // nanoseconds since 1970
    case data(Data)
    case string(String)
    case uuid(UUID)
    case array([XPC])
    case dict([(String, XPC)])  // wire order is kept: some daemons care
    /// A file sent alongside the message on its own HTTP/2 stream: the id ties the two together.
    case fileTransfer(id: UInt64, size: UInt64)
    case unknown(UInt32)

    static func == (a: XPC, b: XPC) -> Bool { a.description == b.description }

    subscript(key: String) -> XPC? {
        if case .dict(let entries) = self { return entries.first(where: { $0.0 == key })?.1 }
        return nil
    }
    var string: String? { if case .string(let s) = self { return s }; return nil }
    var uint: UInt64? {
        switch self {
        case .uint64(let v): return v
        case .int64(let v): return v >= 0 ? UInt64(v) : nil
        case .string(let s): return UInt64(s)
        default: return nil
        }
    }
    var entries: [(String, XPC)] { if case .dict(let e) = self { return e }; return [] }

    enum Tag: UInt32 {
        case null = 0x1000, bool = 0x2000, int64 = 0x3000, uint64 = 0x4000, double = 0x5000, date = 0x7000
        case data = 0x8000, string = 0x9000, uuid = 0xA000, fd = 0xB000, array = 0xE000, dict = 0xF000
        case fileTransfer = 0x1A000
    }

    struct DecodeError: Error, CustomStringConvertible { let description: String }

    // MARK: Encoding

    func encoded() -> Data { var out = Data(); encode(into: &out); return out }

    func encode(into out: inout Data) {
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        func pad() { while out.count % 4 != 0 { out.append(0) } }
        switch self {
        case .null: u32(Tag.null.rawValue)
        case .bool(let b): u32(Tag.bool.rawValue); u32(b ? 1 : 0)
        case .int64(let v): u32(Tag.int64.rawValue); u64(UInt64(bitPattern: v))
        case .uint64(let v): u32(Tag.uint64.rawValue); u64(v)
        case .double(let v): u32(Tag.double.rawValue); u64(v.bitPattern)
        case .date(let v): u32(Tag.date.rawValue); u64(UInt64(bitPattern: v))
        case .data(let d): u32(Tag.data.rawValue); u32(UInt32(d.count)); out.append(d); pad()
        case .string(let s):
            let bytes = Array(s.utf8) + [0]
            u32(Tag.string.rawValue); u32(UInt32(bytes.count)); out.append(contentsOf: bytes); pad()
        case .uuid(let id): u32(Tag.uuid.rawValue); withUnsafeBytes(of: id.uuid) { out.append(contentsOf: $0) }
        case .array(let items):
            var body = Data()
            withUnsafeBytes(of: UInt32(items.count).littleEndian) { body.append(contentsOf: $0) }
            for item in items { item.encode(into: &body) }
            u32(Tag.array.rawValue); u32(UInt32(body.count)); out.append(body)
        case .dict(let entries):
            var body = Data()
            withUnsafeBytes(of: UInt32(entries.count).littleEndian) { body.append(contentsOf: $0) }
            for (key, value) in entries {
                body.append(contentsOf: Array(key.utf8) + [0])
                while body.count % 4 != 0 { body.append(0) }
                value.encode(into: &body)
            }
            u32(Tag.dict.rawValue); u32(UInt32(body.count)); out.append(body)
        case .fileTransfer(let id, let size):
            u32(Tag.fileTransfer.rawValue); u64(id)
            XPC.dict([("s", .uint64(size))]).encode(into: &out)
        case .unknown(let tag): u32(tag)
        }
    }

    // MARK: Decoding

    static func decode(_ data: Data) throws -> XPC {
        var reader = Reader(bytes: [UInt8](data))
        return try reader.object()
    }

    struct Reader {
        let bytes: [UInt8]
        var pos = 0

        mutating func need(_ n: Int) throws {
            guard n >= 0, pos + n <= bytes.count else { throw DecodeError(description: "XPC: truncated at \(pos)") }
        }
        mutating func u32() throws -> UInt32 {
            try need(4)
            defer { pos += 4 }
            return UInt32(bytes[pos]) | UInt32(bytes[pos + 1]) << 8 | UInt32(bytes[pos + 2]) << 16 | UInt32(bytes[pos + 3]) << 24
        }
        mutating func u64() throws -> UInt64 { UInt64(try u32()) | UInt64(try u32()) << 32 }
        mutating func raw(_ n: Int) throws -> [UInt8] { try need(n); defer { pos += n }; return Array(bytes[pos..<pos + n]) }
        mutating func align(from start: Int) { while (pos - start) % 4 != 0 { pos += 1 } }
        mutating func cstring() throws -> String {
            let start = pos
            guard let end = bytes[pos...].firstIndex(of: 0) else { throw DecodeError(description: "XPC: unterminated key") }
            pos = end + 1
            align(from: start)
            return String(decoding: bytes[start..<end], as: UTF8.self)
        }

        mutating func object() throws -> XPC {
            let tag = try u32()
            switch Tag(rawValue: tag) {
            case .null: return .null
            case .bool: return .bool(try u32() != 0)
            case .int64: return .int64(Int64(bitPattern: try u64()))
            case .uint64: return .uint64(try u64())
            case .double: return .double(Double(bitPattern: try u64()))
            case .date: return .date(Int64(bitPattern: try u64()))
            case .fd: _ = try u32(); return .null
            case .data:
                let start = pos
                let n = Int(try u32())
                let d = Data(try raw(n)); align(from: start)
                return .data(d)
            case .string:
                let start = pos
                let n = Int(try u32())
                var s = try raw(n); align(from: start)
                if s.last == 0 { s.removeLast() }
                return .string(String(decoding: s, as: UTF8.self))
            case .uuid:
                let b = try raw(16)
                return .uuid(UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])))
            case .array:
                _ = try u32()
                let count = Int(try u32())
                var items: [XPC] = []
                for _ in 0..<count { items.append(try object()) }
                return .array(items)
            case .dict:
                _ = try u32()
                let count = Int(try u32())
                var entries: [(String, XPC)] = []
                for _ in 0..<count {
                    let key = try cstring()
                    entries.append((key, try object()))
                }
                return .dict(entries)
            case .fileTransfer:
                let id = try u64()
                return .fileTransfer(id: id, size: try object()["s"]?.uint ?? 0)
            case nil:
                throw DecodeError(description: String(format: "XPC: unsupported type 0x%x", tag))
            }
        }
    }
}

extension XPC: CustomStringConvertible {
    var description: String {
        switch self {
        case .null: return "null"
        case .bool(let b): return String(b)
        case .int64(let v): return String(v)
        case .uint64(let v): return "\(v)u"
        case .double(let v): return String(v)
        case .date(let v): return "date(\(v))"
        case .data(let d): return "<\(d.count) bytes>"
        case .string(let s): return "\"\(s)\""
        case .uuid(let u): return u.uuidString
        case .array(let a): return "[" + a.map(\.description).joined(separator: ", ") + "]"
        case .dict(let e): return "{" + e.map { "\($0.0): \($0.1)" }.joined(separator: ", ") + "}"
        case .fileTransfer(let id, let size): return "file(#\(id), \(size) bytes)"
        case .unknown(let t): return String(format: "type(0x%x)", t)
        }
    }
}

/// One RemoteXPC message: a 24-byte header (magic, flags, body size, message id), then an optional body made of a
/// small payload header and one XPC object.
struct XPCWrapper {
    static let magic: UInt32 = 0x29B0_0B92
    static let payloadMagic: UInt32 = 0x4213_3742
    static let headerSize = 24

    struct Flags: OptionSet {
        let rawValue: UInt32
        static let alwaysSet = Flags(rawValue: 0x0000_0001)
        static let dataPresent = Flags(rawValue: 0x0000_0100)
        static let wantingReply = Flags(rawValue: 0x0001_0000)
        static let reply = Flags(rawValue: 0x0002_0000)
        static let initHandshake = Flags(rawValue: 0x0040_0000)
        static let fileTxStreamRequest = Flags(rawValue: 0x0010_0000)
        static let fileTxStreamResponse = Flags(rawValue: 0x0020_0000)
    }

    var flags: Flags
    var messageID: UInt64
    var payload: XPC?

    func encoded() -> Data {
        var body = Data()
        if let payload {
            withUnsafeBytes(of: Self.payloadMagic.littleEndian) { body.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt32(5).littleEndian) { body.append(contentsOf: $0) }
            payload.encode(into: &body)
        }
        var out = Data()
        withUnsafeBytes(of: Self.magic.littleEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: flags.rawValue.littleEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt64(body.count).littleEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: messageID.littleEndian) { out.append(contentsOf: $0) }
        return out + body
    }

    /// Parses one message from the front of `buffer`; nil if it is not all there yet. Returns the bytes used.
    static func parse(_ buffer: Data) throws -> (XPCWrapper, Int)? {
        guard buffer.count >= headerSize else { return nil }
        let b = [UInt8](buffer.prefix(headerSize))
        func le<T: FixedWidthInteger>(_ at: Int, _ n: Int) -> T { (0..<n).reduce(T(0)) { $0 | T(b[at + $1]) << (8 * $1) } }
        guard le(0, 4) as UInt32 == magic else { throw XPC.DecodeError(description: "RemoteXPC: bad magic") }
        let flags = Flags(rawValue: le(4, 4))
        let size = Int(le(8, 8) as UInt64)
        let id: UInt64 = le(16, 8)
        guard buffer.count >= headerSize + size else { return nil }
        var payload: XPC?
        if size >= 8 {
            let body = buffer.subdata(in: buffer.startIndex + headerSize + 8 ..< buffer.startIndex + headerSize + size)
            payload = try? XPC.decode(body)
        }
        return (XPCWrapper(flags: flags, messageID: id, payload: payload), headerSize + size)
    }
}
