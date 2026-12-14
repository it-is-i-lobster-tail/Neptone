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
        try tab("Music")
        try waitFor(button(containing: "Artists,"), timeout: 60)
        XCTAssertTrue(button(containing: "Albums,").exists)
        attachScreenshot("music")
        try tab("Podcasts")
        try seek(button(startingWith: "LibriVox Community Podcast,"))
        attachScreenshot("podcasts")
        try tab("Audiobooks")
        try seek(button(startingWith: "Oscar Wilde,"))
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
        // The original first (the Wi-Fi default may be a transcode).
        try setMusicStreamingOnWiFi("label == 'Original' OR label BEGINSWITH 'Original'")
        try tab("Music")
        popToRoot()
        try waitFor(button(containing: "Artists,"), timeout: 60).tap()
        try waitFor(button(containing: "Jeannette Fang,")).tap()
        try waitFor(app.buttons["The Complete Works of Frédéric Chopin, Jeannette Fang"]).tap()
        try waitFor(button(containing: "Prelude op. 28 no. 1,")).tap() // FLAC, original

        try openPlayer()
        try waitForPlayback(past: 2)
        XCTAssertTrue(app.staticTexts["Prelude op. 28 no. 1"].exists)
        attachScreenshot("FLAC playing")

        try seekPlayer(to: 0.5)
        let afterSeek = playerPosition() ?? 0
        XCTAssertGreaterThan(afterSeek, 12, "seek to half of a 33 s track")
        try waitForPlayback(past: afterSeek + 1)

        app.buttons["Next item"].tap()
        try waitFor(app.staticTexts["Prelude op. 28 no. 14"])
        try waitForPlayback(past: 1)
        app.buttons["Previous item"].tap()
        if !app.staticTexts["Prelude op. 28 no. 1"].waitForExistence(timeout: 3) {
            app.buttons["Previous item"].tap() // the first press restarts the current item
        }
        try waitFor(app.staticTexts["Prelude op. 28 no. 1"])
        try waitForPlayback(past: 1)

        // The debug hook reads the OS metadata after publication. SpringBoard
        // rendering and remote controls still need a locked physical device.
        try await eventually("Now Playing metadata for the previous track", timeout: 5, interval: 0.25) {
            self.app.buttons["player.playPause"].value as? String == "Prelude op. 28 no. 1 • Jeannette Fang • playing"
        }
        knownGap("Verify the lock screen presentation on a physical device. The simulator cannot expose the locked UI to XCUITest.") {
            XCUIApplication(bundleIdentifier: "com.apple.springboard").staticTexts["Prelude op. 28 no. 1"].exists
        }

        // Gapless pair: let part 1 run out; part 2 follows without a pause.
        closePlayer()
        try openAlbum("Our Burning Hearts (gapless AAC)")
        try waitFor(button(containing: "Our Burning Hearts (part 1),")).tap()
        try openPlayer()
        try waitForPlayback(past: 1)
        try seekPlayer(to: 0.9)
        try waitFor(app.staticTexts["Our Burning Hearts (part 2)"], timeout: 20)
        XCTAssertEqual(app.buttons["player.playPause"].label, "Pause", "part 2 should start by itself")
        try waitForPlayback(past: 1)

        closePlayer()

        // A transcoded profile: Settings › Streaming › Music on Wi-Fi = Standard (160 kbps).
        // The first play of an uncached profile is a live encode; the server then completes
        // and caches it, and the next play reads the cached file with byte ranges.
        // The fixed choice reads "Standard · 160 kbps", the server's ladder "160 kbps · Opus".
        try setMusicStreamingOnWiFi("label CONTAINS '160 kbps'")
        attachScreenshot("streaming quality")
        let account = account("music")
        // The stack and its cache are shared by both simulators (and playback may run on into
        // the next tracks), so pick an album track whose 160 kbps representation is not cached.
        // The corpus has the same prelude titles in more than one library: resolve them in the
        // album the UI opens.
        let album = "The Complete Works of Frédéric Chopin"
        var transcoded = "", trackID = ""
        for title in ["Prelude op. 28 no. 14", "Prelude op. 28 no. 1", "Prelude op. 28 no. 7, 8"] {
            let id = try await musicTrackID(title, album: album, account: account)
            if try await representation(trackID: id, profile: "160", account: account)?["ready"] as? Bool == false {
                transcoded = title
                trackID = id
                break
            }
        }
        XCTAssertFalse(transcoded.isEmpty, "every album track's 160 kbps representation was already cached")
        if transcoded.isEmpty {
            transcoded = "Prelude op. 28 no. 14"
            trackID = try await musicTrackID(transcoded, album: album, account: account)
        }
        try tab("Music")
        try openAlbum(album)
        try waitFor(button(startingWith: transcoded + ",")).tap()
        try openPlayer()
        try waitForPlayback(past: 3) // live
        closePlayer()
        let cached = (try? await eventually("160 kbps representation cached", timeout: 120, interval: 3) {
            (try? await self.representation(trackID: trackID, profile: "160", account: account))??["ready"] as? Bool == true
        }) != nil
        XCTAssertTrue(cached, "after a live play the 160 kbps representation of \(transcoded) (\(trackID)) becomes ready")
        try waitFor(button(startingWith: transcoded + ",")).tap()
        try openPlayer()
        try seekPlayer(to: 0.5) // cached: byte ranges
        try waitForPlayback(past: 17)
    }

    /// The id of the track titled `title` in the album titled `album` (exact matches).
    func musicTrackID(_ title: String, album: String, account: String) async throws -> String {
        var cursor = ""
        var albumID: String?
        repeat {
            let query = cursor.isEmpty ? "" : "&cursor=\(cursor)"
            let page = try await serverGET(account: account, "/v1/albums?limit=100" + query) as? [String: Any]
            albumID = (page?["albums"] as? [[String: Any]] ?? []).first { $0["title"] as? String == album }?["id"] as? String
            cursor = page?["next_cursor"] as? String ?? ""
        } while albumID == nil && !cursor.isEmpty
        let id = try XCTUnwrap(albumID, "album \(album)")
        let detail = try await serverGET(account: account, "/v1/albums/\(id)") as? [String: Any]
        let tracks = detail?["tracks"] as? [[String: Any]] ?? []
        return try XCTUnwrap(tracks.first { $0["title"] as? String == title }?["id"] as? String, "\(title) in \(album)")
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
        try openBook("The Selfish Giant")
        playButton.tap()
        try openPlayer()
        try waitForPlayback(past: 2)
        try seekPlayer(to: 0.6)
        try waitForPlayback(past: 300)

        if app.buttons["player.chapters"].exists {
            app.buttons["player.chapters"].tap()
            attachScreenshot("chapters")
            app.buttons["Done"].firstMatch.tap()
        } else {
            knownGap("The Selfish Giant has no chapter marks in this corpus (the server reports 0 chapters), so there is no chapter list to open.") { false }
        }
        // The smaller simulator can spend a minute waiting for a menu
        // animation to settle while the playback timeline is advancing.
        // Pause before opening menus so the book cannot end under the picker.
        let transport = try waitFor(app.buttons["player.playPause"])
        transport.tap()
        try await eventually("paused before changing playback options", timeout: 8, interval: 0.25) {
            transport.label == "Play"
        }
        let paused = try XCTUnwrap(playerPosition())
        let speed = try waitFor(app.buttons["player.speed"])
        speed.tap()
        try waitFor(app.buttons["1.5×"]).tap()
        try await eventually("speed menu closed at 1.5×", timeout: 8, interval: 0.25) {
            speed.isHittable && speed.value as? String == "1.5×"
        }
        let sleep = try waitFor(app.buttons["player.sleepTimer"])
        sleep.tap()
        try waitFor(app.buttons["15 Minutes"]).tap()
        try await eventually("sleep timer set to 15 minutes", timeout: 8, interval: 0.25) {
            sleep.isHittable && sleep.value as? String == "15 min"
        }
        attachScreenshot("speed and sleep timer")

        transport.tap()
        try waitForPlayback(past: paused + 2)
        transport.tap()
        try await eventually("paused for relaunch", timeout: 8, interval: 0.25) {
            transport.label == "Play"
        }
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
        try openBook("The Selfish Giant")
        playButton.tap()
        try openPlayer()
        let resumed = try XCTUnwrap(playerPosition())
        XCTAssertEqual(resumed, kept, accuracy: 15, "resumed at \(resumed), kept \(kept)")
    }
}

