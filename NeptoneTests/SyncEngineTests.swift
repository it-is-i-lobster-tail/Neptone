import Foundation
import GRDB
import Testing
@testable import Neptone

@Suite("Outbox")
struct OutboxTests {
    let book = MediaRef(.audiobooks, "bk_1")

    @Test func unsentProgressCoalescesKeepingKeyAndBaseRevision() async throws {
        let database = try AppDatabase.inMemory()
        try database.saveCatalog([.progress(PlaybackProgress(ref: book, position: 10, isFinished: false, updatedAt: Date(), serverRevision: Rev.n(8)))])
        let listening = StoreListeningStateRepository(database: database)
        try await listening.saveProgress(book, position: 20, isFinished: false, sync: true)
        let first = try #require(try database.outboxEntries().first)
        try await listening.saveProgress(book, position: 30, isFinished: false, sync: true)

        let entries = try database.outboxEntries()
        #expect(entries.count == 1)
        #expect(entries[0].id == first.id)
        #expect(entries[0].mutation == .setProgress(ref: book, position: 30, isFinished: false, baseRevision: Rev.n(8)))
    }

    @Test func attemptedEntryIsNeverRewritten() async throws {
        let database = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        let listening = StoreListeningStateRepository(database: database)
        try await listening.saveProgress(book, position: 20, isFinished: false, sync: true)
        await remote.failNextSends([.transientBeforeApply])
        let report = await SyncEngine(database: database, remote: remote).push()
        #expect(report.stoppedOnTransientError != nil)

        try await listening.saveProgress(book, position: 40, isFinished: false, sync: true)
        let entries = try database.outboxEntries()
        #expect(entries.count == 2)
        #expect(entries[0].attempts == 1)
        #expect(entries[0].mutation == .setProgress(ref: book, position: 20, isFinished: false, baseRevision: nil))
        #expect(entries[1].id != entries[0].id)
    }

    @Test func otherKindsDoNotCoalesceWithProgress() async throws {
        let database = try AppDatabase.inMemory()
        let listening = StoreListeningStateRepository(database: database)
        try await listening.saveProgress(book, position: 1, isFinished: false, sync: true)
        try await listening.saveProgress(MediaRef(.podcasts, "ep_1"), position: 2, isFinished: false, sync: true)
        try await listening.setFavorite(book, true)
        try await listening.setFavorite(book, false)
        let mutations = try database.outboxEntries().map(\.mutation)
        #expect(mutations == [
            .setProgress(ref: book, position: 1, isFinished: false, baseRevision: nil),
            .setProgress(ref: MediaRef(.podcasts, "ep_1"), position: 2, isFinished: false, baseRevision: nil),
            .setFavorite(ref: book, isFavorite: false)
        ])
    }

    @Test func unsyncedProgressIsNotQueued() async throws {
        let database = try AppDatabase.inMemory()
        try await StoreListeningStateRepository(database: database).saveProgress(MediaRef(.music, "tr_1"), position: 5, isFinished: false, sync: false)
        #expect(try database.outboxEntries().isEmpty)
    }
}

@Suite("Sync engine: push")
struct SyncPushTests {
    let book = MediaRef(.audiobooks, "bk_1")

    @Test func drainsInOrderWithIdempotencyKeys() async throws {
        let database = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        await remote.publish([.playlist(Playlist(id: "pl_1", title: "Mix", trackIDs: [], revision: Rev.n(1)))])
        try database.saveCatalog([.playlist(Playlist(id: "pl_1", title: "Mix", trackIDs: [], revision: Rev.n(1)))])
        let listening = StoreListeningStateRepository(database: database)
        try await listening.saveProgress(book, position: 60, isFinished: false, sync: true)
        try await StoreMusicRepository(database: database).addTrack("tr_1", toPlaylist: "pl_1")
        let keys = try database.outboxEntries().map(\.id)

        let report = await SyncEngine(database: database, remote: remote).push()

        #expect(report.sent == 2)
        #expect(await remote.sentKeys == keys)
        #expect(try database.outboxEntries().isEmpty)
        #expect(try await listening.allProgress()[book]?.serverRevision == Rev.n(1))
    }

