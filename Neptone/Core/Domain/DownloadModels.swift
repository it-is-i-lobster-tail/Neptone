import Foundation

/// An encoding the server can deliver. `original` is the published file; the others are
/// server-side transcodes requested by name.
enum AudioProfile: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
    case original
    case high
    case standard
    case low

    var id: Self { self }

    var title: String {
        switch self {
        case .original: "Original"
        case .high: "High"
        case .standard: "Standard"
        case .low: "Data Saver"
        }
    }

    var detail: String {
        switch self {
        case .original: "As published on the server"
        case .high: "About 256 kbps"
        case .standard: "About 128 kbps"
        case .low: "About 64 kbps"
        }
    }
}

enum DownloadState: String, Hashable, Sendable, Codable {
    case queued
    case downloading
    case paused
    case verifying
    case completed
    case failed
    /// Blocked by the Wi-Fi-only setting while on a cellular or expensive network.
    case waitingForWiFi
    /// Blocked by the storage cap or low free space.
    case waitingForStorage

    var isActive: Bool { self == .queued || self == .downloading || self == .verifying }
}

struct DownloadRequest: Hashable, Sendable {
    var ref: MediaRef
    var title: String
    var audioVersion: AudioVersion
    /// SHA-256 of the plaintext as published by the server, if known up front.
    var expectedDigest: String?
}

struct DownloadRecord: Identifiable, Hashable, Sendable, Codable {
    var ref: MediaRef
    var title: String
    var profile: AudioProfile
    var state: DownloadState
    var audioVersion: AudioVersion
    var expectedDigest: String?
    var totalBytes: Int64?
    /// Plaintext bytes durably written to the encrypted file.
    var receivedBytes: Int64
    var contentType: String?
    var fileName: String
    var attempts: Int
    var failureReason: String?
    var createdAt: Date
    var updatedAt: Date

    var id: MediaRef { ref }

    var fractionCompleted: Double {
        guard let totalBytes, totalBytes > 0 else { return 0 }
        return min(1, Double(receivedBytes) / Double(totalBytes))
    }
}

struct DownloadSettings: Hashable, Sendable, Codable {
    var wifiOnly = true
    /// nil means no cap beyond the device's free space.
    var storageCapBytes: Int64? = 10 * 1_024 * 1_024 * 1_024
    var musicProfile: AudioProfile = .high
    var podcastProfile: AudioProfile = .standard
    var audiobookProfile: AudioProfile = .standard
    /// Used instead of the per-kind profile when downloading over cellular.
    var cellularProfile: AudioProfile = .low

    func profile(for kind: MediaKind, onCellular: Bool) -> AudioProfile {
        if onCellular { return cellularProfile }
        return switch kind {
        case .music: musicProfile
        case .podcasts: podcastProfile
        case .audiobooks: audiobookProfile
        }
    }

    static let storageCapChoices: [Int64?] = [
        1 * 1_024 * 1_024 * 1_024,
        5 * 1_024 * 1_024 * 1_024,
        10 * 1_024 * 1_024 * 1_024,
        25 * 1_024 * 1_024 * 1_024,
        nil
    ]
}

/// Whether downloaded media may be played right now under the 30-day offline rule.
enum OfflineAvailability: Hashable, Sendable {
    case available(daysRemaining: Int)
    /// More than 30 days since the last successful server check.
    case lockedUntilReconnect
}
