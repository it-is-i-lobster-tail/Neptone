import Foundation
import NeptoneTLSC

/// NeptoneD's own TLS code (Transport/go, built into NeptoneTLS.xcframework).
///
/// The device key never enters Go: the engine calls `signTrampoline` for each signature and
/// re-verifies what it gets back before using it.
final class GoTransportEngine: TransportEngine, @unchecked Sendable {
    // Unchecked: all state is the lock-protected box registry.
    static let shared = GoTransportEngine()

    private let lock = NSLock()
    /// Signer boxes stay alive while their engine handle exists, and briefly after, because a
    /// handshake in flight on a Go thread may still call back while the handle is stopping.
    private var boxes: [Int: Unmanaged<SignerBox>] = [:]

    var version: String {
        guard let raw = NTVersion() else { return "unknown" }
        defer { NTFree(raw) }
        return String(cString: raw)
    }

    func enroll(_ request: EngineEnrollRequest) throws(EngineFailure) -> EngineEnrollResult {
        try call(request) { json, out in NTEnroll(json, out) }
    }

    func start(_ configuration: EngineConfiguration, key: any DeviceKey) throws(EngineFailure) -> EngineEndpoint {
        let box = Unmanaged.passRetained(SignerBox(key: key))
        let json = try Self.encode(configuration)
        var out: UnsafeMutablePointer<CChar>?
        let handle = json.withCString { NTStart(UnsafeMutablePointer(mutating: $0), signTrampoline, box.toOpaque(), &out) }
        let text = Self.take(out)
        guard handle > 0 else {
            box.release()
            throw Self.failure(from: text)
        }
        struct Started: Decodable { var handle: Int; var port: Int; var token: String; var not_after: Int64 }
        guard let started = try? JSONDecoder().decode(Started.self, from: Data(text.utf8)) else {
            NTStop(handle)
            box.release()
            throw EngineFailure(kind: .internal, message: "unreadable engine response")
        }
        lock.withLock { boxes[Int(handle)] = box }
        return EngineEndpoint(handle: started.handle, port: started.port, token: started.token,
                              notAfter: Date(timeIntervalSince1970: TimeInterval(started.not_after)))
    }

    func setMediaPorts(_ ports: MediaPorts, on endpoint: EngineEndpoint) {
        NTSetMediaPorts(Int32(endpoint.handle), ports.audiobooks, ports.music, ports.podcasts)
    }

    func stop(_ endpoint: EngineEndpoint) {
        NTStop(Int32(endpoint.handle))
        let box = lock.withLock { boxes.removeValue(forKey: endpoint.handle) }
        if let box {
            DispatchQueue.global().asyncAfter(deadline: .now() + 60) { box.release() }
        }
    }

    func closeIdleConnections(_ endpoint: EngineEndpoint) {
        NTCloseIdle(Int32(endpoint.handle))
    }

    func verifyIssued(_ request: EngineVerifyRequest) throws(EngineFailure) {
        struct OK: Decodable { var ok: Bool }
        let _: OK = try call(request) { json, out in NTVerifyIssued(json, out) }
    }

    // MARK: Plumbing

    private func call<Request: Encodable, Response: Decodable>(
        _ request: Request,
        _ body: (UnsafeMutablePointer<CChar>, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32
    ) throws(EngineFailure) -> Response {
        let json = try Self.encode(request)
        var out: UnsafeMutablePointer<CChar>?
        let rc = json.withCString { body(UnsafeMutablePointer(mutating: $0), &out) }
        let text = Self.take(out)
        guard rc == 0 else { throw Self.failure(from: text) }
        do {
            return try JSONDecoder().decode(Response.self, from: Data(text.utf8))
        } catch {
            throw EngineFailure(kind: .internal, message: "unreadable engine response")
        }
    }

    private static func encode(_ value: some Encodable) throws(EngineFailure) -> String {
        guard let data = try? JSONEncoder().encode(value), let text = String(data: data, encoding: .utf8) else {
            throw EngineFailure(kind: .invalidInput, message: "unencodable request")
        }
        return text
    }

    private static func take(_ pointer: UnsafeMutablePointer<CChar>?) -> String {
        guard let pointer else { return "" }
        defer { NTFree(pointer) }
        return String(cString: pointer)
    }

    private static func failure(from text: String) -> EngineFailure {
        struct Envelope: Decodable { var error: EngineFailure }
        return (try? JSONDecoder().decode(Envelope.self, from: Data(text.utf8)))?.error
            ?? EngineFailure(kind: .internal, message: text.isEmpty ? "engine failed" : text)
    }
}

/// Carries the device key across the C boundary.
final class SignerBox: @unchecked Sendable {
    // Unchecked: immutable after init; DeviceKey is Sendable.
    let key: any DeviceKey
    init(key: any DeviceKey) { self.key = key }
}

/// Called by Go (on its own threads) for each CertificateVerify.
private let signTrampoline: nt_sign_fn = { context, message, length, signature, capacity, written in
    guard let context, let signature, let written else { return -1 }
    let box = Unmanaged<SignerBox>.fromOpaque(context).takeUnretainedValue()
    let input = message.map { Data(bytes: $0, count: length) } ?? Data()
    guard let output = try? box.key.sign(input), output.count <= capacity else { return -2 }
    output.copyBytes(to: signature, count: output.count)
    written.pointee = output.count
    return 0
}
