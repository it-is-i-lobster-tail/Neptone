import Foundation

/// `GET /v1/me`, the parts the transport and sign-in use.
struct MeResponse: Decodable, Hashable, Sendable {
    struct Account: Decodable, Hashable, Sendable {
        var id: String
        var display_name: String?
        var role: String
    }

    struct Device: Decodable, Hashable, Sendable {
        var id: String
        var uri: String
    }

    struct LibraryGrant: Decodable, Hashable, Sendable {
        var library_id: String
        var media_kinds: [String]
    }

    struct Certificate: Decodable, Hashable, Sendable {
        var not_after: Int64
        var renew_after: Int64
        var renewal_available: Bool
    }

    var account: Account
    var device: Device
    var grants: [LibraryGrant]
    var certificate: Certificate?
    var features: [String]?

    var appGrants: [Grant] {
        grants.flatMap { grant in
            grant.media_kinds.compactMap { kind -> Grant? in
                switch kind {
                case "audiobook": Grant(libraryID: grant.library_id, kind: .audiobooks)
                case "podcast": Grant(libraryID: grant.library_id, kind: .podcasts)
                case "music": Grant(libraryID: grant.library_id, kind: .music)
                default: nil
                }
            }
        }
    }
}

/// `POST /v1/me/certificate` response.
struct RenewalResponse: Decodable, Hashable, Sendable {
    var device_id: String
    var device_uri: String
    var certificate_chain_pem: String
    var server_ca_pem: String
    var not_after: Int64
    var audit_id: String?
}
