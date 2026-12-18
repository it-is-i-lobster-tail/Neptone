import XCTest

/// Shared launch helpers. Every UI test runs on the demo catalog (`-useMockData`).
@MainActor
class NeptoneUITestCase: XCTestCase {
    var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-useMockData", Self.themeArgument]
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 15))
    }

    /// `TEST_RUNNER_NEPTONE_OBSERVATORY=1 xcodebuild test …` runs the demo in the dark theme.
    static var themeArgument: String {
        ProcessInfo.processInfo.environment["NEPTONE_OBSERVATORY"] == "1" ? "--observatory" : "--lamplight"
    }

    func tab(_ name: String) {
        app.tabBars.buttons[name].tap()
    }

    func button(_ label: String) -> XCUIElement {
        app.buttons[label].firstMatch
    }

    /// Any element whose label or value contains `text` (LabeledContent rows merge both).
    func element(containing text: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text))
            .firstMatch
    }

    @discardableResult
    func waitFor(_ element: XCUIElement, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        XCTAssertTrue(element.waitForExistence(timeout: timeout), "Missing \(element)", file: file, line: line)
        return element
    }

    /// Opens Now Playing from the mini player and checks the title and transport.
    func assertNowPlaying(_ title: String, file: StaticString = #filePath, line: UInt = #line) {
        let mini = waitFor(app.buttons["mini-player"], file: file, line: line)
        XCTAssertEqual(mini.label, "Open Now Playing, \(title)", file: file, line: line)
        if !app.buttons["player.playPause"].exists { mini.tap() }
        let playPause = waitFor(app.buttons["player.playPause"], file: file, line: line)
        XCTAssertEqual(playPause.label, "Pause", "should be playing", file: file, line: line)
        XCTAssertTrue(app.staticTexts[title].exists, file: file, line: line)
        waitFor(app.sliders["player.position"].firstMatch, file: file, line: line)

        playPause.tap()
        XCTAssertEqual(app.buttons["player.playPause"].label, "Play", file: file, line: line)
        app.buttons["player.playPause"].tap()
        XCTAssertEqual(app.buttons["player.playPause"].label, "Pause", file: file, line: line)
        app.buttons["player.close"].tap()
        XCTAssertTrue(app.buttons["player.playPause"].waitForNonExistence(timeout: 5), file: file, line: line)
    }
}

final class LaunchUITests: NeptoneUITestCase {
    func testLaunchShowsDemoLibrary() {
        waitFor(button("Artists, 12"))
        XCTAssertTrue(button("Songs, 133").exists)
        XCTAssertFalse(app.buttons["mini-player"].exists)
    }
}

final class BrowseAndPlayUITests: NeptoneUITestCase {
    func testMusic() {
        waitFor(button("River Road, Juniper & Ash · Field Notes, 3:54")).tap()
        assertNowPlaying("River Road")
    }

    func testMusicFromAlbum() {
        waitFor(button("Albums, 19")).tap()
        waitFor(app.staticTexts["Field Notes"].firstMatch).tap()
        waitFor(button("Play Field Notes")).tap()
        assertNowPlaying("River Road")
    }

    func testPodcasts() {
        tab("Podcasts")
        waitFor(button("A Signal from Europa, Signals After Sundown · Episode 11, 44:02")).tap()
        waitFor(button("Play")).tap()
        assertNowPlaying("A Signal from Europa")
    }

    func testAudiobooksResume() {
        tab("Audiobooks")
        waitFor(button("Resume")).tap()
        waitFor(app.buttons["player.playPause"])
        XCTAssertTrue(app.staticTexts["Light in the Orchard"].exists, "resumes in the saved chapter")
        assertNowPlaying("The Night Orchard")
    }

