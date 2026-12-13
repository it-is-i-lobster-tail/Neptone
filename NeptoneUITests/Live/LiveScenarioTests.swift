import XCTest

// The acceptance scenarios, numbered as in the end-to-end plan. Class names sort in run
// order. Each scenario signs in to its own account (per run and simulator) unless it is
// about sharing one. Corpus: the open-licensed "real" fixture set (Chopin FLAC, a CC-BY EP,
// a gapless AAC pair, LibriVox audiobooks and community podcast episodes).

/// 1. Sign in by pasting the QR text; the library shows all three kinds; every app
/// connection negotiated X25519MLKEM768.
final class E01_SignInAndLibrary: LiveE2ETestCase {
    func testSignInShowsAllKindsOverPostQuantumTLS() async throws {
        let started = Date().timeIntervalSince1970
        try await signIn(account: account("library"), label: deviceLabel("library"))
        tab("Music")
        waitFor(button(containing: "Artists,"), timeout: 60)
        XCTAssertTrue(button(containing: "Albums,").exists)
        attachScreenshot("music")
        tab("Podcasts")
        waitFor(button(containing: "LibriVox Community Podcast,"), timeout: 30)
        attachScreenshot("podcasts")
        tab("Audiobooks")
        waitFor(button(containing: "Oscar Wilde,"), timeout: 30)
        attachScreenshot("audiobooks")

        // TLS evidence from the relay in front of the API (ClientHello/ServerHello are clear).
        let evidence = try await control("GET", "evidence", query: ["last": "500"])
        let connections = (evidence["connections"] as? [[String: Any]] ?? []).filter { ($0["time"] as? Double ?? 0) >= started }
        XCTAssertFalse(connections.isEmpty, "no app connection went through the relay")
        for connection in connections {
            let client = connection["client"] as? [String: Any] ?? [:]
            let server = connection["server"] as? [String: Any] ?? [:]
            XCTAssertEqual(client["supported_groups"] as? [String], ["X25519MLKEM768"], "\(connection)")
            XCTAssertEqual(client["key_shares"] as? [String], ["X25519MLKEM768"], "\(connection)")
            XCTAssertEqual(server["selected_group"] as? String, "X25519MLKEM768", "\(connection)")
            XCTAssertTrue((client["signature_algorithms"] as? [String] ?? []).contains("mldsa65"), "\(connection)")
        }
        let json = XCTAttachment(data: try JSONSerialization.data(withJSONObject: connections, options: [.prettyPrinted]), uniformTypeIdentifier: "public.json")
        json.name = "tls-evidence"
        json.lifetime = .keepAlways
        add(json)
    }
}

