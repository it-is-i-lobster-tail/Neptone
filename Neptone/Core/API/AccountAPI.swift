import Foundation

/// `GET /v1/me`: grants, features, certificate dates and the offline policy.
struct AccountAPI: Sendable {
    let api: NeptoneAPI

    init(http: any AuthenticatedHTTP) {
        api = NeptoneAPI(http: http)
    }

    struct Me: Hashable, Sendable {
        var account: ServerAccount
        var serverTime: Date?
    }

    func me() async throws -> Me {
        let (output, capture) = try await api.call { client in try await client.getMe() }
        guard case .ok(let ok) = output else { throw NeptoneAPI.failure(capture) }
        return Me(account: Self.account(try ok.body.json), serverTime: capture.serverDate)
    }

    /// The `ServerAccount` fields `/me` knows; name and address come from enrollment.
    static func account(_ me: Schemas.Me) -> ServerAccount {
        var grants: [Grant] = []
        for grant in me.grants {
            for kind in grant.mediaKinds {
                let mapped: MediaKind = switch kind {
                case .audiobook: .audiobooks
                case .podcast: .podcasts
                case .music: .music
                }
                grants.append(Grant(libraryID: grant.libraryId, kind: mapped))
            }
        }
        return ServerAccount(
            serverName: "", apiAddress: "", deviceID: me.device.id, grants: grants,
            displayName: me.account.displayName.isEmpty ? nil : me.account.displayName,
            features: Set(me.features),
            certificateNotAfter: Date(timeIntervalSince1970: TimeInterval(me.certificate.notAfter)),
            certificateRenewAfter: Date(timeIntervalSince1970: TimeInterval(me.certificate.renewAfter)),
            maxOfflineDays: me.offlinePolicy.maxOfflineDays
        )
    }
}