    func testAudiobookChapters() {
        tab("Audiobooks")
        waitFor(button("Resume")).tap()
        waitFor(app.buttons["player.chapters"]).tap()
        let firstChapter = app.buttons.containing(NSPredicate(format: "label CONTAINS 'The Letter'")).firstMatch
        waitFor(firstChapter).tap()
        waitFor(app.buttons["player.playPause"])
        XCTAssertTrue(waitFor(element(containing: "The Letter")).exists, "jumped to chapter 1")
        XCTAssertEqual(app.buttons["player.playPause"].label, "Pause")
    }
}

final class SettingsUITests: NeptoneUITestCase {
    func testSettingsPages() {
        tab("Settings")
        waitFor(button("Downloads")).tap()
        waitFor(app.switches.firstMatch)
        // Below Quality, Podcasts and Storage.
        for _ in 0..<6 where !app.staticTexts["Nothing downloaded yet."].isHittable { app.swipeUp() }
        XCTAssertTrue(app.staticTexts["Nothing downloaded yet."].exists)
        XCTAssertFalse(app.buttons["storage.removeAll"].isEnabled, "nothing to remove")
        app.navigationBars.buttons.firstMatch.tap()

        waitFor(button("FAQ")).tap()
        waitFor(button("How do I sign into MediaVault?"))
        XCTAssertFalse(app.staticTexts["What is Podcast Index?"].exists)
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Local Files'")).firstMatch.exists)
        app.navigationBars.buttons.firstMatch.tap()

        waitFor(button("Appearance")).tap()
        // A native inline picker now: each option is a row whose label starts with its name.
        waitFor(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Observatory'")).firstMatch)
    }

    func testSettingsSearchFindsDownloads() {
        tab("Settings")
        let search = app.textFields.firstMatch.exists ? app.textFields.firstMatch : app.searchFields.firstMatch
        waitFor(search).tap()
        search.typeText("wi-fi")
        waitFor(button("Download over Cellular, Settings › Downloads"))
    }
}

final class SignInUITests: NeptoneUITestCase {
    /// A valid v1 code (NeptoneD QR format) for a fake server, expiring an hour from now.
    func signInCode(code: String = "k7q2plmxk7q2plmxk7q2plmxk7q2plmxaa") -> String {
        let expires = Int(Date().timeIntervalSince1970) + 3_600
        let fingerprint = Data(repeating: 0x0f, count: 32).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "neptone://enroll?v=1&n=home.example.net&e=home.example.net:8444&a=home.example.net:8443&ca=\(fingerprint)&c=\(code)&x=\(expires)"
    }

    func openSignIn() {
        tab("Settings")
        waitFor(button("MediaVault")).tap()
        waitFor(app.buttons["signInToMediaVault"]).tap()
        waitFor(app.navigationBars["Sign into MediaVault"])
        XCTAssertTrue(button("Scan QR Code").exists)
    }

    func enter(_ text: String) {
        let field = waitFor(app.textFields["signInCode"].exists ? app.textFields["signInCode"] : app.textViews["signInCode"])
        // The sheet can still be settling; retry until the field really has focus.
        for _ in 0..<5 where (field.value(forKey: "hasKeyboardFocus") as? Bool) != true {
            field.tap()
            _ = app.keyboards.firstMatch.waitForExistence(timeout: 1)
        }
        field.typeText(text)
        app.buttons["signInContinue"].tap()
    }

    func testSignInWithPastedCode() {
        openSignIn()
        enter(signInCode())
        if !element(containing: "home.example.net").waitForExistence(timeout: 5) {
            print("SIGNIN-DUMP\n" + app.debugDescription)
        }
        waitFor(element(containing: "home.example.net"))
        XCTAssertTrue(element(containing: "Dw8P Dw8P Dw8P Dw8P").exists, app.debugDescription)
        XCTAssertEqual(app.buttons["signInConfirm"].label, "Sign into MediaVault")
        app.buttons["signInConfirm"].tap()

        // Back on the account page, signed in.
        waitFor(element(containing: "home.example.net:8443"), timeout: 10)
        XCTAssertTrue(button("Sign Out").exists)

        button("Sign Out").tap()
        waitFor(app.sheets.buttons["Sign Out"]).tap()
        waitFor(app.buttons["signInToMediaVault"])
    }

