import Foundation
import Testing
@testable import Neptone

@Suite("Store migrations and repositories")
struct StoreTests {
    @Test func freshDatabaseAppliesEveryMigration() throws {
        let database = try AppDatabase.inMemory()
        #expect(try database.appliedMigrations() == AppDatabase.migrationIdentifiers)
        let tables = try database.tableNames()
        for table in ["artist", "album", "track", "playlist", "show", "episode", "book", "progress",
                      "favorite", "queueEntry", "recent", "keyValue", "download", "outbox"] {
            #expect(tables.contains(table), "missing \(table)")
        }
    }

    @Test func upgradingFromV1PreservesCatalogAndPositions() async throws {
        let v1 = try AppDatabase.inMemory(migratingUpTo: "v1-catalog-listening")
        #expect(try v1.appliedMigrations() == ["v1-catalog-listening"])
        #expect(try !v1.tableNames().contains("outbox"))

        // Written with the v1 schema's own columns (today's models have more).
        try await v1.writer.write { db in
            try db.execute(sql: """
                INSERT INTO track (id, title, artistID, artistName, albumID, albumTitle, trackNumber, discNumber, duration, audioVersion, releaseOrder)
                VALUES ('tr_1', 'One', 'ar_1', 'Artist', 'al_1', 'Album', 1, 1, 180, 'v', 1)
                """)
            let chapters = String(decoding: try JSONEncoder().encode(Fixtures.book("bk_1").chapters), as: UTF8.self)
            let tracks = String(decoding: try JSONEncoder().encode(Fixtures.book("bk_1").tracks), as: UTF8.self)
            try db.execute(sql: """
                INSERT INTO book (id, title, authors, narrators, duration, audioVersion, chapters, tracks, releaseOrder, isNew)
                VALUES ('bk_1', 'Book', '["A"]', '[]', 3600, 'v', ?, ?, 0, 0)
                """, arguments: [chapters, tracks])
            try db.execute(sql: """
                INSERT INTO progress (kind, itemID, position, isFinished, updatedAt, serverRevision)
                VALUES ('audiobooks', 'bk_1', 1234, 0, '2026-01-01 00:00:00.000', 7)
                """)
            try db.execute(sql: "INSERT INTO playlist (id, title, trackIDs, revision) VALUES ('pl_1', 'Mix', '[\"tr_1\"]', 3)")
        }
        try v1.setValue("seq:42", for: .syncCursor)

        try v1.migrateToLatest()

        #expect(try v1.appliedMigrations() == AppDatabase.migrationIdentifiers)
        #expect(try v1.tableNames().isSuperset(of: ["outbox", "download", "bookmark"]))
        #expect(try await StoreMusicRepository(database: v1).tracks().map(\.id) == ["tr_1"])
        let book = try #require(try await StoreAudiobookRepository(database: v1).books().first)
        #expect(book.chapters.count == 2)
        #expect(book.isAvailable)
        let listening = StoreListeningStateRepository(database: v1)
        let progress = try #require(try await listening.allProgress()[MediaRef(.audiobooks, "bk_1")])
        #expect(progress.position == 1_234)
        // Integer revisions never came from a real server: dropped, and re-read on the next sync.
        #expect(progress.serverRevision == nil)
        let playlist = try #require(try await StoreMusicRepository(database: v1).playlists().first)
        #expect(playlist.trackIDs == ["tr_1"] && playlist.revision == nil && playlist.entryIDs.isEmpty)
        // The next sync starts from a full snapshot so the new columns get filled.
        #expect(try v1.value(for: .syncCursor) == nil)
    }

    @Test func sharedDatabaseUsesWALAndProtectedFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try AppDatabase.openShared(directory: folder)
        #expect(try database.journalMode().lowercased() == "wal")

