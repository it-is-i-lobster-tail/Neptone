import Foundation

/// Minimal DER encoding and parsing: enough to build PKCS#10 requests and to read the few
/// certificate fields the app shows (validity). Certificate *trust* decisions are made by the
/// Go engine with NeptoneD's own verification code, never here.
enum DER {
    static func length(_ n: Int) -> [UInt8] {
        if n < 0x80 { return [UInt8(n)] }
        var bytes: [UInt8] = []
        var v = n
        while v > 0 { bytes.insert(UInt8(v & 0xff), at: 0); v >>= 8 }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    static func tlv(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] { [tag] + length(content.count) + content }
    static func sequence(_ parts: [UInt8]...) -> [UInt8] { tlv(0x30, parts.flatMap { $0 }) }
    static func set(_ parts: [UInt8]...) -> [UInt8] { tlv(0x31, parts.flatMap { $0 }) }
    static func integer(_ v: UInt8) -> [UInt8] { tlv(0x02, [v]) }
    static func bitString(_ b: [UInt8]) -> [UInt8] { tlv(0x03, [0x00] + b) }
    static func utf8String(_ s: String) -> [UInt8] { tlv(0x0c, Array(s.utf8)) }

    static func oid(_ dotted: String) -> [UInt8] {
        let parts = dotted.split(separator: ".").map { UInt64($0)! }
        var out: [UInt8] = [UInt8(parts[0] * 40 + parts[1])]
        for p in parts.dropFirst(2) {
            var stack: [UInt8] = [UInt8(p & 0x7f)]
            var v = p >> 7
            while v > 0 { stack.insert(UInt8(v & 0x7f) | 0x80, at: 0); v >>= 7 }
            out += stack
        }
        return tlv(0x06, out)
    }

    struct Node {
        let tag: UInt8
        let raw: ArraySlice<UInt8>
        let content: ArraySlice<UInt8>

        func children() throws(ParseError) -> [Node] {
            var out: [Node] = []
            var i = content.startIndex
            while i < content.endIndex {
                let n = try DER.parse(content, at: i)
                out.append(n)
                i = n.raw.endIndex
            }
            return out
        }
    }

    enum ParseError: Error { case truncated, badLength, unexpected }

    static func parse(_ b: ArraySlice<UInt8>, at start: Int) throws(ParseError) -> Node {
        guard start + 2 <= b.endIndex else { throw .truncated }
        let tag = b[start]
        var i = start + 1
        var len = Int(b[i]); i += 1
        if len & 0x80 != 0 {
            let n = len & 0x7f
            guard n > 0, n <= 4, i + n <= b.endIndex else { throw .badLength }
            len = 0
            for _ in 0..<n { len = (len << 8) | Int(b[i]); i += 1 }
        }
        guard i + len <= b.endIndex else { throw .truncated }
        return Node(tag: tag, raw: b[start..<(i + len)], content: b[i..<(i + len)])
    }

    static func parseAll(_ data: Data) throws(ParseError) -> Node {
        let bytes = [UInt8](data)
        let node = try parse(bytes[...], at: 0)
        guard node.raw.endIndex == bytes.endIndex else { throw .unexpected }
        return node
    }
}

enum PEM {
    static func encode(_ der: Data, type: String) -> String {
        let b64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN \(type)-----\n\(b64)\n-----END \(type)-----\n"
    }

    /// DER payloads of every `type` block, in order.
    static func blocks(_ text: String, type: String = "CERTIFICATE") -> [Data] {
        var out: [Data] = []
        var current: String?
        for line in text.split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line == "-----BEGIN \(type)-----" {
                current = ""
            } else if line == "-----END \(type)-----" {
                if let current, let d = Data(base64Encoded: current) { out.append(d) }
                current = nil
            } else if current != nil {
                current! += line
            }
        }
        return out
    }
}

/// The two certificate fields the app reads for display and scheduling. Never used for trust.
struct CertificateSummary: Hashable, Sendable {
    var notBefore: Date
    var notAfter: Date

    init(der: Data) throws(DER.ParseError) {
        let cert = try DER.parseAll(der)
        var fields = try cert.children().first?.children() ?? []
        if fields.first?.tag == 0xa0 { fields.removeFirst() } // [0] version
        guard fields.count >= 6 else { throw .unexpected }
        let validity = try fields[3].children()
        guard validity.count == 2 else { throw .unexpected }
        notBefore = try Self.time(validity[0])
        notAfter = try Self.time(validity[1])
    }

    private static func time(_ node: DER.Node) throws(DER.ParseError) -> Date {
        guard let text = String(bytes: node.content, encoding: .ascii) else { throw .unexpected }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        switch node.tag {
        case 0x17: formatter.dateFormat = "yyMMddHHmmss'Z'" // UTCTime
        case 0x18: formatter.dateFormat = "yyyyMMddHHmmss'Z'" // GeneralizedTime
        default: throw .unexpected
        }
        guard let date = formatter.date(from: text) else { throw .unexpected }
        return date
    }
}
