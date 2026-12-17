import Foundation

/// The backend used to be called NeptoneD. Older versions saved some app-written text
/// with that name. Translate only those known app messages when showing them.
/// Never rewrite stored text, and never map a real server's name.
enum LegacyBranding {
    static func text(_ message: String?) -> String? {
        switch message {
        case "Not connected to NeptoneD.": "Not connected to MediaVault."
        case "NeptoneD couldn't prepare this download.": ServerDownloadError.failed(nil).reason
        case "NeptoneD is still preparing this download.": ServerDownloadError.notReady.reason
        case "NeptoneD refused this download.": ServerDownloadError.rejected(0).reason
        case "This iPhone isn’t signed in to a NeptoneD server.": TransportError.notEnrolled.errorDescription
        default: message
        }
    }

    /// Only a revoked marker can hold the old app fallback instead of a real server name.
    static func revokedServerName(_ name: String) -> String {
        name == "NeptoneD" ? "MediaVault" : name
    }
}

extension DownloadRecord {
    var displayFailureReason: String? { LegacyBranding.text(failureReason) }
}