/// 2. Music: artist → album → FLAC original; advance, seek, next/previous, a gapless pair.
final class E02_Music: LiveE2ETestCase {
    func testBrowsePlaySeekSkipAndGapless() async throws {
        try await signIn(account: account("music"), label: deviceLabel("music"))
        tab("Music")
        waitFor(button(containing: "Artists,"), timeout: 60).tap()
        waitFor(button(containing: "Jeannette Fang,")).tap()
        waitFor(app.buttons["The Complete Works of Frédéric Chopin, Jeannette Fang"]).tap()
        waitFor(button(containing: "Prelude op. 28 no. 1,")).tap() // FLAC, original

        openPlayer()
        waitForPlayback(past: 2)
        XCTAssertTrue(app.staticTexts["Prelude op. 28 no. 1"].exists)
        attachScreenshot("FLAC playing")

        seekPlayer(to: 0.5)
        let afterSeek = playerPosition() ?? 0
        XCTAssertGreaterThan(afterSeek, 12, "seek to half of a 33 s track")
        waitForPlayback(past: afterSeek + 1)

        app.buttons["Next item"].tap()
        waitFor(app.staticTexts["Prelude op. 28 no. 14"])
        waitForPlayback(past: 1)
        app.buttons["Previous item"].tap()
        if !app.staticTexts["Prelude op. 28 no. 1"].waitForExistence(timeout: 3) {
            app.buttons["Previous item"].tap() // the first press restarts the current item
        }
        waitFor(app.staticTexts["Prelude op. 28 no. 1"])
        waitForPlayback(past: 1)

        knownGap("Lock screen / Now Playing info can't be read from XCUITest on the simulator (MPNowPlayingInfoCenter is not exposed to the UI test runner); device-only check.") {
            XCUIApplication(bundleIdentifier: "com.apple.springboard").staticTexts["Prelude op. 28 no. 1"].exists
        }

        // Gapless pair: let part 1 run out; part 2 follows without a pause.
        closePlayer()
        openAlbum("Our Burning Hearts (gapless AAC)")
        waitFor(button(containing: "Our Burning Hearts (part 1),")).tap()
        openPlayer()
        waitForPlayback(past: 1)
        seekPlayer(to: 0.9)
        waitFor(app.staticTexts["Our Burning Hearts (part 2)"], timeout: 20)
        XCTAssertEqual(app.buttons["player.playPause"].label, "Pause", "part 2 should start by itself")
        waitForPlayback(past: 1)

        closePlayer()

        // A transcoded profile: Settings › Streaming › Music on Wi-Fi = Standard (160 kbps).
        // The first play of an uncached profile is a live encode; the server then completes
        // and caches it, and the next play reads the cached file with byte ranges.
        tab("Settings")
        popToRoot()
        waitFor(app.buttons["settings.streaming"].firstMatch).tap()
        waitFor(app.buttons["streaming.music.wifi"].firstMatch).tap()
        waitFor(app.buttons["Standard"].firstMatch).tap()
        attachScreenshot("streaming quality")
        let account = account("music")
        let trackID = try await musicTrackID("Prelude op. 28 no. 14", account: account)
        let before = try await representation(trackID: trackID, profile: "160", account: account)
        XCTAssertEqual(before?["ready"] as? Bool, false, "160 should start uncached")
        tab("Music")
        openAlbum("The Complete Works of Frédéric Chopin")
        waitFor(button(containing: "Prelude op. 28 no. 14,")).tap()
        openPlayer()
        waitForPlayback(past: 3) // live
        closePlayer()
        try await eventually("160 kbps representation cached", timeout: 120, interval: 3) {
            (try? await self.representation(trackID: trackID, profile: "160", account: account))??["ready"] as? Bool == true
        }
        waitFor(button(containing: "Prelude op. 28 no. 14,")).tap()
        openPlayer()
        seekPlayer(to: 0.5) // cached: byte ranges
        waitForPlayback(past: 17)
    }

    func musicTrackID(_ title: String, account: String) async throws -> String {
        let tracks = try await serverGET(account: account, "/v1/music/tracks?limit=200") as? [String: Any]
        let list = tracks?["tracks"] as? [[String: Any]] ?? []
        return try XCTUnwrap(list.first { $0["title"] as? String == title }?["id"] as? String)
    }

    func representation(trackID: String, profile: String, account: String) async throws -> [String: Any]? {
        let reps = try await serverGET(account: account, "/v1/music/tracks/\(trackID)/representations") as? [String: Any]
        return (reps?["representations"] as? [[String: Any]])?.first { $0["profile"] as? String == profile }
    }
}