    func testRejectsInvalidCode() {
        openSignIn()
        enter("not a sign-in code")
        waitFor(element(containing: "isn’t a MediaVault sign-in code"))
    }

    func testServerRejectsCode() {
        openSignIn()
        enter(signInCode(code: "badaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"))
        app.buttons["signInConfirm"].tap()
        waitFor(element(containing: "didn’t accept"))
    }

    func testScannerFallsBackOnSimulator() {
        openSignIn()
        button("Scan QR Code").tap()
        waitFor(app.staticTexts["Scanning Isn’t Available"])
    }
}

/// Signs in to the real NeptoneD started by `Transport/run-integration.sh` with the debug
/// `-enrollmentPayload` launch argument, through the live app (Keychain, store, transport).
/// Skipped unless `TEST_RUNNER_NEPTONE_TESTBED` is set.
@MainActor
final class LiveSignInUITests: XCTestCase {
    func testSignInToRealServerWithLaunchArgument() async throws {
        guard let control = ProcessInfo.processInfo.environment["NEPTONE_TESTBED"].flatMap(URL.init(string:)) else {
            throw XCTSkip("no MediaVault testbed")
        }
        var request = URLRequest(url: control.appending(path: "enrollments"))
        request.httpMethod = "POST"
        let (data, _) = try await URLSession.shared.data(for: request)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let text = try XCTUnwrap(object["qr_payload"] as? String)

        let app = XCUIApplication()
        app.launchArguments = ["-enrollmentPayload", text]
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 15))
        app.tabBars.buttons["Settings"].tap()
        let account = app.buttons["MediaVault"].firstMatch
        XCTAssertTrue(account.waitForExistence(timeout: 10))
        account.tap()
        if app.buttons["Sign Out"].waitForExistence(timeout: 2) { // left over from an earlier run
            app.buttons["Sign Out"].tap()
            app.sheets.buttons["Sign Out"].tap()
        }
        let signIn = app.buttons["signInToMediaVault"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 10))
        signIn.tap()
        let continueButton = app.buttons["signInContinue"]
        XCTAssertTrue(continueButton.waitForExistence(timeout: 10))
        continueButton.tap() // the field is pre-filled from the launch argument
        let confirm = app.buttons["signInConfirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 10))
        confirm.tap()
        let apiAddress = try XCTUnwrap(URLComponents(string: text)?.queryItems?.first { $0.name == "a" }?.value)
        let signedIn = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", apiAddress, apiAddress)).firstMatch
        XCTAssertTrue(signedIn.waitForExistence(timeout: 20), app.debugDescription)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Sign Out"].tap()
        app.sheets.buttons["Sign Out"].tap()
        XCTAssertTrue(signIn.waitForExistence(timeout: 10))
    }
}

final class SpokenControlsUITests: NeptoneUITestCase {
    func testSpeedAndSleepTimerForPodcasts() {
        tab("Podcasts")
        waitFor(button("A Signal from Europa, Signals After Sundown · Episode 11, 44:02")).tap()
        waitFor(button("Play")).tap()
        let mini = waitFor(app.buttons["mini-player"])
        if !app.buttons["player.playPause"].exists { mini.tap() }

        let speed = waitFor(app.buttons["player.speed"])
        XCTAssertEqual(speed.value as? String, "1×")
        speed.tap()
        waitFor(app.buttons["1.5×"]).tap()
        XCTAssertEqual(app.buttons["player.speed"].value as? String, "1.5×")

        let sleep = waitFor(app.buttons["player.sleepTimer"])
        XCTAssertEqual(sleep.value as? String, "Off")
        sleep.tap()
        waitFor(app.buttons["15 Minutes"]).tap()
        XCTAssertEqual(app.buttons["player.sleepTimer"].value as? String, "15 min")
        app.buttons["player.sleepTimer"].tap()
        waitFor(app.buttons["Off"]).tap()
        XCTAssertEqual(app.buttons["player.sleepTimer"].value as? String, "Off")
    }