/// 4. Podcast: show → episode, play, queue; mark played and follow.
final class E04_Podcast: LiveE2ETestCase {
    func testEpisodePlayQueueFollow() async throws {
        try await signIn(account: account("podcast"), label: deviceLabel("podcast"))
        try openEpisode("Episode 123")
        app.buttons["Play"].firstMatch.tap()
        try openPlayer()
        try waitForPlayback(past: 2)
        closePlayer()

        try openEpisode("Episode 128")
        let upNext = try waitFor(app.buttons["detail.upNext"].firstMatch)
        upNext.tap()
        try eventuallyLabel(upNext, contains: "In Up Next")
        try openPlayer()
        app.buttons["player.queue"].tap()
        try waitFor(element(containing: "Episode 128"))
        attachScreenshot("queue")
        app.buttons["Done"].firstMatch.tap()
        closePlayer()

        // Mark as played: the Play button's context menu, then the server's episode state.
        let account = account("podcast")
        try openEpisode("Episode 129")
        playButton.press(forDuration: 1.2)
        try waitFor(app.buttons["Mark as Played"].firstMatch).tap()
        backgroundAndReturn() // the outbox is sent on the next sync; activation starts one
        try await eventually("Episode 129 read on the server", timeout: 60, interval: 2) {
            try await self.episode("Episode 129", account: account)?["read"] as? Bool == true
        }
        playButton.press(forDuration: 1.2)
        try waitFor(app.buttons["Mark as Unplayed"].firstMatch)
        app.tap() // dismiss the menu
        attachScreenshot("marked played")

        // Follow from the show page; the server's show lists it as followed, then unfollow.
        app.buttons["BackButton"].firstMatch.tap()
        let follow = try waitFor(app.buttons["show.follow"].firstMatch)
        let wasFollowed = follow.label.hasPrefix("Unfollow")
        follow.tap()
        backgroundAndReturn()
        try await eventually("show follow state changed on the server", timeout: 60, interval: 2) {
            try await self.show("LibriVox Community Podcast", account: account)?["followed"] as? Bool == !wasFollowed
        }
        try waitFor(app.buttons["show.follow"].firstMatch).tap()
        backgroundAndReturn()
        try await eventually("show follow state restored on the server", timeout: 60, interval: 2) {
            try await self.show("LibriVox Community Podcast", account: account)?["followed"] as? Bool == wasFollowed
        }
    }

