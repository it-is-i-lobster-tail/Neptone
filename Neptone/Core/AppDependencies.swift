import Foundation
import SwiftUI

/// How the app produces sound.
enum PlaybackConfiguration: Sendable {
    /// No audio; a clock walks through catalog durations. Used with the demo catalog.
    case simulated
    /// Real output through `AVPlaybackEngine`. Remote bytes come from `provider`; downloads
    /// are decrypted through `encryptedFileSource`.
    case audio(provider: any MediaDataProvider, encryptedFileSource: (@Sendable (URL) -> any ByteSource)?)
}

/// Every service the UI depends on, injected through the environment.
///
/// Build one with `.live()` for the real on-device store, or (debug builds only) `.mock()` for
/// previews, tests and `-useMockData`. Nothing below the UI reaches for a singleton.
struct AppDependencies: Sendable {
    var music: any MusicRepository
    var podcasts: any PodcastRepository
    var audiobooks: any AudiobookRepository
    var listening: any ListeningStateRepository
    var account: any AccountRepository
    var downloads: any DownloadsRepository
    var enrollment: any EnrollmentService
    var artwork: any ArtworkResolver
    var sources: any PlayableSourceResolver
    var playback: PlaybackConfiguration
    var neptuneUnavailable = false
    /// The connection to the NeptoneD server; nil for the demo catalog.
    var transport: Transport?
    /// Set when the app had to start without its saved library (e.g. a database written by a
    /// newer version). The UI explains it; the files on disk are left untouched.
    var startupIssue: String?

    #if DEBUG
    static func mock(emptyLibrary: Bool = false, neptuneUnavailable: Bool = false) -> AppDependencies {
        AppDependencies(
            music: MockMusicRepository(empty: emptyLibrary),
            podcasts: MockPodcastRepository(empty: emptyLibrary),
            audiobooks: MockAudiobookRepository(empty: emptyLibrary),
            listening: MockListeningStateRepository(empty: emptyLibrary),
            account: MockAccountRepository(),
            downloads: MockDownloadsRepository(),
            enrollment: FakeEnrollmentService(),
            artwork: DemoArtworkResolver(),
            sources: RemoteSourceResolver(),
            playback: .simulated,
            neptuneUnavailable: neptuneUnavailable
        )
    }
    #endif

    /// The real app: everything reads from the on-device store, which `SyncEngine` fills, and
    /// media comes from the NeptoneD server through `Transport`.
    static func live(
        database: AppDatabase? = nil,
        secrets: any SecretStore = KeychainSecretStore(),
        transport: Transport? = nil,
        enrollment: (any EnrollmentService)? = nil,
        downloadsDirectory: URL? = nil
    ) throws -> AppDependencies {
        let database = try database ?? AppDatabase.openShared()
        let transport = transport ?? Transport(secrets: secrets)
        let mediaData = TransportMediaDataProvider(transport: transport)
        let fileManager = FileManager.default
        let caches = try fileManager.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let support = try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let downloadsDirectory = downloadsDirectory ?? support.appending(path: "Neptone/Downloads", directoryHint: .isDirectory)
        if database.isNewlyCreated {
            forgetPreviousInstall(secrets: secrets, downloadsDirectory: downloadsDirectory)
        }
        let keyring = DownloadKeyring(secrets: secrets)
        let downloads = DownloadManager(
            database: database,
            directory: downloadsDirectory,
            fetcher: TransportDownloadFetcher(transport: transport, media: mediaData),
            keyring: keyring,
            network: SystemNetworkMonitor()
        )
        return AppDependencies(
            music: StoreMusicRepository(database: database),
            podcasts: StorePodcastRepository(database: database),
            audiobooks: StoreAudiobookRepository(database: database),
            listening: StoreListeningStateRepository(database: database),
            account: StoreAccountRepository(database: database, secrets: secrets, onSignOut: {
                await transport.eraseCredentials()
                try? database.eraseAccountContent()
                await downloads.eraseAll()
            }),
            downloads: downloads,
            enrollment: enrollment ?? TransportEnrollmentService(transport: transport),
            artwork: ArtworkCache(directory: caches.appending(path: "Artwork", directoryHint: .isDirectory)),
            sources: DownloadAwareSourceResolver(downloads: downloads, fallback: RemoteSourceResolver()),
            playback: .audio(provider: mediaData, encryptedFileSource: { url in
                EncryptedFileByteSource(url: url, keyring: keyring)
            }),
            transport: transport
        )
    }

