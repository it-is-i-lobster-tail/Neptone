import Foundation

/// Minimal DER encoder/decoder — just enough for PKCS#10 CSRs and for pulling
/// the TBS bytes, signature and SPKI out of an X.509 certificate.
public enum DER {
    public static func length(_ n: Int) -> [UInt8] {
        if n < 0x80 { return [UInt8(n)] }
        var bytes: [UInt8] = []
        var v = n
        while v > 0 { bytes.insert(UInt8(v & 0xff), at: 0); v >>= 8 }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    public static func tlv(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        [tag] + length(content.count) + content
    }

    public static func sequence(_ parts: [UInt8]...) -> [UInt8] { tlv(0x30, parts.flatMap { $0 }) }
    public static func set(_ parts: [UInt8]...) -> [UInt8] { tlv(0x31, parts.flatMap { $0 }) }
    public static func integer(_ v: UInt8) -> [UInt8] { tlv(0x02, [v]) }
    public static func octetString(_ b: [UInt8]) -> [UInt8] { tlv(0x04, b) }
    public static func bitString(_ b: [UInt8]) -> [UInt8] { tlv(0x03, [0x00] + b) }

    public static func oid(_ s: String) -> [UInt8] {
        let parts = s.split(separator: ".").map { UInt64($0)! }
        var out: [UInt8] = [UInt8(parts[0] * 40 + parts[1])]
        for p in parts.dropFirst(2) {
            var stack: [UInt8] = [UInt8(p & 0x7f)]
            var v = p >> 7
            while v > 0 { stack.insert(UInt8(v & 0x7f) | 0x80, at: 0); v >>= 7 }
            out += stack
        }
        return tlv(0x06, out)
    }

    /// A parsed TLV: tag, the full encoding, and the content bytes.
    public struct Node {
        public let tag: UInt8
        public let raw: ArraySlice<UInt8>
        public let content: ArraySlice<UInt8>

        public func children() throws -> [Node] {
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

    public enum ParseError: Error { case truncated, badLength }

    public static func parse(_ b: ArraySlice<UInt8>, at start: Int) throws -> Node {
        guard start + 2 <= b.endIndex else { throw ParseError.truncated }
        let tag = b[start]
        var i = start + 1
        var len = Int(b[i]); i += 1
        if len & 0x80 != 0 {
            let n = len & 0x7f
            guard n > 0, n <= 4, i + n <= b.endIndex else { throw ParseError.badLength }
            len = 0
            for _ in 0..<n { len = (len << 8) | Int(b[i]); i += 1 }
        }
        guard i + len <= b.endIndex else { throw ParseError.truncated }
        return Node(tag: tag, raw: b[start..<(i + len)], content: b[i..<(i + len)])
    }
}

public enum OID {
    /// id-ml-dsa-65 (FIPS 204 / RFC 9881)
    public static let mlDSA65 = "2.16.840.1.101.3.4.3.18"
    public static let extensionRequest = "1.2.840.113549.1.9.14"
    public static let subjectAltName = "2.5.29.17"
}

/// The pieces of an X.509 certificate needed for our own ML-DSA path checks.
public struct CertificateParts {
    public let tbs: [UInt8]
    public let signatureAlgorithmOID: [UInt8]
    public let signature: [UInt8]
    public let subjectPublicKey: [UInt8]
    public let spkiAlgorithmOID: [UInt8]

    public init(der: Data) throws {
        let bytes = [UInt8](der)
        let cert = try DER.parse(bytes[...], at: 0)
        let top = try cert.children()
        guard top.count == 3 else { throw DER.ParseError.badLength }
        tbs = Array(top[0].raw)
        signatureAlgorithmOID = Array(try top[1].children()[0].raw)
        signature = Array(top[2].content.dropFirst()) // skip unused-bits byte
        // TBSCertificate: [0] version, serial, sigalg, issuer, validity, subject, spki, ...
        var fields = try top[0].children()
        if fields.first?.tag == 0xa0 { fields.removeFirst() }
        let spki = try fields[5].children()
        spkiAlgorithmOID = Array(try spki[0].children()[0].raw)
        subjectPublicKey = Array(spki[1].content.dropFirst())
    }
}