    func show(_ title: String, account: String) async throws -> [String: Any]? {
        let shows = try await serverGET(account: account, "/v1/shows") as? [String: Any]
        return (shows?["shows"] as? [[String: Any]])?.first { $0["title"] as? String == title }
    }

    func episode(_ prefix: String, account: String) async throws -> [String: Any]? {
        guard let id = try await show("LibriVox Community Podcast", account: account)?["id"] as? String else { return nil }
        let episodes = try await serverGET(account: account, "/v1/shows/\(id)/episodes") as? [String: Any]
        return (episodes?["episodes"] as? [[String: Any]])?.first { ($0["title"] as? String)?.hasPrefix(prefix) == true }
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

        try openBook("Long Seek Test")
        if role == "secondary" {
            let other = try XCTUnwrap(before, "the primary simulator should have left progress on the server")
            playButton.tap()
            try openPlayer()
            let shown = try XCTUnwrap(playerPosition())
            XCTAssertEqual(shown, other, accuracy: 15, "this device resumed at \(shown); the other left \(other)")
            attachScreenshot("resumed from the other device")
        } else {
            playButton.tap()
            try openPlayer()
        }
        try waitForPlayback(past: 1)
        try seekPlayer(to: role == "secondary" ? 0.7 : 0.35)
        try waitForPlayback(past: (playerPosition() ?? 0) + 1)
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
        try openBook("Long Seek Test")
        playButton.tap()
        try openPlayer()
        try seekPlayer(to: 0.2)
        try waitForPlayback(past: (playerPosition() ?? 0) + 1)
        app.buttons["player.playPause"].tap()
        closePlayer()
        try await control("POST", "progress", ["account": account, "book_id": bookID, "position_ms": 90_000])
        try await setRelay(cut: false)
        backgroundAndReturn()
        try tab("Settings")
        popToRoot()
        try waitFor(app.buttons["settings.sync"].firstMatch).tap()
        if !app.descendants(matching: .any).matching(identifier: "sync.progressConflict").firstMatch.waitForExistence(timeout: 30) {
            try waitFor(app.buttons["sync.now"].firstMatch).tap()
        }
        let conflict = try waitFor(app.descendants(matching: .any).matching(identifier: "sync.progressConflict").firstMatch, timeout: 60)
        attachScreenshot("progress conflict")
        conflict.tap()
        let keepServer = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'other' OR label CONTAINS[c] 'server' OR label CONTAINS '1:30'")).firstMatch
        try waitFor(keepServer).tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "sync.progressConflict").firstMatch.waitForNonExistence(timeout: 30), "conflict still listed")
    }

    override func tearDown() async throws {
        try? await setRelay(cut: false)
        try await super.tearDown()
    }
}

