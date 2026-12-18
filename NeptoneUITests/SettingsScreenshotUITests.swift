import XCTest

/// Captures the Settings pages in light and dark on the fake server, for side-by-side review
/// with PowerJack and Wind Run. Opt-in, so it never runs in the normal suite:
///
///     TEST_RUNNER_NEPTONE_SETTINGS_SHOTS=1 \
///     TEST_RUNNER_NEPTONE_SETTINGS_SHOTS_DIR=/path/to/folder \
///     xcodebuild test … -only-testing:NeptoneUITests/SettingsScreenshotUITests
///
/// Every shot is attached to the result bundle first (`<name>.png`, kept always). Writing it
/// to the folder comes second and never fails the test, so the attachments are complete even
/// when the folder can't be written.
@MainActor
final class SettingsScreenshotUITests: XCTestCase {
    private let environment = ProcessInfo.processInfo.environment

    func testCaptureSettingsPages() throws {
        try XCTSkipUnless(environment["NEPTONE_SETTINGS_SHOTS"] != nil, "Set TEST_RUNNER_NEPTONE_SETTINGS_SHOTS=1 to capture Settings")
        continueAfterFailure = false

        for (theme, argument) in [("light", "--lamplight"), ("dark", "--observatory")] {
            let app = XCUIApplication()
            app.launchArguments = ["--fake-server", argument]
            app.launch()
            let settings = app.tabBars.buttons["Settings"]
            XCTAssertTrue(settings.waitForExistence(timeout: 15))
            settings.tap()

            capture(app, page: "Settings", name: "settings-top-\(theme)")

            open(app, row: app.buttons["settings.downloads"], page: "Downloads")
            capture(app, page: "Downloads", name: "downloads-top-\(theme)")
            let removeAll = app.buttons["storage.removeAll"]
            for _ in 0..<8 where !(removeAll.exists && removeAll.isHittable) { app.swipeUp() }
            XCTAssertTrue(removeAll.isHittable, "scrolled to Storage")
            capture(app, page: "Downloads", name: "downloads-scrolled-\(theme)")
            back(app, from: "Downloads")

            for (row, page, name) in [
                (app.buttons["settings.streaming"], "Streaming", "streaming"),
                (app.buttons["Appearance"].firstMatch, "Appearance", "appearance"),
                (app.buttons["Tabs"].firstMatch, "Tabs", "tabs"),
                (app.buttons["FAQ"].firstMatch, "FAQ", "faq"),
            ] {
                open(app, row: row, page: page)
                capture(app, page: page, name: "\(name)-\(theme)")
                back(app, from: page)
            }
            app.terminate()
        }
    }

    private func open(_ app: XCUIApplication, row: XCUIElement, page: String) {
        XCTAssertTrue(row.waitForExistence(timeout: 10), "row for \(page)")
        row.tap()
        XCTAssertTrue(app.navigationBars[page].waitForExistence(timeout: 10), page)
    }

    private func back(_ app: XCUIApplication, from page: String) {
        app.navigationBars[page].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
    }

    private func capture(_ app: XCUIApplication, page: String, name: String) {
        XCTAssertTrue(app.navigationBars[page].waitForExistence(timeout: 10), page)
        let png = XCUIScreen.main.screenshot().pngRepresentation

        // 1. Attachment first, always.
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "\(name).png"
        attachment.lifetime = .keepAlways
        add(attachment)

        // 2. Then, if asked, a direct write that can never fail the test.
        guard let path = environment["NEPTONE_SETTINGS_SHOTS_DIR"], !path.isEmpty else { return }
        do {
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try png.write(to: folder.appendingPathComponent("\(name).png"))
        } catch {
            print("host write failed: \(name) (\(error.localizedDescription))")
        }
    }
}
