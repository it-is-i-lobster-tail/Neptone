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
                let mapped: MediaKind
                switch kind {
                case .audiobook: mapped = .audiobooks
                case .podcast: mapped = .podcasts
                case .music: mapped = .music
                case ._unknown: continue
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
            maxOfflineDays: me.offlinePolicy.maxOfflineDays,
            deviceName: me.device.uri.split(separator: ":").last.map(String.init),
            renewalAvailable: me.certificate.renewalAvailable,
            transcodingProfiles: me.transcoding.map { transcoding in
                var ladders: [MediaKind: [AudioProfile]] = [:]
                if let music = transcoding.profiles.music { ladders[.music] = music.map { AudioProfile($0.rawValue) } }
                if let podcast = transcoding.profiles.podcast { ladders[.podcasts] = podcast.map { AudioProfile($0.rawValue) } }
                if let audiobook = transcoding.profiles.audiobook { ladders[.audiobooks] = audiobook.map { AudioProfile($0.rawValue) } }
                return ladders
            },
            lossyCodec: me.transcoding?.lossyCodec
        )
    }
}