    @Test func lostResponseReplaysSameKeyAndAppliesOnce() async throws {
        let database = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        let listening = StoreListeningStateRepository(database: database)
        try await listening.saveProgress(book, position: 90, isFinished: false, sync: true)
        let key = try #require(try database.outboxEntries().first?.id)
        let engine = SyncEngine(database: database, remote: remote)

        await remote.failNextSends([.lostResponse])
        let first = await engine.push()
        #expect(first.sent == 0)
        #expect(first.stoppedOnTransientError != nil)
        #expect(try database.outboxEntries().first?.attempts == 1)

        let second = await engine.push()
        #expect(second.sent == 1)
        #expect(await remote.sentKeys == [key, key])
        #expect(await remote.appliedMutations.count == 1)
        #expect(await remote.serverProgress[book]?.revision == Rev.n(1))
        #expect(try await listening.allProgress()[book]?.serverRevision == Rev.n(1))
    }

    @Test func successRebasesLaterWritesForTheSameItem() async throws {
        let database = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        let listening = StoreListeningStateRepository(database: database)
        let engine = SyncEngine(database: database, remote: remote)
        try await listening.saveProgress(book, position: 100, isFinished: false, sync: true)
        await remote.failNextSends([.transientBeforeApply])
        _ = await engine.push()
        try await listening.saveProgress(book, position: 200, isFinished: false, sync: true)

        let report = await engine.push()

        #expect(report.sent == 2)
        #expect(report.conflicts == 0)
        #expect(await remote.serverProgress[book] == ServerProgress(position: 200, isFinished: false, revision: Rev.n(2)))
        #expect(try await listening.allProgress()[book]?.serverRevision == Rev.n(2))
    }

    @Test func staleProgressSurfacesBothPositionsAndIsNotRetried() async throws {
        let database = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        let engine = SyncEngine(database: database, remote: remote)
        let listening = StoreListeningStateRepository(database: database)
        await remote.otherDeviceSetsProgress(book, position: 2_520)
        _ = try await engine.pull()
        await remote.otherDeviceSetsProgress(book, position: 2_100)
        try await listening.saveProgress(book, position: 2_880, isFinished: false, sync: true)

        let report = await engine.push()

        #expect(report.conflicts == 1)
        let conflict = try #require(try await listening.progressConflicts().first)
        #expect(conflict.localPosition == 2_880)
        #expect(conflict.serverPosition == 2_100)
        #expect(conflict.serverRevision == Rev.n(2))
        let attempts = await remote.sentKeys.count
        let again = await engine.push()
        #expect(again.sent == 0)
        #expect(await remote.sentKeys.count == attempts, "a conflicted write must never be resent")
        #expect(await remote.serverProgress[book]?.position == 2_100)
    }

    /// The plan's acceptance example: both phones read revision 8 at 42 minutes. A rewinds to
    /// 35 minutes (revision 9). B reconnects at 48 minutes with revision 8, sees both, keeps 48,
    /// which creates revision 10 exactly once even after a retry.
    @Test func acceptanceExampleKeepsTheRewindUntilTheListenerChooses() async throws {
        let database = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        await remote.publish([.progress(PlaybackProgress(ref: book, position: 42 * 60, isFinished: false, updatedAt: Date(), serverRevision: Rev.n(8)))])
        let engine = SyncEngine(database: database, remote: remote)
        let phoneB = StoreListeningStateRepository(database: database)
        _ = try await engine.pull()
        #expect(try await phoneB.allProgress()[book]?.serverRevision == Rev.n(8))

        await remote.otherDeviceSetsProgress(book, position: 35 * 60)
        try await phoneB.saveProgress(book, position: 48 * 60, isFinished: false, sync: true)
        _ = await engine.push()
        #expect(await remote.serverProgress[book] == ServerProgress(position: 35 * 60, isFinished: false, revision: Rev.n(9)))

        let conflict = try #require(try await phoneB.progressConflicts().first)
        #expect(conflict.serverPosition == 35 * 60)
        #expect(conflict.localPosition == 48 * 60)
        try await phoneB.resolveConflict(conflict, keeping: .local)
        let replacement = try #require(try database.outboxEntries().first)
        #expect(replacement.id != conflict.outboxID)

        await remote.failNextSends([.lostResponse])
        _ = await engine.push()
        _ = await engine.push()

        #expect(await remote.serverProgress[book] == ServerProgress(position: 48 * 60, isFinished: false, revision: Rev.n(10)))
        #expect(await remote.appliedMutations.count == 1)
        #expect(try await phoneB.progressConflicts().isEmpty)
        #expect(try database.outboxEntries().isEmpty)
    }

