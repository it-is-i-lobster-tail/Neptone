import XCTest

/// The end-to-end suite: the real app (live store, Keychain, transport, no fakes) against the
/// NeptoneD compose stack that `E2E/run.sh` starts. The only test hook is the debug
/// `-enrollmentPayload` launch argument, which pre-fills the sign-in field because the
/// simulator has no camera. Operator actions go through `E2E/control.py`
/// (`TEST_RUNNER_E2E_CONTROL`). Skipped without it.
@MainActor
class LiveE2ETestCase: XCTestCase {
    var app: XCUIApplication!
    /// "primary" or "secondary": which simulator of the pair this run is on.
    var role: String { ProcessInfo.processInfo.environment["E2E_ROLE"] ?? "primary" }
    var runID: String { ProcessInfo.processInfo.environment["E2E_RUN"] ?? "local" }

    static var control: URL? {
        ProcessInfo.processInfo.environment["E2E_CONTROL"].flatMap(URL.init(string:))
    }

    override func setUp() async throws {
        guard Self.control != nil else { throw XCTSkip("no E2E control endpoint (run E2E/run.sh)") }
        continueAfterFailure = false
        app = XCUIApplication()
    }

    override func tearDown() async throws {
        if let app, app.state == .runningForeground {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "\(name) final"
            shot.lifetime = .keepAlways
            add(shot)
        }
    }

    // MARK: Control

    struct ControlError: Error, CustomStringConvertible { var description: String }