/// 3. Audiobook: play, chapters, speed, sleep timer; the position survives a relaunch and
/// reaches the server.
final class E03_Audiobook: LiveE2ETestCase {
    func testPlayControlsAndPositionSurvivesRelaunch() async throws {
        let account = account("book")
        try await signIn(account: account, label: deviceLabel("book"))
        openBook("The Selfish Giant")
        playButton.tap()
        openPlayer()
        waitForPlayback(past: 2)
        seekPlayer(to: 0.6)
        waitForPlayback(past: 300)

        if app.buttons["player.chapters"].exists {
            app.buttons["player.chapters"].tap()
            attachScreenshot("chapters")
            app.buttons["Done"].firstMatch.tap()
        } else {
            knownGap("The Selfish Giant has no chapter marks in this corpus (the server reports 0 chapters), so there is no chapter list to open.") { false }
        }
        let speed = waitFor(app.buttons["player.speed"])
        speed.tap()
        waitFor(app.buttons["1.5×"]).tap()
        XCTAssertEqual(app.buttons["player.speed"].value as? String, "1.5×")
        let sleep = waitFor(app.buttons["player.sleepTimer"])
        sleep.tap()
        let option = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'minutes' OR label CONTAINS[c] 'End of'")).firstMatch
        waitFor(option).tap()
        XCTAssertNotEqual(app.buttons["player.sleepTimer"].value as? String, "Off")
        attachScreenshot("speed and sleep timer")

        app.buttons["player.playPause"].tap() // pause: the position to keep
        let kept = try XCTUnwrap(playerPosition())
        closePlayer()

        // Pushed to the server (progress is keyed by book).
        let bookID = try await bookID("The Selfish Giant", account: account)
        backgroundAndReturn()
        try await eventually("server progress near \(Int(kept)) s", timeout: 90, interval: 3) {
            await self.serverProgress(account: account, bookID: bookID).map { abs($0 - kept) < 15 } ?? false
        }

        // Relaunch: the book resumes where it was.
        app.terminate()
        launch()
        openBook("The Selfish Giant")
        playButton.tap()
        openPlayer()
        let resumed = try XCTUnwrap(playerPosition())
        XCTAssertEqual(resumed, kept, accuracy: 15, "resumed at \(resumed), kept \(kept)")
    }
}

/// 4. Podcast: show → episode, play, queue; mark played and follow.
final class E04_Podcast: LiveE2ETestCase {
    func testEpisodePlayQueueFollow() async throws {
        try await signIn(account: account("podcast"), label: deviceLabel("podcast"))
        openEpisode("Episode 123")
        app.buttons["Play"].firstMatch.tap()
        openPlayer()
        waitForPlayback(past: 2)
        closePlayer()

        openEpisode("Episode 128")
        waitFor(app.buttons["Add to queue"].firstMatch).tap()
        waitFor(app.buttons["Queued"].firstMatch)
        openPlayer()
        app.buttons["player.queue"].tap()
        waitFor(element(containing: "Episode 128"))
        attachScreenshot("queue")
        app.buttons["Done"].firstMatch.tap()
        closePlayer()

        openEpisode("Episode 123")
        knownGap("No 'Mark as Played' control on the episode page or rows (Features); the listening state supports it but no view offers it.") {
            self.button(containing: "Mark as Played").exists || self.button(containing: "Mark Played").exists
        }
        app.navigationBars.buttons["BackButton"].firstMatch.tap()
        knownGap("No Follow / Unfollow control on the show page (Features); /v1/me/follows is not reachable from the UI.") {
            self.button(containing: "Follow").exists
        }
    }
}

