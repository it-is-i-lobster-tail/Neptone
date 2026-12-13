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

    /// The real app: everything reads from the on-device store, which `SyncEngine` fills.
    static func live(database: AppDatabase? = nil, secrets: any SecretStore = KeychainSecretStore()) throws -> AppDependencies {
        let database = try database ?? AppDatabase.openShared()
        let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return AppDependencies(
            music: StoreMusicRepository(database: database),
            podcasts: StorePodcastRepository(database: database),
            audiobooks: StoreAudiobookRepository(database: database),
            listening: StoreListeningStateRepository(database: database),
            account: StoreAccountRepository(database: database, secrets: secrets, onSignOut: {
                try? database.eraseAccountContent()
            }),
            downloads: MockDownloadsRepository(),
            enrollment: FakeEnrollmentService(),
            artwork: ArtworkCache(directory: caches.appending(path: "Artwork", directoryHint: .isDirectory)),
            sources: RemoteSourceResolver(),
            playback: .audio(provider: UnavailableMediaDataProvider(), encryptedFileSource: nil)
        )
    }

    /// Shared instance for SwiftUI previews.
    static let preview = AppDependencies.mock()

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