    @Test func choosingServerPositionAdoptsItLocally() async throws {
        let database = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        let engine = SyncEngine(database: database, remote: remote)
        let listening = StoreListeningStateRepository(database: database)
        await remote.otherDeviceSetsProgress(book, position: 100)
        _ = try await engine.pull()
        await remote.otherDeviceSetsProgress(book, position: 50)
        try await listening.saveProgress(book, position: 300, isFinished: false, sync: true)
        _ = await engine.push()

        let conflict = try #require(try await listening.progressConflicts().first)
        try await listening.resolveConflict(conflict, keeping: .server)

        let progress = try #require(try await listening.allProgress()[book])
        #expect(progress.position == 50)
        #expect(progress.serverRevision == Rev.n(2))
        #expect(try database.outboxEntries().isEmpty)
    }

    @Test func newerLocalPositionsFoldIntoAnOpenConflict() async throws {
        let database = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        let engine = SyncEngine(database: database, remote: remote)
        let listening = StoreListeningStateRepository(database: database)
        await remote.otherDeviceSetsProgress(book, position: 10)
        _ = try await engine.pull()
        await remote.otherDeviceSetsProgress(book, position: 20)
        try await listening.saveProgress(book, position: 30, isFinished: false, sync: true)
        _ = await engine.push()
        try await listening.saveProgress(book, position: 45, isFinished: false, sync: true)

        let entries = try database.outboxEntries()
        #expect(entries.count == 1)
        #expect(try await listening.progressConflicts().first?.localPosition == 45)
    }

    @Test func permanentRejectionIsParkedAndOthersContinue() async throws {
        let database = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        try database.saveCatalog([.playlist(Playlist(id: "pl_gone", title: "Gone", trackIDs: [], revision: Rev.n(1)))])
        try await StoreMusicRepository(database: database).addTrack("tr_1", toPlaylist: "pl_gone")
        try await StoreListeningStateRepository(database: database).saveProgress(book, position: 5, isFinished: false, sync: true)

        let report = await SyncEngine(database: database, remote: remote).push()

        #expect(report.failed == 1)
        #expect(report.sent == 1)
        #expect(try database.outboxEntries().map(\.state) == [.failed])
    }

    @Test func revocationStopsAndNotifies() async throws {
        let database = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        await remote.setRevoked(true)
        let revoked = Recorder<Bool>()
        try await StoreListeningStateRepository(database: database).saveProgress(book, position: 5, isFinished: false, sync: true)
        let engine = SyncEngine(database: database, remote: remote, onRevoked: { await revoked.append(true) })

        _ = await engine.push()
        await #expect(throws: RemoteAPIError.deviceRevoked) { try await engine.pull() }
        #expect(await revoked.values.count == 2)
    }
}

@Suite("Sync engine: pull")
struct SyncPullTests {
    @Test func appliesPagesAndPersistsCursor() async throws {
        let database = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        await remote.publish((1...5).map { .track(Fixtures.track("tr_\($0)", number: $0)) })
        let contact = Recorder<Bool>()
        let engine = SyncEngine(database: database, remote: remote, pageSize: 2, onServerContact: { _ in await contact.append(true) })

        let report = try await engine.pull()

        #expect(report.pages == 3)
        #expect(report.upserts == 5)
        #expect(try await StoreMusicRepository(database: database).tracks().count == 5)
        #expect(try database.value(for: .syncCursor) == "seq:5")
        #expect(await contact.values.count == 1)

        let again = try await engine.pull()
        #expect(again.upserts == 0)
        #expect(again.pages == 1)
    }