    @discardableResult
    func control(_ method: String, _ path: String, _ body: [String: Any]? = nil, query: [String: String] = [:]) async throws -> [String: Any] {
        var components = URLComponents(url: Self.control!.appending(path: path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.timeoutInterval = 300
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let object = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw ControlError(description: "\(method) \(path): \(object["error"] ?? String(decoding: data, as: UTF8.self))")
        }
        return object
    }

    /// An account name for this run and simulator, so scenarios don't disturb each other.
    func account(_ scenario: String, shared: Bool = false) -> String {
        let base = "e2e-\(runID)-\(scenario)"
        return shared ? base : "\(base)-\(role == "primary" ? "p" : "s")"
    }

    /// A fresh enrollment code (device label `label`, so the device URI is known).
    func enrollmentText(account: String, label: String, grants: [String]? = nil) async throws -> String {
        var body: [String: Any] = ["account": account, "device": label]
        if let grants { body["grants"] = grants }
        let reply = try await control("POST", "enroll", body)
        return try XCTUnwrap(reply["qr"] as? String)
    }

    func deviceLabel(_ scenario: String) -> String {
        "ios-\(role.prefix(1))-\(scenario)-\(Int(Date().timeIntervalSince1970) % 100_000_000)"
    }

    /// Reads a server route as the account (through a probe device the script owns).
    func serverGET(account: String, _ path: String) async throws -> Any? {
        try await control("GET", "server", query: ["account": account, "path": path])["body"]
    }

    func bookID(_ title: String, account: String) async throws -> String {
        let books = try await serverGET(account: account, "/v1/books") as? [String: Any]
        let list = books?["books"] as? [[String: Any]] ?? []
        return try XCTUnwrap(list.first { $0["title"] as? String == title }?["id"] as? String)
    }

    /// The server's saved position in a book (`BookProgress.position_ms`), nil if none.
    func serverProgress(account: String, bookID: String) async -> TimeInterval? {
        guard let progress = try? await serverGET(account: account, "/v1/me/progress/\(bookID)") as? [String: Any],
              let ms = progress["position_ms"] as? Double else { return nil }
        return ms / 1000
    }

    func setRelay(cut: Bool) async throws { try await control("POST", "relay", ["cut": cut]) }

    // MARK: App

    /// Launches the live app with `text` ready to paste into the sign-in field.
    func launch(enrollment text: String? = nil) {
        app.terminate()
        app.launchArguments = text.map { ["-enrollmentPayload", $0] } ?? []
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 20), "app did not launch")
    }

    /// Signs out if a previous run left the app signed in.
    func signOutIfNeeded() {
        tab("Settings")
        waitFor(app.buttons["NeptoneD"].firstMatch).tap()
        if app.buttons["Sign Out"].waitForExistence(timeout: 3) {
            app.buttons["Sign Out"].tap()
            waitFor(app.sheets.buttons["Sign Out"].firstMatch).tap()
        }
        waitFor(app.buttons["signInToNeptoneD"], timeout: 15)
        app.navigationBars.buttons.firstMatch.tap()
    }

    /// Clean start, then sign in by pasting the enrollment text (pre-filled), confirm the
    /// server, and wait until the account page shows the server.
    func signIn(account: String, label: String, grants: [String]? = nil) async throws {
        let text = try await enrollmentText(account: account, label: label, grants: grants)
        launch(enrollment: text)
        signOutIfNeeded()
        waitFor(app.buttons["NeptoneD"].firstMatch).tap()
        waitFor(app.buttons["signInToNeptoneD"]).tap()
        waitFor(app.buttons["signInContinue"]).tap()
        let confirm = waitFor(app.buttons["signInConfirm"], timeout: 15)
        attachScreenshot("confirm server")
        confirm.tap()
        waitFor(app.buttons["Sign Out"], timeout: 30)
        app.navigationBars.buttons.firstMatch.tap()
    }

    func tab(_ name: String) {
        let button = app.tabBars.buttons[name].firstMatch
        waitFor(button).tap()
    }

    func element(containing text: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@", text, text))
            .firstMatch
    }

    func button(containing text: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", text)).firstMatch
    }

    @discardableResult
    func waitFor(_ element: XCUIElement, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        if !element.waitForExistence(timeout: timeout) {
            attachScreenshot("missing element")
            XCTFail("Missing \(element)\n\(app.debugDescription.prefix(6000))", file: file, line: line)
        }
        return element
    }

    /// Scrolls the frontmost scroll view until `element` is hittable.
    @discardableResult
    func scrollTo(_ element: XCUIElement, maxSwipes: Int = 12, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        for _ in 0..<maxSwipes where !(element.exists && element.isHittable) {
            app.swipeUp(velocity: .slow)
        }
        return waitFor(element, timeout: 2, file: file, line: line)
    }

    func attachScreenshot(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// A check for something the app doesn't offer yet: recorded as an expected failure with
    /// the reason (becomes an unexpected pass, and so visible, once it exists). Expected
    /// failures must not stop the test, so this runs with continueAfterFailure on.
    func knownGap(_ reason: String, _ check: () -> Bool) {
        let saved = continueAfterFailure
        continueAfterFailure = true
        XCTExpectFailure(reason) { XCTAssertTrue(check(), reason) }
        continueAfterFailure = saved
    }

    // MARK: Navigation

    func openAlbum(_ title: String) {
        tab("Music")
        popToRoot()
        waitFor(button(containing: "Albums,"), timeout: 60).tap()
        scrollTo(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title + ",")).firstMatch).tap()
    }

    func openBook(_ title: String, author: String = "Oscar Wilde") {
        tab("Audiobooks")
        popToRoot()
        waitFor(button(containing: author + ","), timeout: 60).tap()
        scrollTo(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title + ",")).firstMatch).tap()
        waitFor(app.buttons["Play"].firstMatch.exists ? app.buttons["Play"].firstMatch : button(containing: "Resume"))
    }

    func openEpisode(_ prefix: String, show: String = "LibriVox Community Podcast") {
        tab("Podcasts")
        popToRoot()
        waitFor(button(containing: show + ","), timeout: 60).tap()
        scrollTo(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch).tap()
        waitFor(app.buttons["Play"].firstMatch)
    }

    /// Back to the tab's root (the tab's own navigation stack).
    func popToRoot() {
        for _ in 0..<6 {
            let back = app.navigationBars.buttons["BackButton"].firstMatch
            guard back.exists, back.isHittable else { return }
            back.tap()
        }
    }

    /// The detail screen's Play (or Resume) button.
    var playButton: XCUIElement {
        let play = app.buttons["Play"].firstMatch
        return play.exists ? play : button(containing: "Resume")
    }

    /// Long-press Play on a book or episode page and pick Download.
    func downloadFromDetail() {
        playButton.press(forDuration: 1.2)
        waitFor(app.buttons["Download"].firstMatch).tap()
    }

    /// Home, then back: the app syncs when it becomes active.
    func backgroundAndReturn(pause seconds: TimeInterval = 2) {
        XCUIDevice.shared.press(.home)
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
        app.activate()
        _ = app.tabBars.firstMatch.waitForExistence(timeout: 10)
    }

    /// Polls `condition` (with UI idling in between) until it holds.
    func eventually(_ what: String, timeout: TimeInterval = 30, interval: TimeInterval = 1, file: StaticString = #filePath, line: UInt = #line, _ condition: () async throws -> Bool) async rethrows {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try? await Task.sleep(for: .seconds(interval))
        }
        attachScreenshot("timed out: \(what)")
        XCTFail("timed out after \(Int(timeout)) s: \(what)", file: file, line: line)
    }

    // MARK: Player

    func openPlayer() {
        if !app.buttons["player.playPause"].exists { waitFor(app.buttons["mini-player"], timeout: 20).tap() }
        waitFor(app.buttons["player.playPause"])
    }

    func closePlayer() {
        let close = app.buttons["player.close"]
        if close.exists { close.tap() }
        _ = app.buttons["player.playPause"].waitForNonExistence(timeout: 5)
    }

    var nowPlayingTitle: String {
        let mini = app.buttons["mini-player"]
        if mini.exists { return mini.label.replacingOccurrences(of: "Open Now Playing, ", with: "") }
        return ""
    }

    /// Drags the position slider to `fraction` of the item.
    func seekPlayer(to fraction: CGFloat) {
        let slider = waitFor(app.sliders["player.position"].firstMatch)
        slider.adjust(toNormalizedSliderPosition: fraction)
    }

    /// The Now Playing position slider's value in seconds (its value reads like "1:23 of 4:56").
    func playerPosition() -> TimeInterval? {
        let slider = app.sliders["player.position"].firstMatch
        guard slider.exists, let value = slider.value as? String else { return nil }
        return Self.seconds(String(value.split(separator: " ").first ?? ""))
    }

    static func seconds(_ text: String) -> TimeInterval? {
        let parts = text.split(separator: ":").compactMap { Double($0) }
        guard !parts.isEmpty, parts.count == text.split(separator: ":").count else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    /// Waits until playback is running and the position passes `seconds`.
    func waitForPlayback(past seconds: TimeInterval, timeout: TimeInterval = 30, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        var last: TimeInterval?
        while Date() < deadline {
            last = playerPosition()
            if let last, last >= seconds, app.buttons["player.playPause"].label == "Pause" { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        attachScreenshot("playback stuck")
        XCTFail("playback did not pass \(seconds) s (at \(String(describing: last)), \(app.buttons["player.playPause"].label))", file: file, line: line)
    }
}