    /// The Keychain survives deleting the app; the database doesn't. When the database is new,
    /// secrets left by an earlier install (device credential, download master key) belong to
    /// nothing and are removed, along with any stray download files.
    static func forgetPreviousInstall(secrets: any SecretStore, downloadsDirectory: URL) {
        try? CredentialStore(secrets: secrets).eraseAll() // current, pending, renewal key, conflict
        try? secrets.set(nil, for: Transport.enrollmentKeyAccount)
        try? DownloadKeyring(secrets: secrets).destroyMasterKey()
        if let files = try? FileManager.default.contentsOfDirectory(at: downloadsDirectory, includingPropertiesForKeys: nil) {
            files.forEach { try? FileManager.default.removeItem(at: $0) }
        }
    }

    /// An empty live store that touches nothing on disk or in the Keychain: used when the real
    /// store can't be opened, so the saved library stays exactly as it was.
    static func isolated() -> AppDependencies? {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "neptone-isolated-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard let database = try? AppDatabase.inMemory() else { return nil }
        return try? live(database: database, secrets: InMemorySecretStore(), downloadsDirectory: scratch)
    }

    /// The sync engine for a connected transport, wired to downloads and the account: deleted
    /// items lose their downloads, each authenticated server exchange renews the offline window
    /// (stamped with the server's time), and a revoked device signs out (erasing content and
    /// downloads).
    func makeSyncEngine(database: AppDatabase, remote: any RemoteAPI) -> SyncEngine {
        let downloads = downloads as? DownloadManager
        let account = account
        return SyncEngine(
            database: database,
            remote: remote,
            onItemsDeleted: { refs in await downloads?.purge(Set(refs)) },
            onServerContact: { serverTime in await downloads?.noteServerContact(serverTime: serverTime) },
            onRevoked: { await account.markRevoked() }
        )
    }

    /// Long-running background work for the live store: downloads and their account rules, and
    /// the transport (start, account-level server answers, automatic certificate renewal).
    func runBackgroundServices() async {
        await withDiscardingTaskGroup { group in
            if let downloads = downloads as? DownloadManager {
                group.addTask { await downloads.follow(account) }
            }
            if let transport {
                let account = account
                let downloads = downloads as? DownloadManager
                group.addTask { await Self.followTransport(transport, account: account, downloads: downloads) }
                group.addTask { await Self.renewPeriodically(transport) }
            }
        }
    }

    /// Server answers that change the account: revoked devices are erased, expired ones must
    /// sign in again.
    private static func followTransport(_ transport: Transport, account: any AccountRepository,
                                        downloads: DownloadManager?) async {
        for await event in transport.events() {
            switch event {
            case .serverContact(let serverTime): await downloads?.noteServerContact(serverTime: serverTime)
            case .deviceDenied: await account.markRevoked()
            case .credentialExpired: await account.markExpired()
            case .accountDisabled, .renewed, .renewalConflict: break // shown by the account screen
            }
        }
    }

    /// Renews the device certificate once it is past half its life. Checks at launch and every
    /// six hours while the app runs; `Transport` makes repeated calls cheap.
    private static func renewPeriodically(_ transport: Transport) async {
        while !Task.isCancelled {
            if await transport.isEnrolled {
                _ = try? await transport.renewIfDue()
            }
            try? await Task.sleep(for: .seconds(6 * 3_600))
        }
    }

    #if DEBUG
    /// Shared instance for SwiftUI previews.
    static let preview = AppDependencies.mock()
    #endif

    /// The environment default before the app injects its own.
    static let environmentDefault: AppDependencies = {
        #if DEBUG
        preview
        #else
        isolated()!
        #endif
    }()

    @MainActor
    func makePlaybackEngine() -> any PlaybackEngine {
        switch playback {
        case .simulated:
            SimulatedPlaybackEngine()
        case .audio(let provider, let encryptedFileSource):
            AVPlaybackEngine(dataProvider: provider, encryptedFileSource: encryptedFileSource)
        }
    }
}

extension EnvironmentValues {
    @Entry var dependencies: AppDependencies = .environmentDefault
}
