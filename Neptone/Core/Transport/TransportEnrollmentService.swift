import Foundation

/// Enrollment against a real NeptoneD server, through `Transport` (trust order in
/// `Transport.enroll`).
struct TransportEnrollmentService: EnrollmentService {
    let transport: Transport

    func enroll(_ payload: EnrollmentPayload, deviceName: String) async throws -> EnrollmentResult {
        let enrollment: Transport.Enrollment
        do {
            enrollment = try await transport.enroll(payload)
        } catch let failure as EngineFailure {
            throw Self.map(failure)
        }
        let credential = enrollment.credential
        let account = ServerAccount(
            serverName: credential.serverName,
            apiAddress: credential.apiAddress,
            deviceID: credential.deviceID,
            grants: enrollment.me?.appGrants ?? []
        )
        return EnrollmentResult(account: account, credential: try CredentialStore.encode(credential))
    }

    static func map(_ failure: EngineFailure) -> EnrollmentError {
        switch failure.kind {
        case .untrustedServer, .verify, .tls:
            return .untrustedServer
        case .network:
            return .unreachable
        case .http:
            switch (failure.status, failure.code) {
            case (403, _): return .rejected("The server didn’t accept this sign-in code. It may have expired or already been used; ask for a new one.")
            case (429, _): return .rejected("Too many sign-in attempts from this network. Wait a few minutes and try again.")
            case (503, _): return .rejected("The server can’t issue sign-ins right now. Try again later.")
            case (400, "invalid_csr"): return .rejected("The server rejected this iPhone’s key. Update Neptone and try again.")
            default: return .rejected("The server refused the sign-in (\(failure.code ?? String(failure.status ?? 0))).")
            }
        case .invalidInput where failure.message.contains("expired"):
            return .rejected("This sign-in code has expired. Ask for a new one.")
        case .invalidInput, .credentialExpired, .internal:
            return .rejected("Signing into MediaVault failed: \(failure.message)")
        }
    }
}
