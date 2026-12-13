import Foundation

/// PKCS#10 requests exactly as NeptoneD accepts them (docs/enrollment.md):
///
///     CertificationRequest ::= SEQUENCE {
///       certificationRequestInfo SEQUENCE {
///         version       INTEGER 0,
///         subject       SEQUENCE {}                       -- empty
///         subjectPKInfo SEQUENCE { SEQUENCE { id-ml-dsa-65 }, BIT STRING pub }
///         attributes    [0] { challengePassword UTF8String } (enrollment) or [0] {} (renewal) }
///       signatureAlgorithm SEQUENCE { id-ml-dsa-65 }      -- no parameters
///       signature          BIT STRING                      -- ML-DSA-65, empty context
///     }
///
/// Golden vectors shared with the Go tests live in Transport/go/mobile/neptonetls/testdata.
enum CertificateRequest {
    static let mlDSA65OID = "2.16.840.1.101.3.4.3.18"
    static let challengePasswordOID = "1.2.840.113549.1.9.7"

    /// The signed body. `challenge` is the enrollment code, or nil for renewal.
    static func info(publicKey: Data, challenge: String?) -> [UInt8] {
        let algorithm = DER.sequence(DER.oid(mlDSA65OID))
        let spki = DER.sequence(algorithm, DER.bitString([UInt8](publicKey)))
        var attributes: [UInt8] = []
        if let challenge {
            attributes = DER.sequence(DER.oid(challengePasswordOID), DER.set(DER.utf8String(challenge)))
        }
        return DER.sequence(DER.integer(0), DER.sequence(), spki, DER.tlv(0xa0, attributes))
    }

    static func build(key: any DeviceKey, challenge: String?) throws -> Data {
        let body = info(publicKey: key.publicKeyRaw, challenge: challenge)
        let signature = try key.sign(Data(body))
        return Data(DER.sequence(body, DER.sequence(DER.oid(mlDSA65OID)), DER.bitString([UInt8](signature))))
    }

    static func pem(key: any DeviceKey, challenge: String?) throws -> String {
        PEM.encode(try build(key: key, challenge: challenge), type: "CERTIFICATE REQUEST")
    }
}