/// 5. Two simulators, one account: progress made on one appears on the other after sync.
/// The primary runs first; the secondary checks the primary's position, then moves on.
final class E05_TwoDevices: LiveE2ETestCase {
    func testProgressFollowsTheAccountAcrossDevices() async throws {
        let account = account("shared", shared: true)
        try await signIn(account: account, label: deviceLabel("shared"))
        let bookID = try await bookID("Long Seek Test", account: account)
        let before = await serverProgress(account: account, bookID: bookID)

        openBook("Long Seek Test")
        if role == "secondary" {
            let other = try XCTUnwrap(before, "the primary simulator should have left progress on the server")
            playButton.tap()
            openPlayer()
            let shown = try XCTUnwrap(playerPosition())
            XCTAssertEqual(shown, other, accuracy: 15, "this device resumed at \(shown); the other left \(other)")
            attachScreenshot("resumed from the other device")
        } else {
            playButton.tap()
            openPlayer()
        }
        waitForPlayback(past: 1)
        seekPlayer(to: role == "secondary" ? 0.7 : 0.35)
        waitForPlayback(past: (playerPosition() ?? 0) + 1)
        app.buttons["player.playPause"].tap()
        let kept = try XCTUnwrap(playerPosition())
        closePlayer()
        backgroundAndReturn()
        try await eventually("server has this device's position", timeout: 90, interval: 3) {
            await self.serverProgress(account: account, bookID: bookID).map { abs($0 - kept) < 15 } ?? false
        }

        guard role == "secondary" else { return }

        // A conflicting offline edit: this iPhone moves the book while cut off, the other
        // device (the script's probe of the same account) moves it on the server meanwhile.
        try await setRelay(cut: true)
        openBook("Long Seek Test")
        playButton.tap()
        openPlayer()
        seekPlayer(to: 0.2)
        waitForPlayback(past: (playerPosition() ?? 0) + 1)
        app.buttons["player.playPause"].tap()
        closePlayer()
        try await control("POST", "progress", ["account": account, "book_id": bookID, "position_ms": 90_000])
        try await setRelay(cut: false)
        backgroundAndReturn()
        tab("Settings")
        popToRoot()
        waitFor(app.buttons["settings.sync"].firstMatch).tap()
        if !app.descendants(matching: .any)["sync.progressConflict"].waitForExistence(timeout: 30) {
            waitFor(app.buttons["sync.now"].firstMatch).tap()
        }
        let conflict = waitFor(app.descendants(matching: .any)["sync.progressConflict"], timeout: 60)
        attachScreenshot("progress conflict")
        conflict.tap()
        let keepServer = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'other' OR label CONTAINS[c] 'server' OR label CONTAINS '1:30'")).firstMatch
        waitFor(keepServer).tap()
        XCTAssertTrue(app.descendants(matching: .any)["sync.progressConflict"].waitForNonExistence(timeout: 30), "conflict still listed")
    }

    override func tearDown() async throws {
        try? await setRelay(cut: false)
        try await super.tearDown()
    }
}

/// 6. Downloads: book and episode (album has no download control), offline playback with
/// the server cut off, the storage screen lists them, delete.
final class E06_Downloads: LiveE2ETestCase {
    override func tearDown() async throws {
        try? await setRelay(cut: false)
        try await super.tearDown()
    }