    func testPausedAudiobookAcceptsSpeedAndSleepTimerBeforeResume() {
        tab("Audiobooks")
        waitFor(button("Resume")).tap()
        let transport = waitFor(app.buttons["player.playPause"])
        transport.tap()
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Play", timeout: 5))

        let speed = waitFor(app.buttons["player.speed"])
        speed.tap()
        waitFor(app.buttons["1.5×"]).tap()
        expectation(for: NSPredicate(format: "value == %@", "1.5×"), evaluatedWith: speed)
        waitForExpectations(timeout: 5)
        let sleep = waitFor(app.buttons["player.sleepTimer"])
        sleep.tap()
        waitFor(app.buttons["15 Minutes"]).tap()
        expectation(for: NSPredicate(format: "value == %@", "15 min"), evaluatedWith: sleep)
        waitForExpectations(timeout: 5)

        transport.tap()
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Pause", timeout: 5))
        XCTAssertEqual(speed.value as? String, "1.5×")
        XCTAssertEqual(sleep.value as? String, "15 min")
    }

    func testAudiobookOffersEndOfChapter() {
        tab("Audiobooks")
        waitFor(button("Resume")).tap()
        waitFor(app.buttons["player.sleepTimer"]).tap()
        waitFor(app.buttons["End of Chapter"]).tap()
        XCTAssertEqual(app.buttons["player.sleepTimer"].value as? String, "End of chapter")
    }

    func testMusicHasNoSpokenControls() {
        waitFor(button("River Road, Juniper & Ash · Field Notes, 3:54")).tap()
        waitFor(app.buttons["mini-player"]).tap()
        waitFor(app.buttons["player.playPause"])
        XCTAssertFalse(app.buttons["player.speed"].exists)
        XCTAssertFalse(app.buttons["player.sleepTimer"].exists)
    }
}

/// The real (non-demo) app on an empty store: no fake data, no fake account.
@MainActor
final class FreshInstallUITests: XCTestCase {
    func testSignedOutShowsEmptyLibraryAndSignIn() {
        let app = XCUIApplication()
        app.launchArguments = ["--isolated-store", "--lamplight"]
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Not signed in"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Artists, 12"].exists, "no demo catalog")
        app.buttons["library.signIn"].tap()
        XCTAssertTrue(app.navigationBars["Sign into MediaVault"].waitForExistence(timeout: 10))
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.buttons["signInToMediaVault"].waitForExistence(timeout: 10))
    }
}

/// The real repositories, sync engine and API client against the in-memory NeptoneD.
@MainActor
final class FakeServerUITests: XCTestCase {
    func testLibrarySyncsFromTheServer() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--fake-server", "--lamplight"]
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 15))

        func row(_ title: String, _ count: Int) -> XCUIElement {
            app.descendants(matching: .any)
                .matching(NSPredicate(format: "(label BEGINSWITH %@) AND (label CONTAINS %@ OR value CONTAINS %@)", title, "\(count)", "\(count)"))
                .firstMatch
        }
        XCTAssertTrue(row("Songs", 3).waitForExistence(timeout: 15), "the three fake tracks synced")
        XCTAssertTrue(row("Artists", 1).exists)

        app.tabBars.buttons["Podcasts"].tap()
        let episode = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Episode Two")).firstMatch
        XCTAssertTrue(episode.waitForExistence(timeout: 10), "episodes come from the list routes")

        app.tabBars.buttons["Audiobooks"].tap()
        let author = app.buttons["Fake Author, 3 books"].firstMatch
        XCTAssertTrue(author.waitForExistence(timeout: 10), "books come from their list route")
        author.tap()
        let book = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Fake Book")).firstMatch
        XCTAssertTrue(book.waitForExistence(timeout: 10))
    }
}

