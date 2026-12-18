import Foundation
import Testing
@testable import Neptone

/// The backend is called MediaVault, and every sign-in prompt reads "Sign into MediaVault".
@MainActor
struct SettingsCopyTests {
    @Test func copyConstants() {
        #expect(SettingsCopy.server == "MediaVault")
        #expect(SettingsCopy.signIn == "Sign into MediaVault")
        #expect(SettingsCopy.signingIn == "Signing into MediaVault…")
        #expect(SettingsCopy.signedInto("Home") == "Signed into Home")
        // A real server name is data and shows as received.
        #expect(SettingsCopy.signedInto("NeptoneD") == "Signed into NeptoneD")
    }

    @Test func searchCatalog() throws {
        let catalog = SettingMatch.catalog
        // Top-page rows in page order: the app for you, your server and data, help.
        #expect(catalog.filter { $0.path == "Settings" }.map(\.title) ==
                ["Streaming", "Downloads", "Appearance", "Tabs", "MediaVault", "Sync", "FAQ"])
        for entry in catalog {
            #expect(!entry.title.contains("NeptoneD"), "\(entry.title)")
            #expect(!entry.path.contains("NeptoneD"), "\(entry.path)")
        }
        #expect(catalog.contains { $0.title == "MediaVault" && $0.page == .account(opensSignIn: false) })
        let prompt = try #require(catalog.first { $0.title == "Sign into MediaVault" })
        #expect(prompt.page == .account(opensSignIn: true))
        #expect(prompt.path == "Settings › MediaVault")
        // Someone typing the old name still finds it.
        #expect(SettingsSearch("neptoned").matches(prompt.keywords))
    }

    @Test func faq() throws {
        for entry in FAQTopic.entries {
            #expect(!entry.question.contains("NeptoneD"), "\(entry.question)")
            #expect(!entry.answer.contains("NeptoneD"), "\(entry.question)")
        }
        let signIn = try #require(FAQTopic.entries.first { $0.question == "How do I sign into MediaVault?" })
        #expect(signIn.answer.contains("Settings › MediaVault › Sign into MediaVault"))
        #expect(signIn.answer.contains("tap Sign into MediaVault"))
    }

    @Test func invitations() {
        #expect(SyncHealth.signedOut.message == "Sign into MediaVault to sync your library.")
        #expect(SyncHealth.needsReenrollment(server: "Home").title == "Sign into MediaVault again")
        #expect(AccountSettingsScreen.message(for: .signedOut) ==
                "Sign into MediaVault to listen to your music, podcasts and audiobooks.")

        let home = ServerAccount(serverName: "Home", apiAddress: "home.invalid", deviceID: "phone", grants: [])
        let states: [AccountState] = [.signedOut, .revoked(serverName: "Home"), .disabled(home),
                                      .needsReenrollment(home), .signedIn(home)]
        let messages = states.compactMap { AccountSettingsScreen.message(for: $0) }
        #expect(messages.count == 4, "every state but signed in has a note")
        #expect(AccountSettingsScreen.message(for: .signedIn(home)) == nil)

        let health: [SyncHealth] = [.signedOut, .revoked(server: "Home"), .disabled(server: "Home"),
                                    .needsReenrollment(server: "Home"), .unreachable(lastSuccess: nil),
                                    .needsChoice(1), .failedChanges(2), .unreadable, .pending, .ok]
        for line in messages + health.flatMap({ [$0.title, $0.message] }) {
            #expect(!line.contains("NeptoneD"), "\(line)")
            #expect(line.range(of: #"\bsign(ed|ing)? in\b"#, options: [.regularExpression, .caseInsensitive]) == nil,
                    "two-word sign in: \(line)")
        }
    }

    @Test func sharedStrings() {
        #expect(EnrollmentPayload.ParseError.unrecognizedFormat.errorDescription == "This isn’t a MediaVault sign-in code.")
        #expect(TransportError.notEnrolled.errorDescription == "This iPhone isn’t signed into MediaVault.")
        #expect(TransportError.credentialExpired.errorDescription?.contains("Sign into MediaVault again") == true)
        #expect(TransportEnrollmentService.map(EngineFailure(kind: .internal, message: "Invalid key"))
                == .rejected("Signing into MediaVault failed: Invalid key"))
        let errors: [ServerDownloadError] = [.failed(nil), .stale, .multiFileBook, .notReady, .rejected(403)]
        for error in errors {
            #expect(!error.reason.contains("NeptoneD"), "\(error.reason)")
        }
    }

    /// No string literal in Settings, or in the shared code whose text shows there, still says
    /// NeptoneD; no Settings literal uses the two-word "sign in". LegacyBranding.swift is the
    /// one file allowed to name the old app text, so it is left out.
    @Test func sourceLiterals() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let app = repo.appendingPathComponent("Neptone")
        let settingsFolder = app.appendingPathComponent("Features/Settings")
        let settingsFiles = try FileManager.default.contentsOfDirectory(at: settingsFolder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        #expect(settingsFiles.count >= 8, "read \(settingsFiles.count) Settings files")
        let shared = [
            "Core/Enrollment/Enrollment.swift", "Core/Transport/TransportError.swift",
            "Core/Transport/TransportEnrollmentService.swift", "Core/API/ServerDownloads.swift",
            "Core/Downloads/DownloadManager.swift", "Core/Store/StoreAccountRepository.swift",
            "Core/Mock/MockRepositories.swift", "Core/AppDependencies.swift",
            "Features/LibraryScreen.swift", "Features/ServerSearch.swift",
        ].map { app.appendingPathComponent($0) }

        let oldName = #""[^"\n]*\bNeptoneD\b[^"\n]*""#
        let twoWordSignIn = #""[^"\n]*\b[Ss]ign(ed|ing)? [Ii]n\b[^"\n]*""#
        for file in settingsFiles + shared where file.lastPathComponent != "LegacyBranding.swift" {
            let source: String
            do {
                source = try String(contentsOf: file, encoding: .utf8)
            } catch {
                Issue.record("couldn't read \(file.path): \(error)")
                continue
            }
            let inSettings = settingsFiles.contains(file)
            for line in source.components(separatedBy: .newlines) {
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { continue }
                #expect(line.range(of: oldName, options: .regularExpression) == nil,
                        "\(file.lastPathComponent): \(line)")
                if inSettings {
                    #expect(line.range(of: twoWordSignIn, options: .regularExpression) == nil,
                            "\(file.lastPathComponent): \(line)")
                }
            }
        }
    }
}