    func testDownloadPlayOfflineAndDelete() async throws {
        try await signIn(account: account("downloads"), label: deviceLabel("downloads"))
        openBook("The Selfish Giant")
        downloadFromDetail()
        openEpisode("Episode 123")
        downloadFromDetail()
        openAlbum("The Complete Works of Frédéric Chopin")
        waitFor(app.buttons["Album Downloads"].firstMatch).tap()
        waitFor(app.buttons["Download Album"].firstMatch).tap()

        tab("Settings")
        popToRoot()
        waitFor(app.buttons["Downloads"].firstMatch).tap()
        let book = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'The Selfish Giant' AND label CONTAINS 'Downloaded'")).firstMatch
        let episode = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Episode 123' AND label CONTAINS 'Downloaded'")).firstMatch
        XCTAssertTrue(book.waitForExistence(timeout: 180), app.debugDescription)
        XCTAssertTrue(episode.waitForExistence(timeout: 180), app.debugDescription)
        for track in ["Prelude op. 28 no. 1", "Prelude op. 28 no. 14", "Prelude op. 28 no. 7, 8"] {
            let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS 'Downloaded'", track)).firstMatch
            XCTAssertTrue(scrollTo(row).exists, "\(track) not downloaded")
        }
        attachScreenshot("storage screen")
        popToRoot()

        // Airplane-equivalent: the relay in front of the API refuses every connection.
        try await setRelay(cut: true)
        openBook("The Selfish Giant")
        playButton.tap()
        openPlayer()
        waitForPlayback(past: 3)
        closePlayer()
        openEpisode("Episode 123")
        app.buttons["Play"].firstMatch.tap()
        openPlayer()
        waitForPlayback(past: 3)
        app.buttons["player.playPause"].tap()
        closePlayer()
        openAlbum("The Complete Works of Frédéric Chopin")
        waitFor(button(containing: "Prelude op. 28 no. 7, 8,")).tap()
        openPlayer()
        waitForPlayback(past: 3)
        app.buttons["player.playPause"].tap()
        closePlayer()
        try await setRelay(cut: false)

        tab("Settings")
        popToRoot()
        waitFor(app.buttons["Downloads"].firstMatch).tap()
        for row in [book, episode] {
            scrollTo(row).swipeLeft()
            waitFor(app.buttons["Remove"].firstMatch).tap()
        }
        XCTAssertTrue(book.waitForNonExistence(timeout: 10) && episode.waitForNonExistence(timeout: 10))
        let removeAll = app.buttons["storage.removeAll"].firstMatch
        scrollTo(removeAll).tap()
        waitFor(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Remove All'")).element(boundBy: app.buttons.matching(NSPredicate(format: "label CONTAINS 'Remove All'")).count - 1)).tap()
        waitFor(app.staticTexts["Nothing downloaded yet."], timeout: 20)
    }
}

/// 7. A second account with only the audiobook library sees only audiobooks.
final class E07_Grants: LiveE2ETestCase {
    func testRestrictedAccountSeesOnlyItsLibraries() async throws {
        try await signIn(account: account("books-only"), label: deviceLabel("grants"), grants: ["books-main"])
        tab("Audiobooks")
        waitFor(button(containing: "Oscar Wilde,"), timeout: 60)
        tab("Music")
        XCTAssertFalse(button(containing: "Artists,").waitForExistence(timeout: 5), "music is not granted")
        tab("Podcasts")
        XCTAssertFalse(button(containing: "LibriVox Community Podcast,").exists, "podcasts are not granted")
        attachScreenshot("podcasts not granted")
    }
}

/// 8. The operator revokes the device: the app signs out and erases its downloads.
final class E08_Revocation: LiveE2ETestCase {
    func testRevokedDeviceSignsOutAndErasesDownloads() async throws {
        let account = account("revoke")
        let label = deviceLabel("revoke")
        try await signIn(account: account, label: label)
        openEpisode("Episode 129")
        downloadFromDetail()
        tab("Settings")
        popToRoot()
        waitFor(app.buttons["Downloads"].firstMatch).tap()
        waitFor(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Episode 129' AND label CONTAINS 'Downloaded'")).firstMatch, timeout: 180)
        popToRoot()

        let revoked = try await control("POST", "revoke", ["account": account, "device_uri": "urn:neptone:device:\(label)"])["revoked"] as? [String]
        XCTAssertEqual(revoked?.count, 1)
        backgroundAndReturn()
        tab("Settings")
        popToRoot()
        waitFor(app.buttons["NeptoneD"].firstMatch).tap()
        waitFor(app.buttons["signInToNeptoneD"], timeout: 60)
        attachScreenshot("signed out after revocation")
        popToRoot()
        waitFor(app.buttons["Downloads"].firstMatch).tap()
        waitFor(app.staticTexts["Nothing downloaded yet."], timeout: 20)
    }
}

/// 9. Account disabled: the app says so; re-enabled: it recovers.
final class E09_AccountDisabled: LiveE2ETestCase {
    override func tearDown() async throws {
        try? await control("POST", "account", ["account": account("disable"), "disabled": false])
        try await super.tearDown()
    }