/// Each sync and account state shows in the library's status line and in Settings › Sync, and
/// conflicts and refused changes can be resolved there (`--fake-server -fakeScenario`).
@MainActor
final class SyncStateUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ scenario: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--fake-server", "--lamplight", "-fakeScenario", scenario]
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 15))
        return app
    }

    /// The library's status line names the state; tapping it opens Settings › Sync, which says the same.
    @discardableResult
    private func expectStatus(_ app: XCUIApplication, _ name: String) -> XCUIApplication {
        let banner = app.buttons["library.syncStatus.\(name)"]
        XCTAssertTrue(banner.waitForExistence(timeout: 15), "library status line for \(name)")
        banner.tap()
        XCTAssertTrue(app.navigationBars["Sync"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["sync.status.\(name)"].waitForExistence(timeout: 10), "Settings › Sync for \(name)")
        return app
    }

    private func expectUpToDate(_ app: XCUIApplication) {
        XCTAssertTrue(app.descendants(matching: .any)["sync.status.ok"].waitForExistence(timeout: 15), "resolved")
    }

    func testRevoked() {
        let app = expectStatus(launch("revoked"), "revoked")
        XCTAssertTrue(app.buttons["sync.signIn"].exists, "offers signing in again")
    }

    func testDisabled() {
        let app = expectStatus(launch("disabled"), "disabled")
        XCTAssertFalse(app.buttons["sync.signIn"].exists, "signing in again doesn't help")
    }

    func testNeedsReenrollment() {
        let app = expectStatus(launch("reenroll"), "reenroll")
        XCTAssertTrue(app.buttons["sync.signIn"].exists)
    }

    func testServerUnreachable() {
        expectStatus(launch("unreachable"), "unreachable")
    }

    /// No offline time limit: a year without the server is still only "can't reach", and
    /// downloads keep playing.
    func testAYearOfflineIsOnlyUnreachable() {
        let app = expectStatus(launch("unreachableForAYear"), "unreachable")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Downloads keep playing")).firstMatch.exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Downloads pause")).firstMatch.exists)
    }

    func testProgressConflictTakesTheServersPosition() {
        let app = expectStatus(launch("progressConflict"), "conflicts")
        app.buttons["sync.progressConflict"].tap()
        XCTAssertTrue(app.navigationBars["Choose a Position"].waitForExistence(timeout: 10))
        let server = app.buttons["conflict.keepServer"]
        XCTAssertTrue(server.label.contains("0:20"), server.label)
        XCTAssertTrue(app.buttons["conflict.keepLocal"].label.contains("0:08"))
        server.tap()
        expectUpToDate(app)
    }

    func testPlaylistConflictKeepsBoth() {
        let app = expectStatus(launch("playlistConflict"), "conflicts")
        app.buttons["sync.playlistConflict"].tap()
        XCTAssertTrue(app.navigationBars["Playlist Changed"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["conflict.keepMine"].exists)
        XCTAssertTrue(app.buttons["conflict.takeServers"].exists)
        app.buttons["conflict.duplicate"].tap()
        expectUpToDate(app)
    }

    func testRefusedChangeCanBeRetried() {
        let app = expectStatus(launch("failedChange"), "failed")
        XCTAssertTrue(app.descendants(matching: .any)["sync.failedChange"].exists)
        XCTAssertTrue(app.buttons["sync.discard"].exists)
        app.buttons["sync.retry"].tap()
        expectUpToDate(app)
    }
}

