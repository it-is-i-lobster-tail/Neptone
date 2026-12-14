import Foundation
import GRDB
import Testing
@testable import Neptone

@Suite(.serialized)
struct SyncDurabilityTests {
    @Test @MainActor func checkpointAfterOneWriteFailure() async throws {
        let db = try AppDatabase.inMemory()
        let repo = StoreListeningStateRepository(database: db)
        let ref = MediaRef(.audiobooks, "book")
        let reporter = ProgressReporter(repository: repo, now: { Date(timeIntervalSince1970: 100) })
        try await db.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER qa_busy BEFORE INSERT ON progress BEGIN SELECT RAISE(ABORT,'test write failure'); END")
        }
        reporter.record(ref, position: 42, duration: 300, force: true)
        await reporter.flush()
        #expect(reporter.unsaved.contains(ref))
        try await db.writer.write { db in try db.execute(sql: "DROP TRIGGER qa_busy") }
        reporter.record(ref, position: 42, duration: 300, force: false)
        await reporter.flush()
        #expect(reporter.unsaved.contains(ref))
        reporter.record(ref, position: 42, duration: 300, force: true)
        await reporter.flush()
        let recovered = try await repo.allProgress()[ref]
        #expect(recovered?.position == 42)
        #expect(try db.outboxEntries().count == 1)
        #expect(reporter.unsaved.isEmpty)
        reporter.record(ref, position: 43, duration: 300, force: true)
        await reporter.flush()
        let control = try await repo.allProgress()[ref]
        #expect(control?.position == 43)
    }

    @Test @MainActor func retryKeepsTheLatestFailedPositionAcrossItems() async throws {
        let db = try AppDatabase.inMemory()
        let repo = StoreListeningStateRepository(database: db)
        let first = MediaRef(.audiobooks, "first")
        let second = MediaRef(.audiobooks, "second")
        let reporter = ProgressReporter(repository: repo)
        try await db.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER block_progress BEFORE INSERT ON progress BEGIN SELECT RAISE(ABORT,'test write failure'); END")
        }
        reporter.record(first, position: 1, duration: 50, force: true)
        reporter.record(first, position: 22, duration: 50, force: true)
        reporter.record(second, position: 9, duration: 50, force: true)
        await reporter.flush()
        #expect(reporter.unsaved == [first, second])
        try await db.writer.write { db in try db.execute(sql: "DROP TRIGGER block_progress") }
        reporter.record(second, position: 40, duration: 50, force: true)
        reporter.retryFailed()
        await reporter.flush()
        let progress = try await repo.allProgress()
        #expect(progress[first]?.position == 22)
        #expect(progress[second]?.position == 40)
        #expect(reporter.unsaved.isEmpty)
    }

    @Test @MainActor func retrySavesTheNewestThrottledPositionAfterAnOutboxFailure() async throws {
        let db = try AppDatabase.inMemory()
        let repo = StoreListeningStateRepository(database: db)
        let ref = MediaRef(.podcasts, "show")
        let reporter = ProgressReporter(repository: repo, now: { Date(timeIntervalSince1970: 100) })
        try await db.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER full_disk BEFORE INSERT ON outbox BEGIN SELECT RAISE(ABORT,'outbox full'); END")
        }
        reporter.record(ref, position: 14, duration: 20, force: true)
        reporter.record(ref, position: 19, duration: 20, force: false)
        await reporter.flush()
        #expect(try await repo.allProgress().isEmpty, "the position and outbox must roll back together")
        #expect(reporter.unsaved == [ref])
        try await db.writer.write { db in try db.execute(sql: "DROP TRIGGER full_disk") }
        reporter.retryFailed()
        await reporter.flush()
        #expect(try await repo.allProgress()[ref]?.position == 19)
        #expect(try db.outboxEntries().map(\.mutation) == [.setProgress(ref: ref, position: 19, isFinished: false, baseRevision: nil)])
        #expect(reporter.unsaved.isEmpty)
    }

    @Test @MainActor func clockRollbackAndCorrectedDurationDoNotSuppressCheckpoints() async throws {
        let db = try AppDatabase.inMemory()
        let repo = StoreListeningStateRepository(database: db)
        let ref = MediaRef(.audiobooks, "book")
        let clock = ManualWallClock()
        let reporter = ProgressReporter(repository: repo, now: { clock.now() })
        reporter.record(ref, position: 35, duration: 90, force: false)
        clock.advance(by: -3600)
        reporter.record(ref, position: 42, duration: 90, force: false)
        await reporter.flush()
        #expect(try await repo.allProgress()[ref]?.position == 42)
        reporter.record(ref, position: 42, duration: 42, force: true)
        await reporter.flush()
        #expect(try await repo.allProgress()[ref]?.isFinished == true)
        #expect(try db.outboxEntries().count == 1)
    }

    @Test func receiptCommitFailure() async throws {
        let db = try AppDatabase.inMemory()
        let remote = FakeRemoteAPI()
        let engine = SyncEngine(database: db, remote: remote)
        let repo = StoreListeningStateRepository(database: db)
        try await repo.saveProgress(MediaRef(.audiobooks, "book"), position: 42, isFinished: false, sync: true)
        try await db.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER qa_busy BEFORE DELETE ON outbox BEGIN SELECT RAISE(ABORT,'test receipt failure'); END")
        }
        let report = await engine.push()
        let pending = try db.outboxEntries().count
        #expect(pending == 1)
        #expect(report.sent == 0)
        #expect(report.stoppedOnTransientError != nil)
        let key = try #require(try db.outboxEntries().first?.id)
        try await db.writer.write { db in try db.execute(sql: "DROP TRIGGER qa_busy") }
        #expect(await engine.push().sent == 1)
        #expect(await remote.sentKeys == [key, key])
        #expect(try db.outboxEntries().isEmpty)
    }

    @Test @MainActor func pendingStateIsVisibleUntilAcknowledged() async throws {
        let server = FakeNeptoneServer()
        let db = try AppDatabase.inMemory()
        let app = try #require(AppDependencies.fakeServer(server, network: ManualNetworkMonitor(.wifi), database: db))
        #expect(await app.server?.refresh() == true)
        let ref = MediaRef(.audiobooks, FakeNeptoneServer.bookID)
        try await app.listening.addBookmark(ref, at: 3, note: "Pending")
        let model = SyncModel()
        await model.bind(app)
        #expect(model.health == .pending)
        #expect(await app.server?.refresh() == true)
        await model.reload()
        #expect(model.health == .ok)
    }

    @Test func indexedOutboxSurvivesReopenAndDrainsInOrder() async throws {
        let original = try AppDatabase.inMemory(migratingUpTo: "v7-no-offline-limit")
        let repo = StoreListeningStateRepository(database: original)
        for i in 0..<200 {
            try await repo.saveProgress(MediaRef(.audiobooks, "book-\(i)"), position: 42, isFinished: false, sync: true)
        }
        let expected = try original.outboxEntries().map(\.id)
        let upgraded = try AppDatabase(original.writer)
        let db = try AppDatabase(upgraded.writer)
        let remote = FakeRemoteAPI()
        let engine = SyncEngine(database: db, remote: remote)
        #expect(await engine.push().sent == expected.count)
        #expect(await remote.sentKeys == expected)
        #expect(try db.outboxEntries().isEmpty)
    }
}