    @Test func incrementalChangesUpsertAndDelete() async throws {
        let database = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        await remote.publish([.track(Fixtures.track("tr_1")), .track(Fixtures.track("tr_2")), .book(Fixtures.book("bk_1"))])
        let deleted = Recorder<MediaRef>()
        let engine = SyncEngine(database: database, remote: remote, onItemsDeleted: { await deleted.append(contentsOf: $0) })
        _ = try await engine.pull()

        await remote.publish([.track(Fixtures.track("tr_1", title: "Renamed"))])
        await remote.delete([EntityKey(type: .track, id: "tr_2"), EntityKey(type: .book, id: "bk_1")])
        let report = try await engine.pull()

        #expect(report.deletions == 2)
        let tracks = try await StoreMusicRepository(database: database).tracks()
        #expect(tracks.map(\.title) == ["Renamed"])
        #expect(try await StoreAudiobookRepository(database: database).books().isEmpty)
        #expect(Set(await deleted.values) == [MediaRef(.music, "tr_2"), MediaRef(.audiobooks, "bk_1")])
    }

    @Test func expiredCursorTriggersFullResync() async throws {
        let database = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        await remote.publish([.track(Fixtures.track("tr_1")), .track(Fixtures.track("tr_2")), .episode(Fixtures.episode("ep_1"))])
        let deleted = Recorder<MediaRef>()
        let engine = SyncEngine(database: database, remote: remote, pageSize: 2, onItemsDeleted: { await deleted.append(contentsOf: $0) })
        _ = try await engine.pull()

        await remote.delete([EntityKey(type: .track, id: "tr_2")])
        await remote.publish([.track(Fixtures.track("tr_3"))])
        await remote.compactHistory()

        let report = try await engine.pull()

        #expect(report.didFullResync)
        #expect(try await StoreMusicRepository(database: database).tracks().map(\.id).sorted() == ["tr_1", "tr_3"])
        #expect(try await StorePodcastRepository(database: database).episodes().count == 1)
        #expect(await deleted.values == [MediaRef(.music, "tr_2")])
        let cursors = await remote.fetchCursors
        #expect(cursors.contains { $0 == nil })

        let after = try await engine.pull()
        #expect(!after.didFullResync)
    }

    @Test func serverProgressAppliesUnlessALocalWriteIsPending() async throws {
        let database = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        let listening = StoreListeningStateRepository(database: database)
        let a = MediaRef(.audiobooks, "bk_a")
        let b = MediaRef(.audiobooks, "bk_b")
        try await listening.saveProgress(b, position: 999, isFinished: false, sync: true)
        await remote.otherDeviceSetsProgress(a, position: 111)
        await remote.otherDeviceSetsProgress(b, position: 222)

        _ = try await SyncEngine(database: database, remote: remote).pull()

        let progress = try await listening.allProgress()
        #expect(progress[a]?.position == 111)
        #expect(progress[a]?.serverRevision == Rev.n(1))
        #expect(progress[b]?.position == 999, "the unsent local write wins until push decides")
    }
}

@Suite("Sync engine: server contact")
struct SyncContactTests {
    let book = MediaRef(.audiobooks, "bk_1")

    func engine(_ database: AppDatabase, _ remote: FakeRemoteAPI, _ contacts: Recorder<Date>) -> SyncEngine {
        SyncEngine(database: database, remote: remote, onServerContact: { await contacts.append($0) })
    }

    @Test func emptyOutboxIsNotContact() async throws {
        let database = try AppDatabase.inMemory()
        let contacts = Recorder<Date>()
        let report = await engine(database, FakeRemoteAPI(), contacts).push()
        #expect(report.sent == 0)
        #expect(await contacts.values.isEmpty, "no request was made, so nothing proves the server was reached")
    }