/// Settings against the plan: streaming per kind, storage with Remove All, device details.
@MainActor
final class SettingsPlanUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func openSettings(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = arguments + ["--lamplight"]
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 15))
        app.tabBars.buttons["Settings"].tap()
        return app
    }

    func testStreamingQualityPerKindAndCellularRule() {
        let app = openSettings(["--fake-server"])
        app.buttons["settings.streaming"].tap()
        XCTAssertTrue(app.navigationBars["Streaming"].waitForExistence(timeout: 10))
        for kind in ["music", "podcasts", "audiobooks"] {
            XCTAssertTrue(app.buttons["streaming.\(kind).wifi"].exists || app.descendants(matching: .any)["streaming.\(kind).wifi"].exists, kind)
        }
        let cellular = app.switches["streaming.cellular"]
        XCTAssertEqual(cellular.value as? String, "1")
        cellular.switches.firstMatch.tap()
        XCTAssertEqual(cellular.value as? String, "0")
        XCTAssertTrue(app.staticTexts["On cellular only downloads play. Streaming resumes on Wi-Fi."].exists)
    }

    func testDownloadOverCellularIsChosenPerKind() {
        let app = openSettings(["--fake-server"])
        app.buttons["settings.downloads"].tap()
        XCTAssertTrue(app.navigationBars["Downloads"].waitForExistence(timeout: 10))
        for kind in ["music", "podcasts", "audiobooks"] {
            let toggle = app.switches["downloads.cellular.\(kind)"]
            let cellularQuality = app.descendants(matching: .any)["downloads.quality.cellular.\(kind)"]
            for _ in 0..<10 where !toggle.isHittable { app.swipeUp() }
            XCTAssertTrue(toggle.waitForExistence(timeout: 5), kind)
            XCTAssertEqual(toggle.value as? String, "0", "\(kind) is Wi-Fi only by default")
            XCTAssertFalse(cellularQuality.exists, "no cellular quality for \(kind) while it is Wi-Fi only")
            toggle.switches.firstMatch.tap()
            XCTAssertEqual(toggle.value as? String, "1", kind)
            XCTAssertTrue(cellularQuality.waitForExistence(timeout: 5), "\(kind) shows its cellular quality")
        }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "downloads-cellular-per-kind"
        shot.lifetime = .keepAlways
        add(shot)
        // Each choice is its own: turning music back off leaves the others on.
        let music = app.switches["downloads.cellular.music"]
        for _ in 0..<10 where !music.isHittable { app.swipeDown() }
        music.switches.firstMatch.tap()
        XCTAssertEqual(music.value as? String, "0")
        XCTAssertFalse(app.descendants(matching: .any)["downloads.quality.cellular.music"].exists)
        let podcasts = app.switches["downloads.cellular.podcasts"]
        for _ in 0..<10 where !podcasts.isHittable { app.swipeUp() }
        XCTAssertEqual(podcasts.value as? String, "1")
    }

    func testStorageShowsEachKindAndRemovesAllAfterConfirming() {
        let app = openSettings(["--fake-server", "-fakeScenario", "downloaded"])
        app.buttons["settings.downloads"].tap()
        XCTAssertTrue(app.navigationBars["Downloads"].waitForExistence(timeout: 10))
        let music = app.descendants(matching: .any)["storage.music"]
        let removeAll = app.buttons["storage.removeAll"]
        // Default (not compact) section spacing puts Storage further down.
        for _ in 0..<6 where !(removeAll.exists && removeAll.isHittable) { app.swipeUp() }
        XCTAssertTrue(music.waitForExistence(timeout: 10))
        expectation(for: NSPredicate(format: "label CONTAINS %@", "2 items"), evaluatedWith: music)
        expectation(for: NSPredicate(format: "label CONTAINS %@", "1 item"), evaluatedWith: app.descendants(matching: .any)["storage.audiobooks"])
        waitForExpectations(timeout: 15)
        XCTAssertTrue(removeAll.isEnabled)
        removeAll.tap()
        XCTAssertTrue(app.staticTexts["Remove all downloads?"].waitForExistence(timeout: 5))
        // The storage row has the same label, so pick the dialog's button by identifier.
        let confirm = app.buttons["storage.confirmRemoveAll"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let emptied = NSPredicate(format: "label CONTAINS %@", "0 items")
        expectation(for: emptied, evaluatedWith: app.descendants(matching: .any)["storage.music"])
        waitForExpectations(timeout: 10)
    }

    func testDeviceAndCertificateDetails() {
        let app = openSettings(["--fake-server"])
        app.buttons["MediaVault"].firstMatch.tap()
        let name = app.descendants(matching: .any)["device.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["device.expires"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["device.renewAfter"].exists)
        let signOut = app.buttons["Sign Out"].firstMatch
        for _ in 0..<4 where !(signOut.exists && signOut.isHittable) { app.swipeUp() }
        signOut.tap()
        XCTAssertTrue(app.staticTexts["Sign out of this server?"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "downloads on it, will be erased")).firstMatch.exists)
    }
}