/// 6. Downloads: book and episode (album has no download control), offline playback with
/// the server cut off, including after a relaunch that can't reach it (downloads have no
/// offline time limit), the storage screen lists them, delete.
final class E06_Downloads: LiveE2ETestCase {
    override func tearDown() async throws {
        try? await setRelay(cut: false)
        try await super.tearDown()
    }

    func testDownloadPlayOfflineAndDelete() async throws {
        try await signIn(account: account("downloads"), label: deviceLabel("downloads"))
        try openBook("The Selfish Giant")
        try downloadFromDetail()
        try openEpisode("Episode 123")
        try downloadFromDetail()
        try openAlbum("The Complete Works of Frédéric Chopin")
        try waitFor(app.buttons["Album Downloads"].firstMatch).tap()
        try waitFor(app.buttons["Download Album"].firstMatch).tap()

        try tab("Settings")
        popToRoot()
        try waitFor(app.buttons["Downloads"].firstMatch).tap()
        // The list of downloads is the page's last section.
        for _ in 0..<6 { app.swipeUp(velocity: .fast) }
        let book = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'The Selfish Giant' AND label CONTAINS 'Downloaded'")).firstMatch
        let episode = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Episode 123' AND label CONTAINS 'Downloaded'")).firstMatch
        XCTAssertTrue(book.waitForExistence(timeout: 180), app.debugDescription)
        XCTAssertTrue(episode.waitForExistence(timeout: 180), app.debugDescription)
        for track in ["Prelude op. 28 no. 1", "Prelude op. 28 no. 14", "Prelude op. 28 no. 7, 8"] {
            let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS 'Downloaded'", track)).firstMatch
            XCTAssertTrue(try scrollTo(row).exists, "\(track) not downloaded")
        }
        attachScreenshot("storage screen")
        popToRoot()

        // Airplane-equivalent: the relay in front of the API refuses every connection.
        try await setRelay(cut: true)
        try openBook("The Selfish Giant")
        playButton.tap()
        try openPlayer()
        try waitForPlayback(past: 3)
        closePlayer()
        try openEpisode("Episode 123")
        app.buttons["Play"].firstMatch.tap()
        try openPlayer()
        try waitForPlayback(past: 3)
        app.buttons["player.playPause"].tap()
        closePlayer()
        try openAlbum("The Complete Works of Frédéric Chopin")
        try waitFor(button(containing: "Prelude op. 28 no. 7, 8,")).tap()
        try openPlayer()
        try waitForPlayback(past: 3)
        app.buttons["player.playPause"].tap()
        closePlayer()

        // A cold launch that can't reach the server: still only "unreachable", and the
        // downloads still play.
        launch()
        try tab("Settings")
        popToRoot()
        try waitFor(app.buttons["Sync"].firstMatch).tap()
        try waitFor(app.descendants(matching: .any)["sync.status.unreachable"], timeout: 60)
        attachScreenshot("relaunched offline")
        popToRoot()
        try openBook("The Selfish Giant")
        playButton.tap()
        try openPlayer()
        try waitForPlayback(past: 3)
        app.buttons["player.playPause"].tap()
        closePlayer()
        try await setRelay(cut: false)

        try tab("Settings")
        popToRoot()
        try waitFor(app.buttons["Downloads"].firstMatch).tap()
        for row in [book, episode] {
            try scrollTo(row).swipeLeft()
            try waitFor(app.buttons["Remove"].firstMatch).tap()
        }
        XCTAssertTrue(book.waitForNonExistence(timeout: 10) && episode.waitForNonExistence(timeout: 10))
        let removeAll = app.buttons["storage.removeAll"].firstMatch
        for _ in 0..<6 where !(removeAll.exists && removeAll.isHittable) { app.swipeDown(velocity: .slow) }
        try scrollTo(removeAll).tap()
        // The dialog's own button: matching "Remove All" by label could pick the storage row's
        // button again (now covered by the dialog), and then nothing was erased.
        try waitFor(app.buttons["storage.confirmRemoveAll"].firstMatch).tap()
        try expectNoDownloads()
    }
}