    @Test func failedPushIsNotContact() async throws {
        let database = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        try await StoreListeningStateRepository(database: database).saveProgress(book, position: 20, isFinished: false, sync: true)
        await remote.failNextSends([.transientBeforeApply])
        let contacts = Recorder<Date>()
        _ = await engine(database, remote, contacts).push()
        #expect(await contacts.values.isEmpty)
    }

    @Test func successfulPushReportsTheServersTime() async throws {
        let database = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        let serverTime = Date(timeIntervalSince1970: 1_900_000_000)
        await remote.setServerClock(serverTime)
        try await StoreListeningStateRepository(database: database).saveProgress(book, position: 20, isFinished: false, sync: true)
        let contacts = Recorder<Date>()
        _ = await engine(database, remote, contacts).push()
        #expect(await contacts.values == [serverTime])
    }

    @Test func pullReportsServerTimeAndFailedPullDoesNot() async throws {
        let database = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        await remote.publish([.track(Fixtures.track("tr_1"))])
        let contacts = Recorder<Date>()
        let sync = engine(database, remote, contacts)
        _ = try await sync.pull()
        #expect(await contacts.values == [Date(timeIntervalSince1970: 1_800_000_000)])

        await remote.setRevoked(true)
        _ = try? await sync.pull()
        #expect(await contacts.values.count == 1)
    }

    @Test func responseWithoutServerTimeIsNotContact() async throws {
        let database = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        await remote.setServerClock(nil)
        let contacts = Recorder<Date>()
        _ = try await engine(database, remote, contacts).sync()
        #expect(await contacts.values.isEmpty)
    }
}

/// Changes sent while an account-state pull is on its way.
@Suite("Pull and push overlap")
struct PullPushOverlapTests {
    /// Holds `fetchAccountState` until opened, then answers the snapshot taken before.
    actor GatedRemote: RemoteAPI {
        let inner = FakeRemoteAPI()
        var snapshot = AccountSnapshot()
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false
        private(set) var isWaiting = false

        func set(_ snapshot: AccountSnapshot) { self.snapshot = snapshot }
        func open() {
            isOpen = true
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }

        func fetchChanges(since cursor: String?, limit: Int) async throws -> ChangePage {
            try await inner.fetchChanges(since: cursor, limit: limit)
        }

        func send(_ mutation: OutboxMutation, idempotencyKey: UUID) async throws -> MutationReceipt {
            try await inner.send(mutation, idempotencyKey: idempotencyKey)
        }

        func fetchAccountState() async throws -> AccountSnapshot {
            let taken = snapshot
            if !isOpen {
                isWaiting = true
                await withCheckedContinuation { waiters.append($0) }
            }
            return taken
        }
    }

    @Test func aFavouriteSentDuringAPullDoesNotFlickerOff() async throws {
        let database = try AppDatabase.inMemory()
        let remote = GatedRemote()
        let song = MediaRef(.music, "tr_1")
        await remote.set(AccountSnapshot(favorites: []))
        let engine = SyncEngine(database: database, remote: remote)

        let pull = Task { try await engine.pull() }
        for _ in 0..<200 where !(await remote.isWaiting) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await remote.isWaiting)

        // Favourited and sent while the (older) snapshot is on its way.
        try await database.writer.write { db in
            try FavoriteRecord(kind: song.kind, itemID: song.id, createdAt: Date()).insert(db)
            try OutboxEntry.enqueue(.setFavorite(ref: song, isFavorite: true), in: db)
        }
        #expect(await engine.push().sent == 1)
        #expect(try database.outboxEntries().isEmpty)

        await remote.open()
        _ = try await pull.value
        let kept = try await database.writer.read { db in try FavoriteRecord.fetchCount(db) }
        #expect(kept == 1, "the favourite stays while the snapshot predates it")

        // The next pull's snapshot is authoritative again.
        await remote.set(AccountSnapshot(favorites: [song]))
        _ = try await engine.pull()
        await remote.set(AccountSnapshot(favorites: []))
        _ = try await engine.pull()
        #expect(try await database.writer.read { db in try FavoriteRecord.fetchCount(db) } == 0, "removed elsewhere later: it goes")
    }
}