/// Playlist editing, Up Next, bookmarks, favourites and ratings on the demo catalog. Each
/// screen is attached as a screenshot for review on both device sizes.
final class ListeningFeaturesUITests: NeptoneUITestCase {
    private func snap(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func musicLink(_ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", title, title + ",")).firstMatch
    }

    /// A library row (its duration is left out of the label at accessibility sizes).
    private func row(_ prefix: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }

    /// Scrolls until `element` is on screen (at accessibility text sizes rows fall below the fold).
    @discardableResult
    private func reveal(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        _ = element.waitForExistence(timeout: 5)
        var attempts = 0
        while !(element.exists && element.isHittable), attempts < 12 {
            app.swipeUp(velocity: .slow)
            attempts += 1
        }
        XCTAssertTrue(element.exists && element.isHittable, "Not reachable: \(element)", file: file, line: line)
        return element
    }

    func testPlaylistCreateEditAndDelete() {
        let song = reveal(row("River Road, Juniper & Ash · Field Notes"))
        song.press(forDuration: 1.2)
        waitFor(button("Add to Playlist")).tap()
        waitFor(button("New Playlist…")).tap()
        let name = waitFor(app.alerts["New Playlist"].textFields.firstMatch)
        name.typeText("Road Trip")
        snap("playlist-new")
        app.alerts["New Playlist"].buttons["Create"].firstMatch.tap()

        app.swipeDown(velocity: .fast)
        reveal(musicLink("Playlists")).tap()
        reveal(app.staticTexts["Road Trip"].firstMatch).tap()
        waitFor(app.staticTexts["River Road"].firstMatch)
        snap("playlist-detail")
        app.buttons["playlist.options"].tap()
        waitFor(button("Edit Playlist")).tap()
        let field = waitFor(app.textFields["playlist.name"])
        snap("playlist-editor")
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.9)).tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 20) + "Road Trip 2")
        app.buttons["playlist.done"].tap()
        waitFor(app.navigationBars["Road Trip 2"])

        app.buttons["playlist.options"].tap()
        waitFor(button("Delete Playlist")).tap()
        waitFor(app.buttons["playlist.confirmDelete"].firstMatch).tap()
        XCTAssertTrue(app.staticTexts["Road Trip 2"].waitForNonExistence(timeout: 5))
    }

    func testUpNextFromContextMenuAndEdit() {
        tab("Podcasts")
        let episode = reveal(row("A Signal from Europa, Signals After Sundown · Episode 11"))
        episode.press(forDuration: 1.2)
        waitFor(button("Add to Up Next"))
        snap("episode-context-menu")
        button("Add to Up Next").tap()

        app.swipeDown(velocity: .fast)
        let upNext = reveal(row("Up Next"))
        snap("podcasts-up-next")
        upNext.tap()
        waitFor(app.navigationBars["Up Next"])
        app.buttons["upNext.edit"].tap()
        waitFor(app.buttons["listEditor.done"])
        snap("up-next-editor")
        app.buttons["listEditor.done"].tap()
    }

    func testBookmarkAnAudiobook() {
        tab("Audiobooks")
        reveal(button("Resume")).tap()
        reveal(app.buttons["player.bookmarks"]).tap()
        let note = waitFor(app.textFields["bookmarks.note"])
        note.tap()
        note.typeText("The orchard gate")
        reveal(app.buttons["bookmarks.add"]).tap()
        reveal(element(containing: "The orchard gate"))
        snap("bookmarks-panel")
    }

    func testFavouriteAndRateTheNowPlayingSong() {
        reveal(row("River Road, Juniper & Ash · Field Notes")).tap()
        let mini = waitFor(app.buttons["mini-player"])
        if !app.buttons["player.playPause"].exists { mini.tap() }
        let favourite = reveal(app.buttons["player.favorite"])
        favourite.tap()
        XCTAssertEqual(app.buttons["player.favorite"].label, "Remove from Favourites")
        let rating = app.descendants(matching: .any)["player.rating"]
        waitFor(rating)
        XCTAssertEqual(rating.value as? String, "Not rated")
        rating.swipeUp()
        snap("now-playing-music")
        if !app.buttons["player.close"].isHittable { app.swipeDown(velocity: .slow) }
        if app.buttons["player.close"].exists { app.buttons["player.close"].tap() }

        app.swipeDown(velocity: .fast)
        reveal(musicLink("Favourites")).tap()
        reveal(musicLink("Songs")).tap()
        waitFor(app.staticTexts["River Road"].firstMatch)
        snap("favourite-songs")
    }
}