/// 7. A second account with only the audiobook library sees only audiobooks.
final class E07_Grants: LiveE2ETestCase {
    func testRestrictedAccountSeesOnlyItsLibraries() async throws {
        try await signIn(account: account("books-only"), label: deviceLabel("grants"), grants: ["books-main"])
        try tab("Audiobooks")
        try seek(button(startingWith: "Oscar Wilde,"))
        try tab("Music")
        XCTAssertFalse(button(containing: "Artists,").waitForExistence(timeout: 5), "music is not granted")
        try tab("Podcasts")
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
        try openEpisode("Episode 129")
        try downloadFromDetail()
        try tab("Settings")
        popToRoot()
        try waitFor(app.buttons["Downloads"].firstMatch).tap()
        for _ in 0..<6 { app.swipeUp(velocity: .fast) }
        try waitFor(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Episode 129' AND label CONTAINS 'Downloaded'")).firstMatch, timeout: 180)
        popToRoot()

        let revoked = try await control("POST", "revoke", ["account": account, "device_uri": "urn:neptone:device:\(label)"])["revoked"] as? [String]
        XCTAssertEqual(revoked?.count, 1)
        backgroundAndReturn()
        try tab("Settings")
        popToRoot()
        try waitFor(app.buttons["NeptoneD"].firstMatch).tap()
        try waitFor(app.buttons["signInToNeptoneD"], timeout: 60)
        attachScreenshot("signed out after revocation")
        popToRoot()
        try waitFor(app.buttons["Downloads"].firstMatch).tap()
        try expectNoDownloads()
    }
}

/// 9. Account disabled: the app says so; re-enabled: it recovers.
final class E09_AccountDisabled: LiveE2ETestCase {
    override func tearDown() async throws {
        _ = try? await control("POST", "account", ["account": account("disable"), "disabled": false])
        try await super.tearDown()
    }

    func testDisabledThenReenabled() async throws {
        let account = account("disable")
        try await signIn(account: account, label: deviceLabel("disable"))
        try tab("Audiobooks")
        try seek(button(startingWith: "Oscar Wilde,"))
        try await control("POST", "account", ["account": account, "disabled": true])
        backgroundAndReturn()
        try tab("Settings")
        popToRoot()
        try waitFor(app.buttons["NeptoneD"].firstMatch).tap()
        try waitFor(app.descendants(matching: .any).matching(identifier: "account.disabled").firstMatch, timeout: 60)
        attachScreenshot("account disabled")
        try await control("POST", "account", ["account": account, "disabled": false])
        backgroundAndReturn()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "account.disabled").firstMatch.waitForNonExistence(timeout: 60), "still shown as disabled")
        try tab("Audiobooks")
        popToRoot()
        try seek(button(startingWith: "Oscar Wilde,"))
    }
}

/// 10. The server restarts mid-playback: playback keeps going and seeking still works.
final class E10_ServerRestart: LiveE2ETestCase {
    func testPlaybackSurvivesServerRestart() async throws {
        try await signIn(account: account("restart"), label: deviceLabel("restart"))
        try openEpisode("Episode 128")
        app.buttons["Play"].firstMatch.tap()
        try openPlayer()
        try waitForPlayback(past: 2)
        let before = playerPosition() ?? 0
        try await control("POST", "api", ["action": "restart"])
        try waitForPlayback(past: before + 10, timeout: 90)
        try seekPlayer(to: 0.8) // needs the server again
        let target = playerPosition() ?? 0
        XCTAssertGreaterThan(target, 900)
        try waitForPlayback(past: target + 2, timeout: 60)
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
        try openEpisode("Episode 129")
        app.buttons["Play"].firstMatch.tap()
        try openPlayer()
        try waitForPlayback(past: 2)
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
        try signOutIfNeeded()
        try waitFor(app.buttons["NeptoneD"].firstMatch).tap()
        try waitFor(app.buttons["signInToNeptoneD"]).tap()
        try waitFor(app.buttons["signInContinue"]).tap()
        try waitFor(app.buttons["signInConfirm"], timeout: 15).tap()
        let error = try waitFor(app.staticTexts.matching(identifier: "signInError").firstMatch, timeout: 30)
        attachScreenshot("weak server refused")
        XCTAssertFalse(error.label.isEmpty)
        let hits = try await control("GET", "weak-hits")
        XCTAssertGreaterThan(hits["attempts"] as? Int ?? 0, hitsBefore["attempts"] as? Int ?? 0, "the app never tried the endpoint")
        XCTAssertEqual(hits["handshakes"] as? Int, hitsBefore["handshakes"] as? Int, "a classical handshake completed")
        XCTAssertEqual(hits["app_bytes"] as? Int, 0, "bytes reached the weak server")
    }
}
