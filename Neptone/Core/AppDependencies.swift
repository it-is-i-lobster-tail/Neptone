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
/// Build one with `.mock()` for previews, tests and `-useMockData`, or `.live()` for the real
/// on-device store. Nothing below the UI reaches for a singleton.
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

    /// The real app: everything reads from the on-device store, which `SyncEngine` fills, and
    /// media comes from the NeptoneD server through `Transport`.
    static func live(
        database: AppDatabase? = nil,
        secrets: any SecretStore = KeychainSecretStore(),
        transport: Transport? = nil
    ) throws -> AppDependencies {
        let database = try database ?? AppDatabase.openShared()
        let transport = transport ?? Transport(secrets: secrets)
        let mediaData = TransportMediaDataProvider(transport: transport)
        let fileManager = FileManager.default
        let caches = try fileManager.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let support = try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let keyring = DownloadKeyring(secrets: secrets)
        let downloads = DownloadManager(
            database: database,
            directory: support.appending(path: "Neptone/Downloads", directoryHint: .isDirectory),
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
            enrollment: TransportEnrollmentService(transport: transport),
            artwork: ArtworkCache(directory: caches.appending(path: "Artwork", directoryHint: .isDirectory)),
            sources: DownloadAwareSourceResolver(downloads: downloads, fallback: RemoteSourceResolver()),
            playback: .audio(provider: mediaData, encryptedFileSource: { url in
                EncryptedFileByteSource(url: url, keyring: keyring)
            }),
            transport: transport
        )
    }

    /// The sync engine for a connected transport, wired to downloads and the account: deleted
    /// items lose their downloads, each server contact renews the offline window, and a
    /// revoked device signs out (erasing content and downloads).
    func makeSyncEngine(database: AppDatabase, remote: any RemoteAPI) -> SyncEngine {
        let downloads = downloads as? DownloadManager
        let account = account
        return SyncEngine(
            database: database,
            remote: remote,
            onItemsDeleted: { refs in await downloads?.purge(Set(refs)) },
            onServerContact: { await downloads?.noteServerContact() },
            onRevoked: { await account.markRevoked() }
        )
    }

    /// Shared instance for SwiftUI previews.
    static let preview = AppDependencies.mock()

    /// Long-running background work for the live store: downloads and their account rules, and
    /// the transport (start, account-level server answers, automatic certificate renewal).
    func runBackgroundServices() async {
        await withDiscardingTaskGroup { group in
            if let downloads = downloads as? DownloadManager {
                group.addTask { await downloads.follow(account) }
            }
            if let transport {
                let account = account
                group.addTask { await Self.followTransport(transport, account: account) }
                group.addTask { await Self.renewPeriodically(transport) }
            }
        }
    }

    /// Server answers that change the account: revoked devices are erased, expired ones must
    /// sign in again.
    private static func followTransport(_ transport: Transport, account: any AccountRepository) async {
        for await event in transport.events() {
            switch event {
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
    @Entry var dependencies: AppDependencies = .preview
}