/// Quality pickers list the server's ladders (`/v1/me` `transcoding.profiles`).
@MainActor
final class QualityLadderUITests: XCTestCase {
    func testStreamingPickerShowsTheServersProfiles() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--fake-server", NeptoneUITestCase.themeArgument]
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 15))
        app.tabBars.buttons["Settings"].tap()
        app.buttons["settings.streaming"].tap()
        XCTAssertTrue(app.navigationBars["Streaming"].waitForExistence(timeout: 10))
        let picker = app.buttons["streaming.music.wifi"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        picker.tap()
        let option = app.buttons["160 kbps · Opus"].firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 5), "the server's ladder with its codec")
        XCTAssertTrue(app.buttons["Lossless · FLAC"].firstMatch.exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "streaming-quality-ladder"
        attachment.lifetime = .keepAlways
        add(attachment)
        option.tap()
    }
}

/// The largest accessibility text size: transport controls stay reachable by scrolling.
final class LargeTextUITests: XCTestCase {
    @MainActor
    func testNowPlayingTransportIsReachableAtTheLargestTextSize() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-useMockData", NeptoneUITestCase.themeArgument,
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 15))
        app.tabBars.buttons["Audiobooks"].tap()
        let resume = app.buttons["Resume"].firstMatch
        for _ in 0..<6 where !resume.isHittable { app.swipeUp() }
        resume.tap()
        let playPause = app.buttons["player.playPause"]
        XCTAssertTrue(playPause.waitForExistence(timeout: 10))
        for _ in 0..<12 where !playPause.isHittable { app.swipeUp() }
        XCTAssertTrue(playPause.isHittable, "play/pause can be scrolled to")
        let before = playPause.label
        playPause.tap()
        XCTAssertNotEqual(playPause.label, before)
        let speed = app.buttons["player.speed"]
        for _ in 0..<6 where !speed.isHittable { app.swipeUp() }
        XCTAssertTrue(speed.isHittable, "the speed control can be scrolled to")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "now-playing-xxxl"
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    func testMusicHomeKeepsCountsAndChevronsAndDownloadsQualityWraps() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-useMockData", NeptoneUITestCase.themeArgument,
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["Albums, 19"].firstMatch.waitForExistence(timeout: 10), "the count stays in the row")
        let home = XCTAttachment(screenshot: app.screenshot())
        home.name = "music-home-xxxl"
        home.lifetime = .keepAlways
        add(home)
        app.tabBars.buttons["Settings"].tap()
        app.buttons["settings.downloads"].tap()
        XCTAssertTrue(app.navigationBars["Downloads"].waitForExistence(timeout: 10))
        let quality = app.descendants(matching: .any)["downloads.quality.music"]
        for _ in 0..<6 where !quality.isHittable { app.swipeUp() }
        XCTAssertTrue(quality.isHittable)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "downloads-xxxl"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
