import Foundation
import OSLog
import SwiftUI

/// How the app produces sound.
enum PlaybackConfiguration: Sendable {
    /// No audio; a clock walks through catalog durations. Used with the demo catalog.
    case simulated
    /// Real output through `AVPlaybackEngine`. Remote bytes come from `provider`; downloads
    /// are decrypted through `encryptedFileSource`.
    /// `streams`, when set, plays `.remote` sources from server URLs (live transcodes need it).
    case audio(provider: any MediaDataProvider, encryptedFileSource: (@Sendable (URL) -> any ByteSource)?,
               streams: (any RemoteStreamOpening)? = nil)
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
    /// The server connection when a transport is plugged in; nil for mock and offline stores.
    var server: ServerSession?
    /// Server search and home with a local fallback (nil without a transport).
    var catalogService: CatalogService?
    /// Playlist conflicts and refused changes (nil for the demo catalog).
    var syncIssues: (any SyncIssuesRepository)?
    /// Settings › Streaming.
    var streamingQuality: any StreamingQualityStore = InMemoryStreamingQuality()
    var neptuneUnavailable = false
    /// The connection to the NeptoneD server; nil for the demo catalog.
    var transport: Transport?
    #if DEBUG
    /// Runs before the background services start (`-fakeScenario`).
    var prepare: (@Sendable () async -> Void)?
    #endif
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
    /// talks to the NeptoneD server through `Transport` (mutual TLS via the NeptoneTLS engine).
    ///
    /// `http` replaces the transport for the API layer (the in-memory fake server in tests and
    /// `--fake-server`); then there is no `Transport` and media come from `mediaData`.
    static func live(
        database: AppDatabase? = nil,
        secrets: any SecretStore = KeychainSecretStore(),
        transport: Transport? = nil,
        mediaData: (any MediaDataProvider)? = nil,
        enrollment: (any EnrollmentService)? = nil,
        downloadsDirectory: URL? = nil,
        http: (any AuthenticatedHTTP)? = nil,
        network: any NetworkMonitoring = SystemNetworkMonitor()
    ) throws -> AppDependencies {
        let database = try database ?? AppDatabase.openShared()
        let transport: Transport? = http == nil ? (transport ?? Transport(secrets: secrets)) : nil
        let http: any AuthenticatedHTTP = http ?? transport!
        let mediaData: any MediaDataProvider = mediaData ?? transport.map { TransportMediaDataProvider(transport: $0) } ?? UnavailableMediaDataProvider()
        let enrollment: any EnrollmentService = enrollment ?? transport.map { TransportEnrollmentService(transport: $0) } ?? Self.enrollmentWithoutTransport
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
            fetcher: ServerDownloadFetcher(http: http),
            keyring: keyring,
            network: network
        )
        let artworkDirectory = caches.appending(path: "Artwork", directoryHint: .isDirectory)
        let artwork: any ArtworkResolver = RemoteArtworkLoader(http: http, directory: artworkDirectory)
        let streaming: any PlayableSourceResolver = QualitySourceResolver(selector: StreamingProfileSelector(http: http, database: database, network: network))
        var dependencies = AppDependencies(
            music: StoreMusicRepository(database: database),
            podcasts: StorePodcastRepository(database: database),
            audiobooks: StoreAudiobookRepository(database: database),
            listening: StoreListeningStateRepository(database: database),
            account: StoreAccountRepository(database: database, secrets: secrets, onSignOut: {
                await transport?.eraseCredentials()
                try? database.eraseAccountContent()
                await downloads.eraseAll()
            }),
            downloads: downloads,
            enrollment: enrollment,
            artwork: artwork,
            sources: DownloadAwareSourceResolver(downloads: downloads, fallback: streaming),
            playback: .audio(provider: mediaData, encryptedFileSource: { url in
                EncryptedFileByteSource(url: url, keyring: keyring)
            }, streams: transport),
            transport: transport
        )
        do {
            let engine = dependencies.makeSyncEngine(database: database, remote: LiveRemoteAPI(http: http, catalog: StoreCatalogLookup(database: database)))
            dependencies.server = ServerSession(http: http, database: database, account: dependencies.account, downloads: downloads, engine: engine)
            dependencies.catalogService = CatalogService(http: http, database: database)
            dependencies.syncIssues = StoreSyncIssuesRepository(database: database)
            dependencies.streamingQuality = StoreStreamingQuality(database: database)
        }
        return dependencies
    }

    /// Only for an injected `http` (the fake server, debug builds): there is no transport to
    /// enroll through.
    private static var enrollmentWithoutTransport: any EnrollmentService {
        #if DEBUG
        FakeEnrollmentService()
        #else
        TransportlessEnrollment()
        #endif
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
            onRevoked: { await account.markRevoked() },
            onAccountProblem: { error in await ServerSession.route(error, to: account) }
        )
    }

    /// Long-running background work for the live store: downloads and their account rules, and
    /// the transport (start, account-level server answers, automatic certificate renewal).
    func runBackgroundServices() async {
        #if DEBUG
        await prepare?()
        #endif
        let downloads = downloads as? DownloadManager
        let account = account
        let server = server
        let transport = transport
        await withTaskGroup(of: Void.self) { group in
            if let downloads { group.addTask { await downloads.follow(account) } }
            if let server {
                group.addTask { await server.run() }
                group.addTask { await Self.refreshOnSignIn(account: account, server: server) }
            }
            if let transport {
                group.addTask { await Self.followTransport(transport, account: account, server: server) }
                group.addTask { await Self.renewPeriodically(transport) }
            }
        }
    }

    /// A new sign-in (or a re-enabled account) syncs right away instead of at the session's
    /// next periodic refresh.
    private static func refreshOnSignIn(account: any AccountRepository, server: ServerSession) async {
        func isSignedIn(_ state: AccountState) -> Bool {
            if case .signedIn = state { return true }
            return false
        }
        let updates = account.stateUpdates()
        var wasSignedIn = isSignedIn(await account.state())
        for await state in updates {
            let signedIn = isSignedIn(state)
            if signedIn, !wasSignedIn { server.requestRefresh() }
            wasSignedIn = signedIn
        }
    }

    /// Account-level answers the transport sees on any request (including playback and
    /// downloads, which don't go through `ServerSession`).
    private static func followTransport(_ transport: Transport, account: any AccountRepository, server: ServerSession?) async {
        for await event in transport.events() {
            switch event {
            case .deviceDenied: await account.markRevoked()
            case .credentialExpired:
                await transport.stop()
                await account.markNeedsReenrollment()
            case .accountDisabled: await account.markDisabled()
            case .renewed: server?.requestRefresh() // new certificate dates for the account
            case .serverContact, .renewalConflict: break // ServerSession / the account screen
            }
        }
    }

    /// Renews the device certificate once it is past half its life. Checks at launch and every
    /// six hours while the app runs; `Transport` makes repeated calls cheap.
    static let transportLog = Logger(subsystem: "com.brendonstanley.Neptone", category: "transport")

    private static func renewPeriodically(_ transport: Transport) async {
        #if DEBUG
        // End-to-end tests: `-e2eForceRenewal YES` renews once at launch (a server's shortest
        // leaf lasts a day, so a test can't wait for the half-life).
        var force = UserDefaults.standard.bool(forKey: "e2eForceRenewal")
        #else
        var force = false
        #endif
        while !Task.isCancelled {
            if await transport.isEnrolled {
                do {
                    let outcome = try await transport.renewIfDue(force: force)
                    Self.transportLog.info("renewal: \(String(describing: outcome), privacy: .public)")
                } catch {
                    Self.transportLog.error("renewal failed: \(String(describing: error), privacy: .private)")
                }
                force = false
            }
            try? await Task.sleep(for: .seconds(6 * 3_600))
        }
    }

    #if DEBUG
    /// A throwaway signed-in store connected to an in-memory NeptoneD (UI tests).
    static func fakeServer(_ server: FakeNeptoneServer = FakeNeptoneServer(), network: any NetworkMonitoring = SystemNetworkMonitor(), scenario: FakeScenario? = nil, database: AppDatabase? = nil) -> AppDependencies? {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "neptone-fake-\(UUID().uuidString)", directoryHint: .isDirectory)
        let secrets = InMemorySecretStore()
        guard let database = database ?? (try? AppDatabase.inMemory()),
              let dependencies = try? live(database: database, secrets: secrets, downloadsDirectory: scratch, http: server, network: network)
        else { return nil }
        // After `live`, which clears credentials left by an earlier install of a new store.
        try? secrets.set(Data("fake-credential".utf8), for: StoreAccountRepository.credentialAccount)
        try? database.setCodable(ServerAccount(serverName: "Fake NeptoneD", apiAddress: "fake.invalid", deviceID: server.deviceID, grants: []), for: .account)
        var prepared = dependencies
        if let scenario {
            let downloads = dependencies.downloads
            let session = dependencies.server
            prepared.prepare = {
                // Downloads need the catalog first (the first sync drops downloads of unknown items).
                if scenario == .downloaded { _ = await session?.refresh() }
                try? await scenario.prepare(server: server, database: database, downloads: downloads)
            }
        }
        return prepared
    }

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
        case .audio(let provider, let encryptedFileSource, let streams):
            AVPlaybackEngine(dataProvider: provider, encryptedFileSource: encryptedFileSource, streams: streams)
        }
    }
}

extension EnvironmentValues {
    @Entry var dependencies: AppDependencies = .environmentDefault
}

#if !DEBUG
/// Never used in release (it always has a transport); refuses plainly if it ever were.
private struct TransportlessEnrollment: EnrollmentService {
    func enroll(_ payload: EnrollmentPayload, deviceName: String) async throws -> EnrollmentResult {
        throw EnrollmentError.unreachable
    }
}
#endif