    func testDisabledThenReenabled() async throws {
        let account = account("disable")
        try await signIn(account: account, label: deviceLabel("disable"))
        tab("Audiobooks")
        waitFor(button(containing: "Oscar Wilde,"), timeout: 60)
        try await control("POST", "account", ["account": account, "disabled": true])
        backgroundAndReturn()
        tab("Settings")
        popToRoot()
        waitFor(app.buttons["NeptoneD"].firstMatch).tap()
        waitFor(app.descendants(matching: .any)["account.disabled"], timeout: 60)
        attachScreenshot("account disabled")
        try await control("POST", "account", ["account": account, "disabled": false])
        backgroundAndReturn()
        XCTAssertTrue(app.descendants(matching: .any)["account.disabled"].waitForNonExistence(timeout: 60), "still shown as disabled")
        tab("Audiobooks")
        popToRoot()
        waitFor(button(containing: "Oscar Wilde,"), timeout: 30)
    }
}

/// 10. The server restarts mid-playback: playback keeps going and seeking still works.
final class E10_ServerRestart: LiveE2ETestCase {
    func testPlaybackSurvivesServerRestart() async throws {
        try await signIn(account: account("restart"), label: deviceLabel("restart"))
        openEpisode("Episode 128")
        app.buttons["Play"].firstMatch.tap()
        openPlayer()
        waitForPlayback(past: 2)
        let before = playerPosition() ?? 0
        try await control("POST", "api", ["action": "restart"])
        waitForPlayback(past: before + 10, timeout: 90)
        seekPlayer(to: 0.8) // needs the server again
        let target = playerPosition() ?? 0
        XCTAssertGreaterThan(target, 900)
        waitForPlayback(past: target + 2, timeout: 60)
    }
}

/// 11. A forced certificate renewal (debug hook): the server issues a new leaf and the app
/// carries on.
final class E11_Renewal: LiveE2ETestCase {
    func testForcedRenewalKeepsWorking() async throws {
        let account = account("renew")
        let label = deviceLabel("renew")
        try await signIn(account: account, label: label)
        func device() async throws -> [String: Any] {
            let devices = try await control("GET", "devices", query: ["account": account])["devices"] as? [[String: Any]] ?? []
            return try XCTUnwrap(devices.first { $0["uri"] as? String == "urn:neptone:device:\(label)" })
        }
        let before = try await device()
        app.terminate()
        app.launchArguments = ["-e2eForceRenewal", "YES"]
        app.launch()
        try await eventually("server shows a renewed certificate", timeout: 60, interval: 2) {
            let now = try await device()
            return (now["not_after"] as? Double ?? 0) > (before["not_after"] as? Double ?? 0) && (now["renewal_pending"] as? Bool) == false
        }
        openEpisode("Episode 129")
        app.buttons["Play"].firstMatch.tap()
        openPlayer()
        waitForPlayback(past: 2)
    }
}

/// 12. A weak (classical-TLS) enrollment endpoint is refused with a clear error, and the
/// code never reaches it.
final class E12_WeakServer: LiveE2ETestCase {
    func testClassicalTLSEnrollmentIsRefused() async throws {
        let weak = try await control("POST", "weak-enroll", ["account": account("weak")])
        let text = try XCTUnwrap(weak["qr"] as? String)
        let hitsBefore = try await control("GET", "weak-hits")
        launch(enrollment: text)
        signOutIfNeeded()
        waitFor(app.buttons["NeptoneD"].firstMatch).tap()
        waitFor(app.buttons["signInToNeptoneD"]).tap()
        waitFor(app.buttons["signInContinue"]).tap()
        waitFor(app.buttons["signInConfirm"], timeout: 15).tap()
        let error = waitFor(app.descendants(matching: .any)["signInError"], timeout: 30)
        attachScreenshot("weak server refused")
        XCTAssertFalse(error.label.isEmpty)
        let hits = try await control("GET", "weak-hits")
        XCTAssertGreaterThan(hits["attempts"] as? Int ?? 0, hitsBefore["attempts"] as? Int ?? 0, "the app never tried the endpoint")
        XCTAssertEqual(hits["handshakes"] as? Int, hitsBefore["handshakes"] as? Int, "a classical handshake completed")
        XCTAssertEqual(hits["app_bytes"] as? Int, 0, "bytes reached the weak server")
    }
}