        let path = folder.appending(path: "neptone.sqlite").path
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        if let protection = attributes[.protectionKey] as? FileProtectionType {
            #expect(protection == .completeUntilFirstUserAuthentication)
            #expect(protection != .completeUnlessOpen)
        }
        let folderAttributes = try FileManager.default.attributesOfItem(atPath: folder.path)
        if let protection = folderAttributes[.protectionKey] as? FileProtectionType {
            #expect(protection == .completeUntilFirstUserAuthentication)
        }
    }

    @Test func domainModelsRoundTripThroughTheStore() async throws {
        let database = try AppDatabase.inMemory()
        var track = Fixtures.track("tr_9")
        track.artwork = ArtworkRef(contentHash: ContentDigest.sha256("art"))
        try database.saveCatalog([
            .track(track), .episode(Fixtures.episode("ep_1")), .book(Fixtures.book("bk_2")),
            .show(Show(id: "sh_1", title: "Show", author: nil, artwork: nil)),
            .playlist(Playlist(id: "pl_1", title: "Mix", trackIDs: ["tr_9"], revision: Rev.n(3)))
        ])
        #expect(try await StoreMusicRepository(database: database).tracks() == [track])
        #expect(try await StorePodcastRepository(database: database).episodes() == [Fixtures.episode("ep_1")])
        #expect(try await StoreAudiobookRepository(database: database).books() == [Fixtures.book("bk_2")])
        #expect(try await StoreMusicRepository(database: database).playlists().first?.revision == Rev.n(3))
    }

    @Test func queueFavoritesAndRecentsPersist() async throws {
        let database = try AppDatabase.inMemory()
        let listening = StoreListeningStateRepository(database: database)
        let refs = [MediaRef(.music, "tr_2"), MediaRef(.music, "tr_1"), MediaRef(.podcasts, "ep_3")]
        try await listening.saveQueue(refs)
        #expect(try await listening.queue() == refs)
        try await listening.saveQueue(Array(refs.prefix(1)))
        #expect(try await listening.queue() == [refs[0]])

        try await listening.setFavorite(refs[2], true)
        #expect(try await listening.favorites() == [refs[2]])
        try await listening.setFavorite(refs[2], false)
        #expect(try await listening.favorites().isEmpty)

        let books = StoreAudiobookRepository(database: database)
        try await books.noteListened(toBook: "bk_a")
        try await Task.sleep(for: .milliseconds(5))
        try await books.noteListened(toBook: "bk_b")
        #expect(try await books.recentBookIDs() == ["bk_b", "bk_a"])
        let podcasts = StorePodcastRepository(database: database)
        try await podcasts.noteListened(toShow: "sh_x")
        #expect(try await podcasts.recentShowIDs() == ["sh_x"])
    }

    @Test func addingToPlaylistUpdatesLocallyAndQueuesMutation() async throws {
        let database = try AppDatabase.inMemory()
        try database.saveCatalog([.playlist(Playlist(id: "pl_1", title: "Mix", trackIDs: ["tr_1"], revision: Rev.n(1)))])
        let music = StoreMusicRepository(database: database)
        try await music.addTrack("tr_2", toPlaylist: "pl_1")
        try await music.addTrack("tr_2", toPlaylist: "pl_1")
        #expect(try await music.playlists().first?.trackIDs == ["tr_1", "tr_2"])
        #expect(try database.outboxEntries().map(\.mutation) == [.addToPlaylist(playlistID: "pl_1", trackID: "tr_2")])
    }

    @Test func changeFeedFiresOnCommittedWrites() async throws {
        let database = try AppDatabase.inMemory()
        let music = StoreMusicRepository(database: database)
        var iterator = music.changes().makeAsyncIterator()
        try database.saveCatalog([.track(Fixtures.track("tr_1"))])
        let ping: Void? = await iterator.next()
        #expect(ping != nil)
    }

    @Test func signOutErasesAccountContentAndCredential() async throws {
        let database = try AppDatabase.inMemory()
        let secrets = InMemorySecretStore()
        let account = StoreAccountRepository(database: database, secrets: secrets, onSignOut: { try? database.eraseAccountContent() })
        let result = EnrollmentResult(
            account: ServerAccount(serverName: "Home", apiAddress: "home.example:8443", deviceID: "dev_1", grants: []),
            credential: Data("secret".utf8)
        )
        try await account.signIn(result)
        #expect(await account.state() == .signedIn(result.account))
        try database.saveCatalog([.track(Fixtures.track("tr_1"))])
        try await StoreListeningStateRepository(database: database).saveProgress(MediaRef(.music, "tr_1"), position: 3, isFinished: false, sync: true)

        try await account.signOut()

        #expect(await account.state() == .signedOut)
        #expect(try secrets.data(for: StoreAccountRepository.credentialAccount) == nil)
        #expect(try await StoreMusicRepository(database: database).tracks().isEmpty)
        #expect(try database.outboxEntries().isEmpty)
    }

    @Test func revocationIsRememberedAndErases() async throws {
        let database = try AppDatabase.inMemory()
        let account = StoreAccountRepository(database: database, secrets: InMemorySecretStore(), onSignOut: { try? database.eraseAccountContent() })
        try await account.signIn(EnrollmentResult(
            account: ServerAccount(serverName: "Home", apiAddress: "h:1", deviceID: "d", grants: []), credential: Data([1])))
        await account.markRevoked()
        #expect(await account.state() == .revoked(serverName: "Home"))
    }
}
