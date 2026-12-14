import Foundation

/// A zero value keeps the enrolled API address. The proxy accepts only port
/// numbers so a setting can never replace the enrolled host or TLS identity.
struct MediaPorts: Codable, Equatable, Sendable {
    var audiobooks: UInt16 = 0
    var music: UInt16 = 0
    var podcasts: UInt16 = 0

    static func parse(_ text: String) -> UInt16? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return 0 }
        guard value.allSatisfy({ $0.isASCII && $0.isNumber }), let port = UInt16(value), port > 0 else { return nil }
        return port
    }
}

extension CredentialStore {
    static let mediaPortsAccount = currentAccount + ".media-ports"

    private struct SavedPorts: Codable {
        var apiAddress: String
        var deviceID: String
        var ports: MediaPorts
    }

    func mediaPorts(for credential: DeviceCredential) -> MediaPorts {
        guard let data = try? secrets.data(for: Self.mediaPortsAccount),
              let saved = try? JSONDecoder().decode(SavedPorts.self, from: data),
              saved.apiAddress == credential.apiAddress, saved.deviceID == credential.deviceID else { return MediaPorts() }
        return saved.ports
    }

    func saveMediaPorts(_ ports: MediaPorts, for credential: DeviceCredential) throws {
        let saved = SavedPorts(apiAddress: credential.apiAddress, deviceID: credential.deviceID, ports: ports)
        try secrets.set(ports == MediaPorts() ? nil : JSONEncoder().encode(saved), for: Self.mediaPortsAccount)
    }
}
