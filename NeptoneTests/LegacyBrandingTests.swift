import Foundation
import GRDB
import Testing
@testable import Neptone

/// Text that older versions saved with the old name shows as MediaVault, without rewriting
/// what is stored, while real server names stay exactly as received.
@MainActor
struct LegacyBrandingTests {
    @Test func mapsOnlyKnownAppMessages() {
        let known = [
            ("Not connected to NeptoneD.", "Not connected to MediaVault."),
            ("NeptoneD couldn't prepare this download.", "MediaVault couldn't prepare this download."),
            ("NeptoneD is still preparing this download.", "MediaVault is still preparing this download."),
            ("NeptoneD refused this download.", "MediaVault refused this download."),
            ("This iPhone isn’t signed in to a NeptoneD server.", "This iPhone isn’t signed into MediaVault."),
        ]
        for (old, current) in known {
            #expect(LegacyBranding.text(old) == current)
        }
        for other in ["The download didn't finish.", "Server says: NeptoneD maintenance", ""] {
            #expect(LegacyBranding.text(other) == other)
        }
        #expect(LegacyBranding.text(nil) == nil)
    }

    @Test func revokedFallbackName() {
        #expect(LegacyBranding.revokedServerName("NeptoneD") == "MediaVault")
        #expect(LegacyBranding.revokedServerName("Home NeptoneD") == "Home NeptoneD")
        #expect(LegacyBranding.revokedServerName("Brendon's Vault") == "Brendon's Vault")
    }

    @Test func oldRevokedMarkerShowsMediaVaultAndStaysStored() async throws {
        let database = try AppDatabase.inMemory()
        let repository = StoreAccountRepository(database: database, secrets: InMemorySecretStore())

        try database.setValue("revoked:NeptoneD", for: .account)
        let state = await repository.state()
        #expect(state == .revoked(serverName: "NeptoneD"))
        #expect(try database.value(for: .account) == "revoked:NeptoneD", "reading leaves storage alone")
        let account = try #require(AccountSettingsScreen.message(for: state))
        #expect(account.contains("MediaVault"))
        #expect(!account.contains("NeptoneD"))
        let sync = SyncHealth.revoked(server: "NeptoneD").message
        #expect(sync.contains("MediaVault"))
        #expect(!sync.contains("NeptoneD"))

        try database.setValue("revoked:Home Server", for: .account)
        let home = await repository.state()
        #expect(home == .revoked(serverName: "Home Server"))
        #expect(AccountSettingsScreen.message(for: home)?.contains("removed from Home Server.") == true)
        #expect(SyncHealth.revoked(server: "Home Server").message.hasPrefix("Home Server removed"))
    }

    @Test func realServerNamedNeptoneDKeepsItsName() throws {
        let fixture = EnrollmentPayloadTests()
        let payload = try EnrollmentPayload.parse(fixture.with("n", "NeptoneD"), now: fixture.now)
        #expect(payload.serverName == "NeptoneD")

        let account = ServerAccount(serverName: "NeptoneD", apiAddress: payload.apiAddress, deviceID: "dev_1", grants: [])
        #expect(AccountSettingsScreen.message(for: .needsReenrollment(account))?.contains("NeptoneD") == true)
        #expect(AccountSettingsScreen.message(for: .disabled(account))?.contains("NeptoneD") == true)
        #expect(SyncHealth.needsReenrollment(server: "NeptoneD").message.contains("NeptoneD"))
        #expect(SyncHealth.disabled(server: "NeptoneD").message.contains("NeptoneD"))
        #expect(SettingsCopy.signedInto("NeptoneD") == "Signed into NeptoneD")
    }

    @Test func savedDownloadFailureIsTranslatedOnlyForDisplay() throws {
        let database = try AppDatabase.inMemory()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = DownloadRecord(ref: MediaRef(.music, "song"), title: "Song", profile: .original, state: .failed,
                                 audioVersion: "v1", receivedBytes: 0, fileName: "song", attempts: 1,
                                 failureReason: "Not connected to NeptoneD.", createdAt: now, updatedAt: now)
        let other = DownloadRecord(ref: MediaRef(.music, "other"), title: "Other", profile: .original, state: .failed,
                                   audioVersion: "v1", receivedBytes: 0, fileName: "other", attempts: 1,
                                   failureReason: "The server sent an incomplete file.", createdAt: now, updatedAt: now)
        try database.writer.write { db in
            try DownloadRow(old).insert(db)
            try DownloadRow(other).insert(db)
        }
        let saved = try database.writer.read { db in
            try DownloadRow.fetchOne(db, key: ["kind": MediaKind.music.rawValue, "itemID": "song"])?.record
        }
        let savedOther = try database.writer.read { db in
            try DownloadRow.fetchOne(db, key: ["kind": MediaKind.music.rawValue, "itemID": "other"])?.record
        }
        #expect(saved?.failureReason == "Not connected to NeptoneD.", "stored text is unchanged")
        #expect(saved?.displayFailureReason == "Not connected to MediaVault.")
        #expect(savedOther?.displayFailureReason == "The server sent an incomplete file.")
    }
}
